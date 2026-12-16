require "spec"
require "./progress_client"
require "file_utils"
require "../src/marmennill/requires"
require "../src/marmennill/main"

private def with_workspace_document(source : String, *, library = false, &)
  root = File.join(Dir.tempdir, "marmennill-workspace-interactive-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  path = File.join(root, "src", library ? "workspace_interactive.cr" : "main.cr")
  Dir.mkdir_p(File.dirname(path))
  manifest = "name: workspace_interactive\n"
  unless library
    manifest += <<-YAML
      targets:
        workspace_interactive:
          main: src/main.cr
      YAML
  end
  File.write(File.join(root, "shard.yml"), manifest)
  File.write(path, source)

  begin
    Marmennill::EnvironmentConfig.run
    output = IO::Memory.new
    server = LSP::Server.new(IO::Memory.new, output)
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    uri = Marmennill::Utils.parse_file_uri(path)
    workspace.opened_documents[uri.to_s] = Marmennill::TextDocument.new(uri, workspace.projects.first?, source)
    yield server, workspace, uri, output
  ensure
    FileUtils.rm_rf(root)
  end
end

class Marmennill::Workspace
  def send_lightweight_query_for_test(document : Marmennill::TextDocument)
    lightweight_query_for(document)
  end

  def compiled_sites_for_test(uri : URI)
    request_state(@opened_documents[uri.to_s]).sites
  end

  def compile_invalidated_for_test?(key : String, since : Time::Instant? = nil)
    @documents_mutex.synchronize { compile_invalidated?(key, since) }
  end

  def publish_compiler_result_for_test(server, project, result)
    dispatch = @documents_mutex.synchronize { capture_dispatch_locked(project, project.entry_point?.not_nil!) }
    snapshot = Lightweight::ProjectSnapshot.build(result, project.root_path, dispatch, Lightweight::SnapshotMode::FullSemantic)
    project.install_snapshot(snapshot, dispatch.project_epoch).should be_true
    snapshot_installed(server, project, snapshot)
  end

  def install_indexes_for_test(project, index, summary)
    target = Marmennill::Utils.uri_to_path(project.entry_point?.not_nil!)
    digests = index.source_files.to_h { |path| {path, Digest::SHA256.hexdigest(File.read(path))} }
    generation = Lightweight::AnalysisGeneration.new(target, project.flags, "", Hash(String, Int32).new,
      Crystal::VERSION, project.epoch, source_digests: digests)
    calls = ProjectCallDiagnostics.new(project_index: index, prelude_index: Lightweight::Index.new)
    snapshot = Lightweight::ProjectSnapshot.new(generation, index.source_files, Hash(String, Array(String)).new,
      index, summary, calls, Lightweight::DetachedSnapshot.from_index(generation, index))
    project.install_snapshot(snapshot, project.epoch).should be_true
  end

  def publish_compiler_diagnostics_for_test(server, diagnostics, project_compile : Bool)
    @documents_mutex.synchronize { publish_compiler_diagnostics_locked(server, diagnostics, project_compile) }
    @projects.each { |owner| refresh_project_call_diagnostics(server, owner, force_publish: true) } if project_compile
  end
end

module Marmennill::Analysis
  def self.stdlib_llvm_error_for_test?(e : Crystal::CodeError)
    stdlib_llvm_error?(e)
  end
end

private def mark_workspace_document_dirty(document : Marmennill::TextDocument, contents : String, version : Int32 = 1)
  document.update_contents([{contents, nil}], version: version)
end

private def open_diagnostics_document(server, workspace, uri : String, text : String)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: text),
  ), server: server)
end

private def change_diagnostics_document(server, workspace, uri : String, text : String, version : Int32)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri, version: version),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: text)],
  ))
end

private def diagnostic_notifications(output : IO::Memory, uri : String)
  input = IO::Memory.new(output.to_s)
  reports = [] of LSP::PublishDiagnosticsParams
  while header = input.gets
    length = header.split(":").last.to_i
    input.gets
    message = input.read_string(length)
    next unless JSON.parse(message)["method"]? == "textDocument/publishDiagnostics"

    params = LSP::PublishDiagnosticsNotification.from_json(message).params
    reports << params if params.uri == uri
  end
  reports
end

private def diagnostic_reports(output : IO::Memory, uri : String)
  diagnostic_notifications(output, uri).map(&.diagnostics)
end

private def wait_for_workspace_notification(& : -> Bool)
  deadline = Time.instant + 10.seconds
  until yield
    raise "Timed out waiting for workspace notification" if Time.instant >= deadline
    sleep 10.milliseconds
  end
end

private def apply_formatting(source : String, from : {Int32, Int32}? = nil, to : {Int32, Int32}? = nil)
  server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
  controller = Marmennill::Controller.new(server, start: false)
  controller.on_init(LSP::InitializeParams.new(capabilities: LSP::ClientCapabilities.new))
  uri = URI.parse("untitled:format.cr")
  document = Marmennill::TextDocument.new(uri, nil, source)
  controller.workspace.opened_documents[uri.to_s] = document
  identifier = LSP::TextDocumentIdentifier.new(uri: uri.to_s)
  options = LSP::FormattingOptions.new(tab_size: 2, insert_spaces: true)
  request = if from && to
              range = LSP::Range.new(
                start: LSP::Position.new(line: from[0], character: from[1]),
                end: LSP::Position.new(line: to[0], character: to[1]),
              )
              params = LSP::DocumentRangeFormattingParams.new(text_document: identifier, options: options, range: range)
              LSP::DocumentRangeFormattingRequest.new(id: 1, params: params)
            else
              params = LSP::DocumentFormattingParams.new(text_document: identifier, options: options)
              LSP::DocumentFormattingRequest.new(id: 1, params: params)
            end
  edits = controller.on_request(request).as(Array(LSP::TextEdit))
  edits.size.should eq(1)
  document.contents.should eq(source)
  edit = edits.first
  if from && to
    {edit.range.start.line, edit.range.start.character}.should eq(from)
    {edit.range.end.line, edit.range.end.character}.should eq(to)
  end
  document.update_contents([{edit.new_text, edit.range}])
  document.contents
ensure
  controller.try(&.on_shutdown)
end

describe Marmennill::Workspace do
  it "formats multiple lines once and excludes the line at a column-zero endpoint" do
    source = "first=0\na=1\nb=2\nlast=3\n"
    apply_formatting(source, {1, 0}, {3, 0}).should eq("first=0\na = 1\nb = 2\nlast=3\n")
  end

  it "formats a partial line between UTF-16 columns without splitting the suffix" do
    source = "\"😀\"; a=1; b=2\n"
    apply_formatting(source, {0, 6}, {0, 9}).should eq("\"😀\"; a = 1; b=2\n")
  end

  it "preserves both partial lines around a multiline selection" do
    source = "head=0; a=1\nb=\"😀\"; tail=3\r\n"
    apply_formatting(source, {0, 8}, {1, 6}).should eq("head=0; a = 1\nb = \"😀\"; tail=3\r\n")
  end

  it "keeps line breaks separating the selection from adjacent statements" do
    source = "a=1\nb=2\n  c=3\n"
    apply_formatting(source, {0, 3}, {2, 2}).should eq("a=1\nb = 2\n  c=3\n")
    apply_formatting(source, {0, 3}, {1, 0}).should eq(source)
  end

  it "leaves empty selections unchanged" do
    source = "a=1\nb=2\n"
    apply_formatting(source, {1, 0}, {1, 0}).should eq(source)
    apply_formatting(source, {0, 2}, {0, 2}).should eq(source)
    apply_formatting("", {0, 0}, {0, 0}).should eq("")
  end

  it "formats through EOF with and without a selected final newline" do
    apply_formatting("a=1\nb=2\n", {1, 0}, {2, 0}).should eq("a=1\nb = 2\n")
    apply_formatting("a=1\nb=2", {1, 0}, {1, 3}).should eq("a=1\nb = 2")
  end

  it "still adds the final newline for whole-document formatting" do
    apply_formatting("a=1\nb=2").should eq("a = 1\nb = 2\n")
  end

  it "suppresses semantic hover inside comments and string literals while preserving interpolation hover" do
    comment_start = 35.chr
    source = <<-CRYSTAL
      def demo
        value = 1
        #{comment_start} comment text
        plain = "string text"
        interpolated = "value: \#{value}"
        value
      end
    CRYSTAL
    with_workspace_document(source) do |server, workspace, uri, _output|
      position = ->(fragment : String, token : String) do
        row = source.lines.index!(&.includes?(fragment))
        LSP::Position.new(line: row, character: source.lines[row].rindex(token).not_nil! + 1)
      end

      workspace.hover(server, uri, position.call("comment text", "comment")).should be_nil
      workspace.hover(server, uri, position.call("string text", "string")).should be_nil
      hover = workspace.hover(server, uri, position.call("value}", "value")).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("value : Int32")
    end
  end

  it "hovers rescue bindings with Crystal's merged exception types" do
    source = <<-CRYSTAL
      class BaseError < Exception
        def code
          1
        end
      end

      class LeafError < BaseError
        def code
          2
        end
      end

      class OtherError < Exception
      end

      module Checks
        class Exception
        end

        def self.untyped
          raise LeafError.new
        rescue untyped_error
          untyped_error.message
        end
      end

      def typed
        raise LeafError.new
      rescue typed_error : LeafError | BaseError
        typed_error.code
      end

      def leaf
        raise LeafError.new
      rescue leaf_error : LeafError
        leaf_error.code
      end

      def siblings
        raise OtherError.new
      rescue sibling_error : LeafError | OtherError
        sibling_error.message
      end

      exact = BaseError.new
      exact.code
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      lines = source.lines
      {
        {"rescue untyped_error", "untyped_error", "Exception+"},
        {"untyped_error.message", "untyped_error", "Exception+"},
        {"rescue typed_error", "typed_error", "BaseError+"},
        {"typed_error.code", "typed_error", "BaseError+"},
        {"leaf_error.code", "leaf_error", "LeafError"},
        {"sibling_error.message", "sibling_error", "Exception+"},
        {"exact.code", "exact", "BaseError"},
      }.each do |fragment, name, type|
        row = lines.index!(&.includes?(fragment))
        position = LSP::Position.new(line: row, character: lines[row].index!(name))
        hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent)
        hover.value.lines[1].should eq("#{name} : #{type}")
      end

      {"typed_error.code" => [1, 7], "leaf_error.code" => [7], "exact.code" => [1]}.each do |fragment, targets|
        row = lines.index! { |line| line.strip == fragment }
        position = LSP::Position.new(line: row, character: lines[row].index!("code"))
        workspace.definitions(server, uri, position).as(Array(LSP::Location)).map(&.range.start.line).sort.should eq(targets)
      end
    end
  end

  it "hovers typed fields and getters with virtual markers before and after compilation" do
    source = <<-CRYSTAL
      class Queue
      end
      class FastQueue < Queue
      end

      class StreamSocket
      end
      class ListeningSocket < StreamSocket
      end

      class Mailbox(T)
      end
      class SignalMailbox < Mailbox(Nil)
      end

      record Unack, queue : Queue

      class Reader
        getter typed_queue : Queue = Queue.new
        @@shared : Queue = Queue.new
        @mailbox : Mailbox(String)?
        @signals : Mailbox(Nil)?

        def initialize(@socket : StreamSocket)
          @socket
        end

        def values
          {@typed_queue, @@shared, @mailbox, @signals}
        end

        def exact_queue : Queue
          Queue.new
        end
      end

      reader = Reader.new(ListeningSocket.new)
      reader.values
      reader.typed_queue
      reader.exact_queue
      unack = Unack.new(Queue.new)
      unack.queue
      CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      lines = source.lines
      check = ->(phase : String) do
        {
          {"    @socket", "@socket", "@socket : StreamSocket+"},
          {"{@typed_queue,", "@typed_queue", "@typed_queue : Queue+"},
          {"{@typed_queue,", "@@shared", "@@shared : Queue+"},
          {"{@typed_queue,", "@mailbox", "@mailbox : Mailbox(String) | Nil"},
          {"{@typed_queue,", "@signals", "@signals : Mailbox(Nil)+ | Nil"},
          {"reader.typed_queue", "typed_queue", "Reader#typed_queue() : Queue+"},
          {"reader.exact_queue", "exact_queue", "Reader#exact_queue() : Queue"},
          {"unack.queue", "queue", "Unack#queue() : Queue+"},
        }.each do |fragment, name, signature|
          row = lines.index!(&.includes?(fragment))
          position = LSP::Position.new(line: row, character: lines[row].index!(name))
          hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent)
          actual = hover.value.lines[1]
          actual.should eq(signature), "Expected #{signature.inspect} in the #{phase} query, got #{actual.inspect}"
        end
      end

      check.call("source")
      result = Marmennill::Analysis.compile(server, uri, lib_path: File.join(Dir.current, "lib"), ignore_diagnostics: true).not_nil!
      workspace.publish_compiler_result_for_test(server, workspace.projects.first, result)
      check.call("compiled")
    end
  end

  it "resolves constructor-backed collection receivers in a library and after an edit" do
    source = <<-CRYSTAL
      class Entry
        def display : String
          "entry"
        end
      end

      abstract class EntryStore
      end

      class Store < EntryStore
        include Enumerable({String, Entry})
        getter entries

        def initialize(@entries = {} of String => Entry)
        end

        def add(key : String, entry : Entry)
          @entries[key] = entry
          @entries.size
        end

        def each(&)
          @entries.each { |item| yield item }
        end
      end

      class Application
        getter store

        def initialize
          @store = Store.new
        end

        def entry_source : EntryStore
          store
        end
      end

      report = {
        entry: Application.new.entry_source.each { |key, entry| entry.display },
      }
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      lines = source.lines
      at = ->(fragment : String, name : String) do
        line = lines.index!(&.includes?(fragment))
        LSP::Position.new(line: line, character: lines[line].rindex!(name))
      end
      hover_at = ->(fragment : String, name : String) do
        workspace.hover(server, uri, at.call(fragment, name)).not_nil!.contents.as(LSP::MarkupContent).value.lines[1]
      end
      header = at.call("def initialize(@entries", "@entries")
      hover_at.call("def initialize(@entries", "@entries").should eq("@entries : Hash(String, Entry)")
      workspace.type_definitions(server, uri, header).any?(&.uri.ends_with?("/hash.cr")).should be_true
      hover_at.call("@entries.size", "@entries").should eq("@entries : Hash(String, Entry)")
      member = at.call("entry.display", "display")
      document = workspace.opened_documents[uri.to_s]
      query = workspace.send_lightweight_query_for_test(document).not_nil!
      query.methods_named("Application", "store", class_method: false).map(&.return_type).should eq(["Store"])
      hover_at.call("entry.display", "entry").should eq("entry : Entry")
      workspace.definitions(server, uri, member).as(Array(LSP::Location)).map(&.range.start.line).should eq([1])
      workspace.type_definitions(server, uri, at.call("entry.display", "entry")).map(&.range.start.line).should eq([0])

      mark_workspace_document_dirty(document, source.sub("entry.display", "entry.dis"))
      prefix = LSP::Position.new(line: member.line, character: member.character + 3)
      workspace.completion(server, uri, prefix, "s").not_nil!.items.map(&.insert_text).should contain("display")

      conflicting = source.sub("@entries.size", "consume((@entries = entry))")
      mark_workspace_document_dirty(document, conflicting, 2)
      query = workspace.send_lightweight_query_for_test(document).not_nil!
      query.backing_ivar_types("Store", "@entries").should be_empty
      query.methods_named("Store", "entries", class_method: false).map(&.return_type).should eq([nil])
      mark_workspace_document_dirty(document, source.sub("  def initialize\n    @store = Store.new", "  def initialize\n    @store = Store.new\n    @store = Entry.new"), 3)
      query = workspace.send_lightweight_query_for_test(document).not_nil!
      query.methods_named("Application", "store", class_method: false).map(&.return_type).should eq([nil])
    end
  end

  it "uses typed yield results and leaves an unconstrained yield unknown" do
    source = <<-CRYSTAL
      alias Formatter = Proc(Int32, String)

      def format_one(&block : Int32 -> String)
        formatted = yield 1
        formatted
      end

      def format_alias(&block : Formatter)
        aliased = yield 2
        aliased
      end

      def defer_result(&)
        unknown_result = yield 1
        unknown_result
      end
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      [3, 8].each do |line|
        position = LSP::Position.new(line: line, character: 2)
        workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should end_with(" : String")
        workspace.type_definitions(server, uri, position).any?(&.uri.ends_with?("/string.cr")).should be_true
      end
      position = LSP::Position.new(line: 13, character: 2)
      workspace.type_definitions(server, uri, position).should be_empty
    end
  end

  it "keeps the existing local field evidence for a scalar compound assignment" do
    source = <<-CRYSTAL
      class Counter
        def initialize
          @count = 1
        end

        def increase(value : Int32)
          @count += value
        end
      end
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      [2, 6].each do |line|
        position = LSP::Position.new(line: line, character: 4)
        workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("@count : Int32")
        workspace.type_definitions(server, uri, position).any?(&.uri.ends_with?("/int.cr")).should be_true
      end
      operator = LSP::Position.new(line: 6, character: 11)
      workspace.definitions(server, uri, operator).as(Array(LSP::Location)).any?(&.uri.ends_with?("/primitives.cr")).should be_true
    end
  end

  it "projects a standard builder's yielded receiver through a same-file caller" do
    source = <<-CRYSTAL
      require "json"

      class Report
        def write(io : IO)
          JSON.build(io, 2) do |builder|
            builder.object do
              builder.field("name") { export(builder) }
            end
          end
        end

        private def export(writer)
          writer.string("entry")
        end

        private def unused(raw)
          raw
        end
      end
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      type = LSP::Position.new(line: 11, character: 21)
      workspace.type_definitions(server, uri, type).map(&.uri).any?(&.ends_with?("/json/builder.cr")).should be_true
      workspace.type_definitions(server, uri, LSP::Position.new(line: 16, character: 4)).should be_empty
      field_column = source.lines[6].index!("field")
      field = LSP::Position.new(line: 6, character: field_column)
      workspace.definitions(server, uri, field).as(Array(LSP::Location)).any? do |target|
        target.uri.ends_with?("/json/builder.cr") && target.range.start.line == 287
      end.should be_true

      edited = source.sub(/field\("name"\).*/, "fi")
      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s], edited)
      prefix = LSP::Position.new(line: 6, character: field_column + 2)
      workspace.completion(server, uri, prefix, "i").not_nil!.items.map(&.insert_text).should contain("field")
    end
  end

  it "keeps the Fiber result and early nil exit of a selected source helper" do
    source = <<-CRYSTAL
      class Worker
        def schedule(skip : Bool)
          return if skip
          spawn perform, name: "worker"
        end

        def perform : Nil
          nil
        end
      end

      Worker.new.schedule(false)
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      call = LSP::Position.new(line: 11, character: "Worker.new.".size)
      workspace.hover(server, uri, call).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should end_with(" : Fiber | Nil")
      workspace.type_definitions(server, uri, call).any?(&.uri.ends_with?("/fiber.cr")).should be_true

      shadowed = source.sub("class Worker\n", "class Worker\n  macro spawn(call, *, name = nil)\n    :other\n  end\n")
      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s], shadowed)
      edited_call = LSP::Position.new(line: 14, character: call.character)
      workspace.type_definitions(server, uri, edited_call).should be_empty
    end
  end

  it "merges verified results from same-file implementations of an abstract call" do
    source = <<-CRYSTAL
      abstract class Lookup
        abstract def find(input)

        def inspect_result(input)
          result = find(input)
          result
        end
      end

      class FixedLookup < Lookup
        def find(input) : String
          "fixed"
        end
      end

      class OptionalLookup < Lookup
        def find(input)
          if input
            result = fallback
            result
          end
        end

        def fallback : String
          "optional"
        end
      end
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      position = LSP::Position.new(line: 4, character: 4)
      workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("result : String | Nil")
      workspace.type_definitions(server, uri, LSP::Position.new(line: 3, character: 21)).should be_empty
    end
  end

  it "preserves a virtual alias member through a named tuple field projection" do
    source = <<-CRYSTAL
      class ProjectionBase
        def label
          "base"
        end
      end

      class ProjectionChild < ProjectionBase
        def label
          "child"
        end
      end

      alias ProjectionItem = ProjectionBase
      alias Projected = ProjectionItem | Nil

      class Projection
        @row : NamedTuple(item: Projected) = {item: nil}

        def inspect_row
          projected = @row[:item]
          projected.not_nil!.label
          exact = ProjectionBase.new
          exact.label
        end
      end
      CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      workspace.recalculate_dependencies(server, workspace.projects.first)
      lines = source.lines
      position = ->(fragment : String, token : String) do
        line = lines.index!(&.includes?(fragment))
        LSP::Position.new(line: line, character: lines[line].index!(token))
      end
      alias_hover = workspace.hover(server, uri, position.call("alias Projected", "Projected")).not_nil!
      alias_hover.contents.as(LSP::MarkupContent).value.lines[1].should eq("ProjectionBase+ | Nil")
      projected = workspace.hover(server, uri, position.call("projected.not_nil!", "projected")).not_nil!
      projected.contents.as(LSP::MarkupContent).value.lines[1].should eq("projected : ProjectionBase+ | Nil")
      exact = workspace.hover(server, uri, position.call("exact.label", "exact")).not_nil!
      exact.contents.as(LSP::MarkupContent).value.lines[1].should eq("exact : ProjectionBase")

      virtual_definitions = workspace.definitions(server, uri, position.call("projected.not_nil!", "label")).as(Array(LSP::Location))
      virtual_definitions.map { |target| {target.uri, target.range.start.line} }.sort.should eq([{uri.to_s, 1}, {uri.to_s, 7}])
      exact_definitions = workspace.definitions(server, uri, position.call("exact.label", "label")).as(Array(LSP::Location))
      exact_definitions.map { |target| {target.uri, target.range.start.line} }.should eq([{uri.to_s, 1}])
    end
  end

  it "shows the selected source overload's instantiated result on first hover and after a provider edit" do
    main = <<-CRYSTAL
      require "./catalog"

      catalog = Catalog(String).new("first")
      catalog.describe(1)
      catalog.describe(1, label: :custom)
      catalog.check(false)
      catalog.unresolved(false)
      catalog.truly_unresolved(false)
      catalog.forward { |item| item }
      CRYSTAL
    provider = <<-CRYSTAL
      class Catalog(T)
        def initialize(@item : T)
        end

        def describe(page : Int32, *, label = "default")
          counts, pending = totals
          {item: @item, label: label, stats: {counts: counts, pending: pending}}
        end

        def describe(page : String, *, label = "default")
          0
        end

        def totals : {UInt64, UInt64}
          {1_u64, 0_u64}
        end

        def check(available : Bool)
          refuse unless available
        end

        private def refuse
          raise "missing"
        end

        def unresolved(available : Bool)
          external_result unless available
        end

        def truly_unresolved(available : Bool)
          UnknownExternalSource.fetch unless available
        end

        private def external_result
          case @item
          when ""
            0
          else
            1
          end
        end

        def forward(&transform : T -> _)
          convert(&transform)
        end

        private def convert(&transform : T -> _)
          {original: @item, mapped: transform.call(@item)}
        end
      end
      CRYSTAL

    with_workspace_document(main) do |server, workspace, uri, _|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "catalog.cr")
      provider_uri = Marmennill::Utils.path_to_uri(path)
      File.write(path, provider)
      hover_at = ->(line : Int32) do
        position = LSP::Position.new(line: line, character: "catalog.".size)
        workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1]
      end
      hover_at.call(3).should eq("Catalog(String)#describe(page : Int32, *, label = \"default\") : NamedTuple(item: String, label: String, stats: NamedTuple(counts: UInt64, pending: UInt64))")
      hover_at.call(4).should eq("Catalog(String)#describe(page : Int32, *, label = \"default\") : NamedTuple(item: String, label: Symbol, stats: NamedTuple(counts: UInt64, pending: UInt64))")
      hover_at.call(5).should eq("Catalog(String)#check(available : Bool) : Nil")
      hover_at.call(6).should eq("Catalog(String)#unresolved(available : Bool) : Int32 | Nil")
      hover_at.call(7).should eq("Catalog(String)#truly_unresolved(available : Bool)")
      hover_at.call(8).should eq("Catalog(String)#forward(&transform : String -> _) : NamedTuple(original: String, mapped: String)")
      targets = workspace.definitions(server, uri, LSP::Position.new(line: 3, character: "catalog.".size)).as(Array(LSP::Location))
      targets.map { |target| {target.uri, target.range.start.line} }.should eq([{provider_uri, 4}])

      open_diagnostics_document(server, workspace, provider_uri, provider)
      edited = provider.sub("label = \"default\"", "label = 1.5")
      change_diagnostics_document(server, workspace, provider_uri, edited, 2)
      hover_at.call(3).should eq("Catalog(String)#describe(page : Int32, *, label = 1.5) : NamedTuple(item: String, label: Float64, stats: NamedTuple(counts: UInt64, pending: UInt64))")
    end
  end

  it "binds an untyped forwarder from a selected sibling call on the first body request" do
    entry = "require \"./router\"\nrequire \"./caller\"\n"
    router = <<-CRYSTAL
      class Router
        def forward(input)
          unpack(input)
        end

        private def unpack(payload)
          payload
        end

        def identity(value)
          value
        end

        def uncalled(raw)
          raw
        end

        def forward(input : Bool)
          input
        end
      end

      class Other
        def forward(input)
          input
        end
      end
      CRYSTAL
    caller = <<-CRYSTAL
      Router.new.forward(7)
      Other.new.forward(false)
      Router.new.identity("first")
      Router.new.identity(42)
      Router.new.forward(false)
      CRYSTAL

    with_workspace_document(entry, library: true) do |server, workspace, uri|
      directory = File.dirname(Marmennill::Utils.uri_to_path(uri))
      router_path = File.join(directory, "router.cr")
      caller_path = File.join(directory, "caller.cr")
      File.write(router_path, router)
      File.write(caller_path, caller)
      router_uri = Marmennill::Utils.parse_file_uri(router_path)
      caller_uri = Marmennill::Utils.parse_file_uri(caller_path)
      open_diagnostics_document(server, workspace, router_uri.to_s, router)
      position = LSP::Position.new(line: 6, character: 4)
      targets = -> { workspace.type_definitions(server, router_uri, position) }
      hover = -> { workspace.hover(server, router_uri, position).try(&.contents.as(LSP::MarkupContent).value.lines[1]) }
      targets.call.any?(&.uri.ends_with?("/int.cr")).should be_true
      hover.call.should eq("payload : Int32")
      workspace.definitions(server, router_uri, position).as(Array(LSP::Location)).map(&.range.start.line).should eq([5])

      open_diagnostics_document(server, workspace, caller_uri.to_s, caller)
      change_diagnostics_document(server, workspace, caller_uri.to_s, caller.sub("forward(7)", "forward(\"next\")"), 2)
      targets.call.any?(&.uri.ends_with?("/string.cr")).should be_true
      hover.call.should eq("payload : String")
      change_diagnostics_document(server, workspace, caller_uri.to_s, caller.sub("Router.new.forward", "Other.new.forward"), 3)
      targets.call.should be_empty
      hover.call.should be_nil
      workspace.hover(server, router_uri, LSP::Position.new(line: 14, character: 4)).should be_nil
      {2 => "String", 3 => "Int32"}.each do |line, type|
        call = LSP::Position.new(line: line, character: caller.lines[line].index!("identity"))
        workspace.hover(server, caller_uri, call).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should end_with(" : #{type}")
      end
    end
  end

  it "uses typed record fields and the declared block method in source navigation" do
    source = <<-'CRYSTAL'
      module Messages
        record Old, tag : Bool
        record Event, tag : String, count : Int32 do
          def label : String
            "#{@tag}=#{@count}"
          end
        end

        def self.first(event : Event)
          event.label
        end
      end
      CRYSTAL
    with_workspace_document(source, library: true) do |server, workspace, uri|
      lines = source.lines
      {"@tag" => "String", "@count" => "Int32"}.each do |field, type|
        position = LSP::Position.new(line: 4, character: lines[4].index!(field))
        locations = workspace.type_definitions(server, uri, position)
        locations.any?(&.uri.ends_with?(type == "String" ? "/string.cr" : "/int.cr")).should be_true
        workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("#{field} : #{type}")
        target = workspace.definitions(server, uri, position).as(Array(LSP::Location)).first.range
        start = lines[2].index!(field.lchop('@'))
        {target.start.line, target.start.character, target.end.line, target.end.character}.should eq({2, start, 2, start + field.size - 1})
      end
      call = LSP::Position.new(line: 9, character: lines[9].index!("label"))
      workspace.type_definitions(server, uri, call).any?(&.uri.ends_with?("/string.cr")).should be_true
      workspace.definitions(server, uri, call).as(Array(LSP::Location)).map(&.range.start.line).should eq([3])
    end
  end

  it "binds grouped assignments at a selected yield and keeps an unknown yield input unknown" do
    source = <<-CRYSTAL
      class Packet
      end

      class Store
        def fetch(key : String) : Packet?
          Packet.new
        end
      end

      class Reader
        def initialize(@store : Store)
        end

        def read(key : String, &)
          if key && (packet = @store.fetch(key))
            yield packet
          end
        end

        def read_both(key : String, &)
          if key && (packet = @store.fetch(key))
            yield packet
          else
            yield missing_packet
          end
        end

        def sample
          read("x") { |value| value }
          read_both("x") { |value| value }
        end
      end
      CRYSTAL
    with_workspace_document(source, library: true) do |server, workspace, uri|
      lines = source.lines
      rows = lines.map_with_index { |line, i| i if line.includes?("|value|") }.compact
      known, unknown = rows.map { |i| LSP::Position.new(line: i, character: lines[i].rindex!("value")) }
      workspace.type_definitions(server, uri, known).map(&.range.start.line).should eq([0])
      workspace.hover(server, uri, known).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("value : Packet")
      workspace.type_definitions(server, uri, unknown).should be_empty
      workspace.hover(server, uri, unknown).should be_nil
    end
  end

  it "replays selected folds with a stable accumulator in an uncompiled library" do
    source = <<-CRYSTAL
      module Results
        def self.totals(unbound)
          unsigned = [1_u64, 2_u64]
          unsigned.sum { |element| element }
          unsigned.reduce(0_u64) { |memo, element| memo + element }
          unsigned.reduce(0_u64) { |memo, element| unbound }
          [1, 2].reduce(0) { |memo, element| memo + element }
        end
      end
      CRYSTAL

    with_workspace_document(source, library: true) do |server, workspace, uri|
      workspace.projects.first.library_mode?.should be_true
      lines = source.lines
      cases = [{3, "sum", "UInt64"}, {4, "reduce", "UInt64"}, {5, "reduce", nil}, {6, "reduce", "Int32"}]
      cases.each do |line, token, result_type|
        position = LSP::Position.new(line: line, character: lines[line].index!(token))
        hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1]
        targets = workspace.type_definitions(server, uri, position)
        if result_type
          hover.should end_with(" : #{result_type}")
          targets.any? do |location|
            path = Marmennill::Utils.uri_to_path(location.uri)
            File.basename(path) == "int.cr" && File.read_lines(path)[location.range.start.line].includes?("struct #{result_type}")
          end.should be_true
        else
          hover.should end_with("#reduce(memo, &)")
          targets.should be_empty
        end
      end
    end
  end

  it "uses a source call result as the receiver of the next selected call" do
    source = <<-CRYSTAL
      module Participant
        abstract def names : Array(String)
      end

      class Group
        include Participant

        def names : Array(String)
          ["name"]
        end
      end

      class Directory
        @group : Participant? = Group.new

        def names
          local = @group.try(&.names)
          local || [] of String
        end
      end

      directory = Directory.new
      directory.names.any? { |name| name.empty? }
      directory.names.reject { |name| name.empty? }
      CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      {"any?" => {"Bool", "/bool.cr"}, "reject" => {"Array(String)", "/array.cr"}}.each do |token, (result_type, suffix)|
        lines = source.lines
        line = lines.index!(&.starts_with?("directory.names.#{token}"))
        position = LSP::Position.new(line: line, character: lines[line].index!(token))
        hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1]
        hover.should end_with(" : #{result_type}")
        targets = workspace.type_definitions(server, uri, position)
        targets.any? { |location| location.uri.ends_with?(suffix) }.should be_true
      end
    end
  end

  it "resolves grouped shard getters from an untyped parameter across files" do
    main = <<-CRYSTAL
      require "wire"
      require "./router"

      class Client
        @routers = [Router.new] of AbstractRouter

        private def with_router(&)
          if router = @routers[0]?
            yield router
          end
        end

        def route(input : Wire::Publish | Wire::Return)
          case input
          when Wire::Publish
            forward(input)
          when Wire::Return
            OtherRouter.new.accept(input)
          end
        end

        private def forward(input)
          with_router &.accept(input)
        end
      end

      Client.new.route(Wire::Publish.new("publish"))
      Client.new.route(Wire::Return.new("return"))
      CRYSTAL
    router = <<-CRYSTAL
      abstract class AbstractRouter
      end

      class Router < AbstractRouter
        def accept(frame)
          frame.topic
          frame.durable
        end

        def typed(frame : Wire::Publish)
          frame.topic
        end
      end

      class OtherRouter
        def accept(frame)
          frame.topic
        end
      end
      CRYSTAL
    frames = <<-CRYSTAL
      module Wire
        struct Publish
          getter topic, durable

          def initialize(@topic : String, @durable = true)
          end
        end

        struct Return
          getter topic

          def initialize(@topic : String)
          end
        end
      end
      CRYSTAL

    with_workspace_document(main) do |server, workspace, main_uri, _|
      project = workspace.projects.first
      router_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(main_uri)), "router.cr")
      shard_path = File.join(project.default_lib_path, "wire", "src", "wire.cr")
      Dir.mkdir_p(File.dirname(shard_path))
      File.write(shard_path, frames)
      File.write(router_path, router)
      File.write(File.join(File.dirname(router_path), "unused.cr"), "Router.new.accept(Wire::Return.new(\"unused\") )")
      router_uri = Marmennill::Utils.parse_file_uri(router_path)
      open_diagnostics_document(server, workspace, router_uri.to_s, router)
      shard_uri = Marmennill::Utils.path_to_uri(shard_path)
      check = -> {
        {5 => 2, 6 => 2, 10 => 2, 16 => 9}.each do |row, getter_row|
          field = router.lines[row].strip.split('.').last
          start = frames.lines[getter_row].index!(field)
          targets = workspace.definitions(server, router_uri, LSP::Position.new(line: row, character: 10)).as(Array(LSP::Location))
          targets.map { |target| {target.uri, target.range.start.line, target.range.start.character, target.range.end.line, target.range.end.character} }
            .should eq([{shard_uri, getter_row, start, getter_row, start + field.size}])
        end
      }

      check.call
      workspace.recalculate_dependencies(server, project)
      check.call
      result = Marmennill::Analysis.compile(server, main_uri, lib_path: project.default_lib_path, ignore_diagnostics: true).not_nil!
      workspace.publish_compiler_result_for_test(server, project, result)
      check.call
    end
  end

  it "scopes stdlib reopenings to the entry point, including unsaved shard imports" do
    root = File.join(Dir.tempdir, "marmennill-scoped-types-#{Random::Secure.hex(8)}")
    main = File.join(root, "src", "main.cr")
    shard = File.join(root, "lib", "formats", "src", "formats.cr")
    Dir.mkdir_p(File.dirname(main))
    Dir.mkdir_p(File.dirname(shard))
    File.write(File.join(root, "shard.yml"), "name: sample\ntargets:\n  sample:\n    main: src/main.cr\n")
    File.write(File.join(root, "src", "unused.cr"), "require \"uri/yaml\"\n")
    source = "require \"formats\"\nclass URI\nend\nURI.parse(\"https://example.org\")\n"
    File.write(main, source)
    File.write(shard, "require \"uri\"\n")
    begin
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(main)
      open_diagnostics_document(server, workspace, uri.to_s, source)
      open_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), File.read(shard))
      stdlib = File.dirname(Crystal::CrystalPath.new.find("uri").first)
      base = ["uri.cr", "uri/encoding.cr", "uri/params.cr", "uri/uri_parser.cr"].map { |file| File.expand_path(file, stdlib) } + [main]
      targets = -> {
        hits = workspace.definitions(server, uri, LSP::Position.new(line: 3, character: 1)).as(Array(LSP::Location))
        hits.map { |hit| Marmennill::Utils.uri_to_path(hit.uri) }.sort
      }
      targets.call.should eq(base.sort)
      change_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), "require \"uri/json\"", 2)
      targets.call.should eq((base + [File.join(stdlib, "uri", "json.cr")]).sort)
      change_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), "require \"uri\"", 3)
      targets.call.should eq(base.sort)
      workspace.recalculate_dependencies(server, workspace.projects.first)
      targets.call.should eq(base.sort)
      workspace.projects.first.required_files(shard, {} of String => String).should contain(main)
      change_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), "require \"uri/yaml\"", 4)
      targets.call.should eq((base + [File.join(stdlib, "uri", "yaml.cr")]).sort)
      change_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), "require \"uri/json\"", 5)
      File.write(shard, "require \"uri/json\"")
      workspace.handle_save(server, LSP::DidSaveTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: Marmennill::Utils.path_to_uri(shard))))
      workspace.recalculate_dependencies(server, workspace.projects.first)
      change_diagnostics_document(server, workspace, Marmennill::Utils.path_to_uri(shard), "require \"uri\"", 6)
      targets.call.should eq(base.sort)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "publishes syntax errors on open and change and clears them when fixed" do
    with_workspace_document("puts 1\n") do |server, workspace, uri, output|
      file_uri = uri.to_s
      broken = "puts 1\nif true\n"
      open_diagnostics_document(server, workspace, file_uri, broken)
      reports = diagnostic_reports(output, file_uri)
      reports.size.should eq(1)
      reports[0].first.range.start.line.should eq(2)
      reports[0].first.source.should eq(Marmennill::Utils.uri_to_path(uri))

      change_diagnostics_document(server, workspace, file_uri, "puts 2\n", 2)
      diagnostic_reports(output, file_uri).last.should be_empty
      change_diagnostics_document(server, workspace, file_uri, broken, 3)
      diagnostic_reports(output, file_uri).last.first.range.start.line.should eq(2)
      change_diagnostics_document(server, workspace, file_uri, "puts 3\n", 4)
      diagnostic_reports(output, file_uri).map(&.size).should eq([1, 0, 1, 0])
    end
  end

  it "type-checks standalone buffers on open and change and uses their exact URI" do
    with_workspace_document("puts 1\n") do |server, workspace, entry, output|
      uri = Marmennill::Utils.path_to_uri(File.join(File.dirname(File.dirname(Marmennill::Utils.uri_to_path(entry))), "standalone buffer.cr"))
      broken = "value = 1\nvalue.nonexistent_standalone_method\n"
      open_diagnostics_document(server, workspace, uri, broken)
      wait_for_workspace_notification { diagnostic_reports(output, uri).size == 1 }
      report = diagnostic_reports(output, uri).last.first
      report.message.should contain("nonexistent_standalone_method")
      report.range.start.line.should eq(1)

      change_diagnostics_document(server, workspace, uri, "puts 1\n", 2)
      wait_for_workspace_notification { diagnostic_reports(output, uri).size == 2 }
      diagnostic_reports(output, uri).last.should be_empty

      change_diagnostics_document(server, workspace, uri, "\n#{broken}", 3)
      wait_for_workspace_notification { diagnostic_reports(output, uri).size == 3 }
      diagnostic_reports(output, uri).last.first.range.start.line.should eq(2)

      change_diagnostics_document(server, workspace, uri, broken, 4)
      workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: uri)))
      open_diagnostics_document(server, workspace, uri, "puts 2\n")
      wait_for_workspace_notification { diagnostic_reports(output, uri).size >= 5 }
      diagnostic_reports(output, uri).map(&.size).should eq([1, 0, 1, 0, 0])
    end
  end

  it "preserves and restores a startup semantic diagnostic on a project buffer" do
    source = "x = 42\nx.nonexistent_type_method\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      file_uri = uri.to_s
      workspace.recalculate_dependencies(server, workspace.projects.first)
      server.enable_progress_for_test
      workspace.compile(server, uri, ignore_diagnostics: false)
      server.pending_sent_count.should eq(0)
      startup_reports = diagnostic_reports(output, file_uri)
      startup_reports.size.should eq(1)
      semantic = startup_reports.first.first
      semantic.message.should contain("nonexistent_type_method")

      open_diagnostics_document(server, workspace, file_uri, source)
      change_diagnostics_document(server, workspace, file_uri, source + "# Still broken\n", 2)
      diagnostic_reports(output, file_uri).size.should eq(1)

      change_diagnostics_document(server, workspace, file_uri, source + "if true\n", 3)
      diagnostic_reports(output, file_uri).last.first.range.start.line.should eq(3)

      change_diagnostics_document(server, workspace, file_uri, source, 4)
      reports = diagnostic_reports(output, file_uri)
      reports.size.should eq(3)
      reports.last.map(&.to_json).should eq([semantic.to_json])
    end
  end

  it "reconciles compiler diagnostics with a buffer opened during startup" do
    source = "def broken\n  1.counterfactual_missing\nend\nbroken\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)
      diagnostics = Marmennill::Diagnostics.new
      Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        wants_doc: true,
        compiler_flags: project.flags,
        diagnostics: diagnostics,
      )

      file_uri = uri.to_s
      opened = source + "# trailing comment\n"
      open_diagnostics_document(server, workspace, file_uri, opened)
      workspace.publish_compiler_diagnostics_for_test(server, diagnostics, true)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(1)
      report.diagnostics.size.should eq(1)
      report.diagnostics.first.message.should contain("counterfactual_missing")
      report.diagnostics.first.range.start.line.should eq(1)
      report.diagnostics.first.range.start.character.should eq(4)

      moved = "\n" + opened
      change_diagnostics_document(server, workspace, file_uri, moved, 2)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(2)
      report.diagnostics.first.range.start.line.should eq(2)

      fixed = moved.sub("counterfactual_missing", "to_i")
      change_diagnostics_document(server, workspace, file_uri, fixed, 3)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(3)
      report.diagnostics.should be_empty
    end
  end

  it "publishes project call diagnostics for each edited version and clears corrected calls" do
    source = <<-CRYSTAL
      require "./overloads"

      def project_diagnostic_overload(value : Int32) : Int32
        value
      end

      def project_diagnostic_overload(value : String) : String
        value
      end

      def project_diagnostic_int(value : Int32) : Int32
        value
      end

      def from_sibling(value : Int32)
        value
      end

      def with_private_overload(value : Int32)
        value
      end

      private def with_private_overload(value : String)
        value
      end

      project_diagnostic_overload("valid")
      from_sibling("valid")
      with_private_overload("valid")
      123.generated_integer_method
      marker = 1
      project_diagnostic_int(1)
      CRYSTAL
    with_workspace_document(source) do |server, workspace, uri, output|
      sibling = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "overloads.cr")
      sibling_source = <<-CRYSTAL
        def from_sibling(value : String)
          value
        end

        macro define_integer_method
          struct Int32
            def generated_integer_method
              self
            end
          end
        end

        define_integer_method
        CRYSTAL
      File.write(sibling, sibling_source)
      file_uri = uri.to_s.sub("main.cr", "%6Dain.cr")
      workspace.recalculate_dependencies(server, workspace.projects.first)

      unknown = source.sub("project_diagnostic_int(1)", "123.project_diagnostic_missing")
      open_diagnostics_document(server, workspace, file_uri, unknown)
      notifications = diagnostic_notifications(output, file_uri)
      notifications.map(&.version).should eq([1])
      report = notifications.last.diagnostics.first
      report.message.should contain("undefined method 'project_diagnostic_missing' for Int32")
      report.range.start.line.should eq(unknown.lines.size - 1)

      change_diagnostics_document(server, workspace, file_uri, "\n#{unknown.sub("marker = 1", "marker = 2")}", 2)
      report = diagnostic_reports(output, file_uri).last.first
      report.range.start.line.should eq(unknown.lines.size)

      mismatch = source.sub("project_diagnostic_int(1)", "project_diagnostic_int(\"wrong\")")
      change_diagnostics_document(server, workspace, file_uri, mismatch, 3)
      report = diagnostic_reports(output, file_uri).last.first
      report.message.should contain("expected argument")
      report.message.should contain("project_diagnostic_int")
      report.range.start.line.should eq(mismatch.lines.size - 1)

      added_overload = sibling_source + "\ndef project_diagnostic_int(value : String); value; end\n"
      sibling_uri = Marmennill::Utils.path_to_uri(sibling)
      open_diagnostics_document(server, workspace, sibling_uri, added_overload)
      diagnostic_reports(output, file_uri).last.should be_empty

      change_diagnostics_document(server, workspace, sibling_uri, sibling_source, 2)
      diagnostic_reports(output, file_uri).last.first.message.should contain("project_diagnostic_int")

      appended_mismatch = source + "\ndef another_restriction(value : Int32); value; end\nanother_restriction(\"wrong\")\n"
      change_diagnostics_document(server, workspace, file_uri, appended_mismatch, 4)
      diagnostic_reports(output, file_uri).last.first.message.should contain("another_restriction")

      corrected = source.sub("project_diagnostic_int(1)", "project_diagnostic_overload(\"also valid\")")
      change_diagnostics_document(server, workspace, file_uri, corrected, 5)
      notifications = diagnostic_notifications(output, file_uri)
      notifications.map(&.version).should eq([1, 2, 3, 3, 3, 4, 5])
      notifications.map(&.diagnostics.size).should eq([1, 1, 1, 0, 1, 1, 0])
    end
  end

  it "clears a saved project call diagnostic after adding a matching overload" do
    source = "def restricted_call(value : Int32); value; end\nrestricted_call(\"value\")\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      file_uri = uri.to_s
      workspace.recalculate_dependencies(server, workspace.projects.first)
      server.enable_progress_for_test
      workspace.compile(server, uri, ignore_diagnostics: false)
      server.pending_sent_count.should eq(0)
      diagnostic_reports(output, file_uri).last.first.message.should contain("restricted_call")

      open_diagnostics_document(server, workspace, file_uri, source)
      corrected = source + "def restricted_call(value : String); value; end\n"
      change_diagnostics_document(server, workspace, file_uri, corrected, 2)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(2)
      report.diagnostics.should be_empty
    end
  end

  {
    {"../../shared", "../shared.cr", "SharedWidget"},
    {"./widgets/**", "custom/widgets/deep/leaf.cr", "LeafWidget"},
    {"../src/bridge", "src/indexed.cr", "IndexedWidget"},
  }.each do |required, sibling, type_name|
    it "refreshes cold definition ranges through #{required} before dependencies publish" do
      parent = File.join(Dir.tempdir, "marmennill-relative-require-#{Random::Secure.hex(8)}")
      root = File.join(parent, "app")
      main_path = File.join(root, "custom", "main.cr")
      sibling_path = File.expand_path(sibling, root)
      main_source = "require \"./first\"\nrequire \"#{required}\"\n#{type_name}.new\n"
      sibling_source = "class #{type_name}\nend\n"
      begin
        Dir.mkdir_p(File.dirname(main_path))
        Dir.mkdir_p(File.dirname(sibling_path))
        Dir.mkdir_p(File.join(root, "src"))
        File.write(File.join(root, "shard.yml"), "name: app\ntargets:\n  app:\n    main: src/entry.cr\n")
        File.write(File.join(root, "src", "entry.cr"), "")
        if required == "../src/bridge"
          File.write(File.join(root, "src", "bridge.cr"), "require \"./indexed\"")
        end
        File.write(File.join(root, "custom", "first.cr"), "")
        File.write(main_path, main_source)
        File.write(sibling_path, sibling_source)
        Process.run("crystal", ["build", "--no-codegen", main_path], error: STDERR).success?.should be_true

        Marmennill::EnvironmentConfig.run
        server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
        workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
        project = workspace.projects.first
        project.entry_point?.should_not be_nil
        project.dependencies.size.should eq(1)
        main_uri = Marmennill::Utils.parse_file_uri(main_path)
        sibling_uri = Marmennill::Utils.path_to_uri(sibling_path)
        open = ->(uri : String, source : String) do
          workspace.open_document(LSP::DidOpenTextDocumentParams.new(
            text_document: LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: source),
          ))
        end
        check_range = ->(line : Int32) do
          position = LSP::Position.new(line: 2, character: 3)
          locations = workspace.definitions(server, main_uri, position).as(Array(LSP::Location))
          locations.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
            .should eq([{sibling_uri, line, 6, line, 6 + type_name.size}])
        end

        open.call(main_uri.to_s, main_source)
        check_range.call(0)
        document = workspace.opened_documents[main_uri.to_s]
        cached = workspace.send_lightweight_query_for_test(document).not_nil!
        workspace.send_lightweight_query_for_test(document).should be(cached)
        disk_index = project.source_index.not_nil!
        open.call(sibling_uri, "\n" + sibling_source)
        check_range.call(1)
        project.source_index.should be(disk_index)
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: sibling_uri, version: 2),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: "\n\n" + sibling_source)],
        ))
        check_range.call(2)
        project.source_index.should be(disk_index)
        workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: sibling_uri)))
        check_range.call(0)
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end

  it "follows transitive relative requires and shallow wildcards once per file" do
    parent = File.join(Dir.tempdir, "marmennill-relative-transitive-#{Random::Secure.hex(8)}")
    root = File.join(parent, "app")
    nested_dir = File.join(root, "sub")
    Dir.mkdir_p(nested_dir)
    main_path = File.join(root, "main.cr")
    a_path = File.join(root, "a.cr")
    nested_path = File.join(nested_dir, "sub.cr")
    flat_dir = File.join(root, "flat")
    Dir.mkdir_p(File.join(flat_dir, "deep"))
    b_path = File.join(flat_dir, "b.cr")
    outside_path = File.join(parent, "outside.cr")

    main_source = "require \"./a\"\nDeepThing.new\nOutsideThing.new\nIgnoredThing.new\n"
    File.write(main_path, main_source)
    File.write(a_path, "require \"./sub\"\nrequire \"../outside\"\n")
    File.write(nested_path, "require \"../flat/*\"\n")
    File.write(File.join(flat_dir, "deep", "ignored.cr"), "class IgnoredThing\nend\n")
    File.write(b_path, "require \"../a\"\nrequire \"../main\"\nclass DeepThing\nend\n<<-TEXT\nrequire \"./deep/ignored\"\nTEXT\n")
    File.write(outside_path, "class OutsideThing\nend\n")

    begin
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)
      workspace.opened_documents[main_uri.to_s] = Marmennill::TextDocument.new(main_uri, workspace.projects.first?, main_source)

      deep_locations = workspace.definitions(server, main_uri, LSP::Position.new(line: 1, character: 3)).as(Array(LSP::Location))
      deep_locations.first.uri.should eq(Marmennill::Utils.path_to_uri(b_path))
      deep_locations.first.range.start.line.should eq(2)

      outside = workspace.definitions(server, main_uri, LSP::Position.new(line: 2, character: 3)).as(Array(LSP::Location))
      outside.map(&.uri).should eq([Marmennill::Utils.path_to_uri(outside_path)])
      workspace.definitions(server, main_uri, LSP::Position.new(line: 3, character: 3)).should be_nil

      b_uri = Marmennill::Utils.parse_file_uri(b_path)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: b_uri.to_s, language_id: "crystal", version: 1, text: "require \"../a\"\n\n\nclass DeepThing\nend\n"),
      ))
      edited_locations = workspace.definitions(server, main_uri, LSP::Position.new(line: 1, character: 3)).as(Array(LSP::Location))
      edited_locations.first.uri.should eq(Marmennill::Utils.path_to_uri(b_path))
      edited_locations.first.range.start.line.should eq(3)
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "includes unsaved wildcard matches and recovers imports from an incomplete dependency" do
    source = "require \"../widgets/**\"\nNewWidget.new\nRecoveredWidget.new\nIgnoredWidget.new\n"
    with_workspace_document(source) do |server, workspace, uri|
      root = workspace.projects.first.root_path
      widgets = File.join(root, "widgets")
      Dir.mkdir_p(widgets)
      File.symlink(widgets, File.join(widgets, "loop"))
      File.write(File.join(widgets, "partial.cr"), <<-CRYSTAL)
        class 123
        require "../recovered"
        <<-TEXT
        require "../ignored"
        TEXT
        CRYSTAL
      File.write(File.join(root, "recovered.cr"), "class RecoveredWidget\nend")
      File.write(File.join(root, "ignored.cr"), "class IgnoredWidget\nend")
      new_uri = Marmennill::Utils.path_to_uri(File.join(widgets, "new.cr"))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: new_uri, language_id: "crystal", version: 1, text: "class NewWidget\nend"),
      ))

      new_widget = workspace.definitions(server, uri, LSP::Position.new(line: 1, character: 2)).as(Array(LSP::Location))
      new_widget.map(&.uri).should eq([new_uri])
      recovered = workspace.definitions(server, uri, LSP::Position.new(line: 2, character: 2)).as(Array(LSP::Location))
      recovered.map(&.uri).should eq([Marmennill::Utils.path_to_uri(File.join(root, "recovered.cr"))])
      workspace.definitions(server, uri, LSP::Position.new(line: 3, character: 2)).should be_nil
    end
  end

  it "does not compile unsupported completion requests before a snapshot is published" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      class Factory
        def build(name : String) : Greeter
          Greeter.new
        end
      end

      def demo(factory : Factory)
        factory.build("hi").unknown.sh
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("factory.build(\"hi\").unknown.sh") }
      position = LSP::Position.new(line: line_number, character: lines[line_number].size - 1)

      workspace.completion(server, uri, position, nil).should be_nil
    end
  end

  it "does not compile unsupported hover requests before a snapshot is published" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      class Factory
        def build(name : String) : Greeter
          Greeter.new
        end
      end

      def demo(factory : Factory)
        factory.build("hi").unknown.shout
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("factory.build(\"hi\").unknown.shout") }
      character = lines[line_number].rindex("shout").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      workspace.hover(server, uri, position).should be_nil
    end
  end

  it "moves a local definition into the enclosing block after didChange" do
    source = <<-CRYSTAL
      def read
        value = 1
        1.times do
          puts 2
          puts value
        end
      end
    CRYSTAL
    edited = source.sub("value = 1", "1.times { value = 1 }").sub("puts 2", "value = 2")
    with_workspace_document(source) do |server, workspace, uri|
      position = LSP::Position.new(line: 4, character: source.lines[4].index!("value"))
      check = ->(line : Int32, column : Int32) do
        locations = workspace.definitions(server, uri, position).as(Array(LSP::Location))
        locations.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
          .should eq([{uri.to_s, line, column, line, column + "value".size}])
      end
      check.call(1, source.lines[1].index!("value"))
      change_diagnostics_document(server, workspace, uri.to_s, edited, 2)
      check.call(3, edited.lines[3].index!("value"))
    end
  end

  it "uses lightweight definitions before a snapshot is published" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(greeter : Greeter)
        greeter.shout
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("greeter.shout") }
      character = lines[line_number].rindex("shout").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      definitions = workspace.definitions(server, uri, position)
      definitions.should_not be_nil
      definitions.not_nil!.size.should be > 0
    end
  end

  it "completes methods of project types before the first compile" do
    source = <<-CRYSTAL
      def demo
        helper = LocalHelper.new
        helper.
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      # A second project file that is only ever parsed, never compiled.
      root = workspace.projects.first?.not_nil!.root_path
      File.write(Path[root, "src", "helper.cr"], <<-CRYSTAL)
        class LocalHelper
          def shout : String
            "!"
          end
        end
      CRYSTAL

      position = LSP::Position.new(line: 2, character: 15)
      items = workspace.completion(server, uri, position, nil)
      items.should_not be_nil
      items.not_nil!.items.map(&.insert_text).compact.should contain("shout")
    end
  end

  it "excludes compiled sites for dirty buffers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(greeter : Greeter)
        greeter.shout
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.compile(server, uri, ignore_diagnostics: true, wants_doc: true).should_not be_nil
      snapshot = project.snapshot.not_nil!
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)

      workspace.opened_documents[uri.to_s].not_nil!.update_contents([
        {"sh", LSP::Range.new(
          start: LSP::Position.new(line: 6, character: 16),
          end: LSP::Position.new(line: 6, character: 21),
        )},
      ], version: 1)

      position = LSP::Position.new(line: 6, character: 18)
      workspace.compiled_sites_for_test(uri).should be_nil
      workspace.hover(server, uri, position).should be_nil
      workspace.definitions(server, uri, position).should be_nil
      # Completion resolves the dirty buffer through the lightweight engine
      # (the "h" fragment matches nothing in the buffer's `gsh` parameter).
      completion = workspace.completion(server, uri, position, nil).should_not be_nil
      completion.as(LSP::CompletionList).items.should be_empty
    end
  end

  it "startup generic receiver evidence" do
    source = <<-CRYSTAL
      class Key
        def outer_member
        end
      end

      module Shelf
        class Key
          def inner_member
          end
        end

        class Ledger(K)
          @entries : Hash(K, UInt8) = Hash(K, UInt8).new

          def entries : Hash(K, UInt8)
            @entries
          end

          def visit
            @entries.each { |shared, value| puts shared.to_s, value }
          end
        end
      end

      class Catalog
        getter ledger : Shelf::Ledger(Key) = Shelf::Ledger(Key).new
      end

      require "./callers"
      CRYSTAL
    calls = <<-CRYSTAL
      macro visit_ledger(receiver)
        {{ receiver }}.{{ ("vi" + "sit").id }}
      end

      def visit_second(receiver)
        visit_ledger(receiver)
      end

      outer = Catalog.new.ledger
      inner = Shelf::Ledger(Shelf::Key).new
      outer.entries.each { |outer_key, value| puts outer_key.to_s, value }
      inner.entries.each { |inner_key, value| puts inner_key.to_s, value }
      outer.visit
      CRYSTAL

    {false, true}.each do |second_visit|
      with_workspace_document(source) do |server, workspace, uri|
        caller_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "callers.cr")
        caller_uri = Marmennill::Utils.parse_file_uri(caller_path)
        caller_source = second_visit ? calls + "\nvisit_second(inner)\n" : calls
        File.write(caller_path, caller_source)
        open_diagnostics_document(server, workspace, caller_uri.to_s, caller_source)

        hover_type = ->(file : URI, line : String, name : String) do
          contents = workspace.opened_documents[file.to_s].contents.lines
          row = contents.index!(&.includes?(line))
          col = contents[row].index!(name)
          hover = workspace.hover(server, file, LSP::Position.new(line: row, character: col))
          hover.should_not(be_nil).contents.as(LSP::MarkupContent).value.lines[1].split(" : ").last.split(" | ").sort
        end
        shared = -> { hover_type.call(uri, "|shared,", "shared") }
        expected = second_visit ? ["Key", "Shelf::Key"] : ["Key"]
        order = second_visit ? {"inner_key", "outer_key"} : {"outer_key", "inner_key"}
        check_receivers = ->(inner_type : String) do
          order.each do |name|
            hover_type.call(caller_uri, "|#{name},", name).should eq([name == "outer_key" ? "Key" : inner_type])
          end
        end

        complete = ->(file : URI, name : String) do
          lines = workspace.opened_documents[file.to_s].contents.lines
          row = lines.index!(&.includes?("#{name}.to_s"))
          col = lines[row].index!("#{name}.to_s") + name.size + 1
          result = workspace.completion(server, file, LSP::Position.new(line: row, character: col), ".")
          result.as(LSP::CompletionList).items.compact_map(&.insert_text)
        end
        check_members = ->(inner : String) do
          outer_methods = complete.call(caller_uri, "outer_key")
          outer_methods.should contain("outer_member")
          outer_methods.should_not contain("inner_member")
          inner_methods = complete.call(caller_uri, "inner_key")
          inner_methods.should contain(inner)
          inner_methods.should_not contain("outer_member")
          shared_methods = complete.call(uri, "shared")
          shared_methods.should contain("outer_member")
          shared_methods.includes?(inner).should eq(second_visit)
        end

        shared.call.should eq(expected)
        workspace.recalculate_dependencies(server, workspace.projects.first)
        2.times { shared.call.should eq(expected) }
        check_members.call("inner_member")
        hover_type.call(uri, "|shared,", "value").should eq(["UInt8"])
        check_receivers.call("Shelf::Key")

        server.enable_progress_for_test
        workspace.compile(server, uri, ignore_diagnostics: true)
        server.pending_sent_count.should eq(0)
        2.times { shared.call.should eq(expected) }
        check_receivers.call("Shelf::Key")

        changed = caller_source.sub("Shelf::Ledger(Shelf::Key).new", "Shelf::Ledger(Symbol).new")
        change_diagnostics_document(server, workspace, caller_uri.to_s, changed, 2)
        updated = second_visit ? ["Key", "Symbol"] : ["Key"]
        shared.call.should eq(updated)
        check_members.call("to_i")
        check_receivers.call("Symbol")

        buffer = source.sub("@entries.each { |shared, value| puts shared.to_s, value }", "@entries.each do |shared, value|\n          shared.\n        end")
        change_diagnostics_document(server, workspace, uri.to_s, buffer, 2)
        row = buffer.lines.index!(&.strip.==("shared."))
        position = LSP::Position.new(line: row, character: buffer.lines[row].size)
        items = workspace.completion(server, uri, position, ".").as(LSP::CompletionList).items
        items.any?(&.insert_text.==("outer_member")).should be_true
        items.any?(&.insert_text.==("to_i")).should eq(second_visit)
      end
    end
  end

  it "uses summary-backed lightweight hover on dirty generic receiver chains" do
    source = <<-CRYSTAL
      def demo
        reply_channel = Channel(String).new
        reply_channel.receive.upcase
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("reply_channel.receive.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("String#upcase")
    end
  end

  it "uses current-source lightweight overlays for dirty file method hovers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        greeter = Greeter.new
        greeter.shout
      end
    CRYSTAL

    dirty_source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        def whisper : String
          "."
        end
      end

      def demo
        greeter = Greeter.new
        greeter.whisper
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, dirty_source)

      lines = dirty_source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("greeter.whisper") }
      character = lines[line_number].rindex("whisper").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("Greeter#whisper() : String")
    end
  end

  it "refreshes edited method hovers and definitions and restores them after revert and close" do
    source = <<-CRYSTAL
      class LabX_EiBox
        def val
          1_i32
        end
      end

      __lab_ei_b = LabX_EiBox.new.val
      __lab_ei_b
    CRYSTAL
    edited = <<-CRYSTAL
      class LabX_EiBox
        def label
          "box"
        end

        def val
          true
        end
      end

      __lab_ei_b = LabX_EiBox.new.val
      __lab_ei_b
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      fixed_source = Marmennill::BrokenSourceFixer.fix(source)
      base = Marmennill::Lightweight::Index.from_source(fixed_source, Marmennill::Utils.uri_to_path(uri)).not_nil!
      original_method = base.types["LabX_EiBox"].methods.find! { |method| method.name == "val" }
      summary = Marmennill::Lightweight::Summary.new
      summary_type = Marmennill::Lightweight::SummaryType.new("LabX_EiBox")
      summary_type.methods << original_method.copy_with(return_type: "Int32")
      summary.types["LabX_EiBox"] = summary_type
      workspace.install_indexes_for_test(project, base, summary)

      change = ->(contents : String, version : Int32) {
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: contents)],
        ))
      }
      hover_for = ->(contents : String) {
        line = contents.lines(chomp: false).index! { |entry| entry.includes?("__lab_ei_b") && !entry.includes?("=") }
        workspace.hover(server, uri, LSP::Position.new(line: line, character: 2)).not_nil!.contents.as(LSP::MarkupContent).value
      }
      definition_line = ->(contents : String) {
        lines = contents.lines(chomp: false)
        line = lines.index! { |entry| entry.includes?("LabX_EiBox.new.val") }
        locations = workspace.definitions(server, uri, LSP::Position.new(line: line, character: lines[line].rindex("val").not_nil! + 1)).as(Array(LSP::Location))
        locations.map(&.range.start.line).should eq([lines.index! { |entry| entry.includes?("def val") }])
      }

      change.call(edited, 2)
      hover_for.call(edited).should contain("Bool")
      definition_line.call(edited)

      change.call(source, 3)
      hover_for.call(source).should contain("Int32")
      definition_line.call(source)

      change.call(edited, 4)
      hover_for.call(edited).should contain("Bool")
      workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s)))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 5, text: source),
      ))
      hover_for.call(source).should contain("Int32")
      definition_line.call(source)
    end
  end

  it "applies an unsaved dependency edit to hover and definitions in an open sibling" do
    main_source = <<-CRYSTAL
      require "./box"

      box = CrossBox.new
      box.val
    CRYSTAL
    box_source = <<-CRYSTAL
      class CrossBox
        def val
          1_i32
        end
      end
    CRYSTAL
    edited_box = <<-CRYSTAL
      class CrossBox
        def label
          "box"
        end

        def val
          true
        end
      end
    CRYSTAL

    with_workspace_document(main_source) do |server, workspace, main_uri|
      box_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(main_uri)), "box.cr")
      File.write(box_path, box_source)
      box_uri = Marmennill::Utils.parse_file_uri(box_path)
      project = workspace.projects.first
      box_index = Marmennill::Lightweight::Index.from_source(box_source, box_path).not_nil!
      main_index = Marmennill::Lightweight::Index.from_source(main_source, Marmennill::Utils.uri_to_path(main_uri)).not_nil!
      base = Marmennill::Lightweight::Index.merge([box_index, main_index])
      original_method = box_index.types["CrossBox"].methods.find! { |method| method.name == "val" }
      summary = Marmennill::Lightweight::Summary.new
      summary_type = Marmennill::Lightweight::SummaryType.new("CrossBox")
      summary_type.methods << original_method.copy_with(return_type: "Int32")
      summary.types["CrossBox"] = summary_type
      workspace.install_indexes_for_test(project, base, summary)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: box_uri.to_s, language_id: "crystal", version: 1, text: box_source),
      ))

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: box_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: edited_box)],
      ))

      hover = workspace.hover(server, main_uri, LSP::Position.new(line: 3, character: 6)).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("Bool")
      locations = workspace.definitions(server, main_uri, LSP::Position.new(line: 3, character: 6)).as(Array(LSP::Location))
      locations.map(&.range.start.line).should eq([edited_box.lines(chomp: false).index! { |line| line.includes?("def val") }])
    end
  end

  it "keeps inherited methods specialized for sibling buffers after an unsaved edit" do
    main = <<-CRYSTAL
      require "./sibling"

      class StoredValue(T)
        def echo(value : T) : T
          value
        end
      end

      class WrappedValue(T) < StoredValue(T)
      end

      value = WrappedValue(String).new.echo("text")
      value.upcase
      CRYSTAL
    sibling = <<-CRYSTAL
      value = WrappedValue(Int32).new.echo(42)
      value.abs
      CRYSTAL

    with_workspace_document(main) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "sibling.cr")
      File.write(path, sibling)
      sibling_uri = Marmennill::Utils.parse_file_uri(path)
      open_diagnostics_document(server, workspace, sibling_uri.to_s, sibling)
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)
      project.lightweight_index.should_not be_nil

      sibling_call = LSP::Position.new(line: 0, character: sibling.lines.first.index!("echo"))
      main_dot = LSP::Position.new(line: main.lines.size - 1, character: "value.".size)
      sibling_dot = LSP::Position.new(line: 1, character: "value.".size)
      labels = ->(file : URI, position : LSP::Position) {
        workspace.completion(server, file, position, ".").not_nil!.items.compact_map(&.insert_text)
      }

      labels.call(sibling_uri, sibling_dot).should contain("abs")
      original = labels.call(uri, main_dot)
      original.should contain("upcase")

      edited = sibling.sub("Int32", "Bool").sub("42", "true").sub("value.abs", "value.to_s")
      change_diagnostics_document(server, workspace, sibling_uri.to_s, edited, 2)
      updated_call = LSP::Position.new(line: 0, character: edited.lines.first.index!("echo"))
      hover = workspace.hover(server, sibling_uri, updated_call).not_nil!.contents.as(LSP::MarkupContent)
      hover.value.should contain("Bool")
      labels.call(sibling_uri, sibling_dot).should_not contain("abs")
      labels.call(uri, main_dot).should eq(original)

      change_diagnostics_document(server, workspace, sibling_uri.to_s, sibling, 3)
      hover = workspace.hover(server, sibling_uri, sibling_call).not_nil!.contents.as(LSP::MarkupContent)
      hover.value.should contain("Int32")
    end
  end

  it "uses dirty-buffer hover for relative namespace tuple and try chains" do
    source = <<-CRYSTAL
      module Outer
        class Visitor
          def process : Tuple(Array(String), Hash(String, Tuple(String | Nil, Int32 | Nil)))
            {["hello"], {"key" => {nil, 1}}}
          end
        end

        def self.demo
          nodes, context = Visitor.new.process
          nodes.last?.try do |node|
            node.upcase
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("node.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("String#upcase")
    end
  end

  it "uses dirty-buffer hover through is_a? and conditional-assignment helper chains" do
    source = <<-CRYSTAL
      module Outer
        class Location
          def expanded_location : String
            "x"
          end
        end

        class Item
          def location : Outer::Location | Nil
            Outer::Location.new
          end
        end

        class Node
          def target_defs : Array(Outer::Item) | Nil
            [Outer::Item.new]
          end
        end

        def self.demo(node : Outer::Node | String)
          if node.is_a?(Outer::Node)
            if (defs = node.target_defs)
              defs.compact_map do |d|
                d.location.try do |loc|
                  loc.expanded_location.upcase
                end
              end
            end
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("loc.expanded_location.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("String#upcase")
    end
  end

  it "uses dirty-buffer hover inside exception-handler bodies" do
    source = <<-CRYSTAL
      def demo
        reply_channel = Channel(String).new

        begin
          reply_channel.receive.upcase
        rescue error : Exception
          error.message
        ensure
          1
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("reply_channel.receive.upcase") }
      character = lines[line_number].rindex("receive").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("Channel(String)#receive()")
    end
  end

  it "uses dirty-buffer hover inside assigned begin-style value bodies" do
    source = <<-CRYSTAL
      def demo(items : Array(String))
        value = begin
          items.each do |item|
            item.upcase
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("item.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("String#upcase")
    end
  end

  it "gives non-dependency files lightweight project context" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)

      # A second file inside the project root that the entry point does not
      # require: it must still resolve project types in lightweight queries.
      scratch_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "scratch.cr")
      scratch_uri = Marmennill::Utils.parse_file_uri(scratch_path)
      scratch_document = Marmennill::TextDocument.new(scratch_uri, nil, "greeter = Greeter.new\ngreeter.shout\n")
      workspace.opened_documents[scratch_uri.to_s] = scratch_document

      query = workspace.send_lightweight_query_for_test(scratch_document).should_not be_nil
      query.not_nil!.find_type("Greeter").should_not be_nil
    end
  end

  it "returns an empty list for resolved-but-empty lightweight completions" do
    source = <<-CRYSTAL
      class Greeter
        def demo
          @zzz
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s].not_nil!
      mark_workspace_document_dirty(document, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("@zzz") }
      character = lines[line_number].size - 1
      position = LSP::Position.new(line: line_number, character: character)

      # The engine resolves the request but finds no matching ivars: the
      # client must get a real (empty) list, not a fallthrough to nil.
      result = workspace.completion(server, uri, position, "@")
      result.should_not be_nil
      result = result.as(LSP::CompletionList)
      result.items.should be_empty
      result.is_incomplete.should be_false
    end
  end

  it "exposes lightweight miss reasons for dirty-buffer interactive requests" do
    # The prelude (stdlib surface) loads asynchronously once in the
    # process: load it deterministically so this spec behaves the same
    # whether it runs first or after the lightweight suite.
    Marmennill::Lightweight::PreludeIndex.ensure_loaded
    until Marmennill::Lightweight::PreludeIndex.get
      sleep 50.milliseconds
    end

    source = <<-CRYSTAL
      def demo(items : Array(String))
        items.unknown_method
      end
    CRYSTAL

    with_workspace_document(source) do |_server, workspace, uri|
      workspace.opened_documents[uri.to_s].not_nil!.update_contents([{source, nil}], version: 1)
      fixed_source = workspace.opened_documents[uri.to_s].not_nil!.contents
      lines = fixed_source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("items.unknown_method") }
      character = lines[line_number].rindex("unknown_method").not_nil! + 2
      completion_context = Marmennill::CompletionContext.detect(lines[line_number], character, ".").not_nil!
      query = workspace.send_lightweight_query_for_test(workspace.opened_documents[uri.to_s].not_nil!).not_nil!

      Marmennill::Lightweight::Hover.diagnose(fixed_source, line_number, character, query).should contain("no lightweight method hover")
      Marmennill::Lightweight::Definitions.diagnose(fixed_source, uri, line_number, character, query).should contain("no lightweight method definitions")
      # With the prelude layered under the project source, `items` (an
      # `Array(String)`) resolves to the full stdlib method list: the
      # completion itself is not a miss, only the unknown method is.
      Marmennill::Lightweight::Completion.diagnose(fixed_source, line_number, completion_context, query).should contain("resolved")
    end
  end

  it "rebuilds lightweight queries when the document changes" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      workspace.recalculate_dependencies(server, workspace.projects.first?.not_nil!)

      document = workspace.opened_documents[uri.to_s].not_nil!
      first_query = workspace.send_lightweight_query_for_test(document).not_nil!

      # A second request with the same contents is served from the cache.
      workspace.send_lightweight_query_for_test(document).should be(first_query)

      document.update_contents([{source.sub("def shout", "def shouter"), nil}], version: 1)

      # After the change the query is rebuilt from the new buffer.
      workspace.send_lightweight_query_for_test(document).should_not be(first_query)
    end
  end

  it "rebuilds cached queries when the prelude is published" do
    source = "def demo(value : PreludeProbe)\nend\n"

    with_workspace_document(source) do |_server, workspace, _uri|
      prelude_index = Marmennill::Lightweight::PreludeIndex.snapshot[0]
      Marmennill::Lightweight::PreludeIndex.replace_for_test(nil)
      begin
        document = workspace.opened_documents.values.first
        first_query = workspace.send_lightweight_query_for_test(document).not_nil!
        first_query.find_type("PreludeProbe").should be_nil
        workspace.send_lightweight_query_for_test(document).should be(first_query)

        published = Marmennill::Lightweight::Index.new
        published.types["PreludeProbe"] = Marmennill::Lightweight::TypeInfo.new("PreludeProbe", Marmennill::Lightweight::TypeKind::Class)
        Marmennill::Lightweight::PreludeIndex.replace_for_test(published)

        refreshed_query = workspace.send_lightweight_query_for_test(document).not_nil!
        refreshed_query.should_not be(first_query)
        refreshed_query.find_type("PreludeProbe").should_not be_nil
      ensure
        Marmennill::Lightweight::PreludeIndex.replace_for_test(prelude_index)
      end
    end
  end

  it "refreshes cached queries when saving updates the project source index" do
    source = "def demo\n  1\nend\n"

    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s].not_nil!
      first_query = workspace.send_lightweight_query_for_test(document).not_nil!
      first_query.find_type("SavedProjectType").should be_nil

      extra_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "extra.cr")
      File.write(extra_path, "class SavedProjectType\nend\n")
      workspace.handle_save(
        server,
        LSP::DidSaveTextDocumentParams.new(
          text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s),
        ),
      )

      refreshed_query = workspace.send_lightweight_query_for_test(document).not_nil!
      refreshed_query.should_not be(first_query)
      refreshed_query.find_type("SavedProjectType").should_not be_nil
    end
  end

  it "filters error-tolerant artifacts from the stdlib llvm wrapper" do
    llvm_error = Crystal::TypeException.new(
      "bogus conversion",
      Crystal::Location.new("/home/linuxbrew/.linuxbrew/Cellar/crystal/1.21.0/share/crystal/src/llvm/di_builder.cr", 99, 13),
    )
    user_error = Crystal::TypeException.new(
      "real error",
      Crystal::Location.new("/home/user/project/src/main.cr", 1, 1),
    )

    Marmennill::Analysis.stdlib_llvm_error_for_test?(llvm_error).should be_true
    Marmennill::Analysis.stdlib_llvm_error_for_test?(user_error).should be_false
  end

  it "invalidates the entry on save even when dependency lookup no longer matches" do
    with_workspace_document("class Greeter; def shout : String; \"!\"; end; end") do |server, workspace, uri|
      project = workspace.projects.first
      entry = project.entry_point?.not_nil!
      project.dependencies.should eq(Set{Marmennill::Utils.uri_to_path(entry)})
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = project.snapshot.not_nil!
      workspace.compile_invalidated_for_test?(entry.to_s).should be_false
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)

      # A document can still remember its original project after leaving the closure.
      sibling = URI.parse(uri.to_s.sub("main.cr", "old.cr"))
      File.write(Marmennill::Utils.uri_to_path(sibling), "OLD = 1")
      workspace.opened_documents[sibling.to_s] = Marmennill::TextDocument.new(sibling, project, "OLD = 1")
      project.dependencies.should_not contain(Marmennill::Utils.uri_to_path(sibling))
      workspace.handle_save(server, LSP::DidSaveTextDocumentParams.new(
        text_document: LSP::TextDocumentIdentifier.new(uri: sibling.to_s),
      )).should be_true

      workspace.compile_invalidated_for_test?(entry.to_s).should be_true
      project.snapshot.should be(snapshot)
      workspace.compiled_sites_for_test(uri).should be_nil
    end
  end

  it "keeps dependency discovery across a byte-identical editor resync" do
    source = "puts 42"
    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      queue = workspace.scheduler
      done = Channel(Nil).new
      queue.pause_slot_for_test do
        spawn do
          workspace.recalculate_dependencies(server, project)
          done.send(nil)
        end
        wait_for_workspace_notification { queue.pending_count > 0 }
        change_diagnostics_document(server, workspace, uri.to_s, source, 2)
      end
      done.receive
      snapshot = project.snapshot.not_nil!
      snapshot.generation.mode.top_level?.should be_true
      snapshot.generation.source_digest(Marmennill::Utils.uri_to_path(uri)).should eq(Digest::SHA256.hexdigest(source))
      project.call_diagnostics.should be(snapshot.call_diagnostics)
      workspace.compiled_sites_for_test(uri).should be_nil
      workspace.compile_invalidated_for_test?(uri.to_s).should be_true
    end
  end

  it "accepts identical bytes for a newly discovered dependency without publishing stale diagnostics" do
    with_workspace_document(%(require "./providers/*")) do |server, workspace, uri, output|
      project = workspace.projects.first
      folder = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "providers")
      Dir.mkdir(folder)
      File.write(File.join(folder, "first.cr"), "FIRST = 1")
      workspace.recalculate_dependencies(server, project)
      project.snapshot.not_nil!.generation.mode.top_level?.should be_true

      path = File.join(folder, "second.cr")
      source = "SECOND = 2"
      File.write(path, source)
      key = Marmennill::Utils.path_to_uri(path)
      open_diagnostics_document(server, workspace, key, source)
      project.dependencies.should_not contain(path)
      queue = workspace.scheduler
      reply = Channel(Marmennill::CompileSummary?).new(1)
      queue.pause_slot_for_test do
        spawn { reply.send(workspace.compile(server, uri)) }
        wait_for_workspace_notification { queue.pending_count > 0 }
        change_diagnostics_document(server, workspace, key, source, 2)
      end
      reply.receive.not_nil!.committed.should be_true
      snapshot = project.snapshot.not_nil!
      snapshot.generation.mode.full_semantic?.should be_true
      snapshot.generation.source_digest(path).should eq(Digest::SHA256.hexdigest(source))
      diagnostic_notifications(output, key).should be_empty
    end
  end

  it "reuses a clean publication and rejects a compile invalidated while waiting for the compiler" do
    source = "puts 42"
    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      first = workspace.compile(server, uri).not_nil!
      first.committed.should be_true
      first.outcome.complete_semantic?.should be_true
      snapshot = project.snapshot.not_nil!
      first.snapshot_id.should eq(snapshot.id)
      workspace.compile_invalidated_for_test?(uri.to_s).should be_false
      hit = workspace.compile(server, uri).not_nil!
      hit.should eq(first.copy_with(committed: false))
      project.snapshot.should be(snapshot)

      queue = workspace.scheduler
      reply = Channel(Marmennill::CompileSummary?).new(1)
      queue.pause_slot_for_test do
        spawn { reply.send(workspace.compile(server, uri, ignore_cached_result: true)) }
        wait_for_workspace_notification { queue.pending_count > 0 }
        started = Time.instant
        change_diagnostics_document(server, workspace, uri.to_s, source, 2)
        workspace.compile_invalidated_for_test?(uri.to_s, started).should be_true
        workspace.compile_invalidated_for_test?(uri.to_s, Time.instant).should be_false
      end
      reply.receive.should be_nil
      workspace.compile_invalidated_for_test?(uri.to_s).should be_true
      project.snapshot.should be(snapshot)
      fresh = workspace.compile(server, uri).not_nil!
      fresh.committed.should be_true
      fresh.snapshot_id.should eq(project.snapshot.not_nil!.id)
      fresh.snapshot_id.should_not eq(first.snapshot_id)
      workspace.compile_invalidated_for_test?(uri.to_s).should be_false
    end
  end

  it "keeps the previous snapshot and resolves the saved buffer through an overlay after an edit" do
    source = <<-CRYSTAL
      def demo(message : Message)
        message.params
      end
      class Message
        def params; 42; end
      end
      demo(Message.new)
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = project.snapshot.not_nil!
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      workspace.update_document(
        server,
        LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: 2),
          content_changes: [
            LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(
              range: LSP::Range.new(
                start: LSP::Position.new(line: 1, character: 1),
                end: LSP::Position.new(line: 1, character: 1),
              ),
              text: " ",
            ),
          ],
        ),
      )
      File.write(Marmennill::Utils.uri_to_path(uri), workspace.opened_documents[uri.to_s].contents)
      workspace.handle_save(
        server,
        LSP::DidSaveTextDocumentParams.new(
          text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s),
        ),
      ).should be_true

      project.snapshot.should be(snapshot)
      workspace.opened_documents[uri.to_s].unsaved?.should be_false
      workspace.compiled_sites_for_test(uri).should be_nil
      snapshot.generation.source_digest(Marmennill::Utils.uri_to_path(uri)).should eq(Digest::SHA256.hexdigest(source))
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("message.params") }
      character = lines[line_number].rindex("params").not_nil! + 2
      hover = workspace.hover(server, uri, LSP::Position.new(line: line_number, character: character))
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("Message#params")
    end
  end

  it "accepts identical bytes and rejects a same-mtime rewrite of a closed provider" do
    source = %(require "./message"\nmessage = Message.new\nmessage.params\n)
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "message.cr")
      provider = "class Message; def params; 42; end; end"
      File.write(path, provider)
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = workspace.projects.first.snapshot.not_nil!
      snapshot.generation.source_digest(path).should eq(Digest::SHA256.hexdigest(provider))
      position = LSP::Position.new(line: 2, character: 10)
      workspace.hover(server, uri, position).should_not be_nil

      File.touch(path)
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      mtime = File.info(path).modification_time
      File.write(path, provider.sub("params", "others"))
      File.touch(path, mtime)
      workspace.compiled_sites_for_test(uri).should be_nil
      workspace.hover(server, uri, position).should be_nil
      workspace.compile(server, uri).should be_nil
      workspace.projects.first.snapshot.should be(snapshot)
      workspace.projects.first.compile_fingerprint.not_nil!.outcome.recoverable_source_errors?.should be_true
      File.write(path, provider)
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      workspace.hover(server, uri, position).should_not be_nil
    end
  end
end

describe Marmennill::Workspace do
  it "completes truncated shorthand and cast-name prefixes in a dirty document" do
    source = "require \"json\"\nparsed = JSON.parse(%({\"tags\":[\"one\"]}))\n"
    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s]
      ["parsed[\"tags\"].as", "parsed[\"tags\"].as_a.map(&.as"].each_with_index do |line, index|
        mark_workspace_document_dirty(document, source + line + "\n", index + 1)
        result = workspace.completion(server, uri, LSP::Position.new(line: 2, character: line.size), nil)
        result.as(LSP::CompletionList).items.map(&.filter_text).should contain("as_s")
      end
    end
  end
end

describe Marmennill::Workspace do
  it "resolves the complete method name at EOF in an unfinished def" do
    path = File.expand_path("fixtures/inherited_dispatch/greet.cr", __DIR__)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.chomp.should eq("HELLO")
    source = File.read(path)
    with_workspace_document(source) do |server, workspace, uri|
      unfinished = source.lines.first(2).join("\n")
      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s], unfinished)
      position = LSP::Position.new(line: 1, character: 9)
      locations = workspace.definitions(server, uri, position).as(Array(LSP::Location))
      locations.map { |loc| {File.basename(loc.uri), loc.range.start.line + 1} }.should eq([{"string.cr", 1416}])
      workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.should contain("String#upcase")
    end
  end

  it "drops stale overlay declarations when editing a reopened sibling across cached source_index merges" do
    root = File.join(Dir.tempdir, "marmennill-reopen-edit-#{Random::Secure.hex(8)}")
    src_dir = File.join(root, "src")
    Dir.mkdir_p(src_dir)
    File.write(File.join(root, "shard.yml"), <<-YAML)
      name: reopen_edit
      targets:
        reopen_edit:
          main: src/main.cr
    YAML
    base_path = File.join(src_dir, "base.cr")
    reopen_path = File.join(src_dir, "reopen.cr")
    main_path = File.join(src_dir, "main.cr")

    File.write(base_path, <<-CRYSTAL)
      class Widget
        def base_only : Int32
          1
        end
      end
    CRYSTAL
    File.write(reopen_path, "class Widget\nend\n")
    main_source = <<-CRYSTAL
      require "./reopen"

      def demo
        widget = Widget.new
        widget.
      end
    CRYSTAL
    File.write(main_path, main_source)

    begin
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)
      reopen_uri = Marmennill::Utils.parse_file_uri(reopen_path)
      project = workspace.projects.first

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: reopen_uri.to_s, language_id: "crystal", version: 1, text: "class Widget\nend\n"),
      ))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: main_uri.to_s, language_id: "crystal", version: 1, text: main_source),
      ))

      project.source_index.should_not be_nil

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: reopen_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: "class Widget\n  def alpha_only : String\n    \"a\"\n  end\nend\n")],
      ))
      dot_pos = LSP::Position.new(line: 4, character: main_source.lines[4].size)
      first_items = workspace.completion(server, main_uri, dot_pos, nil).as(LSP::CompletionList)
      first_names = first_items.items.map(&.filter_text)
      first_names.should contain("base_only")
      first_names.should contain("alpha_only")

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: reopen_uri.to_s, version: 3),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: "class Widget\n  def beta_only : Bool\n    true\n  end\nend\n")],
      ))
      second_items = workspace.completion(server, main_uri, dot_pos, nil).as(LSP::CompletionList)
      second_names = second_items.items.map(&.filter_text)
      second_names.should contain("base_only")
      second_names.should contain("beta_only")
      second_names.should_not contain("alpha_only")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "refreshes declared and forwarded block inputs from an edited dependency after publication" do
    fixture = File.read(File.join(__DIR__, "fixtures/yielded_receivers.cr"))
    declarations, caller = fixture.split("class Press < Printer")
    source = "require \"./printer\"\nclass Press < Printer" + caller
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "printer.cr")
      File.write(path, declarations)
      provider = Marmennill::Utils.parse_file_uri(path)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: provider.to_s, language_id: "crystal", version: 1, text: declarations),
      ))
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)
      project.lightweight_index.should_not be_nil
      sites = ["      puts tip.mark", "Press.write { |nib| puts nib.mark"].map do |text|
        row = source.lines.index!(&.includes?(text))
        LSP::Position.new(line: row, character: source.lines[row].index!("mark"))
      end
      edited = declarations.sub("Nib, Broad ->", "Broad, Nib ->")
        .sub("yield Nib.new, Broad.new", "yield Broad.new, Nib.new")
        .sub("nib = Nib.new", "nib = Broad.new")
      [{declarations, 5}, {edited, 11}, {declarations, 5}].each_with_index do |(buffer, target), i|
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: provider.to_s, version: i + 2),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: buffer)],
        ))
        sites.each do |position|
          locations = workspace.definitions(server, uri, position).as(Array(LSP::Location))
          locations.map { |loc| {loc.uri, loc.range.start.line + 1} }.should eq([{provider.to_s, target}])
        end
      end
    end
  end

  it "completes receiver members inside unfinished interpolations while preserving UTF-16 ranges, prose rejection, and buffer state" do
    base = <<-CRYSTAL
      class BeaconLedger
        def beacon_fingerprint : String
          "fp"
        end
      end

      class DecoyRecord
        def decoy_signal : String
          "no"
        end
      end

      class BeaconFault < Exception
        def fault_code : Int32
          42
        end
      end

      class Coordinator
        def initialize(@ledger : BeaconLedger)
          @label = "😀 \#{@ledger.beacon_fingerprint} tail"
        end

        def capture
          1
        rescue fault : BeaconFault
          log { "Timeout (\#{fault.fault_code})" }
        end
      end
    CRYSTAL

    with_workspace_document(base) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s]
      label_row = base.lines.index!(&.includes?("@ledger.beacon_fingerprint"))
      rescue_row = base.lines.index!(&.includes?("fault.fault_code"))

      version = 1
      [
        {label_row, %(    @label = "😀 \#{@ledger.), ".", "beacon_fingerprint", 27, 27},
        {label_row, %(    @label = "😀 \#{@ledger.bea), "a", "beacon_fingerprint", 27, 30},
        {label_row, %(    @label = "😀 \#{@ledger.}"), ".", "beacon_fingerprint", 27, 27},
        {label_row, %(    @label = "😀 \#{@ledger.beacon_fingerprint}"), "a", "beacon_fingerprint", 27, 45},
        {rescue_row, %[    log { "Timeout (\#{fault.], ".", "fault_code", 28, 28},
        {rescue_row, %[    log { "Timeout (\#{fault.fau], "u", "fault_code", 28, 31},
      ].each do |row, edited_line, trigger, expected, start_utf16, end_utf16|
        lines = base.lines
        lines[row] = edited_line
        mutated = lines.join("\n") + "\n"
        version += 1
        mark_workspace_document_dirty(document, mutated, version)

        cursor_char = edited_line.includes?("beacon_fingerprint") ? edited_line.index!("bea") + 3 : edited_line.ends_with?("}\"") ? edited_line.size - 2 : edited_line.size
        pos = LSP::Position.new(line: row, character: Marmennill::PositionUtils.char_to_utf16_index(edited_line, cursor_char))
        result = workspace.completion(server, uri, pos, trigger).as(LSP::CompletionList)
        names = result.items.map(&.insert_text).compact
        names.should contain(expected)
        names.should_not contain("decoy_signal")

        matched = result.items.find { |item| item.insert_text == expected }.not_nil!
        range = matched.text_edit.not_nil!.range
        range.start.line.should eq(row)
        range.start.character.should eq(start_utf16)
        range.end.line.should eq(row)
        range.end.character.should eq(end_utf16)
        document.contents.should eq(mutated)
      end

      version += 1
      mark_workspace_document_dirty(document, base, version)

      orig_label = base.lines[label_row]
      before_interp = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("\#{"))
      after_interp = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("tail") + 2)
      workspace.completion(server, uri, LSP::Position.new(line: label_row, character: before_interp), nil).should be_nil
      workspace.completion(server, uri, LSP::Position.new(line: label_row, character: after_interp), nil).should be_nil

      member_col = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("beacon_fingerprint") + 2)
      hover = workspace.hover(server, uri, LSP::Position.new(line: label_row, character: member_col)).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("BeaconLedger#beacon_fingerprint")

      defs = workspace.definitions(server, uri, LSP::Position.new(line: label_row, character: member_col)).as(Array(LSP::Location))
      defs.map { |loc| loc.range.start.line + 1 }.should eq([2])

      [
        %(    @label = "😀   @ledger.bea"),
        %(    @label = "😀 \\\#{@ledger.bea"),
      ].each do |prose_line|
        lines = base.lines
        lines[label_row] = prose_line
        version += 1
        mark_workspace_document_dirty(document, lines.join("\n") + "\n", version)
        pos = LSP::Position.new(line: label_row, character: Marmennill::PositionUtils.char_to_utf16_index(prose_line, prose_line.size - 1))
        workspace.completion(server, uri, pos, "a").should be_nil
      end
    end
  end

  it "shares clean project queries across unmodified documents and refreshes after edits" do
    dir = File.join(Dir.tempdir, "marmennill-shared-query-#{Random::Secure.hex(8)}")
    src_dir = File.join(dir, "src")
    FileUtils.mkdir_p(src_dir)
    File.write(File.join(dir, "shard.yml"), "name: sample\ntargets:\n  sample:\n    main: src/main.cr\n")
    main_path = File.join(src_dir, "main.cr")
    helper_path = File.join(src_dir, "helper.cr")
    main_source = <<-CRYSTAL
      require "./helper"

      class Runner
        def run
          Helper.new.greet
        end
      end
    CRYSTAL
    helper_source = <<-CRYSTAL
      class Helper
        def greet : String
          "hi"
        end
      end
    CRYSTAL
    File.write(main_path, main_source)
    File.write(helper_path, helper_source)

    begin
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)
      helper_uri = Marmennill::Utils.parse_file_uri(helper_path)
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: main_uri.to_s, language_id: "crystal", version: 1, text: main_source),
      ))
      main_doc = workspace.opened_documents[main_uri.to_s]
      first_query = workspace.send_lightweight_query_for_test(main_doc).not_nil!

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: helper_uri.to_s, language_id: "crystal", version: 1, text: helper_source),
      ))
      helper_doc = workspace.opened_documents[helper_uri.to_s]
      second_query = workspace.send_lightweight_query_for_test(helper_doc).not_nil!
      second_query.should be(first_query)

      greet_row = main_source.lines.index!(&.includes?("Helper.new.greet"))
      greet_col = main_source.lines[greet_row].index!("greet")
      hover_before = workspace.hover(server, main_uri, LSP::Position.new(line: greet_row, character: greet_col)).not_nil!
      hover_before.contents.as(LSP::MarkupContent).value.should contain("String")

      edited_helper = helper_source.sub("def greet : String", "def greet : Int32").sub("\"hi\"", "42")
      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: helper_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: edited_helper)],
      ))

      updated_query = workspace.send_lightweight_query_for_test(main_doc).not_nil!
      updated_query.should_not be(first_query)
      hover_after = workspace.hover(server, main_uri, LSP::Position.new(line: greet_row, character: greet_col)).not_nil!
      hover_after.contents.as(LSP::MarkupContent).value.should contain("Int32")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "completes macro-generated ivars, compiled untyped parameters, and trailing dots before rescue on dirty buffers" do
    source = <<-CRYSTAL
      require "atomic"

      module CounterMacro
        macro counter(name)
          @{{ name.id }}_count = Atomic(UInt64).new(0_u64)
        end
      end

      class Worker
        include CounterMacro
        counter deliver

        def tick(reason)
          @deliver_count.add(1)
          reason.to_s
          begin
            return File.read("/tmp/x").to_i64?
          rescue File::NotFoundError
          end
        end
      end

      Worker.new.tick(:ok)
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      result = Marmennill::Analysis.compile(server, uri, lib_path: project.default_lib_path, ignore_diagnostics: true).not_nil!
      workspace.publish_compiler_result_for_test(server, project, result)
      document = workspace.opened_documents[uri.to_s]
      version = 1

      ivar_dirty = source.sub("@deliver_count.add(1)", "@deliver_count.")
      version += 1
      mark_workspace_document_dirty(document, ivar_dirty, version)
      ivar_row = ivar_dirty.lines.index!(&.includes?("@deliver_count."))
      ivar_col = ivar_dirty.lines[ivar_row].size
      ivar_list = workspace.completion(server, uri, LSP::Position.new(line: ivar_row, character: ivar_col), nil).not_nil!
      ivar_list.items.map(&.insert_text).should contain("add")

      param_dirty = source.sub("reason.to_s", "reason.")
      version += 1
      mark_workspace_document_dirty(document, param_dirty, version)
      param_row = param_dirty.lines.index!(&.includes?("reason."))
      param_col = param_dirty.lines[param_row].size
      param_list = workspace.completion(server, uri, LSP::Position.new(line: param_row, character: param_col), nil).not_nil!
      param_list.items.map(&.insert_text).should contain("to_s")

      rescue_dirty = source.sub("return File.read(\"/tmp/x\").to_i64?", "return File.read(\"/tmp/x\").")
      version += 1
      mark_workspace_document_dirty(document, rescue_dirty, version)
      rescue_row = rescue_dirty.lines.index!(&.includes?("File.read(\"/tmp/x\")."))
      rescue_col = rescue_dirty.lines[rescue_row].size
      rescue_list = workspace.completion(server, uri, LSP::Position.new(line: rescue_row, character: rescue_col), nil).not_nil!
      rescue_list.items.map(&.insert_text).should contain("to_i64?")
    end
  end

  it "propagates verified call exits, short-block receivers, enum base values, and multi-hop formal witnesses while preserving intentional_unknown" do
    helper_source = <<-CRYSTAL
      enum ReplyCode : UInt16
        NotFound = 404_u16
        Internal = 500_u16
      end

      abstract class AbstractSink
        abstract def settle(tag : UInt64)
        abstract def ambiguous(tag : UInt64)
      end

      class MemorySink < AbstractSink
        def settle(tag : UInt64)
          @last = tag
          nil
        end

        def ambiguous(tag : UInt64)
          external_unknown(tag)
        end
      end

      struct RawSample
        getter ticks : Int64

        def initialize(@ticks : Int64)
        end
      end

      struct SampleUsage
        getter span : Int64

        def initialize(raw)
          @span = RawSample.scale(raw.ticks)
        end
      end

      struct RawSample
        def self.scale(ticks)
          ticks * 1000_i64
        end
      end

      class EntryItem
        getter label : String
        property limit : Int64?

        def initialize(@label : String, @active : Bool = true)
        end

        def active? : Bool
          @active
        end
      end

      class VerifiedPipeline
        def initialize(@sink : AbstractSink, @items : Array(EntryItem), @payload : String | Array(String) | Nil)
        end

        def items_list
          case @payload
          in String
            [@payload]
          in Array(String)
            @payload
          in Nil
            nil
          end
        end

        def non_exhaustive_tag(input : Int32 | String)
          case input
          when Int32
            "num"
          end
        end

        def close_with_ensure(code : ReplyCode)
          case code
          in ReplyCode::NotFound
            @closed = true
          in ReplyCode::Internal
            @closed = false
          end
          nil
        ensure
          @cleaned = true
        end

        def check_code(code : ReplyCode) : Bool
          case code
          in .not_found?
            true
          in .internal?
            false
          end
        end

        def run_entry(entry : EntryItem)
          step_one(entry)
        end

        private def step_one(entry)
          label = entry.label
          step_two(label)
        end

        private def step_two(label)
          step_three(label)
        end

        private def step_three(text)
          text.rindex(':')
        end

        def orphan_untyped(mystery)
          mystery
        end

        def settle_sink
          @sink.settle(1_u64)
          @sink.ambiguous(1_u64)
        end
      end
    CRYSTAL

    main_source = <<-CRYSTAL
      require "./verified_helper"

      raw = RawSample.new(5_i64)
      usage = SampleUsage.new(raw)
      item = EntryItem.new("alpha:1")
      item.limit = "12".to_i64?
      pipe = VerifiedPipeline.new(MemorySink.new, [item], "aud")
      list = pipe.items_list
      if list
        has_aud = list.includes?("aud")
      end
      choice = [1, "str"].first
      maybe_tag = pipe.non_exhaustive_tag(choice)
      pipe.close_with_ensure(ReplyCode::NotFound)
      sink : AbstractSink = MemorySink.new
      sink.settle(1_u64)
      sink.ambiguous(1_u64)
      items = [item]
      picked = items.find(&.active?).try(&.label.split(":"))
      code = ReplyCode::NotFound
      raw_code = code.value
      prefix = 16_u8
      quotient = prefix // 8
      bytes_len = sizeof(Int32) + 4
      left = [1]
      right = ["two"]
      combined = left + right
    CRYSTAL

    with_workspace_document(main_source) do |server, workspace, main_uri|
      helper_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(main_uri)), "verified_helper.cr")
      helper_uri = Marmennill::Utils.parse_file_uri(helper_path)
      File.write(helper_path, helper_source)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(
          uri: helper_uri.to_s,
          language_id: "crystal",
          version: 1,
          text: helper_source,
        ),
      ))

      hover_line = ->(u : URI, src : String, needle : String, token : String) do
        row = src.lines.index!(&.includes?(needle))
        col = src.lines[row].index!(token)
        workspace.hover(server, u, LSP::Position.new(line: row, character: col)).try(&.contents.as(LSP::MarkupContent).value.lines[1])
      end

      tdef_lines = ->(u : URI, src : String, needle : String, token : String) do
        row = src.lines.index!(&.includes?(needle))
        col = src.lines[row].index!(token)
        locs = workspace.type_definitions(server, u, LSP::Position.new(line: row, character: col)).as(Array(LSP::Location))
        locs.map { |loc| File.basename(Marmennill::Utils.uri_to_path(loc.uri)) }.uniq.sort
      end

      hover_line.call(helper_uri, helper_source, "text.rindex(':')", "text").should eq("text : String")
      hover_line.call(helper_uri, helper_source, "ticks * 1000_i64", "ticks").should eq("ticks : Int64")
      hover_line.call(helper_uri, helper_source, "in .not_found?", "not_found?").not_nil!.should contain(": Bool")
      hover_line.call(helper_uri, helper_source, "def orphan_untyped(mystery)", "mystery").should be_nil

      hover_line.call(main_uri, main_source, "item.limit =", "limit").not_nil!.should contain(": Int64 | Nil")
      hover_line.call(main_uri, main_source, "has_aud = list.includes?", "includes?").not_nil!.should contain(": Bool")
      hover_line.call(main_uri, main_source, "maybe_tag = pipe.non_exhaustive_tag", "maybe_tag").should eq("maybe_tag : String | Nil")
      hover_line.call(main_uri, main_source, "pipe.close_with_ensure", "close_with_ensure").not_nil!.should contain(": Nil")
      hover_line.call(helper_uri, helper_source, "@sink.settle(1_u64)", "settle").should eq("AbstractSink#settle(tag : UInt64) : Nil")
      hover_line.call(helper_uri, helper_source, "@sink.ambiguous(1_u64)", "ambiguous").should eq("AbstractSink#ambiguous(tag : UInt64)")
      hover_line.call(main_uri, main_source, "picked = items.find(&.active?)", "active?").not_nil!.should contain(": Bool")
      hover_line.call(main_uri, main_source, "picked = items.find(&.active?)", "picked").should eq("picked : Array(String) | Nil")
      hover_line.call(main_uri, main_source, "raw_code = code.value", "raw_code").should eq("raw_code : UInt16")
      hover_line.call(main_uri, main_source, "bytes_len = sizeof(Int32) + 4", "bytes_len").should eq("bytes_len : Int32")
      hover_line.call(main_uri, main_source, "combined = left + right", "+").not_nil!.should contain(": Array(Int32 | String)")

      tdef_lines.call(main_uri, main_source, "raw_code = code.value", "value").should contain("int.cr")
      tdef_lines.call(main_uri, main_source, "quotient = prefix // 8", "//").should contain("int.cr")
      tdef_lines.call(main_uri, main_source, "bytes_len = sizeof(Int32) + 4", "+").should contain("int.cr")
    end
  end

  it "routes sibling-target src files through project diagnostics instead of standalone compiles" do
    root = File.tempname("marmennill-multitarget-")
    main_path = File.join(root, "src", "app.cr")
    helper_path = File.join(root, "src", "helper.cr")
    cli_path = File.join(root, "src", "appctl", "cli.cr")
    Dir.mkdir_p(File.dirname(cli_path))
    File.write(File.join(root, "shard.yml"), "name: app\ntargets:\n  app:\n    main: src/app.cr\n  appctl:\n    main: src/appctl/cli.cr\n")
    File.write(helper_path, "class Helper\nend\n")
    File.write(main_path, "require \"./helper\"\nHelper.new\n")
    cli_source = "class CLI\n  def run\n    1\n  end\nend\n"
    File.write(cli_path, cli_source)
    begin
      Marmennill::EnvironmentConfig.run
      output = IO::Memory.new
      server = LSP::Server.new(IO::Memory.new, output)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      workspace.recalculate_dependencies(server, workspace.projects.first)
      workspace.projects.first.dependencies.size.should be > 1

      cli_uri = Marmennill::Utils.path_to_uri(cli_path)
      open_diagnostics_document(server, workspace, cli_uri, cli_source)
      change_diagnostics_document(server, workspace, cli_uri, "class CLI\n  def run\n    1.missing_call_target\n  end\nend\n", 2)
      reports = diagnostic_reports(output, cli_uri)
      reports.should_not be_empty
      reports.last.any?(&.message.includes?("missing_call_target")).should be_true
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

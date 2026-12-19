require "./workspace_helpers"

private def during_startup_compile(server, workspace, uri, &)
  workspace.opened_documents.delete(uri.to_s)
  scheduler = workspace.scheduler
  done = Channel(Nil).new
  scheduler.pause_slot_for_test do
    spawn do
      begin
        workspace.compile(server, uri, priority: :startup, ignore_diagnostics: false)
      ensure
        done.close
      end
    end
    until scheduler.pending_count > 0 || done.closed?
      Fiber.yield
    end
    scheduler.pending_count.should eq(1)
    yield
  end
  done.receive?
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
          {"reader.typed_queue", "typed_queue", "# Reader\ndef typed_queue() : Queue+"},
          {"reader.exact_queue", "exact_queue", "# Reader\ndef exact_queue() : Queue"},
          {"unack.queue", "queue", "# Unack\ndef queue() : Queue+"},
        }.each do |fragment, name, signature|
          row = lines.index!(&.includes?(fragment))
          position = LSP::Position.new(line: row, character: lines[row].index!(name))
          hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent)
          actual = hover.value.split("```")[1].lines.skip(1).join("\n")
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
      workspace.hover(server, uri, call).not_nil!.contents.as(LSP::MarkupContent).value.lines[2].should end_with(" : Fiber | Nil")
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
        workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n")
      end
      hover_at.call(3).should eq("# Catalog(String)\ndef describe(page : Int32, *, label = \"default\") : NamedTuple(item: String, label: String, stats: NamedTuple(counts: UInt64, pending: UInt64))")
      hover_at.call(4).should eq("# Catalog(String)\ndef describe(page : Int32, *, label = \"default\") : NamedTuple(item: String, label: Symbol, stats: NamedTuple(counts: UInt64, pending: UInt64))")
      hover_at.call(5).should eq("# Catalog(String)\ndef check(available : Bool) : Nil")
      hover_at.call(6).should eq("# Catalog(String)\ndef unresolved(available : Bool) : Int32 | Nil")
      hover_at.call(7).should eq("# Catalog(String)\ndef truly_unresolved(available : Bool)")
      hover_at.call(8).should eq("# Catalog(String)\ndef forward(&transform : String -> _) : NamedTuple(original: String, mapped: String)")
      targets = workspace.definitions(server, uri, LSP::Position.new(line: 3, character: "catalog.".size)).as(Array(LSP::Location))
      targets.map { |target| {target.uri, target.range.start.line} }.should eq([{provider_uri, 4}])

      open_diagnostics_document(server, workspace, provider_uri, provider)
      edited = provider.sub("label = \"default\"", "label = 1.5")
      change_diagnostics_document(server, workspace, provider_uri, edited, 2)
      hover_at.call(3).should eq("# Catalog(String)\ndef describe(page : Int32, *, label = 1.5) : NamedTuple(item: String, label: Float64, stats: NamedTuple(counts: UInt64, pending: UInt64))")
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
        workspace.hover(server, caller_uri, call).not_nil!.contents.as(LSP::MarkupContent).value.lines[2].should end_with(" : #{type}")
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
        hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[2]
        targets = workspace.type_definitions(server, uri, position)
        if result_type
          hover.should end_with(" : #{result_type}")
          targets.any? do |location|
            path = Marmennill::Utils.uri_to_path(location.uri)
            File.basename(path) == "int.cr" && File.read_lines(path)[location.range.start.line].includes?("struct #{result_type}")
          end.should be_true
        else
          hover.should eq("def reduce(memo, &)")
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
        hover = workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[2]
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

  it "publishes and tracks entry diagnostics after a commented first open during startup" do
    source = "def broken\n  1.counterfactual_missing\nend\nbroken\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      file_uri = uri.to_s
      opened = source + " \t\n  # trailing comment\n\n"
      during_startup_compile(server, workspace, uri) do
        open_diagnostics_document(server, workspace, file_uri, opened)
        diagnostic_notifications(output, file_uri).should be_empty
      end
      workspace.projects.first.snapshot.should be_nil
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(1)
      report.diagnostics.size.should eq(1)
      error = report.diagnostics.first
      error.message.should contain("counterfactual_missing")
      {error.range.start.line, error.range.start.character}.should eq({1, 4})

      moved = "\n" + opened
      change_diagnostics_document(server, workspace, file_uri, moved, 2)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(2)
      report.diagnostics.first.range.start.line.should eq(2)

      change_diagnostics_document(server, workspace, file_uri, moved.sub("counterfactual_missing", "to_i"), 3)
      report = diagnostic_notifications(output, file_uri).last
      report.version.should eq(3)
      report.diagnostics.should be_empty
    end
  end

  it "discards entry diagnostics after an edit during startup" do
    source = "def broken\n  1.counterfactual_missing\nend\nbroken\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      during_startup_compile(server, workspace, uri) do
        opened = source + "# trailing comment\n"
        open_diagnostics_document(server, workspace, uri.to_s, opened)
        change_diagnostics_document(server, workspace, uri.to_s, opened.sub("counterfactual_missing", "to_i"), 2)
      end
      diagnostic_reports(output, uri.to_s).flatten.should be_empty
    end
  end

  it "discards entry diagnostics after a trailing non-comment first open during startup" do
    source = "def broken\n  1.counterfactual_missing\nend\nbroken\n"
    with_workspace_document(source) do |server, workspace, uri, output|
      during_startup_compile(server, workspace, uri) do
        opened = source + "struct Int32\n  def counterfactual_missing\n    42\n  end\nend\n"
        open_diagnostics_document(server, workspace, uri.to_s, opened)
      end
      diagnostic_reports(output, uri.to_s).flatten.should be_empty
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
end

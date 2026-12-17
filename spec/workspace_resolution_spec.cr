require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias Resolution = Marmennill::Lightweight

private class ResolutionWorkspace
  getter server : LSP::Server
  getter workspace : Marmennill::Workspace
  getter output = IO::Memory.new

  def initialize(@root : String, main : String)
    write("shard.yml", "name: example\ntargets:\n  example:\n    main: src/main.cr\n  other:\n    main: src/other.cr\n")
    write("src/main.cr", main)
    @server = LSP::Server.new(IO::Memory.new, @output)
    @workspace = Marmennill::Workspace.new(@server, Marmennill::Utils.path_to_uri(@root), emit_project_status: true)
  end

  def path(file)
    File.expand_path(file, @root)
  end

  def uri(file)
    Marmennill::Utils.parse_file_uri(path(file))
  end

  def write(file, source)
    Dir.mkdir_p(File.dirname(path(file)))
    File.write(path(file), source)
  end

  def open(file, source = File.read(path(file)), *, language = "crystal", diagnostics = false)
    target = uri(file)
    workspace.open_document(LSP::DidOpenTextDocumentParams.new(text_document: LSP::TextDocumentItem.new(
      uri: target.to_s, language_id: language, version: 1, text: source)), server: diagnostics ? server : nil)
    target
  end

  def change(file, source, version = 2)
    workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
      text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri(file).to_s, version: version),
      content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)]))
  end

  def compile
    workspace.compile(server, uri("src/main.cr"), wants_doc: true, ignore_cached_result: true)
  end

  def messages(method)
    io = IO::Memory.new(output.to_s)
    messages = [] of JSON::Any
    while header = io.gets
      io.gets.should eq("")
      message = JSON.parse(io.read_string(header.split(":").last.to_i))
      messages << message["params"] if message["method"]? == method
    end
    messages
  end

  def diagnostics
    messages("textDocument/publishDiagnostics")
  end

  def wait_for_workers
    Fiber.yield
    deadline = Time.instant + 30.seconds
    until workspace.scheduler.active_count == 0 && workspace.scheduler.pending_count == 0
      raise "Timed out waiting for diagnostics" if Time.instant > deadline
      sleep 10.milliseconds
    end
  end

  def at(target, line, word)
    text = workspace.opened_documents[target.to_s].contents.lines[line]
    LSP::Position.new(line: line, character: Marmennill::PositionUtils.char_to_utf16_index(text, text.index!(word)))
  end

  def definitions(target, row, word)
    workspace.definitions(server, target, at(target, row, word)).as(Array(LSP::Location))
  end

  def hover(target, row, word)
    workspace.hover(server, target, at(target, row, word)).not_nil!.contents.as(LSP::MarkupContent).value
  end

  def items(target, row, word)
    workspace.completion(server, target, at(target, row, word), nil).not_nil!.items.compact_map(&.insert_text)
  end

  def signature(target, row, word)
    help = workspace.signature_help(target, at(target, row, word)).not_nil!
    help.signatures[help.active_signature.not_nil!].label
  end
end

private def with_resolution(main = "puts 42\n", &)
  dir = File.tempname("marmennill-resolution-")
  old = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(dir, "cache")
  app = ResolutionWorkspace.new(File.join(dir, "project"), main)
  yield app
ensure
  app.try(&.workspace.shutdown)
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = old
  FileUtils.rm_rf(dir) if dir
end

describe "workspace resolution" do
  it "emits a status barrier even when didOpen ignores a manifest" do
    with_resolution do |app|
      app.open("shard.yml", language: "yaml", diagnostics: true)
      app.workspace.opened_documents.should be_empty
      app.messages("marmennill/projectStatus").map(&.["seq"].as_i).should eq([1])
    end
  end

  it "follows transitive relative imports from a secondary target, including globs, cycles and editor-only files" do
    with_resolution("module Net; end\n") do |app|
      app.compile.not_nil!.committed.should be_true
      app.write("src/other.cr", <<-SRC)
        require "./other/*"
        module Other
          Net::Throughput.new
          Net::Unsaved.new
        end
        SRC
      app.write("src/other/imports.cr", %(require "../other"\nrequire "./nested/**"\nrequire "../main"\n))
      app.write("src/other/nested/deep/provider.cr", "module Other::Net\n  class Disk; end\nend\n")
      app.write("src/other/nested/deep/throughput.cr", "module Other::Net\n  class Throughput; end\nend\n")
      app.open("src/other/nested/deep/provider.cr", "module Other::Net\n  class Editor; end\nend\n")
      app.open("src/other/nested/unsaved.cr", "module Other::Net\n  class Unsaved; end\nend\n")
      target = app.open("src/other.cr")
      app.hover(target, 2, "Throughput").should contain("Other::Net::Throughput")
      app.definitions(target, 2, "Throughput").map(&.uri).should eq([app.uri("src/other/nested/deep/throughput.cr").to_s])
      names = app.items(target, 2, "Throughput")
      %w(Throughput Editor Unsaved).each { |name| names.should contain(name) }
      names.should_not contain("Disk")
      app.workspace.projects.first.snapshot.not_nil!.includes?(app.path("src/other.cr")).should be_false
    end
  end

  it "expands new relative requires from a dirty snapshot file and a standalone spec" do
    with_resolution do |app|
      app.compile.not_nil!.committed.should be_true
      app.write("src/helper.cr", "class UnwiredHelper; end\n")
      target = app.open("src/main.cr")
      app.change("src/main.cr", %(require "./helper"\nUnwiredHelper.new))
      spec = app.open("spec/db_spec.cr", %(require "../src/helper"\nUnwiredHelper.new))
      [target, spec].each do |file|
        app.definitions(file, 1, "UnwiredHelper").map(&.uri).should eq([app.uri("src/helper.cr").to_s])
      end
    end
  end

  it "compiles a standalone spec against the same unsaved rename as its provider" do
    with_resolution("module DB; def self.read; 1; end; end\n") do |app|
      app.write("spec/db_spec.cr", %(require "../src/main"\nDB.read\n))
      app.open("src/main.cr")
      spec = app.open("spec/db_spec.cr")
      app.change("src/main.cr", "module DB; def self.fetch; 1; end; end\n")
      app.change("spec/db_spec.cr", %(require "../src/main"\nDB.fetch\n))
      app.wait_for_workers
      reports = app.diagnostics.select { |params| params["uri"] == spec.to_s }
      reports.last["version"].as_i.should eq(2)
      reports.last["diagnostics"].as_a.should be_empty
      app.change("spec/db_spec.cr", %(require "../src/main"\nDB.read\n), version: 3)
      app.wait_for_workers
      report = app.diagnostics.select { |params| params["uri"] == spec.to_s }.last
      report["version"].as_i.should eq(3)
      report["diagnostics"][0]["message"].as_s.should contain("undefined method 'read'")
    end
  end

  it "rejects queued standalone diagnostics after a sibling override changes" do
    with_resolution do |app|
      app.open("src/main.cr", "module DB; end\n")
      spec = app.open("spec/db_spec.cr", %(require "../src/main"\nDB.fetch\n))
      app.workspace.scheduler.pause_slot_for_test do
        app.change("spec/db_spec.cr", %(require "../src/main"\nDB.fetch\n# edit))
        Fiber.yield
        app.workspace.scheduler.pending_count.should eq(1)
        app.change("src/main.cr", "module DB; def self.fetch; 1; end; end\n")
      end
      app.wait_for_workers
      app.diagnostics.select { |params| params["uri"] == spec.to_s }.each do |params|
        params["diagnostics"].as_a.should be_empty
      end
    end
  end

  it "skips unseen external clears but still withdraws a previous external error" do
    with_resolution(%(require "../../external"\n)) do |app|
      app.write("../external.cr", "puts 1\n")
      app.compile.not_nil!.committed.should be_true
      app.diagnostics.map(&.["uri"].as_s).uniq.should eq([app.uri("src/main.cr").to_s])
      external = app.uri("../external.cr").to_s
      app.write("../external.cr", "puts 1.upcase\n")
      app.compile
      app.diagnostics.select { |p| p["uri"] == external }.last["diagnostics"].as_a.should_not be_empty
      app.write("../external.cr", "puts 1\n")
      app.compile.not_nil!.committed.should be_true
      app.diagnostics.select { |p| p["uri"] == external }.last["diagnostics"].as_a.should be_empty
    end
  end

  it "keeps explicit namespace misses empty, root lookups global and compiler constants hidden" do
    index = Resolution::Index.from_source("class Foo; end\nmodule Scope; VALUE = 1; end").not_nil!
    index.types["$Slice:0"] = Resolution::TypeInfo.new("$Slice:0", :constant)
    index.types["Scope::$Generated"] = Resolution::TypeInfo.new("Scope::$Generated", :constant)
    index.types["Scope"].subtypes.concat(["Scope::$Generated", "$Hidden"])
    query = Resolution::Query.new(index)
    labels = ->(source : String) do
      context = Marmennill::CompletionContext.detect(source, source.size, nil).not_nil!
      Resolution::Completion.complete(Marmennill::BrokenSourceFixer.fix(source), 0, context, query).not_nil!.map(&.label)
    end
    labels.call("UnknownNamespace::").should be_empty
    labels.call("Scope::Missing::Fo").should be_empty
    labels.call("::Fo").should eq(["Foo"])
    labels.call("return ::Fo").should eq(["Foo"])
    labels.call("::").none?(&.includes?('$')).should be_true
    labels.call("Scope::").should eq(["Scope::VALUE"])
  end

  it "does not reuse a different forall instantiation's return, and selects the metaclass overload" do
    main = <<-SRC
      module Factory
        def self.box(val : T) forall T
          {val, val}
        end
        def self.identity(val : T) : T forall T
          val
        end
      end
      Factory.box(42)
      Factory.box(true)
      Factory.identity(true)
      slice = Bytes.new(4)
      IO::ByteFormat::NetworkEndian.decode(UInt32, slice)
      SRC
    with_resolution(main) do |app|
      target = app.open("src/main.cr")
      app.compile.not_nil!.committed.should be_true
      app.signature(target, 9, "true").should eq("box(val : T)")
      app.signature(target, 10, "true").should eq("identity(val : T) : T")
      label = app.signature(target, 12, "slice")
      label.should contain("UInt32.class")
      label.should contain("Bytes")
    end
  end

  it "leaves the active parameter unset for a misspelled keyword" do
    source = %(def connect(host : String, port = 80, fragment = nil); end\nconnect(hsot: "localhost"))
    query = Resolution::Query.new(Resolution::Index.from_source(source).not_nil!)
    help = Resolution::SignatureHelp.help(source, 1, "connect(hsot: ".size, query).not_nil!
    help.active_parameter.should be_nil
  end

  it "retains document and workspace symbol locations after unmatched closers, including cached disk and open sources" do
    with_resolution do |app|
      file = "src/watched.cr"
      body = "# heading\nclass WatchProbe\n  def check; end\nend\n"
      app.write(file, body + "value = )\n")
      app.workspace.workspace_symbols("WatchProbe").map(&.location.range.start.line).should eq([1])
      [")", "]", "}", ""].each do |closer|
        target = app.open(file, body + "value = #{closer}\n")
        symbols = app.workspace.document_symbols(app.server, target).not_nil!
        symbols.map(&.name).should eq(["WatchProbe"])
        symbols.first.children.not_nil!.map(&.range.start.line).should eq([2])
        app.workspace.workspace_symbols("WatchProbe").map(&.location.range.start.line).should eq([1])
      end
      app.open(file, body + "value = )\nclass AfterProbe; end\n")
      app.workspace.workspace_symbols("AfterProbe").map(&.location.range.start.line).should eq([5])
      app.open(file, "class Replacement; end\n")
      app.workspace.workspace_symbols("WatchProbe").should be_empty
    end
  end

  it "resolves a record method from the header and both shorthand and explicit calls" do
    with_resolution do |app|
      target = app.open("src/main.cr", <<-SRC)
        module Queueing
          record Job, id : Int32 do
            def summary; id; end
          end
        end
        def summary; end
        jobs = [Queueing::Job.new(1)]
        jobs.map(&.summary)
        jobs[0].summary
        SRC
      [2, 7, 8].each do |row|
        pos = app.at(target, row, "summary")
        refs = app.workspace.references(app.server, target, pos)
        refs.map(&.range.start.line).should eq([2, 7, 8])
        app.workspace.references(app.server, target, pos, include_declaration: false).map(&.range.start.line).should eq([7, 8])
      end
    end
  end

  it "binds out arguments and navigates typed struct and union fields in a dirty buffer" do
    with_resolution do |app|
      target = app.open("src/main.cr", <<-SRC)
        lib LibWire
          struct Header
            size : UInt32
            flags : UInt8
          end
          union Word
            bits : UInt16
          end
          fun parse(data : UInt8*, header : Header*) : Int32
          fun read(word : Pointer(Word)) : Int32
        end
        ptr = Pointer(UInt8).null
        LibWire.parse(ptr, out header)
        header.flags
        explicit = uninitialized LibWire::Header
        explicit.flags = 1_u8
        status = LibWire.read(out word)
        word.bits
        SRC
      app.workspace.opened_documents[target.to_s].unsaved?.should be_true
      app.hover(target, 12, "header").should contain("LibWire::Header")
      app.hover(target, 13, "flags").should contain("UInt8")
      [13, 15].each do |row|
        range = app.definitions(target, row, "flags").first.range
        {range.start.line, range.start.character, range.end.character}.should eq({3, 4, 9})
        items = app.items(target, row, "flags")
        %w(flags flags= size size=).each { |name| items.should contain(name) }
      end
      app.hover(target, 17, "bits").should contain("UInt16")
      app.definitions(target, 17, "bits").map(&.range.start.line).should eq([6])
      app.items(target, 17, "bits").should contain("bits=")
    end
  end

  it "binds named out parameters of defs only for pointer restrictions" do
    source = <<-SRC
      module Probe
        struct Result; end
        def self.read(value : ::Pointer(Result), count : Int32); end
      end
      def copy(value : T, dest : Pointer(T)) forall T; end
      Probe.read(count: out bad, value: out result)
      copy(1, out number)
      result
      SRC
    query = Resolution::Query.new(Resolution::Index.from_source(source).not_nil!)
    inference = Resolution::Inference.for(source, source.lines.size, 1, query).not_nil!
    inference.types_for("result").should eq(["Probe::Result"])
    inference.types_for("number").should eq(["Int32"])
    inference.types_for("bad").should be_empty
  end
end

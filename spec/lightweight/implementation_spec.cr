require "spec"
require "file_utils"
require "log/spec"
require "../../src/marmennill/main"

private alias Impl = Marmennill::Lightweight::Implementation

private def implementation_lines(source, row, needle)
  path = File.join(Dir.tempdir, "implementation.cr")
  index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
  query = Marmennill::Lightweight::Query.new(index)
  line = source.lines[row]
  column = Marmennill::PositionUtils.char_to_utf16_index(line, line.index!(needle))
  Impl.implementations(source, Marmennill::Utils.parse_file_uri(path), row, column, query, filename: path).map(&.range.start.line)
end

describe Impl do
  it "walks concrete, abstract and generic parents, expanding aliases and excluding the target" do
    source = <<-'CR'
      abstract class Box(T); end
      abstract class Middle(T) < Box(T); end
      class Child < Middle(String); end
      class Grandchild < Child; end
      class Direct < Box(Int32); end
      alias Container = Box(String)
      abstract struct Base; end
      struct ValueType < Base; end
      CR
    implementation_lines(source, 0, "Box").should eq([2, 3, 4])
    implementation_lines(source, 5, "Container").should eq([2, 3, 4])
    implementation_lines(source, 2, "Child").should eq([3])
    implementation_lines(source, 3, "Grandchild").should be_empty
    implementation_lines(source, 6, "Base").should eq([7])
  end

  it "keeps lexical namespaces distinct, including clicked path prefixes" do
    source = <<-'CR'
      module Foo
        class Base; end
        class Child < Base; end
      end
      module Bar
        class Base; end
        class Child < Base; end
      end
      class More < Foo::Base; end
      class User; include Foo; end
      class Foo::Another < Base; end
      CR
    implementation_lines(source, 1, "Base").should eq([2, 8, 10])
    implementation_lines(source, 6, "Base").should eq([6])
    implementation_lines(source, 8, "Base").should eq([2, 8, 10])
    implementation_lines(source, 8, "Foo").should eq([9])
    implementation_lines(source, 10, "Base").should eq([2, 8, 10])
  end

  it "resolves module calls and qualified extensions without mixing namesakes" do
    source = <<-'CR'
      module Foo::Helper
        extend self
        def run; end
      end
      module Bar::Helper; end
      class Foo::A; extend Helper
        def self.run; end
      end
      class Bar::A; extend Helper
        def self.run; end
      end
      Foo::Helper.run
      CR
    implementation_lines(source, 0, "Helper").should eq([5])
    implementation_lines(source, 2, "run").should eq([6])
    implementation_lines(source, 11, "run").should eq([6])
  end

  it "follows includes, extensions and inheritance on the correct method side" do
    source = <<-'CR'
      module Handler(T)
        def run(x); end
      end
      module Wrapped; include Handler(String); end
      class Direct; include Handler(Int32); end
      class A; include Wrapped
        def run(x); end
        def self.run(x); end
      end
      class B; extend Wrapped
        def run(x); end
        def self.run(x); end
      end
      class C < B
        def self.run(x); end
      end
      CR
    implementation_lines(source, 0, "Handler").should eq([4, 5, 9, 13])
    implementation_lines(source, 1, "run").should eq([6, 11, 14])
  end

  it "does not propagate extend across extend->extend or extend->include, while keeping struct subclasses" do
    source = <<-'CR'
      module A
        def foo; end
      end
      module B
        extend A
        def self.foo; end
      end
      class TwoHopExt
        extend B
        def self.foo; end
      end
      class ExtThenInc
        include B
        def foo; end
        def self.foo; end
      end
      module MidInc
        include A
      end
      class IncThenExt
        extend MidInc
        def self.foo; end
      end
      abstract struct BaseStruct
        extend A
      end
      struct SubStruct < BaseStruct
        def self.foo; end
      end
      CR
    implementation_lines(source, 0, "A").should eq([19, 26])
    implementation_lines(source, 1, "foo").should eq([5, 21, 27])
  end

  it "resolves extend self and module extensions across overlaid reopened files" do
    base_path = File.join(Dir.tempdir, "impl-ext-base.cr")
    ext_path = File.join(Dir.tempdir, "impl-ext-open.cr")
    base_source = <<-'CR'
      module Mod
        def run; end
      end
      class Impl
        extend Mod
        def self.run; end
      end
      Mod.run
      CR
    index = Marmennill::Lightweight::Index.from_source(base_source, base_path).not_nil!
    overlay = Marmennill::Lightweight::Index.from_source("module Mod\n  extend self\nend\nclass Impl\n  def extra; end\nend\n", ext_path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, overlay: overlay)
    Impl.implementations(base_source, Marmennill::Utils.parse_file_uri(base_path), 7, 4, query, filename: base_path).map(&.range.start.line).should eq([5])
  end

  it "finds only direct concrete overrides of an abstract declaration, self calls and virtual calls" do
    source = <<-'CR'
      abstract class Animal
        abstract def speak
        def ask
          speak
          self.speak
        end
      end
      abstract class Mammal < Animal
        abstract def speak
      end
      class Dog < Mammal
        def speak; end
      end
      class Puppy < Dog; end
      class Cat < Animal
        def speak; end
      end
      def ask(a : Animal)
        a.speak
      end
      CR
    {1, 3, 4, 18}.each do |row|
      implementation_lines(source, row, "speak").should eq([11, 15]), source.lines[row]
    end
    implementation_lines(source, 11, "speak").should be_empty
  end

  it "excludes the base implementation and separates class and instance calls" do
    source = <<-'CR'
      class Parent
        def greet; end
        def self.greet; end
      end
      class Child < Parent
        def greet; end
        def self.greet; end
      end
      p = Parent.new
      p.greet
      Parent.greet
      Child.new.greet
      CR
    {1, 9}.each { |row| implementation_lines(source, row, "greet").should eq([5]) }
    {2, 10}.each { |row| implementation_lines(source, row, "greet").should eq([6]) }
    implementation_lines(source, 11, "greet").should be_empty
  end

  it "checks positional overlap, block presence and actual arguments" do
    source = <<-'CR'
      class Runner
        def run(x); end
        def run(x, &block); end
      end
      class Sub < Runner
        def run; end
        def run(x); end
        def run(x, y); end
        def run(x, y = 1); end
        def run(*args); end
        def run(x, &block); end
        def run(x, *, label); end
      end
      def test(r : Runner)
        r.run(1)
      end
      CR
    implementation_lines(source, 1, "run").should eq([6, 8, 9, 11])
    implementation_lines(source, 2, "run").should eq([10])
    implementation_lines(source, 14, "run").should eq([6, 8, 9])
  end

  it "ignores non-code, unknown names, macros and constructors" do
    source = <<-'CR'
      class Base
        macro build; end
        def initialize; end
      end
      class Child < Base
        macro build; end
        def initialize; end
      end
      # Base
      "Base"
      Unknown
      Base.new
      CR
    { {1, "build"}, {2, "initialize"}, {4, " <"}, {8, "Base"}, {9, "Base"}, {10, "Unknown"}, {11, "new"} }.each do |row, token|
      implementation_lines(source, row, token).should be_empty
    end
  end
end

# Publish snapshots explicitly, after the wire handshake.
private class ImplementationController < Marmennill::Controller
  def when_ready : Nil
  end
end

private class ImplementationClient
  @id = 0

  def initialize(@writer : IO, @reader : IO)
  end

  def send_message(message)
    body = message.to_json
    @writer << "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    @writer.flush
  end

  def request(method, params)
    @id += 1
    send_message({jsonrpc: "2.0", id: @id, method: method, params: params})
    loop do
      size = @reader.read_line.lchop("Content-Length: ").strip.to_i
      @reader.read_line.should be_empty
      response = JSON.parse(@reader.read_string(size))
      next unless response["id"]? == @id
      response["error"]?.should be_nil
      return response["result"]
    end
  end

  def open(uri, source)
    doc = {uri: uri, text: source, languageId: "crystal", version: 1}
    send_message({jsonrpc: "2.0", method: "textDocument/didOpen", params: {textDocument: doc}})
  end

  def change(uri, source, version)
    edit = {textDocument: {uri: uri, version: version}, contentChanges: [{text: source}]}
    send_message({jsonrpc: "2.0", method: "textDocument/didChange", params: edit})
  end

  def targets(uri, line, column)
    params = {textDocument: {uri: uri}, position: {line: line, character: column}, workDoneToken: "work", partialResultToken: 1}
    request("textDocument/implementation", params).as_a.map do |location|
      range = location["range"]
      range["end"]["line"].should eq(range["start"]["line"])
      {File.basename(location["uri"].as_s), range["start"]["line"].as_i, range["start"]["character"].as_i, range["end"]["character"].as_i}
    end
  end
end

private def with_implementation_project(*, compiled = true, extra_main = "", extra_models = "", &)
  root = File.join(Dir.tempdir, "implementation-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
  main = File.join(root, "src", "main.cr")
  models = File.join(root, "src", "models.cr")
  source = <<-'CR'
    abstract class Animal
      abstract def speak
      def ask; speak; end
    end
    require "./models"
    def ask(a : Animal)
      a.speak
    end
    ask(Dog.new)
    Dog.new.ask
    class Parent
      def greet; end
    end
    class Child < Parent
      def greet; end
    end
    def greet(p)
      p.greet
    end
    greet(Parent.new)
    CR
  children = "class Dog < Animal\n  def speak; end\nend\nclass Cat < Animal\n  def speak; end\nend\n"
  main_source = extra_main.empty? ? source : "#{source}\n#{extra_main}"
  File.write(main, main_source)
  File.write(models, extra_models.empty? ? children : "#{children}#{extra_models}")
  previous = %w(MARMENNILL_SNAPSHOT_CACHE_DIR MARMENNILL_SNAPSHOT_CACHE MARMENNILL_WORKER_BIN).to_h { |key| {key, ENV[key]?} }
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(root, ".cache")
  ENV["MARMENNILL_SNAPSHOT_CACHE"] = compiled ? nil : "0"
  ENV["MARMENNILL_WORKER_BIN"] = compiled ? nil : "/nonexistent-worker"
  Marmennill::EnvironmentConfig.run
  input, writer = IO.pipe
  reader, output = IO.pipe
  reader.read_timeout = 20.seconds
  server = LSP::Server.new(input, output, Marmennill::SERVER_CAPABILITIES)
  controller = ImplementationController.new(server, start: false)
  done = Channel(Nil).new
  spawn do
    server.start(controller)
  ensure
    done.close
  end
  begin
    client = ImplementationClient.new(writer, reader)
    root_uri = Marmennill::Utils.path_to_uri(root)
    init = client.request("initialize", {rootUri: root_uri, capabilities: {textDocument: {implementation: {linkSupport: false}}}})
    init["capabilities"]["implementationProvider"].as_bool.should be_true
    uri = Marmennill::Utils.path_to_uri(main)
    workspace = controller.workspace
    if compiled
      workspace.compile(server, URI.parse(uri), wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
    end
    client.open(uri, main_source)
    yield client, uri, Marmennill::Utils.path_to_uri(models), workspace, server, root_uri
  ensure
    writer.close
    done.receive?
    input.close
    reader.close
    output.close
    controller.on_shutdown
  end
ensure
  previous.try(&.each { |key, value| ENV[key] = value })
  FileUtils.rm_rf(root) if root
end

describe "textDocument/implementation" do
  it "serves compiled call sites, declarations and an exact disk restore over project files" do
    with_implementation_project do |client, uri, models, workspace, server, root|
      Marmennill::Lightweight::SnapshotCodec::MAGIC.should eq("MPRJ\x06")
      Marmennill::Lightweight::SnapshotCache::FORMAT_VERSION.should eq(5)
      snapshot = workspace.projects.first.snapshot.not_nil!
      snapshot.compiled_sites.not_nil!.lookup(Marmennill::Utils.uri_to_path(uri), 6, 4).not_nil!.variants.any?(&.role.call?).should be_true
      client.targets(uri, 0, 15).should eq([{"models.cr", 0, 6, 9}, {"models.cr", 3, 6, 9}])
      expected = [{"models.cr", 1, 6, 11}, {"models.cr", 4, 6, 11}]
      { {1, 15}, {2, 11}, {6, 4} }.each do |row, col|
        client.targets(uri, row, col).should eq(expected)
      end
      client.targets(uri, 17, 4).should eq([{"main.cr", 14, 6, 11}])
      workspace.shutdown
      restored = Marmennill::Workspace.new(server, root)
      begin
        restored.restore_cached_snapshot(server, restored.projects.first).not_nil!.exact_hit?.should be_true
        restored.open_document(LSP::DidOpenTextDocumentParams.new(text_document: LSP::TextDocumentItem.new(
          uri: uri, language_id: "crystal", version: 1, text: File.read(Marmennill::Utils.uri_to_path(uri)))))
        position = LSP::Position.new(line: 6, character: 4)
        restored.implementations(server, URI.parse(uri), position).map(&.range.start.line).should eq([1, 4])
        expect_raises(LSP::Exception) { restored.implementations(server, URI.parse(uri), position, cancelled: -> { true }) }.code.should eq(LSP::ErrorCodes::RequestCancelled)
      ensure
        restored.shutdown
      end
    end
  end

  it "projects dirty lines, replaces deleted subclasses and tracks unsaved overrides across files" do
    with_implementation_project do |client, uri, models, workspace, server, root|
      source = File.read(Marmennill::Utils.uri_to_path(models))
      client.open(models, source)
      client.change(models, "\n" + source, 2)
      client.targets(uri, 1, 15).should eq([{"models.cr", 2, 6, 11}, {"models.cr", 5, 6, 11}])
      edited = "class Dog < Animal; end\nclass NewImpl < Animal\n  \"🐕\"; def speak; end\nend\n"
      client.change(models, edited, 3)
      client.targets(uri, 0, 15).should eq([{"models.cr", 0, 6, 9}, {"models.cr", 1, 6, 13}])
      client.targets(uri, 1, 15).should eq([{"models.cr", 2, 12, 17}])
      client.change(models, "class Dog; end\n", 4)
      client.targets(uri, 0, 15).should be_empty
      client.targets(uri, 1, 15).should be_empty
      main = File.read(Marmennill::Utils.uri_to_path(uri))
      client.change(uri, main + "\nclass Fox < Animal\n  def speak; end\nend", 2)
      client.targets(uri, 6, 4).should eq([{"main.cr", 21, 6, 11}])
      client.change(uri, main, 3)
      client.targets(uri, 6, 4).should be_empty
      client.change(uri, "class Broken(\n", 4)
      client.targets(uri, 0, 6).should be_empty
    end
  end

  it "uses project sources and unsaved files outside the require closure without a worker" do
    with_implementation_project(compiled: false) do |client, uri, models, workspace, server, root|
      workspace.projects.first.snapshot.should be_nil
      client.targets(uri, 6, 4).map(&.[1]).should eq([1, 4])
      other = root + "/src/other.cr"
      client.open(other, "")
      client.change(other, "class Extra < Animal\n  def speak; end\nend", 2)
      client.targets(uri, 1, 15).last.should eq({"other.cr", 1, 6, 11})
      client.change(other, "", 3)
      client.targets(uri, 1, 15).map(&.[1]).should eq([1, 4])
      client.targets(root + "/missing.cr", 0, 0).should be_empty
    end
  end

  it "resolves extend self in compiled mode from the compiled snapshot without extend leaks" do
    extra_main = <<-'CR'
      Foo::Helper.run
      Foo::A.run
      Foo::Sub.run
      Foo::IncExt.run
      Foo::Inc.new.run
      CR
    extra_models = <<-'CR'
      module Foo::Helper
        extend self
        def run; end
      end
      module Foo::MidExt
        extend Helper
      end
      module Foo::MidInc
        include Helper
      end
      class Foo::A
        extend Helper
        def self.run; end
      end
      class Foo::Sub < Foo::A
        def self.run; end
      end
      class Foo::Inc
        include Helper
        def run; end
        def self.run; end
      end
      class Foo::TwoHop
        extend MidExt
        def self.run; end
      end
      class Foo::ExtThenInc
        include MidExt
        def run; end
        def self.run; end
      end
      class Foo::IncExt
        extend MidInc
        def self.run; end
      end
      CR
    with_implementation_project(extra_main: extra_main, extra_models: extra_models) do |client, uri, _models, workspace, server, _root|
      snapshot = workspace.projects.first.snapshot.not_nil!
      helper = snapshot.index.types["Foo::Helper"]
      helper.extended_modules.should eq(["Foo::Helper"])
      main_path = Marmennill::Utils.uri_to_path(uri)
      call_line = File.read(main_path).lines.index!("Foo::Helper.run")
      call_col = "Foo::Helper.".size
      snapshot.compiled_sites.not_nil!.lookup(main_path, call_line, call_col).not_nil!.variants.any?(&.role.call?).should be_true

      expected = [
        {"models.cr", 18, 11, 14},
        {"models.cr", 21, 11, 14},
        {"models.cr", 25, 6, 9},
        {"models.cr", 39, 11, 14},
      ]
      client.targets(uri, call_line, call_col).should eq(expected)

      provenance = Marmennill::Lightweight::ReadProvenance.new
      position = LSP::Position.new(line: call_line, character: call_col)
      locations = nil
      logs = Log.capture(LSP::Log.source, :debug) do
        locations = workspace.implementations(server, URI.parse(uri), position, provenance: provenance)
      end
      provenance.source.should eq(:compiled_snapshot)
      provenance.stale?.should be_false
      logs.check(:debug, /\[read-view\] op=implementation snapshot=#{snapshot.id} .*class=clean .*vetoes= sites=1 /)
      locations.not_nil!.map do |location|
        {File.basename(location.uri.to_s), location.range.start.line, location.range.start.character, location.range.end.character}
      end.should eq(expected)
    end
  end
end

require "spec"
require "./progress_client"
require "../src/marmennill/requires"
require "../src/marmennill/main"

private alias Navigation = Marmennill::Lightweight

private class NavigationProbe
  getter query : Navigation::Query
  getter uri : URI
  getter source : String

  def initialize(@source, secondary = nil)
    @path = File.join(Dir.tempdir, "navigation-#{Random::Secure.hex(5)}.cr")
    @uri = Marmennill::Utils.parse_file_uri(@path)
    @query = Navigation::Query.new(Navigation::Index.from_source(@source, @path).not_nil!, secondary: secondary)
  end

  def col(row, word)
    line = source.lines[row]
    Marmennill::PositionUtils.char_to_utf16_index(line, line.index!(word))
  end

  def refs(row, word, decl = true)
    Navigation::References.references(source, uri, row, col(row, word), query, nil, include_declaration: decl).map { |l| l.range.start.line }
  end

  def target(row, word)
    Navigation::Definitions.definitions(source, uri, row, col(row, word), query).try &.map { |l|
      {l.range.start.line, l.range.start.character, l.range.end.character}
    }
  end

  def hover(row, word)
    Navigation::Hover.hover(source, row, col(row, word), query, filename: @path).try(&.contents.as(LSP::MarkupContent).value) || ""
  end
end

describe "source navigation" do
  it "links property readers, writes and backing field reads to the argument" do
    probe = NavigationProbe.new <<-CR
      class Settings
        property region : String = "US"
        def show
          @region
        end
      end
      s = Settings.new
      s.region = "UK"
      s.region
      CR
    [1, 7, 8].each do |row|
      probe.refs(row, "region").should eq([1, 3, 7, 8])
      probe.refs(row, "region", false).should eq([3, 7, 8])
    end
    probe.target(7, "region").should eq([{1, 11, 17}])
  end

  it "navigates foreign declarations inside the library namespace" do
    probe = NavigationProbe.new <<-CR
      module SQLite3
      end
      lib LibDB
        type SQLite3 = Void*
        fun use(db : SQLite3*) : Void
      end
      ptr = uninitialized LibDB::SQLite3*
      LibDB.use(ptr)
      CR
    [4, 7].each { |row| probe.refs(row, "use").should eq([4, 7]) }
    [3, 4, 6].each { |row| probe.refs(row, "SQLite3").should eq([3, 4, 6]) }
    probe.target(4, "SQLite3").should eq([{3, 7, 14}])
  end

  it "separates rescue bindings in sequential begin blocks" do
    probe = NavigationProbe.new <<-CR
      def recover
        begin
          raise "first"
        rescue ex : Exception
          1.times { puts ex }
        end
        begin
          raise "second"
        rescue ex : Exception
          puts ex
        end
      end
      CR
    probe.refs(3, "ex").should eq([3, 4])
    probe.refs(9, "ex", false).should eq([9])
    probe.target(4, "ex").should eq([{3, 9, 11}])
  end

  it "keeps lexical type parameters ahead of similarly named constants" do
    probe = NavigationProbe.new <<-CR
      class Outer::T
      end
      class Pool(T)
        def checkout : T
        end
        def convert(x : T) : V forall V
        end
      end
      CR
    probe.target(3, "T").should eq([{2, 11, 12}])
    probe.target(5, "V").should eq([{5, 32, 33}])
    probe.refs(2, "T").should eq([2, 3, 5])
    probe.hover(3, "T").should_not contain("Outer::T")
  end

  it "uses a scoped yield receiver for bare calls" do
    probe = NavigationProbe.new <<-CR
      class Builder
        def widget : String
          "ok"
        end
      end
      def draw
        builder = Builder.new
        with builder yield
      end
      draw do
        widget
      end
      CR
    probe.target(10, "widget").should eq([{1, 6, 12}])
    probe.hover(10, "widget").should contain("# Builder\ndef widget")
    [1, 10].each { |row| probe.refs(row, "widget").should eq([1, 10]) }
    context = Marmennill::CompletionContext.detect(probe.source.lines[10], 5, nil).not_nil!
    Navigation::Completion.complete(probe.source, 10, context, probe.query).not_nil!.map(&.filter_text).should contain("widget")
  end

  it "prefers visible inherited macros over unrelated global functions" do
    probe = NavigationProbe.new <<-'CR'
      def main(argc, argv)
      end
      class Base
        macro main(&block)
          {{block.body}}
        end
      end
      class Child < Base
        def run
          main do
            puts 1
          end
        end
      end
      CR
    probe.target(9, "main").should eq([{3, 8, 12}])
    probe.hover(9, "main").should contain("macro")
    probe.refs(9, "main").should eq([3, 9])
  end

  it "indexes top-level and qualified macros in source and follows calls from their headers" do
    probe = NavigationProbe.new <<-'CR'
      module Features
        macro create(name)
          {{name}} = 1
        end
      end
      macro define_flag(name)
        {{name}} = true
      end
      Features.create(ANSWER)
      define_flag(ENABLED)
      CR
    probe.target(8, "create").should eq([{1, 8, 14}])
    probe.target(9, "define_flag").should eq([{5, 6, 17}])
    probe.hover(8, "create").should contain("# Features\nmacro create")
    probe.hover(9, "define_flag").should contain("macro define_flag")
    probe.refs(1, "create").should eq([1, 8])
    probe.refs(5, "define_flag").should eq([5, 9])
  end

  it "unmasks nested interpolation expressions but leaves raw heredocs literal" do
    probe = NavigationProbe.new <<-'CR'
      table_name = "users"
      sql = <<-SQL
      📚 #{ {key: "}"}.size } #{table_name}
      SQL
      raw = <<-'SQL'
      #{table_name}
      SQL
      CR
    probe.refs(0, "table_name").should eq([0, 2])
    probe.target(2, "table_name").should eq([{0, 0, 10}])
    probe.hover(2, "table_name").should contain("table_name : String")
    probe.hover(5, "table_name").should be_empty
  end

  it "preserves incomplete tuple positions and defers partial conditional summaries" do
    probe = NavigationProbe.new <<-CR
      class Value
        @data : String?
        def maybe
          res = "abc"
          res.empty? ? nil : res
        end
        def pair
          {1, unknown}
        end
        def surely
          @data.not_nil!
        end
      end
      CR
    methods = probe.query.methods_for("Value")
    methods.find!(&.name.==("maybe")).return_type.should be_nil
    methods.find!(&.name.==("pair")).return_type.should be_nil
    methods.find!(&.name.==("surely")).return_type.should eq("String")
  end

  it "infers uninitialized declarations, endless ranges and logical assignments" do
    probe = NavigationProbe.new <<-CR
      value = uninitialized Int32
      span = 1..
      def check(a : String?)
        name = (a ||= "ok")
        name
      end
      CR
    probe.hover(0, "value").should contain("value : Int32")
    probe.hover(1, "span").should contain("Range(Int32, Nil)")
    probe.hover(4, "name").should contain("name : String")
    early = Navigation::PreludeIndex.early_source_index_for_test.not_nil!
    typed = NavigationProbe.new(probe.source + "\nstruct Range(B, E)\nend", early)
    {0 => "value", 1 => "span", 4 => "name"}.each do |row, name|
      Navigation::TypeDefinition.type_definitions(typed.source, typed.uri, row, typed.col(row, name), typed.query).not_nil!.should_not be_empty
    end
  end

  it "partitions responds_to? arms" do
    probe = NavigationProbe.new <<-CR
      class HasFoo
        def foo
        end
      end
      class Other
        def bar
        end
      end
      def check(x : HasFoo | Other)
        if x.responds_to?(:foo)
          x.foo
        else
          x.bar
        end
      end
      CR
    probe.hover(10, "x").lines.should contain("x : HasFoo")
    probe.hover(12, "x").lines.should contain("x : Other")
    {10 => {"foo", "bar"}, 12 => {"bar", "foo"}}.each do |row, names|
      context = Marmennill::CompletionContext.detect(probe.source.lines[row], probe.col(row, names[0]), ".").not_nil!
      items = Navigation::Completion.complete(probe.source, row, context, probe.query).not_nil!.map(&.filter_text)
      items.should contain(names[0])
      items.should_not contain(names[1])
    end
  end

  it "specializes the result of lazy array initialization in generic methods" do
    probe = NavigationProbe.new <<-CR
      class Cache(T)
        @data : Array(T)?
        def data
          @data ||= [] of T
        end
        def read
          local = (@data ||= [] of T)
          local
        end
      end
      items = Cache(Int32).new.data
      CR
    probe.hover(3, "@data").should contain("Array(T)")
    probe.hover(6, "local").lines.should contain("local : Array(T)")
    probe.hover(10, "items").lines.should contain("items : Array(Int32)")
  end
end

describe "reference symmetry" do
  it "connects abstract declarations, overrides, super and polymorphic calls" do
    probe = NavigationProbe.new <<-CR
      abstract class Root
        abstract def render
      end
      class Child < Root
        def render
          1
        end
      end
      class Leaf < Child
        def render
          super
        end
      end
      def print_it(value : Root)
        value.render
      end
      Leaf.new.render
      class Unrelated
        def render
        end
      end
      CR
    [1, 4, 9, 10, 14, 16].each do |row|
      probe.refs(row, row == 10 ? "super" : "render").should eq([1, 4, 9, 10, 14, 16])
    end
    probe.refs(4, "render", false).should eq([10, 14, 16])
  end

  it "follows ivars back through mixins and subclasses without reaching unrelated owners" do
    probe = NavigationProbe.new <<-CR
      class Base
        def initialize(@server : Int32)
        end
      end
      module Helpers
        def read
          @server
        end
      end
      class Child < Base
        include Helpers
        def child
          @server
        end
      end
      class Other < Base
        def sibling
          @server
        end
      end
      class Alien
        @server = 1
      end
      CR
    [1, 6, 12, 17].each do |row|
      probe.refs(row, "@server").should eq([1, 6, 12, 17])
    end
  end

  it "limits module contracts to compatible implementations and their calls" do
    probe = NavigationProbe.new <<-CR
      module Renderer
        abstract def render(value : String)
      end
      class Html
        include Renderer
        def render(value : String)
        end
        def render(value : Int32)
        end
      end
      def show(view : Renderer)
        view.render("text")
      end
      Html.new.render(42)
      CR
    [1, 5, 11].each { |row| probe.refs(row, "render").should eq([1, 5, 11]) }
    probe.refs(7, "render").should eq([7, 13])
  end

  it "resolves record and qualified type declarations and field tokens on an overlay" do
    probe = NavigationProbe.new <<-CR
      module Ns
      end
      class Ns::Child
        getter a, b : Int32
        setter color : String
      end
      record Options, count : Int32
      Ns::Child.new.b
      Ns::Child.new.color = "red"
      Options.new(1).count
      CR
    probe.target(7, "Child").should eq([{2, 10, 15}])
    probe.target(9, "Options").should eq([{6, 7, 14}])
    probe.target(9, "count").should eq([{6, 16, 21}])
    probe.refs(6, "count").should eq([6, 9])
    probe.refs(3, "b").should eq([3, 7])
    probe.refs(4, "color").should eq([4, 8])
  end

  it "uses typed block inputs for short blocks and follows forwarded arguments" do
    probe = NavigationProbe.new <<-CR
      class Emitter
        def emit(text : String)
        end
      end
      class Logger
        def self.debug(*, exception : Exception)
        end
        def self.debug(*, exception : Exception? = nil, &block : Emitter ->)
        end
      end
      Logger.debug &.emit("msg")
      CR
    probe.target(10, "emit").should eq([{1, 6, 10}])
  end

  it "chooses the Regex overload and narrows channel receives inside loops" do
    early = Navigation::PreludeIndex.early_source_index_for_test.not_nil!
    probe = NavigationProbe.new(<<-CR, early)
      def read(ch : Channel(String))
        while item = ch.receive?
          item.upcase
        end
      end
      index = "text" =~ /re/
      CR
    probe.hover(2, "item").lines.should contain("item : String")
    probe.hover(5, "=~").should contain("# String\ndef =~")
  end
end

private def navigation_position(row, column)
  LSP::Position.new(line: row, character: column)
end

private def navigation_open(workspace, path, source)
  uri = Marmennill::Utils.parse_file_uri(path)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
  uri
end

private def navigation_workspace(source, files = {} of String => String, &)
  dir = File.join(Dir.tempdir, "navigation-#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(File.join(dir, "src"))
  begin
    File.write(File.join(dir, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    files.merge({"src/main.cr" => source}).each do |file, content|
      path = File.join(dir, file)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    server.enable_progress_for_test
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
    uri = navigation_open(workspace, File.join(dir, "src/main.cr"), source)
    yield workspace, server, uri, dir
  ensure
    workspace.try(&.shutdown)
    FileUtils.rm_rf(dir)
  end
end

describe "workspace navigation" do
  it "keeps unopened spec callers scoped to spec queries and respects open buffers" do
    source = "class Service\n  def ping\n  end\nend\nService.new.ping"
    use = "require \"../src/main\"\nService.new.ping"
    navigation_workspace(source, {"spec/a.cr" => use, "spec/nested/b.cr" => use, "benchmarks/bench.cr" => use}) do |ws, server, uri, dir|
      position = navigation_position(1, 6)
      ws.references(server, uri, position).map(&.range.start.line).should eq([1, 4])
      file = File.join(dir, "spec/a.cr")
      spec_uri = Marmennill::Utils.parse_file_uri(file)
      ws.references(server, spec_uri, navigation_position(1, 12)).map { |l| File.basename(l.uri) }.sort.should eq(%w[a.cr b.cr main.cr main.cr])
      navigation_open(ws, file, "\n" + use)
      ws.references(server, uri, position).map { |l| {File.basename(l.uri), l.range.start.line} }.sort.should eq([{"a.cr", 2}, {"main.cr", 1}, {"main.cr", 4}])
    end
  end

  it "renames a simple property from the field declaration including its verified reader, writer and ivar" do
    source = <<-CR
      class Box
        property amount : Int32 = 1
        def read
          @amount
        end
      end
      box = Box.new
      box.amount = 2
      box.amount
      CR
    navigation_workspace(source) do |ws, _, uri, _|
      position = navigation_position(1, 11)
      ws.rename(uri, position).as(LSP::PrepareRenameResult).placeholder.should eq("amount")
      edits = ws.rename(uri, position, "total").as(LSP::WorkspaceEdit).changes.not_nil![uri.to_s]
      edits.map { |e| {e.range.start.line, e.new_text} }.should eq([{1, "total"}, {3, "@total"}, {7, "total"}, {8, "total"}])
    end
  end

  it "edits only authored heredoc expressions and completes after a UTF-16 prefix" do
    source = <<-'CR'
      class Table
        def label : String
          "name"
        end
      end
      table = Table.new
      sql = <<-SQL
      📚 #{table.label}
      #{render(4)}
      SQL
      raw = <<-'RAW'
      #{table.label}
      #{render(4)}
      RAW
      def render(limit : Int32)
        limit
      end
      CR
    navigation_workspace(source) do |ws, server, uri, _|
      pos = navigation_position(7, 5)
      ws.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.should contain("table : Table")
      ws.type_definitions(server, uri, pos).map(&.range.start.line).should eq([0])
      ws.references(server, uri, pos).map(&.range.start.line).should eq([5, 7])
      ws.completion(server, uri, navigation_position(7, 11), ".").not_nil!.items.any?(&.filter_text.==("label")).should be_true
      ws.completion(server, uri, navigation_position(11, 8), ".").should be_nil
      hints = ws.inlay_hints(uri, LSP::Range.new(start: navigation_position(6, 0), end: navigation_position(13, 0)))
      hints.map(&.position.line).should eq([8])
      changes = ws.rename(uri, pos, "model").as(LSP::WorkspaceEdit).changes.not_nil![uri.to_s]
      changes.map { |e| {e.range.start.line, e.range.start.character} }.should eq([{5, 0}, {7, 5}])
    end
  end

  it "projects compiled default wrappers and macro-spliced calls back to authored names" do
    source = <<-'CR'
      require "log"
      class Worker
        def issue(a : String, b : Int32 = 1)
          a * b
        end
        def jobs
          1
        end
      end
      def unused(worker : Worker)
        worker.issue("x")
        Log.debug &.emit("msg", count: 1)
      end
      Worker.new.issue("x")
      macro main(&block)
        def run
          flags = Worker.new
          {{block.body}}
        end
      end
      main do
        puts flags.jobs
        flags.jobs
      end
      run
      record Options, count : Int32
      class Settings
        property region : String = "US"
      end
      settings = Settings.new
      settings.region = "UK"
      settings.region
      Options.new(1).count
      CR
    navigation_workspace(source) do |ws, server, uri, _|
      ws.compile(server, uri, ignore_diagnostics: true).should_not be_nil
      snapshot = ws.projects.first.snapshot.not_nil!
      path = Marmennill::Utils.uri_to_path(uri)
      query = Navigation::Query.new(snapshot.index, snapshot.summary)
      targets = Navigation::Definitions.definitions(source, uri, 10, 9, query).not_nil!
      targets.map { |l| {l.range.start.line, l.range.start.character} }.should eq([{2, 6}])
      [2, 10, 13].each do |row|
        refs = ws.references(server, uri, navigation_position(row, source.lines[row].index!("issue")))
        refs.map { |l| {l.range.start.line, l.range.start.character} }.should eq([{2, 6}, {10, 9}, {13, 11}])
      end
      sites = snapshot.compiled_sites
      sites.lookup(path, 31, 9).try(&.definitions.try(&.map(&.range.start.character))).should eq([11])
      sites.lookup(path, 32, 0).try(&.definitions.try(&.map(&.range.start.character))).should eq([7])
      sites.lookup(path, 32, 15).try(&.definitions.try(&.map(&.range.start.character))).should eq([16])
      [27, 30, 31].each do |row|
        refs = ws.references(server, uri, navigation_position(row, source.lines[row].index!("region")))
        refs.map(&.range.start.line).should eq([27, 30, 31])
      end
      [21, 22].each do |row|
        col = source.lines[row].index!("jobs")
        sites.lookup(path, row, col).try(&.definitions.try(&.map(&.range.start.line))).should eq([5])
        snapshot.compiled_edges.not_nil!.targets_at(path, row, col).try(&.map(&.name)).should eq(["jobs"])
      end
      Navigation::Hover.hover(source, 11, 14, query).try(&.contents.as(LSP::MarkupContent).value).to_s.should contain("# Log::Emitter\ndef emit")
    end
  end
end

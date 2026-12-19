require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

private SUPER_SOURCE = <<-CRYSTAL
  module Routing
    class Root
      def accept(value : Float64) : Bool
        true
      end
    end

    class Parent < Root
      def initialize(@serial : Int32)
      end

      def echo
        :empty
      end

      def echo(value)
        false
      end

      def echo(value : Int32)
        value = "changed"
        value
      end

      def echo(value : String)
        9_i64
      end

      def self.echo(value : Int32)
        0.5
      end

      def accept(value : String)
        :text
      end

      def label(*, code value : Symbol)
        value
      end

      def gather(values : Array(Int32))
        :integers
      end

      def gather(*values : Array(String))
        :many
      end

      def gather(values)
        false
      end

      def details(value : Int32)
        value.digits.reverse
      end
    end

    module First
      def stamp
        0
      end
    end

    module Second
      def stamp
        :second
      end
    end

    module Factory
      def stamp
        'F'
      end
    end

    abstract class AbstractLeaf < Parent
      abstract def label(*, code token : Symbol)
    end

    class Leaf < AbstractLeaf
      include First
      include Second
      extend Factory

      def initialize(serial : Int32)
        saved = super(serial)
      end

      def echo(value : Int32)
        forwarded = super
        empty = super()
        value = "now"
        changed = super
        {forwarded, empty, changed}
      end

      def self.echo(value : Int32)
        built = super
      end

      def accept(value : Float64)
        accepted = super
      end

      def stamp
        stamped = super
      end

      def self.stamp
        stamp_class = super
      end

      def label(*, code token : Symbol)
        labeled = super
      end

      def gather(values : Array(String))
        gathered = super
      end

      def details(value : Int32)
        details = super
      end
    end

    def Leaf.echo(value : String)
      external = super(1)
    end
  end

  Routing::Parent.new(1).echo(2)
  CRYSTAL

private def super_queries(source = SUPER_SOURCE, *, top_level = true, &)
  path = File.join(Dir.tempdir, "marmennill-super-#{Random::Secure.hex(8)}.cr")
  File.write(path, source)
  uri = Marmennill::Utils.parse_file_uri(path)
  begin
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    yield Marmennill::Lightweight::Query.new(index), uri
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(server, uri, lib_path: File.join(Dir.current, "lib"), top_level: top_level, ignore_diagnostics: true).not_nil!
    summary = Marmennill::Lightweight::Summary.from_result(result) unless top_level
    yield Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_program(result.program), summary), uri
  ensure
    File.delete(path)
  end
end

private def super_position(prefix)
  lines = SUPER_SOURCE.lines
  line = lines.index!(&.strip.starts_with?(prefix))
  {line, lines[line].index!("super") + 2}
end

describe "super dispatch" do
  it "jumps to the selected declaration in ancestor order on the correct receiver" do
    targets = {
      "saved ="     => "def initialize(@serial : Int32)",
      "forwarded =" => "def echo(value : Int32)",
      "empty ="     => "def echo",
      "changed ="   => "def echo(value : String)",
      "built ="     => "def self.echo(value : Int32)",
      "accepted ="  => "def accept(value : Float64) : Bool",
      "labeled ="   => "def label(*, code value : Symbol)",
      "gathered ="  => "def gather(values)",
      "details ="   => "def details(value : Int32)",
      "external ="  => "def self.echo(value : Int32)",
    }
    lines = SUPER_SOURCE.lines.map(&.strip)
    super_queries do |query, uri|
      locations = ->(prefix : String) {
        line, column = super_position(prefix)
        Marmennill::Lightweight::Definitions.definitions(SUPER_SOURCE, uri, line, column, query).not_nil!.map { |loc| {loc.uri, loc.range.start.line} }
      }
      targets.each do |prefix, declaration|
        locations.call(prefix).should eq([{uri.to_s, lines.index!(declaration)}])
      end
      locations.call("stamped =").should eq([{uri.to_s, lines.index!("module Second") + 1}])
      locations.call("stamp_class =").should eq([{uri.to_s, lines.index!("module Factory") + 1}])
    end
  end

  it "types the selected call including forwarded locals, a shorthand assignment and an explicit empty call" do
    types = {
      "saved ="       => "Int32",
      "forwarded ="   => "String",
      "empty ="       => "Symbol",
      "changed ="     => "Int64",
      "built ="       => "Float64",
      "accepted ="    => "Bool",
      "stamped ="     => "Symbol",
      "stamp_class =" => "Char",
      "labeled ="     => "Symbol",
      "gathered ="    => "Bool",
      "external ="    => "Float64",
    }
    super_queries do |query, _|
      types.each do |prefix, expected|
        line, column = super_position(prefix)
        hover = Marmennill::Lightweight::Hover.hover(SUPER_SOURCE, line, column, query).should_not be_nil
        hover.contents.as(LSP::MarkupContent).value.lines[2].should end_with(") : #{expected}")
      end
      line, column = super_position("details =")
      hover = Marmennill::Lightweight::Hover.hover(SUPER_SOURCE, line, column, query).should_not be_nil
      hover.contents.as(LSP::MarkupContent).value.lines[1..2].should eq(["# Routing::Parent", "def details(value : Int32)"])
      line = SUPER_SOURCE.lines.index!(&.includes?("{forwarded, empty, changed}"))
      {"forwarded" => "String", "empty" => "Symbol", "changed" => "Int64"}.each do |name, expected|
        column = SUPER_SOURCE.lines[line].index!(name)
        hover = Marmennill::Lightweight::Hover.hover(SUPER_SOURCE, line, column, query).should_not be_nil
        hover.contents.as(LSP::MarkupContent).value.lines[1].should eq("#{name} : #{expected}")
      end
      line = SUPER_SOURCE.lines.size - 1
      hover = Marmennill::Lightweight::Hover.hover(SUPER_SOURCE, line, SUPER_SOURCE.lines.last.index!("echo"), query).should_not be_nil
      hover.contents.as(LSP::MarkupContent).value.lines[1..2].should eq(["# Routing::Parent", "def echo(value : Int32) : String"])
    end
  end

  it "stops at the first initializer and keeps overload lookup within the first declaring ancestor's hierarchy" do
    source = <<-CRYSTAL
      class Grandparent
        def initialize(x : Int32)
        end
        def route(x : Int32)
        end
      end
      class Parent < Grandparent
        def initialize(x : String)
        end
      end
      module Routes
        def route(x : String)
        end
      end
      class Child < Parent
        include Routes
        def initialize(x : Int32)
          super
        end
        def route(x : Int32)
          super
        end
      end
      CRYSTAL
    uri = URI.parse("file:///tmp/invalid_super.cr")
    index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(uri)).not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    source.lines.each_with_index do |line, row|
      next unless column = line.index("super")
      Marmennill::Lightweight::Definitions.definitions(source, uri, row, column, query).should be_nil
      Marmennill::Lightweight::Hover.hover(source, row, column, query).should be_nil
    end
  end

  it "uses a compiled result at the parent declaration for the matching receiver and arguments" do
    source = SUPER_SOURCE + "\nRouting::Leaf.new(1).details(2)"
    line, column = super_position("details =")
    signatures = [] of String
    super_queries(source, top_level: false) do |query, _|
      hover = Marmennill::Lightweight::Hover.hover(source, line, column, query).should_not be_nil
      signatures << hover.contents.as(LSP::MarkupContent).value.lines[1..2].join("\n")
    end
    signature = "# Routing::Parent\ndef details(value : Int32)"
    signatures.should eq([signature, "#{signature} : Array(Int32)"])
  end

  it "reads the reassigned parameter from a parent edited at the same location" do
    path = "/tmp/reassigned_super.cr"
    saved = Marmennill::Lightweight::Index.from_source(SUPER_SOURCE, path).not_nil!
    source = SUPER_SOURCE.sub(%(value = "changed"), "value = 7_i64")
    edited = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(saved, overlay: edited)
    line, column = super_position("forwarded =")
    hover = Marmennill::Lightweight::Hover.hover(source, line, column, query).should_not be_nil
    hover.contents.as(LSP::MarkupContent).value.lines[1..2].should eq(["# Routing::Parent", "def echo(value : Int32) : Int64"])
  end
end

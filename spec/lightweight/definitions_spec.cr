require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"
require "../../src/crystalline/lightweight/definitions"

private def build_definition_query(source : String)
  index = Crystalline::Lightweight::Index.from_source(source)
  raise "expected syntax index" unless index
  Crystalline::Lightweight::Query.new(index)
end

private def build_program_definition_query(source : String)
  path = File.join(Dir.tempdir, "crystalline-lightweight-definitions-#{Random::Secure.hex(8)}.cr")
  File.write(path, source)

  begin
    Crystalline::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Crystalline::Analysis.compile(
      server,
      URI.parse("file://#{path}"),
      lib_path: File.join(Dir.current, "lib"),
      top_level: true,
      ignore_diagnostics: true,
    )
    raise "expected top-level semantic result" unless result
    Crystalline::Lightweight::Query.new(Crystalline::Lightweight::Index.from_program(result.program))
  ensure
    File.delete(path) if File.exists?(path)
  end
end

describe Crystalline::Lightweight::Definitions do
  it "resolves shadowed constants at declarations and references in source and compiled indexes" do
    source = <<-CRYSTAL
      Log = 1
      module Outer
        Log = 2
        def self.value
          {Log, ::Log, Outer::Log}
        end
      end
      puts Outer.value
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    source_index = Crystalline::Lightweight::Index.from_source(source, file_uri.decoded_path).not_nil!
    old_index = Crystalline::Lightweight::Index.from_source("Log = 0\nmodule Outer\n  Log = 0\nend", "/tmp/old.cr").not_nil!
    queries = [
      Crystalline::Lightweight::Query.new(source_index),
      Crystalline::Lightweight::Query.new(old_index, overlay: source_index),
      build_program_definition_query(source),
    ]
    queries.each do |query|
      lines = source.lines
      { {2, lines[2].index("Log").not_nil!, 2},
       {4, lines[4].index("Log").not_nil!, 2},
       {4, lines[4].index("::Log").not_nil! + 2, 0},
       {4, lines[4].index("Outer::Log").not_nil! + 7, 2} }.each do |line, column, expected|
        locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line, column, query)
        locations.should_not be_nil
        locations.not_nil!.first.range.start.line.should eq(expected)
        locations.not_nil!.first.uri.should eq(file_uri.to_s) unless query == queries.last
      end
    end
  end

  it "finds type definitions in standalone syntax-only files" do
    source = <<-CRYSTAL
      class Clazz
      end

      puts Clazz
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("puts Clazz") }
    character = lines[line_number].rindex("Clazz").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(0)
  end

  it "finds method definitions for resolved receivers" do
    source = <<-CRYSTAL
      class Clazz
        def method1(num : Int32)
          2
        end
      end

      puts Clazz.new.method1(num: 42)
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("Clazz.new.method1") }
    character = lines[line_number].rindex("method1").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds top-level method definitions" do
    source = <<-CRYSTAL
      def helper
        1
      end

      helper
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "helper" }
    character = lines[line_number].index("helper").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(0)
  end

  it "selects stdlib raise overloads before and after compiler publication while preserving shadowing" do
    source = <<-CRYSTAL
      class ClosedError < ::Channel::ClosedError
      end

      class Store
        def close
          raise ClosedError.new
          raise("already closed")
          raise IO::EOFError.new
        end

        def uncertain(error : String | ClosedError)
          raise error
        end
      end

      class RecoveringStore < Store
        def raise(error : ClosedError)
        end

        def close
          raise ClosedError.new
          self.raise ClosedError.new
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    index = Crystalline::Lightweight::Index.from_source(source, file_uri.decoded_path).not_nil!
    prelude = Crystalline::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    cold_query = Crystalline::Lightweight::Query.new(index, secondary: prelude)

    [cold_query, build_program_definition_query(source)].each do |query|
      { {5, 242}, {6, 266}, {7, 242}, {20, 17}, {21, 17} }.each do |line, expected|
        column = source.lines[line].index("raise").not_nil!
        locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line, column, query).not_nil!
        locations.map { |location| location.range.start.line + 1 }.should eq([expected])
        locations.first.uri.ends_with?("/raise.cr").should eq(expected > 200)
      end

      column = source.lines[11].index("raise").not_nil!
      locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, 11, column, query).not_nil!
      locations.map { |location| location.range.start.line + 1 }.sort.should eq([242, 266])
    end
  end

  it "finds method definitions through richer helper chains" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        lookup = {"primary" => Greeter.new}
        lookup.dig.shout

        items = [Greeter.new]
        items.find!.shout
        items.compact_map
        candidate.try &.shout
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_program_definition_query(source)
    lines = source.lines(chomp: false)

    dig_line_number = lines.index! { |line| line.strip == "lookup.dig.shout" }
    dig_character = lines[dig_line_number].rindex("shout").not_nil! + 2
    dig_locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, dig_line_number, dig_character, query)
    dig_locations.should_not be_nil
    dig_locations.not_nil!.first.range.start.line.should eq(1)

    find_bang_line_number = lines.index! { |line| line.strip == "items.find!.shout" }
    find_bang_character = lines[find_bang_line_number].rindex("shout").not_nil! + 2
    find_bang_locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, find_bang_line_number, find_bang_character, query)
    find_bang_locations.should_not be_nil
    find_bang_locations.not_nil!.first.range.start.line.should eq(1)

    inherited_line_number = lines.index! { |line| line.strip == "items.compact_map" }
    inherited_character = lines[inherited_line_number].rindex("compact_map").not_nil! + 2
    inherited_locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, inherited_line_number, inherited_character, query)
    inherited_locations.should_not be_nil

    try_line_number = lines.index! { |line| line.strip == "candidate.try &.shout" }
    try_character = lines[try_line_number].rindex("shout").not_nil! + 2
    try_locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, try_line_number, try_character, query)
    try_locations.should_not be_nil
    try_locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds namespace-relative type definitions through the indexed location" do
    source = <<-CRYSTAL
      module Outer
        class Inner
        end

        def demo
          Inner.new
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "Inner.new" }
    character = lines[line_number].rindex("Inner").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds the declaration of an instance variable" do
    source = <<-CRYSTAL
      class Greeter
        @server : String

        def initialize(@server : String)
        end

        def demo
          @server
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)

    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "@server" }
    character = lines[line_number].rindex("@server").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "jumps to the accessor macro for a bare getter self-call" do
    source = <<-CRYSTAL
      class Clazz
        getter! workspace : Clazz

        def demo
          workspace
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "workspace" }
    character = lines[line_number].index("workspace").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "jumps to the first assignment for an undeclared ivar" do
    source = <<-CRYSTAL
      class Clazz
        def initialize
          @service = Service.new
        end

        def demo
          @service
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "@service" }
    character = lines[line_number].index("@service").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(2)
  end

  it "finds the shorthand ivar argument of initialize" do
    source = <<-CRYSTAL
      class Greeter
        def initialize(@server : String)
        end
      end
    CRYSTAL

    file_uri = URI.parse("file:///tmp/standalone.cr")
    query = build_definition_query(source)

    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("initialize") }
    character = lines[line_number].index("@server").not_nil! + 2

    locations = Crystalline::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end
end

require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/query"
require "../../src/marmennill/lightweight/inference"
require "../../src/marmennill/lightweight/hover"
require "../../src/marmennill/lightweight/definitions"

private def build_lightweight_index(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-inference-#{Random::Secure.hex(8)}.cr")
  File.write(path, source)

  begin
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(
      server,
      Marmennill::Utils.parse_file_uri(path),
      lib_path: File.join(Dir.current, "lib"),
      top_level: true,
      ignore_diagnostics: true,
    )
    raise "expected top-level semantic result" unless result
    Marmennill::Lightweight::Index.from_program(result.program)
  ensure
    File.delete(path) if File.exists?(path)
  end
end

private def prelude_index : Marmennill::Lightweight::Index
  Marmennill::Lightweight::PreludeIndex.ensure_loaded
  until (index = Marmennill::Lightweight::PreludeIndex.get)
    sleep 50.milliseconds
  end
  index
end

private def expect_seeded_receiver(source : String, receiver : String, method : String, types : Array(String))
  uri = URI.parse("file:///tmp/seeded_receiver.cr")
  index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(uri)).not_nil!
  query = Marmennill::Lightweight::Query.new(index)
  lines = source.lines
  line = lines.index!(&.includes?("#{receiver}.#{method}"))
  column = lines[line].index!(receiver)
  inference = Marmennill::Lightweight::Inference.for(source, line + 1, column + 1, query).not_nil!
  inference.types_for(receiver).should eq(types)
  inference.exact_types_for(receiver).should eq(types.to_set)

  hover = Marmennill::Lightweight::Hover.hover(source, line, column, query).not_nil!
  hover.contents.as(LSP::MarkupContent).value.lines.should contain("#{receiver} : #{types.join(" | ")}")
  locations = Marmennill::Lightweight::Definitions.definitions(source, uri, line, lines[line].index!(method), query).not_nil!
  expected = types.map do |owner|
    start = lines.index! { |l| l.strip == "class #{owner}" }
    lines.index!(start) { |l| l.strip == "def #{method}" }
  end
  locations.map(&.range.start.line).sort.should eq(expected.sort)
end

describe Marmennill::Lightweight::Inference do
  it "infers argument restrictions and simple literal assignments before the cursor" do
    index = build_lightweight_index <<-CRYSTAL
      class Foo
      end

      def top_level(value : Bool) : Int32
        value ? 1 : 0
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo(x : Int32)
        message = "hello"
        enabled = true
        amount = 1
        thing = Foo.new
        total = top_level(enabled)
        amount
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      7,
      14,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("x").should eq(["Int32"])
    inference.types_for("message").should eq(["String"])
    inference.types_for("enabled").should eq(["Bool"])
    inference.types_for("amount").should eq(["Int32"])
    inference.types_for("thing").should eq(["Foo"])
    inference.types_for("total").should eq(["Int32"])
  end

  it "infers self and instance variables from the enclosing type" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      class Wrapper
        def hello : String
          "hi"
        end
      end
    CRYSTAL

    source = <<-CRYSTAL
      class Wrapper
        def initialize
          @greeter = Greeter.new
        end

        def demo
          current = self
          @greeter.shout
          current.hello
        end

        def hello : String
          "hi"
        end
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      8,
      12,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.self_types.should eq({["Wrapper"], false})
    inference.types_for("current").should eq(["Wrapper"])
    inference.types_for_instance_var("@greeter").should eq(["Greeter"])
  end

  it "merges conditional branch assignments into union-like local types" do
    index = build_lightweight_index <<-CRYSTAL
      class Foo
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo(flag : Bool)
        value = 1

        if flag
          item = Foo.new
          value = "hello"
        else
          item = 1
        end

        item
        value
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      11,
      8,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("item").sort.should eq(["Foo", "Int32"])
    inference.types_for("value").sort.should eq(["Int32", "String"])
  end

  it "expands union restrictions and explicit return types into individual names" do
    index = build_lightweight_index <<-CRYSTAL
      class Foo
      end

      class Bar
      end

      def maybe_item : Foo | Bar | Nil
        Foo.new
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo(value : Foo | Bar | Nil)
        result = maybe_item
        result
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      3,
      8,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("value").sort.should eq(["Bar", "Foo", "Nil"])
    inference.types_for("result").sort.should eq(["Bar", "Foo", "Nil"])
  end

  it "narrows types inside is_a? and truthy conditional branches" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    isa_source = <<-CRYSTAL
      def demo(candidate : Greeter | Nil | Int32)
        if candidate.is_a?(Greeter)
          narrowed = candidate
          narrowed
        end
      end
    CRYSTAL

    narrowed_inference = Marmennill::Lightweight::Inference.for(
      isa_source,
      4,
      10,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    narrowed_inference.should_not be_nil
    narrowed_inference = narrowed_inference.not_nil!
    narrowed_inference.types_for("candidate").should eq(["Greeter"])
    narrowed_inference.types_for("narrowed").should eq(["Greeter"])

    truthy_source = <<-CRYSTAL
      def demo(candidate : Greeter | Nil)
        if candidate
          truthy_candidate = candidate
          truthy_candidate
        end
      end
    CRYSTAL

    truthy_inference = Marmennill::Lightweight::Inference.for(
      truthy_source,
      4,
      12,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    truthy_inference.should_not be_nil
    truthy_inference = truthy_inference.not_nil!
    truthy_inference.types_for("candidate").should eq(["Greeter"])
    truthy_inference.types_for("truthy_candidate").should eq(["Greeter"])
  end

  it "merges conditional state from reassigned locals" do
    source = <<-CRYSTAL
      def demo(flag : Bool?, runtime : Bool)
        flag = "updated"
        if runtime
          flag = "changed"
        end
        flag
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      6,
      10,
      Marmennill::Lightweight::Query.new(build_lightweight_index(""), secondary: prelude_index),
    )

    inference.should_not be_nil
    inference.not_nil!.types_for("flag").should eq(["String"])
  end

  it "narrows case subjects and removes only fully matched types from else" do
    index = build_lightweight_index <<-CRYSTAL
      abstract class Greeting
      end

      class Greeter < Greeting
      end

      class Wrapper
      end
    CRYSTAL
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)

    {
      "Greeter | Wrapper" => ["Wrapper"],
      "Greeting"          => ["Greeting"],
      "Greeter"           => [] of String,
    }.each do |restriction, remaining|
      source = <<-CRYSTAL
        def demo(candidate : #{restriction})
          case candidate
          when Greeter
            narrowed = candidate
            narrowed
          else
            other = candidate
            other
          end
        end
        CRYSTAL

      branch = Marmennill::Lightweight::Inference.for(source, 5, 5, query).not_nil!
      branch.types_for("candidate").should eq(["Greeter"])
      branch.types_for("narrowed").should eq(["Greeter"])

      fallback = Marmennill::Lightweight::Inference.for(source, 8, 5, query).not_nil!
      fallback.types_for("other").should eq(remaining)
      fallback.types_for("narrowed").should be_empty
    end
  end

  it "resolves inherited methods from bare-named parents" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)
    names = query.methods_for("Crystal::Def").map(&.name)
    # `location`/`doc` live on Crystal::ASTNode, which the prelude
    # records as a bare-named parent of Crystal::Def.
    names.should contain("location")
    names.should contain("doc")
  end

  it "infers fallback types from logical or expressions" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo(candidate : Greeter | Nil)
        resolved = candidate || Greeter.new
        resolved
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      3,
      12,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("resolved").should eq(["Greeter"])
  end

  it "preserves tuple literal element shapes for generic specialization" do
    index = build_lightweight_index <<-CRYSTAL
      def noop
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo
        pair = {1, "x"}
        pair
      end
    CRYSTAL

    inference = Marmennill::Lightweight::Inference.for(
      source,
      3,
      6,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("pair").should eq(["Tuple(Int32, String)"])
  end

  it "infers block args and container return types for richer collection helpers" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        def word : String | Nil
          "hi"
        end
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo
        lookup = {"primary" => Greeter.new}
        lookup.each do |key, value|
          key
          value
        end

        numbers = [1, 2]
        numbers.reduce do |memo, item|
          memo
          item
        end

        collected = lookup.values.each_with_object([] of String) do |item, memo|
          item.word.not_nil!
          memo.first?
        end

        mapped = lookup.values.map { |item| item.word.not_nil! }
        flat_mapped = lookup.values.flat_map { |item| [item.word.not_nil!] }
        compacted = lookup.values.compact_map { |item| item.word }
        indexed = lookup.values.index_by { |item| item.word.not_nil! }
        grouped = lookup.values.group_by { |item| item.word.not_nil! }
        found_value = lookup.values.find_value { |item| item.word }
        resolved = lookup.values.first?.try { |item| item.word.not_nil! }

        found = lookup.dig
        current = numbers.find!
        found
        current
      end
    CRYSTAL

    lines = source.lines(chomp: false)

    key_line_number = lines.index! { |line| line.strip == "key" } + 1
    key_column_number = lines[key_line_number - 1].index("key").not_nil! + 2
    hash_inference = Marmennill::Lightweight::Inference.for(
      source,
      key_line_number,
      key_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    hash_inference.should_not be_nil
    hash_inference = hash_inference.not_nil!
    hash_inference.types_for("key").should eq(["String"])
    hash_inference.types_for("value").should eq(["Greeter"])

    memo_line_number = lines.index! { |line| line.strip == "memo" } + 1
    memo_column_number = lines[memo_line_number - 1].index("memo").not_nil! + 2
    reduce_inference = Marmennill::Lightweight::Inference.for(
      source,
      memo_line_number,
      memo_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    reduce_inference.should_not be_nil
    reduce_inference = reduce_inference.not_nil!
    reduce_inference.types_for("memo").should eq(["Int32"])
    reduce_inference.types_for("item").should eq(["Int32"])

    each_with_object_line_number = lines.index! { |line| line.includes?("memo.first?") } + 1
    each_with_object_column_number = lines[each_with_object_line_number - 1].index("memo").not_nil! + 2
    each_with_object_inference = Marmennill::Lightweight::Inference.for(
      source,
      each_with_object_line_number,
      each_with_object_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    each_with_object_inference.should_not be_nil
    each_with_object_inference = each_with_object_inference.not_nil!
    each_with_object_inference.types_for("item").should eq(["Greeter"])
    each_with_object_inference.types_for("memo").should eq(["Array(String)"])

    found_line_number = lines.index! { |line| line.strip == "found" } + 1
    found_column_number = lines[found_line_number - 1].index("found").not_nil! + 2
    return_inference = Marmennill::Lightweight::Inference.for(
      source,
      found_line_number,
      found_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    return_inference.should_not be_nil
    return_inference = return_inference.not_nil!
    return_inference.types_for("collected").should eq(["Array(String)"])
    return_inference.types_for("mapped").should eq(["Array(String)"])
    return_inference.types_for("flat_mapped").should eq(["Array(String)"])
    return_inference.types_for("compacted").should eq(["Array(String)"])
    return_inference.types_for("indexed").should eq(["Hash(String, Greeter)"])
    return_inference.types_for("grouped").should eq(["Hash(String, Array(Greeter))"])
    return_inference.types_for("found_value").sort.should eq(["Nil", "String"])
    return_inference.types_for("resolved").sort.should eq(["Nil", "String"])
    return_inference.types_for("found").should eq(["Greeter", "Nil"])
    return_inference.types_for("current").should eq(["Int32"])
  end

  it "infers the reduce accumulator from the memo argument" do
    index = build_lightweight_index <<-CRYSTAL
      class Foo
      end
    CRYSTAL

    source = <<-CRYSTAL
      def demo(items : Array(String))
        items.reduce([] of Int32) do |acc, item|
          acc
        end
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    acc_line_number = lines.index! { |line| line.strip == "acc" } + 1
    acc_column_number = lines[acc_line_number - 1].index("acc").not_nil! + 2
    inference = Marmennill::Lightweight::Inference.for(
      source,
      acc_line_number,
      acc_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("acc").should eq(["Array(Int32)"])
    inference.types_for("item").should eq(["String"])
  end

  it "infers top-level locals before the cursor" do
    index = build_lightweight_index <<-CRYSTAL
      class Foo
      end
    CRYSTAL

    source = <<-CRYSTAL
      foo = Foo.new
      message = "hello"
      count = 42
      foo
    CRYSTAL

    lines = source.lines(chomp: false)
    cursor_line_number = lines.index! { |line| line.strip == "foo" } + 1
    cursor_column_number = lines[cursor_line_number - 1].index("foo").not_nil! + 2
    inference = Marmennill::Lightweight::Inference.for(
      source,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("foo").should eq(["Foo"])
    inference.types_for("message").should eq(["String"])
    inference.types_for("count").should eq(["Int32"])
  end

  it "infers inside private defs and resolves bare self-calls" do
    index = build_lightweight_index <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        private def message : String
          shout
        end
      end
    CRYSTAL

    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        private def message : String
          m = shout
          m
        end
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    cursor_line_number = lines.index! { |line| line.strip == "m" } + 1
    cursor_column_number = lines[cursor_line_number - 1].index("m").not_nil! + 2
    inference = Marmennill::Lightweight::Inference.for(
      source,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.current_def.not_nil!.name.should eq("message")
    inference.self_types[0].should eq(["Greeter"])
    # The bare self-call `shout` resolves through the enclosing type.
    inference.types_for("m").should eq(["String"])
  end

  it "infers assignments inside while loops and their conditions" do
    source = <<-CRYSTAL
      def demo
        while (line = "x")
          message = line
          message
        end
        message
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    cursor_line_number = lines.rindex { |line| line.strip == "message" }.not_nil! + 1
    cursor_column_number = lines[cursor_line_number - 1].index("message").not_nil! + 2
    inference = Marmennill::Lightweight::Inference.for(
      source,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.new),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("line").should eq(["String"])
    inference.types_for("message").should eq(["String"])
  end

  it "infers assignments inside case and select when bodies" do
    source = <<-CRYSTAL
      def demo
        case 1
        when 1
          message = "one"
        when 2
          message = "two"
        end

        select
        when x = foo()
          selected = "x"
        else
          selected = "y"
        end
        message
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    cursor_line_number = lines.rindex { |line| line.strip == "message" }.not_nil! + 1
    cursor_column_number = lines[cursor_line_number - 1].index("message").not_nil! + 2
    inference = Marmennill::Lightweight::Inference.for(
      source,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.new),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("message").should eq(["String"])
    inference.types_for("selected").should eq(["String"])
  end

  it "infers untyped args from call sites and same-name locals" do
    source = <<-CRYSTAL
      def compile(server : LSP::Server, file_uri)
        project = Project.best_fit_for_file
      end

      def recalculate_dependencies(server, project)
        server.
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    lines = fixed.lines(chomp: false)
    cursor_line_number = lines.index! { |line| line.includes?("server.") } + 1
    cursor_column_number = lines[cursor_line_number - 1].index("server").not_nil! + 2
    index = build_lightweight_index(<<-CRYSTAL)
      class Project
        def self.best_fit_for_file : Project?
          nil
        end
      end
    CRYSTAL
    inference = Marmennill::Lightweight::Inference.for(
      fixed,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("server").should eq(["LSP::Server"])
    inference.types_for("project").should contain("Project")
  end

  it "infers locals assigned inside a return unless guard" do
    source = <<-CRYSTAL
      def compile(server)
        project = Project.new
        recalculate_dependencies(project)
      end

      def recalculate_dependencies(project)
        return unless (target = project.entry_point?)
        target.
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    lines = fixed.lines(chomp: false)
    cursor_line_number = lines.index! { |line| line.includes?("target.") } + 1
    cursor_column_number = lines[cursor_line_number - 1].index("target").not_nil! + 2
    index = build_lightweight_index(<<-CRYSTAL)
      class Project
        def entry_point? : String
          "x"
        end
      end
    CRYSTAL
    inference = Marmennill::Lightweight::Inference.for(
      fixed,
      cursor_line_number,
      cursor_column_number,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference = inference.not_nil!
    inference.types_for("target").should eq(["String"])
  end

  it "walks ||= begin ... end blocks so the ivar keeps the block's type" do
    source = <<-CRYSTAL
      class Cache
        def get(key : String) : String
          @values ||= begin
            {} of String => String
          end
          @values[key]
        end
      end
    CRYSTAL

    index = build_lightweight_index(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("@values[key]") }
    cursor = lines[line_number].index("@values").not_nil! + "@values".size

    inference = Marmennill::Lightweight::Inference.for(
      source,
      line_number + 1,
      cursor + 1,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    # The index records no ivars; the ||= block's hash literal types it.
    inference.not_nil!.types_for_instance_var("@values").should eq(["Hash(String, String)"])
  end

  it "keeps array element types when a factory call reassigns a getter in an overlay" do
    source = <<-CRYSTAL
      class Item
        def self.load : Array(Item)
          [new]
        end

        def label : String
          "item"
        end
      end

      class Store
        getter items = [] of Item

        def initialize(load : Bool)
          @items = Item.load if load
        end

        def display
          @items.each do |item|
            item.label
          end
        end
      end
    CRYSTAL
    uri = URI.parse("file:///tmp/store.cr")
    path = Marmennill::Utils.uri_to_path(uri)
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    source = source.sub("item.label", "text = item.label\n      text.size\n      item.label")
    overlay = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, overlay: overlay, secondary: prelude_index)
    lines = source.lines
    row = lines.index!(&.includes?("text.size"))
    hover = Marmennill::Lightweight::Hover.hover(source, row, lines[row].index!("text"), query).not_nil!
    hover.contents.as(LSP::MarkupContent).value.lines.should contain("text : String")
    row = lines.rindex!(&.includes?("item.label"))
    targets = Marmennill::Lightweight::Definitions.definitions(source, uri, row, lines[row].index!("label"), query).not_nil!
    targets.map(&.range.start.line).should eq([lines.index!(&.includes?("def label"))])
  end

  it "terminates cleanly when a same-file method recurses inside a block" do
    source = <<-CRYSTAL
      class Worker
        def fetch(items : Array(String))
          items.each do |item|
            next if item.empty?
            fetch([item])
          end
        end

        def run(items : Array(String))
          out = fetch(items)
          items.each do |item|
            probe_target = item
          end
        end
      end
    CRYSTAL

    index = build_lightweight_index(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("probe_target = item") }
    cursor = lines[line_number].index("item").not_nil! + "item".size

    inference = Marmennill::Lightweight::Inference.for(
      source,
      line_number + 1,
      cursor + 1,
      Marmennill::Lightweight::Query.new(index, secondary: prelude_index),
    )

    inference.should_not be_nil
    inference.not_nil!.types_for("item").should eq(["String"])
  end

  it "keeps identical named-argument calls across a same-line reassignment" do
    source = <<-CRYSTAL
      class Amber
        def chime
          1
        end
      end

      class Cobalt
        def chime
          2
        end
      end

      def relay(payload)
        payload.chime
      end

      def trigger
        item = Amber.new; relay(payload: item); item = Cobalt.new; relay(payload: item)
      end
    CRYSTAL

    expect_seeded_receiver(source, "payload", "chime", ["Amber", "Cobalt"])
  end

  it "preserves deferred calls inside when branches alongside later reassignments" do
    source = <<-CRYSTAL
      class Maple
        def measure
          1
        end
      end

      class Rowan
        def measure
          2
        end
      end

      def inspect_tree(payload)
        payload.measure
      end

      def trigger
        item = Maple.new
        case
        when true
          inspect_tree(payload: item)
        end
        item = Rowan.new
        inspect_tree(payload: item)
      end
    CRYSTAL

    expect_seeded_receiver(source, "payload", "measure", ["Maple", "Rowan"])
  end

  it "preserves calls across sibling branches without leaking branch-local assignments" do
    source = <<-CRYSTAL
      class Cedar
      end

      class Maple
      end

      class Birch
      end

      def classify(first, second)
        first
      end

      def dispatch(flag : Int32)
        case flag
        when 1
          local = Cedar.new
          other = Maple.new
          classify(local, other)
        when 2
          local = Birch.new
          classify(local, other)
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/sibling_branches.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = source.lines(chomp: false)
    cursor_line = lines.index! { |line| line.strip == "first" }

    inference = Marmennill::Lightweight::Inference.for(source, cursor_line + 1, lines[cursor_line].index("first").not_nil! + 1, query).not_nil!
    inference.types_for("first").should eq(["Cedar", "Birch"])
    inference.exact_types_for("first").should eq(Set{"Cedar", "Birch"})
    inference.types_for("second").should eq(["Maple"])
  end

  it "seeds multiple deferred arguments and nested calls from their call-site state" do
    source = <<-CRYSTAL
      class Initial
      end

      class Current
      end

      class Companion
      end

      class Recovered < Exception
      end

      def combine(first, second)
        first
      end

      def run
        first = Initial.new
        second = Companion.new
        first = Current.new
        saved = combine(first, second)
        begin
          saved
        rescue ex : Recovered
          combine(ex, second)
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/nested_deferred_calls.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = source.lines(chomp: false)
    cursor_line = lines.index! { |line| line.strip == "first" }

    inference = Marmennill::Lightweight::Inference.for(source, cursor_line + 1, lines[cursor_line].index("first").not_nil! + 1, query).not_nil!
    inference.types_for("first").should eq(["Current", "Recovered"])
    inference.types_for("second").should eq(["Companion"])
    inference.exact_types_for("first").should eq(Set{"Current"})
  end

  it "uses only the top-level publish call for hover and definition" do
    source = <<-CRYSTAL
      class Canvas
        def render
          1
        end
      end

      class Console
        def render
          2
        end
      end

      module Preview
        def self.publish(item)
          item
        end
      end

      def publish(item)
        item.render
      end

      canvas = Canvas.new
      console = Console.new
      publish(canvas)
      case
      when true
        Preview.publish(console)
      end
    CRYSTAL

    expect_seeded_receiver(source, "item", "render", ["Canvas"])
  end

  it "keeps instance, class, and top-level calls in the receiving method's scope" do
    source = <<-CRYSTAL
      class Target
        def deliver(instance_item)
          instance_item
        end

        def self.deliver(class_item)
          class_item
        end

        deliver('a')
        def self.from_class
          self.deliver(:class_call)
        end
      end

      class Child < Target
        def from_child
          deliver(1)
        end
      end

      class Other
        def self.from_other
          deliver("other")
          ::deliver(1_i64)
        end
      end

      def Other.deliver(other_item)
        other_item
      end

      module Mail
        def deliver(included_item)
          included_item
        end

        def self.run
          deliver(3_u16)
        end
      end

      class Outbox
        extend Mail
      end

      Outbox.deliver(4_u32)

      def deliver(top_item)
        top_item
      end

      class Unused
        def deliver(unused_item)
          unused_item
        end
      end

      def run(receiver : Target, unused_item : String)
        receiver.deliver(true)
        Target.deliver(2.0)
        klass = Target
        klass.deliver(1_u8)
        Other.deliver(nil)
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/deliver.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = source.lines
    {
      "instance_item" => ["Bool", "Int32"],
      "class_item"    => ["Char", "Float64", "Symbol", "UInt8"],
      "top_item"      => ["Int64", "UInt16"],
      "included_item" => ["UInt32"],
      "unused_item"   => [] of String,
      "other_item"    => ["Nil", "String"],
    }.each do |name, expected|
      line = lines.index! { |l| l.strip == name }
      inference = Marmennill::Lightweight::Inference.for(source, line + 1, lines[line].index!(name) + 1, query).not_nil!
      inference.types_for(name).sort.should eq(expected)
    end
  end

  it "includes the second named call inside a tuple in an if branch" do
    source = <<-CRYSTAL
      class Meter
        def readout
          1
        end
      end

      class Sensor
        def readout
          2
        end
      end

      def show(sample)
        sample.readout
      end

      def run(flag : Bool)
        meter = Meter.new
        show(sample: meter)
        if flag
          sensor = Sensor.new
          {show(sample: sensor), meter}
        end
      end
    CRYSTAL

    expect_seeded_receiver(source, "sample", "readout", ["Meter", "Sensor"])
  end

  it "resolves nested receiver names in the caller and respects module inclusion and overrides" do
    source = <<-CRYSTAL
      module East
        module Sink
          def write(item)
            item
          end
        end

        class Writer
          include Sink
        end

        class Replacement < Writer
          def write(other)
            other
          end
        end

        def self.run
          Writer.new.write(1)
          Replacement.new.write(false)
        end
      end

      module West
        class Writer
          def write(other)
            other
          end
        end

        def self.run
          Writer.new.write(:west)
          East::Writer.new.write('e')
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/nested_writers.cr").not_nil!
    line = source.lines.index! { |l| l.strip == "item" }
    inference = Marmennill::Lightweight::Inference.for(source, line + 1, source.lines[line].index!("item") + 1, Marmennill::Lightweight::Query.new(index)).not_nil!
    inference.types_for("item").sort.should eq(["Char", "Int32"])
  end
end

describe "Positional tuple inference" do
  it "keeps holes, merges like positions and rejects incompatible shapes" do
    source = <<-CRYSTAL
      class Left
      end
      class Right
      end
      class Alternate
      end
      def choose(flag : Bool)
        flag ? {Left.new, Array(Right).new} : {Left.new, Array(Alternate).new}
      end
      def through(value)
        {Left.new, value, Right.new}
      end
      def check(gap, flag : Bool)
        triple = {Left.new, gap, Right.new}
        middle = Left.new
        first, middle, last = triple
        indexed = triple[1]
        direct, hole, final = {Left.new, gap, Right.new}
        start, missing, finish = through(gap)
        expanded = Tuple.new(*triple)
        unknown = Tuple.new(*gap)
        x, batch = choose(flag)
        found = batch.find { |entry| true }
        y, z = flag ? {Left.new, Right.new} : {Left.new, Right.new, Alternate.new}
        mixed, other = flag ? {Left.new, Right.new} : Alternate.new
        a, b, c = flag ? triple : {Left.new, Left.new, Alternate.new}
        batch.each { |item| item }
      end
      CRYSTAL
    path = "/tmp/positions.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)
    line = source.lines.index!(&.includes?("batch.each"))
    inference = Marmennill::Lightweight::Inference.for(source, line + 1, source.lines[line].rindex!("item") + 1, query, filename: path).not_nil!
    inference.types_for("triple").should eq(["Tuple(Left, _, Right)"])
    inference.types_for("expanded").should eq(["Tuple(Left, _, Right)"])
    inference.types_for("unknown").should eq(["Tuple"])
    %w(first direct start x a).each { |name| inference.types_for(name).should eq(["Left"]), name }
    %w(last final finish).each { |name| inference.types_for(name).should eq(["Right"]), name }
    %w(middle indexed hole missing y z mixed other b).each { |name| inference.types_for(name).should be_empty, name }
    inference.types_for("batch").should eq(["Array(Right)", "Array(Alternate)"])
    inference.types_for("found").sort.should eq(["Alternate", "Nil", "Right"])
    %w(item c).each { |name| inference.types_for(name).should eq(["Right", "Alternate"]), name }
  end

  it "projects an empty constructor through a factory and a generic block" do
    source = <<-CRYSTAL
      class Factory
        def self.empty
          Tuple.new
        end
      end
      empty = Factory.empty
      array = empty.to_a
      both = {1, "x"}.to_a
      array.map { |elt| elt }
      CRYSTAL
    path = "/tmp/empty_tuple.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)
    inference = Marmennill::Lightweight::Inference.for(source, source.lines.size, source.lines.last.rindex!("elt") + 1, query, filename: path).not_nil!
    inference.types_for("empty").should eq(["Tuple()"])
    inference.types_for("array").should eq(["Array(NoReturn)"])
    inference.types_for("both").should eq(["Array(Int32 | String)"])
    inference.types_for("elt").should eq(["NoReturn"])
  end
end

describe "Tuple block dispatch" do
  it "requires compatible evidence for unpacking and dispatch on every receiver" do
    source = <<-CRYSTAL
      class One
      end
      class Two
      end
      class Reader(T)
        def read(& : T ->)
        end
      end
      def demo(gap, flag : Bool)
        pairs = flag ? {One.new, Two.new} : {Two.new, Two.new}
        partial = {One.new, gap, Two.new}
        broken = flag ? {One.new, Two.new} : {Two.new, One.new, Two.new}
        a, stream = flag ? {1, Reader(One).new} : {2, Two.new}
        pairs.tap { |alpha, beta| beta }
        partial.tap { |(a1, a2, a3)| a3 }
        broken.tap { |left, right| right }
        broken.tap { |(x, y)| y }
        stream.read { |item| item }
      end
      CRYSTAL
    path = "/tmp/tuple_blocks.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)
    {
      "alpha" => ["One", "Two"],
      "beta"  => ["Two"],
      "a1"    => ["One"],
      "a2"    => [] of String,
      "a3"    => ["Two"],
      "left"  => [] of String,
      "right" => [] of String,
      "x"     => [] of String,
      "y"     => [] of String,
      "item"  => [] of String,
    }.each do |name, types|
      line = source.lines.index! { |row| row.includes?("{ |") && row.includes?(name) }
      col = source.lines[line].index!(name)
      inference = Marmennill::Lightweight::Inference.for(source, line + 1, col + 1, query, filename: path).not_nil!
      inference.types_for(name).should eq(types), name
    end
  end
end

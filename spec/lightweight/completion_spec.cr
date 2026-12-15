require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/completion_context"
require "../../src/marmennill/lightweight/completion"

private def build_lightweight_query(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-completion-#{Random::Secure.hex(8)}.cr")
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
    Marmennill::Lightweight::Query.new(
      Marmennill::Lightweight::Index.from_program(result.program),
      secondary: prelude_index,
    )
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

private def build_syntax_query(source : String)
  index = Marmennill::Lightweight::Index.from_source(source)
  raise "expected syntax index" unless index
  Marmennill::Lightweight::Query.new(index)
end

describe Marmennill::Lightweight::Completion do
  it "completes instance methods from inferred local receiver types" do
    source = <<-CRYSTAL
      class Greeter
        def greet(name : String) : String
          name
        end

        def shout : String
          "!"
        end
      end

      def demo
        greeter = Greeter.new
        greeter.gr
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("greeter.gr") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    items.map(&.insert_text).compact.should contain("greet")
    items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes through a record getter whose return type is a bare name" do
    # Mirrors `result.node.ac` where `result : Crystal::Compiler::Result`
    # and `#node : ASTNode` is recorded as the bare name: the chain must
    # resolve `ASTNode` against the method owner's namespace.
    source = <<-CRYSTAL
      module Compiler
        class ASTNode
          def accept(visitor)
          end

          def at : Location?
            nil
          end
        end

        record Result, program : Program, node : ASTNode

        def demo(result : Result)
          result.node.ac
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("result.node.ac") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    items.map(&.insert_text).compact.should contain("accept")
    items.map(&.insert_text).compact.should contain("at")
  end

  it "completes bare identifiers with the current type's methods" do
    # A bare `proc` inside a def is a self-call: the enclosing type's own
    # methods and the methods of its included modules must be offered.
    source = <<-CRYSTAL
      module Mixin
        def process_result(result)
        end
      end

      class Visitor
        include Mixin

        def process_type(type)
        end

        def demo
          proc
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "proc" }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    names = items.map(&.insert_text).compact
    names.should contain("process_type")
    names.should contain("process_result")
  end

  it "completes ivar receivers whose types carry unions" do
    # `getter root_uri : URI?` seeds `@root_uri` with the raw union:
    # receiver lookups must expand it before checking type knowledge.
    source = <<-CRYSTAL
      class URI
        def path : String
          ""
        end

        def to_s : String
          ""
        end
      end

      class Holder
        getter root_uri : URI?
        getter projects = [] of Project

        def demo
          @root_uri.pa
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("@root_uri.") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    names = items.map(&.insert_text).compact
    names.should contain("path")
    names.should contain("to_s")
  end

  it "completes class receivers through the synthesized new method" do
    source = <<-CRYSTAL
      class Greeter
        def initialize(name : String)
        end

        def self.build : Greeter
          new("x")
        end
      end

      def demo
        Greeter.bui
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Greeter.bui") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    names = items.map(&.insert_text).compact
    names.should contain("new")
    names.should contain("build")
  end

  it "completes module receivers with the module's methods" do
    # A module's instance methods are callable on the module itself
    # (`extend self`): `Helpers.` must offer them.
    source = <<-CRYSTAL
      module Helpers
        extend self

        def greet(name : String) : String
          name
        end

        def shout : String
          "!"
        end
      end

      def demo
        Helpers.gr
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Helpers.gr") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    names = items.map(&.insert_text).compact
    names.should contain("greet")
    names.should contain("shout")
  end

  it "completes class methods from constant receivers" do
    source = <<-CRYSTAL
      class Greeter
        def self.build(name : String) : Greeter
          new
        end
      end

      def demo
        Greeter.bu
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Greeter.bu") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    items.map(&.insert_text).compact.should contain("build")
  end

  it "completes chained receivers using explicit return types" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      class Factory
        def build : Greeter
          Greeter.new
        end
      end

      def demo
        factory = Factory.new
        factory.build.sh
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("factory.build.sh") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes self and instance variable receivers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      class Wrapper
        def initialize
          @greeter = Greeter.new
        end

        def hello : String
          "hi"
        end

        def demo
          self.he
          @greeter.sh
        end
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    self_line_number = lines.index! { |item| item.includes?("self.he") }
    self_context = Marmennill::CompletionContext.detect(lines[self_line_number], lines[self_line_number].chomp.size, nil)
    self_context.should_not be_nil

    self_items = Marmennill::Lightweight::Completion.complete(
      source,
      self_line_number,
      self_context.not_nil!,
      query,
    )

    self_items.should_not be_nil
    self_items.not_nil!.map(&.insert_text).compact.should contain("hello")

    ivar_line_number = lines.index! { |item| item.includes?("@greeter.sh") }
    ivar_context = Marmennill::CompletionContext.detect(lines[ivar_line_number], lines[ivar_line_number].chomp.size, nil)
    ivar_context.should_not be_nil

    ivar_items = Marmennill::Lightweight::Completion.complete(
      source,
      ivar_line_number,
      ivar_context.not_nil!,
      query,
    )

    ivar_items.should_not be_nil
    ivar_items.not_nil!.map(&.insert_text).compact.should contain("shout")
  end

  it "completes locals, top-level methods, self, instance variables, and types without dot triggers" do
    source = <<-CRYSTAL
      class Greeter
      end

      def top_level_name : String
        "name"
      end

      class Wrapper
        def initialize
          @greeter = Greeter.new
        end

        def demo(local_name : String)
          local_copy = local_name
          loc
          top_lev
          sel
          @gre
          Gre
        end
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    local_line_number = lines.index! { |item| item.strip == "loc" }
    local_context = Marmennill::CompletionContext.detect(lines[local_line_number], lines[local_line_number].index("loc").not_nil! + 3, nil)
    local_items = Marmennill::Lightweight::Completion.complete(source, local_line_number, local_context.not_nil!, query).not_nil!
    local_items.map(&.insert_text).compact.should contain("local_copy")

    method_line_number = lines.index! { |item| item.strip == "top_lev" }
    method_context = Marmennill::CompletionContext.detect(lines[method_line_number], lines[method_line_number].index("top_lev").not_nil! + 7, nil)
    method_items = Marmennill::Lightweight::Completion.complete(source, method_line_number, method_context.not_nil!, query).not_nil!
    method_items.map(&.insert_text).compact.should contain("top_level_name")

    self_line_number = lines.index! { |item| item.strip == "sel" }
    self_context = Marmennill::CompletionContext.detect(lines[self_line_number], lines[self_line_number].index("sel").not_nil! + 3, nil)
    self_items = Marmennill::Lightweight::Completion.complete(source, self_line_number, self_context.not_nil!, query).not_nil!
    self_items.map(&.insert_text).compact.should contain("self")

    ivar_line_number = lines.index! { |item| item.strip == "@gre" }
    ivar_context = Marmennill::CompletionContext.detect(lines[ivar_line_number], lines[ivar_line_number].index("@gre").not_nil! + 4, nil)
    ivar_items = Marmennill::Lightweight::Completion.complete(source, ivar_line_number, ivar_context.not_nil!, query).not_nil!
    ivar_items.map(&.insert_text).compact.should contain("@greeter")

    type_line_number = lines.index! { |item| item.strip == "Gre" }
    type_context = Marmennill::CompletionContext.detect(lines[type_line_number], lines[type_line_number].index("Gre").not_nil! + 3, nil)
    type_items = Marmennill::Lightweight::Completion.complete(source, type_line_number, type_context.not_nil!, query).not_nil!
    type_items.map(&.insert_text).compact.should contain("Greeter")
  end

  it "completes narrowed receivers inside conditional branches" do
    isa_source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil | Int32)
        if candidate.is_a?(Greeter)
          candidate.sh
        end
      end
    CRYSTAL

    query = build_lightweight_query(isa_source)
    isa_lines = isa_source.lines(chomp: false)
    isa_line_number = isa_lines.index! { |item| item.includes?("candidate.sh") }
    isa_context = Marmennill::CompletionContext.detect(isa_lines[isa_line_number], isa_lines[isa_line_number].chomp.size, nil)
    isa_items = Marmennill::Lightweight::Completion.complete(isa_source, isa_line_number, isa_context.not_nil!, query).not_nil!
    isa_items.map(&.insert_text).compact.should contain("shout")

    truthy_source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        if candidate
          candidate.sh
        end
      end
    CRYSTAL

    truthy_query = build_lightweight_query(truthy_source)
    truthy_lines = truthy_source.lines(chomp: false)
    truthy_line_number = truthy_lines.index! { |item| item.includes?("candidate.sh") }
    truthy_context = Marmennill::CompletionContext.detect(truthy_lines[truthy_line_number], truthy_lines[truthy_line_number].chomp.size, nil)
    truthy_items = Marmennill::Lightweight::Completion.complete(truthy_source, truthy_line_number, truthy_context.not_nil!, truthy_query).not_nil!
    truthy_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes receivers inferred from logical or fallbacks" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        resolved = candidate || Greeter.new
        resolved.sh
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("resolved.sh") }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    items = Marmennill::Lightweight::Completion.complete(source, line_number, context.not_nil!, query).not_nil!
    items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes common helper and container receivers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        items = [Greeter.new]
        items.first.sh
        candidate.not_nil!.sh
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    first_line_number = lines.index! { |item| item.includes?("items.first.sh") }
    first_context = Marmennill::CompletionContext.detect(lines[first_line_number], lines[first_line_number].chomp.size, nil)
    first_items = Marmennill::Lightweight::Completion.complete(source, first_line_number, first_context.not_nil!, query).not_nil!
    first_items.map(&.insert_text).compact.should contain("shout")

    not_nil_line_number = lines.index! { |item| item.includes?("candidate.not_nil!.sh") }
    not_nil_context = Marmennill::CompletionContext.detect(lines[not_nil_line_number], lines[not_nil_line_number].chomp.size, nil)
    not_nil_items = Marmennill::Lightweight::Completion.complete(source, not_nil_line_number, not_nil_context.not_nil!, query).not_nil!
    not_nil_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes methods in standalone syntax-only files" do
    source = <<-CRYSTAL
      class Clazz
        def method1(num : Int32)
          2
        end
      end

      puts Clazz.new.method
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Clazz.new.method") }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    items = Marmennill::Lightweight::Completion.complete(source, line_number, context.not_nil!, query).not_nil!
    items.map(&.insert_text).compact.should contain("method1")
  end

  it "completes block arguments for iterator helpers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        items = [Greeter.new]
        items.each_with_index do |item, index|
          item.sh
          index.to_
        end

        Greeter.new.tap do |value|
          value.sh
        end
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    item_line_number = lines.index! { |item| item.includes?("item.sh") }
    item_context = Marmennill::CompletionContext.detect(lines[item_line_number], lines[item_line_number].chomp.size, nil)
    item_items = Marmennill::Lightweight::Completion.complete(source, item_line_number, item_context.not_nil!, query).not_nil!
    item_items.map(&.insert_text).compact.should contain("shout")

    index_line_number = lines.index! { |item| item.includes?("index.to_") }
    index_context = Marmennill::CompletionContext.detect(lines[index_line_number], lines[index_line_number].chomp.size, nil)
    index_items = Marmennill::Lightweight::Completion.complete(source, index_line_number, index_context.not_nil!, query).not_nil!
    index_items.map(&.insert_text).compact.should contain("to_i")

    value_line_number = lines.index! { |item| item.includes?("value.sh") }
    value_context = Marmennill::CompletionContext.detect(lines[value_line_number], lines[value_line_number].chomp.size, nil)
    value_items = Marmennill::Lightweight::Completion.complete(source, value_line_number, value_context.not_nil!, query).not_nil!
    value_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes tuple and named tuple derived receivers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        pair = {Greeter.new, 1}
        pair.first.sh

        named = {greeter: Greeter.new}
        named.greeter.sh
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    tuple_line_number = lines.index! { |item| item.includes?("pair.first.sh") }
    tuple_context = Marmennill::CompletionContext.detect(lines[tuple_line_number], lines[tuple_line_number].chomp.size, nil)
    tuple_items = Marmennill::Lightweight::Completion.complete(source, tuple_line_number, tuple_context.not_nil!, query).not_nil!
    tuple_items.map(&.insert_text).compact.should contain("shout")

    named_line_number = lines.index! { |item| item.includes?("named.greeter.sh") }
    named_context = Marmennill::CompletionContext.detect(lines[named_line_number], lines[named_line_number].chomp.size, nil)
    named_items = Marmennill::Lightweight::Completion.complete(source, named_line_number, named_context.not_nil!, query).not_nil!
    named_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes helper methods that preserve or refine collection receiver shapes" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(items : Array(Greeter), candidate : Greeter | Nil)
        items.select.first?.not_nil!.sh
        items.find.not_nil!.sh
        candidate.try &.sh
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    select_line_number = lines.index! { |item| item.includes?("items.select.first?.not_nil!.sh") }
    select_context = Marmennill::CompletionContext.detect(lines[select_line_number], lines[select_line_number].chomp.size, nil)
    select_items = Marmennill::Lightweight::Completion.complete(source, select_line_number, select_context.not_nil!, query).not_nil!
    select_items.map(&.insert_text).compact.should contain("shout")

    find_line_number = lines.index! { |item| item.includes?("items.find.not_nil!.sh") }
    find_context = Marmennill::CompletionContext.detect(lines[find_line_number], lines[find_line_number].chomp.size, nil)
    find_items = Marmennill::Lightweight::Completion.complete(source, find_line_number, find_context.not_nil!, query).not_nil!
    find_items.map(&.insert_text).compact.should contain("shout")

    try_line_number = lines.index! { |item| item.includes?("candidate.try &.sh") }
    try_context = Marmennill::CompletionContext.detect(lines[try_line_number], lines[try_line_number].chomp.size, nil)
    try_items = Marmennill::Lightweight::Completion.complete(source, try_line_number, try_context.not_nil!, query).not_nil!
    try_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes richer hash and reducer helper flows" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        def word : String | Nil
          "hi"
        end
      end

      def demo
        lookup = {"primary" => Greeter.new}
        lookup.each do |key, value|
          key.up
          value.sh
        end

        numbers = [1, 2]
        numbers.reduce do |memo, item|
          memo.to_
          item.to_
        end

        collected = lookup.values.each_with_object([] of String) do |collected_item, collected_memo|
          collected_item.sh
          collected_memo.fi
        end
        collected.first.up

        mapped = lookup.values.map { |item| item.word.not_nil! }
        mapped.first.up

        flat_mapped = lookup.values.flat_map { |item| [item.word.not_nil!] }
        flat_mapped.first.up

        compacted = lookup.values.compact_map { |item| item.word }
        compacted.first.up

        indexed = lookup.values.index_by { |item| item.word.not_nil! }
        indexed["primary"].sh

        grouped = lookup.values.group_by { |item| item.word.not_nil! }
        grouped["primary"].first.sh

        found_value = lookup.values.find_value { |item| item.word }
        found_value.not_nil!.up

        resolved = lookup.values.first?.try { |item| item.word.not_nil! }
        resolved.not_nil!.up

        lookup.dig.sh

        items = [Greeter.new]
        items.find!.sh
        items.comp
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)

    key_line_number = lines.index! { |item| item.includes?("key.up") }
    key_context = Marmennill::CompletionContext.detect(lines[key_line_number], lines[key_line_number].chomp.size, nil)
    key_items = Marmennill::Lightweight::Completion.complete(source, key_line_number, key_context.not_nil!, query).not_nil!
    key_items.map(&.insert_text).compact.should contain("upcase")

    value_line_number = lines.index! { |item| item.includes?("value.sh") }
    value_context = Marmennill::CompletionContext.detect(lines[value_line_number], lines[value_line_number].chomp.size, nil)
    value_items = Marmennill::Lightweight::Completion.complete(source, value_line_number, value_context.not_nil!, query).not_nil!
    value_items.map(&.insert_text).compact.should contain("shout")

    memo_line_number = lines.index! { |item| item.includes?("memo.to_") }
    memo_context = Marmennill::CompletionContext.detect(lines[memo_line_number], lines[memo_line_number].chomp.size, nil)
    memo_items = Marmennill::Lightweight::Completion.complete(source, memo_line_number, memo_context.not_nil!, query).not_nil!
    memo_items.map(&.insert_text).compact.should contain("to_i")

    item_line_number = lines.index! { |item| item.includes?("item.to_") }
    item_context = Marmennill::CompletionContext.detect(lines[item_line_number], lines[item_line_number].chomp.size, nil)
    item_items = Marmennill::Lightweight::Completion.complete(source, item_line_number, item_context.not_nil!, query).not_nil!
    item_items.map(&.insert_text).compact.should contain("to_i")

    each_with_object_item_line_number = lines.index! { |item| item.includes?("collected_item.sh") }
    each_with_object_item_context = Marmennill::CompletionContext.detect(lines[each_with_object_item_line_number], lines[each_with_object_item_line_number].chomp.size, nil)
    each_with_object_item_items = Marmennill::Lightweight::Completion.complete(source, each_with_object_item_line_number, each_with_object_item_context.not_nil!, query).not_nil!
    each_with_object_item_items.map(&.insert_text).compact.should contain("shout")

    each_with_object_memo_line_number = lines.index! { |item| item.includes?("collected_memo.fi") }
    each_with_object_memo_context = Marmennill::CompletionContext.detect(lines[each_with_object_memo_line_number], lines[each_with_object_memo_line_number].chomp.size, nil)
    each_with_object_memo_items = Marmennill::Lightweight::Completion.complete(source, each_with_object_memo_line_number, each_with_object_memo_context.not_nil!, query).not_nil!
    each_with_object_memo_items.map(&.insert_text).compact.should contain("first?")

    collected_line_number = lines.index! { |item| item.includes?("collected.first.up") }
    collected_context = Marmennill::CompletionContext.detect(lines[collected_line_number], lines[collected_line_number].chomp.size, nil)
    collected_items = Marmennill::Lightweight::Completion.complete(source, collected_line_number, collected_context.not_nil!, query).not_nil!
    collected_items.map(&.insert_text).compact.should contain("upcase")

    mapped_line_number = lines.index! { |item| item.includes?("mapped.first.up") }
    mapped_context = Marmennill::CompletionContext.detect(lines[mapped_line_number], lines[mapped_line_number].chomp.size, nil)
    mapped_items = Marmennill::Lightweight::Completion.complete(source, mapped_line_number, mapped_context.not_nil!, query).not_nil!
    mapped_items.map(&.insert_text).compact.should contain("upcase")

    flat_mapped_line_number = lines.index! { |item| item.includes?("flat_mapped.first.up") }
    flat_mapped_context = Marmennill::CompletionContext.detect(lines[flat_mapped_line_number], lines[flat_mapped_line_number].chomp.size, nil)
    flat_mapped_items = Marmennill::Lightweight::Completion.complete(source, flat_mapped_line_number, flat_mapped_context.not_nil!, query).not_nil!
    flat_mapped_items.map(&.insert_text).compact.should contain("upcase")

    compacted_line_number = lines.index! { |item| item.includes?("compacted.first.up") }
    compacted_context = Marmennill::CompletionContext.detect(lines[compacted_line_number], lines[compacted_line_number].chomp.size, nil)
    compacted_items = Marmennill::Lightweight::Completion.complete(source, compacted_line_number, compacted_context.not_nil!, query).not_nil!
    compacted_items.map(&.insert_text).compact.should contain("upcase")

    indexed_line_number = lines.index! { |item| item.includes?("indexed[\"primary\"].sh") }
    indexed_context = Marmennill::CompletionContext.detect(lines[indexed_line_number], lines[indexed_line_number].chomp.size, nil)
    indexed_items = Marmennill::Lightweight::Completion.complete(source, indexed_line_number, indexed_context.not_nil!, query).not_nil!
    indexed_items.map(&.insert_text).compact.should contain("shout")

    grouped_line_number = lines.index! { |item| item.includes?("grouped[\"primary\"].first.sh") }
    grouped_context = Marmennill::CompletionContext.detect(lines[grouped_line_number], lines[grouped_line_number].chomp.size, nil)
    grouped_items = Marmennill::Lightweight::Completion.complete(source, grouped_line_number, grouped_context.not_nil!, query).not_nil!
    grouped_items.map(&.insert_text).compact.should contain("shout")

    found_value_line_number = lines.index! { |item| item.includes?("found_value.not_nil!.up") }
    found_value_context = Marmennill::CompletionContext.detect(lines[found_value_line_number], lines[found_value_line_number].chomp.size, nil)
    found_value_items = Marmennill::Lightweight::Completion.complete(source, found_value_line_number, found_value_context.not_nil!, query).not_nil!
    found_value_items.map(&.insert_text).compact.should contain("upcase")

    resolved_line_number = lines.index! { |item| item.includes?("resolved.not_nil!.up") }
    resolved_context = Marmennill::CompletionContext.detect(lines[resolved_line_number], lines[resolved_line_number].chomp.size, nil)
    resolved_items = Marmennill::Lightweight::Completion.complete(source, resolved_line_number, resolved_context.not_nil!, query).not_nil!
    resolved_items.map(&.insert_text).compact.should contain("upcase")

    dig_line_number = lines.index! { |item| item.includes?("lookup.dig.sh") }
    dig_context = Marmennill::CompletionContext.detect(lines[dig_line_number], lines[dig_line_number].chomp.size, nil)
    dig_items = Marmennill::Lightweight::Completion.complete(source, dig_line_number, dig_context.not_nil!, query).not_nil!
    dig_items.map(&.insert_text).compact.should contain("shout")

    find_bang_line_number = lines.index! { |item| item.includes?("items.find!.sh") }
    find_bang_context = Marmennill::CompletionContext.detect(lines[find_bang_line_number], lines[find_bang_line_number].chomp.size, nil)
    find_bang_items = Marmennill::Lightweight::Completion.complete(source, find_bang_line_number, find_bang_context.not_nil!, query).not_nil!
    find_bang_items.map(&.insert_text).compact.should contain("shout")

    inherited_line_number = lines.index! { |item| item.includes?("items.comp") }
    inherited_context = Marmennill::CompletionContext.detect(lines[inherited_line_number], lines[inherited_line_number].chomp.size, nil)
    inherited_items = Marmennill::Lightweight::Completion.complete(source, inherited_line_number, inherited_context.not_nil!, query).not_nil!
    inherited_items.map(&.insert_text).compact.should contain("compact_map")
  end

  it "scopes namespace completion to the receiver's nested types" do
    source = <<-CRYSTAL
      class Foo
        class Inner; end
      end
      class Unrelated; end

      def demo
        Foo::In
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Foo::In") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    ).not_nil!

    labels = items.map(&.label)
    labels.should contain("Foo::Inner")
    labels.should_not contain("Unrelated")

    inner = items.find { |item| item.label == "Foo::Inner" }.not_nil!
    inner.insert_text.should eq("Inner")
  end

  it "completes receivers from method calls with arguments" do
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
        Greeter.new("hi").sh
        factory.build("hi").sh
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)

    new_line_number = lines.index! { |item| item.strip == "Greeter.new(\"hi\").sh" }
    new_context = Marmennill::CompletionContext.detect(lines[new_line_number], lines[new_line_number].chomp.size, nil)
    new_items = Marmennill::Lightweight::Completion.complete(source, new_line_number, new_context.not_nil!, query).not_nil!
    new_items.map(&.insert_text).compact.should contain("shout")

    build_line_number = lines.index! { |item| item.strip == "factory.build(\"hi\").sh" }
    build_context = Marmennill::CompletionContext.detect(lines[build_line_number], lines[build_line_number].chomp.size, nil)
    build_items = Marmennill::Lightweight::Completion.complete(source, build_line_number, build_context.not_nil!, query).not_nil!
    build_items.map(&.insert_text).compact.should contain("shout")
  end

  it "completes accessor macros and top-level locals from source" do
    source = <<-CRYSTAL
      class User
        getter name : String
      end

      user = User.new
      user.na
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)

    accessor_line_number = lines.index! { |item| item.strip == "user.na" }
    accessor_context = Marmennill::CompletionContext.detect(lines[accessor_line_number], lines[accessor_line_number].chomp.size, nil)
    accessor_items = Marmennill::Lightweight::Completion.complete(source, accessor_line_number, accessor_context.not_nil!, query).not_nil!
    accessor_items.map(&.insert_text).compact.should contain("name")
  end

  it "completes ivar receivers from parsed source at the class body" do
    source = <<-CRYSTAL
      class Service
        def ping : String
          "pong"
        end
      end

      class Controller
        @service = Service.new

        @service.
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_syntax_query(fixed)
    # Locate the marker in the raw source: the fixer rewrites the line to
    # `@service.placeholder` but keeps line positions intact.
    line_number = source.lines.index! { |item| item.strip == "@service." }
    fixed_lines = fixed.lines(chomp: false)
    context = Marmennill::CompletionContext.detect(fixed_lines[line_number], fixed_lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    items.should_not be_nil
    items.not_nil!.map(&.insert_text).compact.should contain("ping")
  end

  it "completes generic receivers against the secondary index" do
    source = <<-CRYSTAL
      class Controller
        @pending : Set(String)

        @pending.
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    primary = Marmennill::Lightweight::Index.from_source(fixed).not_nil!
    secondary = Marmennill::Lightweight::Index.from_source("class Set(T)\n  def add(x : T) : Nil\n  end\nend\n").not_nil!
    query = Marmennill::Lightweight::Query.new(primary, secondary: secondary)

    line_number = source.lines.index! { |item| item.strip == "@pending." }
    fixed_lines = fixed.lines(chomp: false)
    context = Marmennill::CompletionContext.detect(fixed_lines[line_number], fixed_lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    items.should_not be_nil
    items.not_nil!.map(&.insert_text).compact.should contain("add")
  end

  it "completes methods on a value typed as an alias" do
    source = <<-CRYSTAL
      class Greeter
        def hello : String
          "hi"
        end
      end

      alias Greet = Greeter

      def demo
        greeter = Greet.new
        greeter.he
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("greeter.he") }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(source, line_number, context.not_nil!, query)
    items.should_not be_nil
    items.not_nil!.map(&.insert_text).compact.should contain("hello")
  end

  it "completes ivars from source when the buffer does not parse" do
    source = <<-CRYSTAL
      class Greeter
        @pending : Int32

        def demo
          @p
        end
      end
      x = "unclosed
    CRYSTAL

    # The query is built from the parsed state of the file; the buffer is
    # the mid-edit version with an unclosed string that fails to parse.
    query = build_syntax_query(source.sub(/\n[ \t]*x = "unclosed/, "\n"))
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "@p" }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].size, "@").not_nil!
    items = Marmennill::Lightweight::Completion.complete(source, line_number, context, query).not_nil!
    items.map(&.insert_text).compact.should contain("@pending")
  end

  it "keeps the sigil in ivar completion items" do
    source = <<-CRYSTAL
      class Controller
        @documents_lock = Mutex.new

        def on_request
          @documents_lock.synchronize do
            @documents_
          end
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "@documents_" }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(source, line_number, context.not_nil!, query)
    items.should_not be_nil
    item = items.not_nil!.find { |i| i.filter_text == "@documents_lock" }
    item.should_not be_nil
    item = item.not_nil!
    item.insert_text.should eq("@documents_lock")
    text_edit = item.text_edit.not_nil!
    text_edit.new_text.should eq("@documents_lock")
    replaced = lines[line_number][text_edit.range.start.character...text_edit.range.end.character]
    replaced.should eq("@documents_")
  end

  it "completes ivars after a lone @" do
    source = <<-CRYSTAL
      class Store
        @documents_mutex = Mutex.new

        def open(raw_uri : String)
          @documents_mutex.synchronize { @opened_documents[raw_uri] = raw_uri }
          @
        end
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_syntax_query(fixed)
    lines = fixed.lines(chomp: false)
    line_number = source.lines.index! { |item| item.strip == "@" }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].index("@").not_nil! + 1, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    items.should_not be_nil
    names = items.not_nil!.map(&.insert_text).compact
    names.should contain("@documents_mutex")
    names.should contain("@opened_documents")
  end

  it "completes locals assigned inside && conditions" do
    source = <<-CRYSTAL
      class Project
        def entry_point? : Path?
          nil
        end
      end

      def demo(project : Project)
        if project && (entry_point = project.entry_point?)
          target = entry_point
          target.
        end
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_lightweight_query(fixed)
    lines = fixed.lines(chomp: false)
    line_number = source.lines.index! { |item| item.strip == "target." }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    items.should_not be_nil
    items.not_nil!.map(&.insert_text).compact.should contain("dirname")
  end

  it "resolves constant receivers and class methods when inferring calls" do
    source = <<-CRYSTAL
      module Marmennill
        class Project
          def self.best_fit_for_file(projects, file_uri) : Project?
            nil
          end

          def entry_point? : Path?
            nil
          end
        end

        class Workspace
          def compile(server, file_uri)
            project = Project.best_fit_for_file(@projects, file_uri)
            if project && (entry_point = project.entry_point?)
              target = entry_point
              target.
            end
          end
        end
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_lightweight_query(fixed)
    lines = fixed.lines(chomp: false)
    line_number = source.lines.index! { |item| item.strip == "target." }
    context = Marmennill::CompletionContext.detect(lines[line_number], lines[line_number].chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    items.should_not be_nil
    items.not_nil!.map(&.insert_text).compact.should contain("dirname")
  end

  it "keeps overloads with untyped args distinct from no-arg overloads" do
    # `foo` and `foo(x)` (an untyped arg) must both complete: a dedup key
    # built from restrictions alone joins both to the same empty signature
    # and silently drops one overload.
    source = <<-CRYSTAL
      class Overloads
        def foo : Int32
          1
        end

        def foo(x) : String
          "x"
        end
      end

      def demo(overloads : Overloads)
        overloads.fo
      end
    CRYSTAL

    query = build_lightweight_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("overloads.fo") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    items = items.not_nil!
    foos = items.select { |item| item.insert_text == "foo" }
    foos.size.should eq(2)
    foos.map(&.detail).compact.sort.should contain("Overloads#foo() : Int32")
    foos.map(&.detail).compact.sort.should contain("Overloads#foo(x) : String")
  end

  it "ranks named receiver methods before operators and keeps distinct inherited overloads" do
    source = <<-CRYSTAL
      class CollectionBase
        def active?; end
        def fetch; end
        def fetch(key); end
        def ==(other); end
        def [](key : String); end
        def []?(key : String); end
      end

      class Indexed < CollectionBase
        def [](index : Int32); end
        def reset!; end
        def title=(name); end
      end

      class Other < CollectionBase; end

      def demo(entry : Indexed | Other)
        entry.[](0)
      end
    CRYSTAL

    query = build_syntax_query(source)
    row = source.lines.index!(&.includes?("entry."))
    line = source.lines[row]
    cursor = line.index!('.') + 1
    compiled = compiled_receivers(["Indexed", "Other"], exact: true)

    [nil, compiled].each do |sites|
      context = Marmennill::CompletionContext.detect(line, cursor, nil).not_nil!
      items = Marmennill::Lightweight::Completion.complete_and_reason(source, row, context, query, compiled: sites).first.not_nil!
      ordered = items.sort_by { |item| item.sort_text || item.label }
      ordered.map(&.insert_text).should eq(["reset!", "title=", "active?", "fetch", "fetch", "[]", "==", "[]", "[]?"])
      ordered.select(&.insert_text.==("[]")).map(&.detail).should eq(["Indexed#[](index : Int32)", "CollectionBase#[](key : String)"])

      prefix = Marmennill::CompletionContext.detect(line, cursor + 1, nil).not_nil!
      matches = Marmennill::Lightweight::Completion.complete_and_reason(source, row, prefix, query, compiled: sites).first.not_nil!
      matches.sort_by { |item| item.sort_text || item.label }.map(&.insert_text).should eq(["[]", "[]", "[]?"])
      edit = matches.first.text_edit.not_nil!
      edit.range.start.character.should eq(cursor)
      edit.range.end.character.should eq(cursor + 2)
    end
  end

  it "ranks subtype suggestions last within each group and excludes them for exact receivers" do
    source = <<-CRYSTAL
      module Crystal
        class ASTNode
          def location; end
          def [](index); end
        end
        class Call < ASTNode
          def args; end
          def ==(other); end
        end
      end

      def demo(node : Crystal::ASTNode)
        node.location
      end
    CRYSTAL

    query = build_syntax_query(source)
    row = source.lines.index!(&.includes?("node."))
    line = source.lines[row]
    context = Marmennill::CompletionContext.detect(line, line.index!('.') + 1, nil).not_nil!
    [false, true].each do |exact|
      compiled = compiled_receivers(["Crystal::ASTNode"], exact: exact)
      items = Marmennill::Lightweight::Completion.complete_and_reason(source, row, context, query, compiled: compiled).first.not_nil!
      ordered = items.sort_by { |item| item.sort_text || item.label }
      expected = exact ? ["location", "[]"] : ["location", "args", "[]", "=="]
      ordered.map(&.insert_text).should eq(expected)
    end
  end

  it "completes equality operators after an unfinished equals sign" do
    source = <<-CRYSTAL
      class Key
        def ==(other); end
        def ===(other); end
        def hash; end
      end
      key = Key.new
      key.=
    CRYSTAL
    row = source.lines.size - 1
    line = source.lines[row]
    context = Marmennill::CompletionContext.detect(line, line.size, nil).not_nil!
    fixed = Marmennill::BrokenSourceFixer.fix(source, cursor_line: row, cursor_dot: context.analysis_column)
    items = Marmennill::Lightweight::Completion.complete(fixed, row, context, build_syntax_query(fixed)).not_nil!
    items.map(&.insert_text).compact.sort.should eq(["==", "==="])
  end

  it "completes ivar names after a bare sigil" do
    source = <<-CRYSTAL
      class Foo
        @server : String
        @cache = {} of String => Int32

        def bar
          @
        end
      end
    CRYSTAL

    # A lone sigil does not parse: the fixer appends the placeholder, and
    # completion must still offer the ivars through the sigil trigger.
    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_syntax_query(fixed)
    lines = fixed.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "@placeholder" }
    line = lines[line_number]
    cursor = line.index('@').not_nil! + 1
    context = Marmennill::CompletionContext.detect(line, cursor, "@")
    context.should_not be_nil
    # The analysis prefix ends at the sigil so the fragment stays empty.
    context.not_nil!.analysis_column.should eq(cursor - 1)

    items = Marmennill::Lightweight::Completion.complete(
      fixed,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    names = items.not_nil!.map(&.insert_text).compact
    names.should contain("@server")
    names.should contain("@cache")
  end

  it "completes through a getter-with-initializer hash receiver" do
    source = <<-CRYSTAL
      class Store
        getter cache = {} of String => Int32

        def demo
          cache.has_
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source)
    raise "expected syntax index" unless index
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude_index)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("cache.has_") }
    line = lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.chomp.size, nil)
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(
      source,
      line_number,
      context.not_nil!,
      query,
    )

    items.should_not be_nil
    # The getter's `of` clause names the shape: the receiver resolves to
    # Hash(String, Int32), whose methods complete.
    items.not_nil!.map(&.insert_text).compact.should contain("has_key?")
  end

  it "does not complete bogus subtypes from non-macro record calls" do
    source = <<-CRYSTAL
      class Recorder
        record("boot")
      end

      def demo
        Recorder::
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(source)
    query = build_syntax_query(fixed)
    lines = fixed.lines(chomp: false)
    line_number = source.lines.index! { |item| item.strip == "Recorder::" }
    line = lines[line_number]
    cursor = line.index("::").not_nil! + 2
    context = Marmennill::CompletionContext.detect(line, cursor, ":")
    context.should_not be_nil

    items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context.not_nil!, query)
    (items || [] of LSP::CompletionItem).should be_empty
  end

  it "completes receiver members inside unfinished interpolations without matching literal prose" do
    header = <<-CRYSTAL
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

      class Runner
        def initialize(@ledger : BeaconLedger)
    CRYSTAL

    [
      %(    @label = "😀 \#{@ledger.),
      %(    @label = "😀 \#{@ledger.bea),
    ].each do |line_text|
      source = "#{header}#{line_text}\n  end\nend\n"
      fixed = Marmennill::BrokenSourceFixer.fix(source)
      query = build_syntax_query(fixed)
      line_number = source.lines.size - 3
      cursor = Marmennill::PositionUtils.char_to_utf16_index(line_text, line_text.size)
      context = Marmennill::CompletionContext.detect(line_text, cursor, line_text.ends_with?('.') ? "." : "a").not_nil!
      items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context, query).not_nil!
      names = items.map(&.insert_text).compact
      names.should contain("beacon_fingerprint")
      names.should_not contain("decoy_signal")
    end

    rescue_prefix = <<-CRYSTAL
      class BeaconFault < Exception
        def fault_code : Int32
          42
        end
      end

      class DecoyRecord
        def decoy_signal : String
          "no"
        end
      end

      def run_task
        yield
      rescue fault : BeaconFault
        log { "failed (\#{fault.fau
        false
      end
    CRYSTAL

    fixed_rescue = Marmennill::BrokenSourceFixer.fix(rescue_prefix)
    rescue_query = build_syntax_query(fixed_rescue)
    rescue_line_number = rescue_prefix.lines.index!(&.includes?("fault.fau"))
    rescue_line = rescue_prefix.lines[rescue_line_number]
    rescue_context = Marmennill::CompletionContext.detect(rescue_line, rescue_line.size, "u").not_nil!
    rescue_items = Marmennill::Lightweight::Completion.complete(fixed_rescue, rescue_line_number, rescue_context, rescue_query).not_nil!
    rescue_names = rescue_items.map(&.insert_text).compact
    rescue_names.should contain("fault_code")
    rescue_names.should_not contain("decoy_signal")
  end

  it "completes through generic constructor inference and typed map blocks" do
    ["", "fo"].each do |prefix|
      source = <<-CRYSTAL
        struct Money
          def formatted : String
            "100 USD"
          end
        end

        class Customer
          getter balance : Money
          def initialize(@balance : Money)
          end
        end

        class ItemBox(T)
          property item : T
          def initialize(@item : T)
          end

          def map(& : T -> U) : ItemBox(U) forall U
            ItemBox(U).new(yield @item)
          end
        end

        c = Customer.new(Money.new)
        box = ItemBox.new(c)
        mapped = box.map { |cust| cust.balance.#{prefix}
        puts mapped
      CRYSTAL

      line_number = source.lines.index!(&.includes?("cust.balance."))
      line = source.lines[line_number]
      fixed = Marmennill::BrokenSourceFixer.fix(source, cursor_line: line_number)
      query = build_syntax_query(fixed)
      context = Marmennill::CompletionContext.detect(line, line.size, prefix.empty? ? "." : "o").not_nil!
      items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context, query).not_nil!
      items.map(&.insert_text).compact.should contain("formatted")
    end
  end

  it "completes block parameters typed through Proc aliases" do
    ["", "qu"].each do |prefix|
      source = <<-CRYSTAL
        module Web
          class Request
            def query_params : String
              ""
            end
          end

          class Context
            getter request : Request
            def initialize(@request : Request)
            end
          end

          module Router
            alias Params = Hash(String, String)
            alias Action = Proc(Context, Params, Context)

            def get(path : String, &block : Action)
            end
          end

          class Endpoint
            include Router

            def register
              get "/metrics" do |context, _|
                context.request.#{prefix}
              end
            end
          end
        end
      CRYSTAL

      line_number = source.lines.index!(&.includes?("context.request."))
      line = source.lines[line_number]
      fixed = Marmennill::BrokenSourceFixer.fix(source, cursor_line: line_number)
      query = build_syntax_query(fixed)
      context = Marmennill::CompletionContext.detect(line, line.size, prefix.empty? ? "." : "u").not_nil!
      items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context, query).not_nil!
      items.map(&.insert_text).compact.should contain("query_params")
    end
  end

  it "completes short blocks yielded from guarded conditional helpers" do
    ["", "ba"].each do |prefix|
      source = <<-CRYSTAL
        class Frame
          getter channel : UInt16
          def initialize(@channel : UInt16)
          end
        end

        class Chan
          def running? : Bool
            true
          end

          def basic_recover(frame : Frame) : Nil
          end
        end

        class Client
          @channels = Hash(UInt16, Chan).new

          private def with_channel(frame, &)
            if ch = @channels[frame.channel]?
              if ch.running?
                yield ch
              end
            end
          end

          def handle(frame : Frame)
            with_channel frame, &.#{prefix}
          end
        end
      CRYSTAL

      line_number = source.lines.index!(&.includes?("with_channel frame, &."))
      line = source.lines[line_number]
      fixed = Marmennill::BrokenSourceFixer.fix(source, cursor_line: line_number)
      index = Marmennill::Lightweight::Index.from_source(fixed).not_nil!
      context = Marmennill::CompletionContext.detect(line, line.size, prefix.empty? ? "." : "a").not_nil!
      [nil, prelude_index].each do |prelude|
        query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
        items = Marmennill::Lightweight::Completion.complete(fixed, line_number, context, query).not_nil!
        items.map(&.insert_text).compact.should contain("basic_recover")
      end
    end
  end

  it "resolves sound backing-ivar getters without misinferring custom constructors or reassigned parameters" do
    ["", "fl"].each do |prefix|
      source = <<-CRYSTAL
        class VHost
          def flow? : Bool
            true
          end

          def event_tick : Nil
          end
        end

        class Broker
          getter vhost

          def initialize(@vhost : VHost)
          end
        end

        class MqttClient
          @closed = false

          def initialize(@broker : Broker)
          end

          def vhost
            @broker.vhost
          end

          def state
            @closed ? "closed" : (@broker.vhost.#{prefix}
          end

          def tick
            vhost.#{prefix}
          end
        end
      CRYSTAL

      state_line = source.lines.index!(&.includes?("@broker.vhost."))
      fixed_state = Marmennill::BrokenSourceFixer.fix(source, cursor_line: state_line)
      query = build_syntax_query(fixed_state)
      line = source.lines[state_line]
      ctx = Marmennill::CompletionContext.detect(line, line.size, prefix.empty? ? "." : "l").not_nil!
      items = Marmennill::Lightweight::Completion.complete(fixed_state, state_line, ctx, query).not_nil!
      items.map(&.insert_text).compact.should contain("flow?")

      tick_line = source.lines.rindex!(&.includes?("vhost.#{prefix}"))
      tick_text = source.lines[tick_line]
      tick_ctx = Marmennill::CompletionContext.detect(tick_text, tick_text.size, prefix.empty? ? "." : "l").not_nil!
      tick_items = Marmennill::Lightweight::Completion.complete(fixed_state, tick_line, tick_ctx, query).not_nil!
      tick_items.map(&.insert_text).compact.should contain("event_tick")
    end

    decoy_source = <<-CRYSTAL
      class Envelope
        def stamp : Symbol
          :envelope
        end
      end

      class Decoy
        def self.new
          Envelope.new
        end

        def decoy_only : Symbol
          :decoy
        end
      end

      class Shelf
        getter parcel

        def initialize
          @parcel = Decoy.new
        end
      end

      Shelf.new.parcel.
    CRYSTAL

    fixed_decoy = Marmennill::BrokenSourceFixer.fix(decoy_source)
    decoy_query = build_syntax_query(fixed_decoy)
    decoy_line = decoy_source.lines.size - 1
    decoy_ctx = Marmennill::CompletionContext.detect(decoy_source.lines[decoy_line], decoy_source.lines[decoy_line].size, ".").not_nil!
    decoy_items = Marmennill::Lightweight::Completion.complete(fixed_decoy, decoy_line, decoy_ctx, decoy_query)
    decoy_items.should be_nil

    reassigned_source = <<-CRYSTAL
      class Incoming
        def incoming_only : String
          "in"
        end
      end

      class Replacement
        def replacement_only : Int32
          1
        end
      end

      class Holder
        getter item

        def initialize(incoming : Incoming)
          @item = Replacement.new
          incoming = Replacement.new
          @item = incoming
        end
      end

      Holder.new(Incoming.new).item.
    CRYSTAL

    fixed_reassigned = Marmennill::BrokenSourceFixer.fix(reassigned_source)
    reassigned_query = build_syntax_query(fixed_reassigned)
    reassigned_line = reassigned_source.lines.size - 1
    reassigned_ctx = Marmennill::CompletionContext.detect(reassigned_source.lines[reassigned_line], reassigned_source.lines[reassigned_line].size, ".").not_nil!
    reassigned_items = Marmennill::Lightweight::Completion.complete(fixed_reassigned, reassigned_line, reassigned_ctx, reassigned_query)
    reassigned_items.should be_nil
  end

  it "resolves abstract class receivers only when a unique concrete subclass exists" do
    unique_source = <<-CRYSTAL
      abstract class BaseChannel
        def running? : Bool
          true
        end
      end

      class AmqpChannel < BaseChannel
        def basic_recover : Nil
        end
      end

      def run(ch : BaseChannel)
        ch.
      end
    CRYSTAL

    fixed = Marmennill::BrokenSourceFixer.fix(unique_source)
    query = build_syntax_query(fixed)
    line_num = unique_source.lines.index!(&.includes?("ch."))
    ctx = Marmennill::CompletionContext.detect(unique_source.lines[line_num], unique_source.lines[line_num].size, ".").not_nil!
    items = Marmennill::Lightweight::Completion.complete(fixed, line_num, ctx, query).not_nil!
    names = items.map(&.insert_text).compact
    names.should contain("basic_recover")
    names.should contain("running?")

    multi_source = <<-CRYSTAL
      abstract class BaseChannel
        def running? : Bool
          true
        end
      end

      class AmqpChannel < BaseChannel
        def basic_recover : Nil
        end
      end

      class OtherChannel < BaseChannel
        def other_only : Nil
        end
      end

      def run(ch : BaseChannel)
        ch.
      end
    CRYSTAL

    fixed_multi = Marmennill::BrokenSourceFixer.fix(multi_source)
    multi_query = build_syntax_query(fixed_multi)
    multi_line = multi_source.lines.index!(&.includes?("ch."))
    multi_ctx = Marmennill::CompletionContext.detect(multi_source.lines[multi_line], multi_source.lines[multi_line].size, ".").not_nil!
    multi_items = Marmennill::Lightweight::Completion.complete(fixed_multi, multi_line, multi_ctx, multi_query).not_nil!
    multi_names = multi_items.map(&.insert_text).compact
    multi_names.should contain("running?")
    multi_names.should_not contain("basic_recover")
    multi_names.should_not contain("other_only")
  end

  it "offers owner and ancestor fields while excluding unrelated classes, cursor tokens, and unverified factories" do
    source = <<-CRYSTAL
      class Vault
        @local_secret : String = "secret"
      end

      class Ledger
        @local_record : Int32 = 1

        def read
          @loc
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "@loc" }
    cursor = lines[line_number].index("@loc").not_nil! + 4
    context = Marmennill::CompletionContext.detect(lines[line_number], cursor, "@").not_nil!
    items = Marmennill::Lightweight::Completion.complete(source, line_number, context, query).not_nil!
    items.map(&.insert_text).compact.should eq(["@local_record"])
    item = items.first
    item.detail.should eq("@local_record : Int32")
    edit = item.text_edit.not_nil!
    edit.new_text.should eq("@local_record")
    lines[line_number][edit.range.start.character...edit.range.end.character].should eq("@loc")

    inherited_source = <<-CRYSTAL
      module Auditable
        @local_audit = "ok"

        def record_hit(key : String)
          @local_hits[key] = 1
        end
      end

      class BaseLedger
        @local_base : String = "base"
      end

      class Vault
        @local_secret : String = "secret"

        def lock_key(key : String)
          @local_locks[key] = 1
        end
      end

      class ChildLedger < BaseLedger
        include Auditable
        @local_record : Int32 = 1

        def read
          @loc
        end
      end
    CRYSTAL

    inherited_query = build_syntax_query(inherited_source)
    inherited_lines = inherited_source.lines(chomp: false)
    inherited_line = inherited_lines.index! { |item| item.strip == "@loc" }
    inherited_cursor = inherited_lines[inherited_line].index("@loc").not_nil! + 4
    inherited_ctx = Marmennill::CompletionContext.detect(inherited_lines[inherited_line], inherited_cursor, "@").not_nil!
    inherited_items = Marmennill::Lightweight::Completion.complete(inherited_source, inherited_line, inherited_ctx, inherited_query).not_nil!
    inherited_names = inherited_items.map(&.insert_text).compact
    inherited_names.should contain("@local_record")
    inherited_names.should contain("@local_base")
    inherited_names.should contain("@local_audit")
    inherited_names.should contain("@local_hits")
    inherited_names.should_not contain("@local_secret")
    inherited_names.should_not contain("@local_locks")

    cursor_only_source = <<-CRYSTAL
      class Greeter
        def demo
          @zzz
        end
      end
    CRYSTAL

    cursor_only_query = build_syntax_query(cursor_only_source)
    cursor_only_lines = cursor_only_source.lines(chomp: false)
    cursor_only_line = cursor_only_lines.index! { |entry| entry.strip == "@zzz" }
    cursor_only_ctx = Marmennill::CompletionContext.detect(cursor_only_lines[cursor_only_line], cursor_only_lines[cursor_only_line].chomp.size, "@").not_nil!
    Marmennill::Lightweight::Completion.complete(cursor_only_source, cursor_only_line, cursor_only_ctx, cursor_only_query).not_nil!.should be_empty

    unverified_factory_source = <<-CRYSTAL
      class Shelf
        getter parcel

        def initialize
          @parcel = UnindexedFactory.new
        end
      end

      Shelf.new.parcel.
    CRYSTAL

    fixed_factory = Marmennill::BrokenSourceFixer.fix(unverified_factory_source)
    factory_query = build_syntax_query(fixed_factory)
    factory_line = unverified_factory_source.lines.size - 1
    factory_ctx = Marmennill::CompletionContext.detect(unverified_factory_source.lines[factory_line], unverified_factory_source.lines[factory_line].size, ".").not_nil!
    Marmennill::Lightweight::Completion.complete(fixed_factory, factory_line, factory_ctx, factory_query).should be_nil
  end

  it "keeps class variable completion in the receiver hierarchy when the buffer is incomplete" do
    source = <<-CRYSTAL
      class Base
        @@local_limit : Int32 = 1
      end

      class Unrelated
        @@local_secret : String = "hidden"
      end

      class Worker < Base
        @local_item : Int32 = 1
        @@local_count : Int32 = 0

        def self.read
          @@loc
        end
      end
    CRYSTAL

    query = build_syntax_query(source)
    line_number = source.lines.index! { |line| line.strip == "@@loc" }
    line = source.lines[line_number]
    context = Marmennill::CompletionContext.detect(line, line.size, "@").not_nil!
    items = Marmennill::Lightweight::Completion.complete(source + "\n\"unfinished", line_number, context, query).not_nil!
    items.map(&.insert_text).compact.sort.should eq(["@@local_count", "@@local_limit"])
  end
end

private def compiled_receivers(names : Array(String), *, exact : Bool)
  receivers = names.map do |name|
    Marmennill::Lightweight::CompiledSiteIndex::Receiver.new(name, false, exact)
  end
  Marmennill::Lightweight::CompiledSiteIndex::Context.new(
    receivers, {} of String => Array(String), [] of Marmennill::Lightweight::CompiledSiteIndex::Receiver,
  )
end

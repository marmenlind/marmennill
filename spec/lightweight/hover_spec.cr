require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/hover"

private def build_lightweight_hover_query(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-hover-#{Random::Secure.hex(8)}.cr")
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
    Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_program(result.program), secondary: prelude_index)
  ensure
    File.delete(path) if File.exists?(path)
  end
end

private def hover_value(hover : LSP::Hover)
  hover.contents.as(LSP::MarkupContent).value
end

private def build_syntax_hover_query(source : String)
  index = Marmennill::Lightweight::Index.from_source(source)
  raise "expected syntax index" unless index
  Marmennill::Lightweight::Query.new(index)
end

private def member_hover_query(source, path, prelude, summary = nil)
  members = Marmennill::Lightweight::MemberSources.new
  index = Marmennill::Lightweight::Index.from_source(source, path, members: members).not_nil!
  syntax = Marmennill::Lightweight::Query.new(index, secondary: prelude)
  bindings = Marmennill::Lightweight::MemberBindings.new(members, Set{path}, syntax)
  query = Marmennill::Lightweight::Query.new(index, summary, secondary: prelude)
  query.source_members = -> { bindings.as(Marmennill::Lightweight::MemberBindings?) }
  query.source_member_body = ->(definition : Crystal::Def, filename : String, owner : String) do
    bindings.for(definition, filename, owner)
  end
  query
end

private def prelude_index : Marmennill::Lightweight::Index
  Marmennill::Lightweight::PreludeIndex.ensure_loaded
  until (index = Marmennill::Lightweight::PreludeIndex.get)
    sleep 50.milliseconds
  end
  index
end

describe Marmennill::Lightweight::Hover do
  it "renders nilable method returns in compiler type notation" do
    source = <<-CRYSTAL
      module Example
        class Nil
        end

        class Contact
          def lookup_label : String | ::Nil
            nil
          end

          def identity : Example::Nil
            Example::Nil.new
          end
        end
      end

      def selected_label(contact : Example::Contact)
        selected = contact.lookup_label || "fallback"
        selected
      end
    CRYSTAL
    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    method_line = lines.index! { |line| line.includes?("selected = contact.lookup_label") }
    method_column = lines[method_line].index("lookup_label").not_nil! + 2
    method_hover = Marmennill::Lightweight::Hover.hover(source, method_line, method_column, query)
    method_hover.should_not be_nil
    hover_value(method_hover.not_nil!).lines[1..2].should eq(["# Example::Contact", "def lookup_label() : String | Nil"])

    identity_line = lines.index! { |line| line.includes?("def identity") }
    identity_column = lines[identity_line].index("identity").not_nil! + 2
    identity_hover = Marmennill::Lightweight::Hover.hover(source, identity_line, identity_column, query)
    identity_hover.should_not be_nil
    hover_value(identity_hover.not_nil!).lines[1..2].should eq(["# Example::Contact", "def identity() : Example::Nil"])

    selected_line = lines.index! { |line| line.strip == "selected" }
    selected_column = lines[selected_line].index("selected").not_nil! + 2
    selected_hover = Marmennill::Lightweight::Hover.hover(source, selected_line, selected_column, query)
    selected_hover.should_not be_nil
    hover_value(selected_hover.not_nil!).lines[1].should eq("selected : String")
  end

  it "qualifies ordinary return names in the declaring type scope" do
    source = <<-CRYSTAL
      module Factory
        class Packet
        end

        class Parent
          def fetch : Packet?
            nil
          end
        end
      end

      class Caller < Factory::Parent
        class Packet
        end

        def use
          selected = fetch
          selected
        end
      end
    CRYSTAL
    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    call_line = lines.index! { |line| line.includes?("selected = fetch") }
    call_hover = Marmennill::Lightweight::Hover.hover(source, call_line, lines[call_line].index("fetch").not_nil! + 2, query)
    call_hover.should_not be_nil
    hover_value(call_hover.not_nil!).lines[1..2].should eq(["# Factory::Parent", "def fetch() : Factory::Packet | Nil"])

    value_line = lines.index! { |line| line.strip == "selected" }
    value_hover = Marmennill::Lightweight::Hover.hover(source, value_line, lines[value_line].index("selected").not_nil! + 2, query)
    value_hover.should_not be_nil
    hover_value(value_hover.not_nil!).lines[1].should eq("selected : Factory::Packet | Nil")
  end

  it "keeps both falsey Bool values in conditional branches" do
    source = <<-CRYSTAL
      def unless_bool(flag : Bool?, runtime : Bool)
        flag = runtime ? flag : nil
        unless flag
          typeof(flag)
        end
      end

      def if_bool(flag : Bool?)
        if flag
          nil
        else
          typeof(flag)
        end
      end

      def unless_string(value : String?, runtime : Bool)
        value = runtime ? value : nil
        unless value
          typeof(value)
        end
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    bool_line = lines.index! { |line| line.strip == "typeof(flag)" }
    bool_hover = Marmennill::Lightweight::Hover.hover(source, bool_line, lines[bool_line].index("flag").not_nil! + 2, query)
    bool_hover.should_not be_nil
    hover_value(bool_hover.not_nil!).should contain("flag : Bool | Nil")

    if_line = (bool_line + 1...lines.size).find { |index| lines[index].strip == "typeof(flag)" }.not_nil!
    if_hover = Marmennill::Lightweight::Hover.hover(source, if_line, lines[if_line].index("flag").not_nil! + 2, query)
    if_hover.should_not be_nil
    hover_value(if_hover.not_nil!).should contain("flag : Bool | Nil")

    string_line = lines.index! { |line| line.strip == "typeof(value)" }
    string_hover = Marmennill::Lightweight::Hover.hover(source, string_line, lines[string_line].index("value").not_nil! + 2, query)
    string_hover.should_not be_nil
    hover_value(string_hover.not_nil!).should contain("value : Nil")
  end

  it "hovers inferred local variable types" do
    source = <<-CRYSTAL
      class Greeter
      end

      class Headers
        def []=(key : String, value : String)
        end
      end

      def demo
        greeter = Greeter.new
        greeter
        headers = Headers{"Name" => "Value"}
        headers
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    {
      "greeter = Greeter.new"                 => "greeter : Greeter",
      "greeter"                               => "greeter : Greeter",
      %(headers = Headers{"Name" => "Value"}) => "headers : Headers",
      "headers"                               => "headers : Headers",
    }.each do |expression, signature|
      line_number = lines.index! { |item| item.strip == expression }
      column_number = lines[line_number].size - lines[line_number].lstrip.size + 2

      hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
      actual = hover.try { |result| hover_value(result).lines[1] }
      actual.should eq(signature), "Expected #{signature} at #{expression}, got #{actual.inspect}"
    end
  end

  it "hovers each occurrence of a reassigned local with its own type" do
    source = <<-CRYSTAL
      def demo
        x = 1
        x
        x = x.to_s
        x
        x = false
      end
    CRYSTAL
    query = build_lightweight_hover_query(source)

    lines = source.lines
    [{1, 0, "Int32"}, {2, 0, "Int32"}, {3, 0, "String"}, {3, 1, "String"}, {3, 4, "Int32"}, {4, 0, "String"}].each do |line, offset, type|
      column = lines[line].size - lines[line].lstrip.size + offset
      hover = Marmennill::Lightweight::Hover.hover(source, line, column, query)
      actual = hover.try { |result| hover_value(result).lines[1] }
      actual.should eq("x : #{type}"), "Expected x : #{type} at #{line + 1}:#{column + 1}, got #{actual.inspect}"
    end
  end

  it "keeps assignment types and reads distinct in blocks and conditions" do
    source = <<-CRYSTAL
      def from_block
        x = 1
        x = [x].map do |element|
          element = element.to_s
          x
          element
        end
        x
      end

      def from_condition
        x = 1
        if x = x.to_s
          x
        end
      end
    CRYSTAL
    query = build_lightweight_hover_query(source)

    lines = source.lines
    {
      {2, 0}  => "x : Array(String)",
      {3, 0}  => "element : String",
      {3, 10} => "element : Int32",
      {4, 0}  => "x : Int32",
      {5, 0}  => "element : String",
      {7, 0}  => "x : Array(String)",
      {12, 3} => "x : String",
      {12, 7} => "x : Int32",
      {13, 0} => "x : String",
    }.each do |(line, offset), signature|
      column = lines[line].size - lines[line].lstrip.size + offset
      hover = Marmennill::Lightweight::Hover.hover(source, line, column, query)
      actual = hover.try { |result| hover_value(result).lines[1] }
      actual.should eq(signature), "Expected #{signature} at #{line + 1}:#{column + 1}, got #{actual.inspect}"
    end
  end

  it "hovers instance methods from inferred local receivers" do
    source = <<-CRYSTAL
      class Greeter
        def greet(name : String) : String
          name
        end
      end

      def demo
        greeter = Greeter.new
        greeter.greet
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "greeter.greet" }
    column_number = lines[line_number].rindex("greet").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("# Greeter\ndef greet(name : String) : String")
  end

  it "hovers class methods from constant receivers" do
    source = <<-CRYSTAL
      class Greeter
        def self.build(name : String) : Greeter
          new
        end
      end

      def demo
        Greeter.build
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "Greeter.build" }
    column_number = lines[line_number].rindex("build").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("# Greeter\ndef self.build(name : String) : Greeter")
  end

  it "hovers type names from the lightweight index" do
    source = <<-CRYSTAL
      # Greeter docs
      class Greeter
      end

      def demo
        Greeter
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "Greeter" }
    column_number = lines[line_number].index("Greeter").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    value = hover_value(hover.not_nil!)
    value.should contain("Greeter")
  end

  it "hovers chained receiver methods using explicit return types" do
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
        factory.build.shout
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "factory.build.shout" }
    column_number = lines[line_number].rindex("shout").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers self and instance variables from lightweight inference" do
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
          self
          @greeter
          self.hello
          @greeter.shout
        end
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    self_line_number = lines.index! { |item| item.strip == "self" }
    self_column_number = lines[self_line_number].index("self").not_nil! + 1
    self_hover = Marmennill::Lightweight::Hover.hover(source, self_line_number, self_column_number, query)
    self_hover.should_not be_nil
    hover_value(self_hover.not_nil!).should contain("self : Wrapper")

    ivar_line_number = lines.index! { |item| item.strip == "@greeter" }
    ivar_column_number = lines[ivar_line_number].index("@greeter").not_nil! + 2
    ivar_hover = Marmennill::Lightweight::Hover.hover(source, ivar_line_number, ivar_column_number, query)
    ivar_hover.should_not be_nil
    hover_value(ivar_hover.not_nil!).should contain("@greeter : Greeter")

    self_method_line_number = lines.index! { |item| item.strip == "self.hello" }
    self_method_column_number = lines[self_method_line_number].rindex("hello").not_nil! + 2
    self_method_hover = Marmennill::Lightweight::Hover.hover(source, self_method_line_number, self_method_column_number, query)
    self_method_hover.should_not be_nil
    hover_value(self_method_hover.not_nil!).should contain("# Wrapper\ndef hello() : String")

    ivar_method_line_number = lines.index! { |item| item.strip == "@greeter.shout" }
    ivar_method_column_number = lines[ivar_method_line_number].rindex("shout").not_nil! + 2
    ivar_method_hover = Marmennill::Lightweight::Hover.hover(source, ivar_method_line_number, ivar_method_column_number, query)
    ivar_method_hover.should_not be_nil
    hover_value(ivar_method_hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers helper and container receiver methods" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        items = [Greeter.new]
        items.first.shout
        candidate.not_nil!.shout
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    first_line_number = lines.index! { |item| item.strip == "items.first.shout" }
    first_column_number = lines[first_line_number].rindex("shout").not_nil! + 2
    first_hover = Marmennill::Lightweight::Hover.hover(source, first_line_number, first_column_number, query)
    first_hover.should_not be_nil
    hover_value(first_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    not_nil_line_number = lines.index! { |item| item.strip == "candidate.not_nil!.shout" }
    not_nil_column_number = lines[not_nil_line_number].rindex("shout").not_nil! + 2
    not_nil_hover = Marmennill::Lightweight::Hover.hover(source, not_nil_line_number, not_nil_column_number, query)
    not_nil_hover.should_not be_nil
    hover_value(not_nil_hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers methods in standalone syntax-only files" do
    source = <<-CRYSTAL
      class Clazz
        def method1(num : Int32)
          2
        end
      end

      puts Clazz.new.method1(num: 42)
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("Clazz.new.method1") }
    column_number = lines[line_number].rindex("method1").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("# Clazz\ndef method1(num : Int32)")
  end

  it "hovers block arguments inferred from helpers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        items = [Greeter.new]
        items.each_with_index do |item, index|
          item
          index
        end

        Greeter.new.tap do |value|
          value
        end
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    item_line_number = lines.index! { |item| item.strip == "item" }
    item_column_number = lines[item_line_number].index("item").not_nil! + 1
    item_hover = Marmennill::Lightweight::Hover.hover(source, item_line_number, item_column_number, query)
    item_hover.should_not be_nil
    hover_value(item_hover.not_nil!).should contain("item : Greeter")

    index_line_number = lines.index! { |item| item.strip == "index" }
    index_column_number = lines[index_line_number].index("index").not_nil! + 1
    index_hover = Marmennill::Lightweight::Hover.hover(source, index_line_number, index_column_number, query)
    index_hover.should_not be_nil
    hover_value(index_hover.not_nil!).should contain("index : Int32")

    value_line_number = lines.index! { |item| item.strip == "value" }
    value_column_number = lines[value_line_number].index("value").not_nil! + 1
    value_hover = Marmennill::Lightweight::Hover.hover(source, value_line_number, value_column_number, query)
    value_hover.should_not be_nil
    hover_value(value_hover.not_nil!).should contain("value : Greeter")
  end

  it "prefers selected yield inputs over tap receiver fallbacks" do
    source = <<-CRYSTAL
      class MessageBox
        def tap(&block : String ->)
          yield "message"
          self
        end
      end

      class Greeter
      end

      def demo
        MessageBox.new.tap do |message|
          message
        end

        Greeter.new.tap do |greeter|
          greeter
        end
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    {"message", "String", "greeter", "Greeter"}.each_slice(2) do |pair|
      name, type = pair
      line_number = lines.index! { |line| line.strip == name }
      column_number = lines[line_number].index(name).not_nil! + 1
      hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
      hover.should_not be_nil
      hover_value(hover.not_nil!).should contain("#{name} : #{type}")
    end
  end

  it "hovers tuple and named tuple derived receivers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        pair = {Greeter.new, 1}
        pair.first.shout

        tuple_pair = {1, "x"}
        tuple_pair.map

        named = {greeter: Greeter.new}
        named.greeter.shout
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    tuple_line_number = lines.index! { |item| item.strip == "pair.first.shout" }
    tuple_column_number = lines[tuple_line_number].rindex("shout").not_nil! + 2
    tuple_hover = Marmennill::Lightweight::Hover.hover(source, tuple_line_number, tuple_column_number, query)
    tuple_hover.should_not be_nil
    hover_value(tuple_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    tuple_map_line_number = lines.index! { |item| item.strip == "tuple_pair.map" }
    tuple_map_column_number = lines[tuple_map_line_number].rindex("map").not_nil! + 2
    tuple_map_hover = Marmennill::Lightweight::Hover.hover(source, tuple_map_line_number, tuple_map_column_number, query)
    tuple_map_hover.should_not be_nil
    hover_value(tuple_map_hover.not_nil!).should contain("# Tuple(Int32, String)\ndef map(& : Int32 | String ->)")

    named_line_number = lines.index! { |item| item.strip == "named.greeter.shout" }
    named_column_number = lines[named_line_number].rindex("shout").not_nil! + 2
    named_hover = Marmennill::Lightweight::Hover.hover(source, named_line_number, named_column_number, query)
    named_hover.should_not be_nil
    hover_value(named_hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers helper chains that preserve collection receiver shapes" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(items : Array(Greeter), candidate : Greeter | Nil)
        items.select.first?.not_nil!.shout
        items.find.not_nil!.shout
        candidate.try &.shout
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    select_line_number = lines.index! { |item| item.strip == "items.select.first?.not_nil!.shout" }
    select_column_number = lines[select_line_number].rindex("shout").not_nil! + 2
    select_hover = Marmennill::Lightweight::Hover.hover(source, select_line_number, select_column_number, query)
    select_hover.should_not be_nil
    hover_value(select_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    find_line_number = lines.index! { |item| item.strip == "items.find.not_nil!.shout" }
    find_column_number = lines[find_line_number].rindex("shout").not_nil! + 2
    find_hover = Marmennill::Lightweight::Hover.hover(source, find_line_number, find_column_number, query)
    find_hover.should_not be_nil
    hover_value(find_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    try_line_number = lines.index! { |item| item.strip == "candidate.try &.shout" }
    try_column_number = lines[try_line_number].rindex("shout").not_nil! + 2
    try_hover = Marmennill::Lightweight::Hover.hover(source, try_line_number, try_column_number, query)
    try_hover.should_not be_nil
    hover_value(try_hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers richer hash and reducer helper flows" do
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
          key
          value
        end

        numbers = [1, 2]
        numbers.reduce do |memo, item|
          memo
          item
        end

        collected = lookup.values.each_with_object([] of String) do |collected_item, collected_memo|
          collected_item
          collected_memo
        end
        collected.first.upcase

        mapped = lookup.values.map { |item| item.word.not_nil! }
        mapped.first.upcase

        flat_mapped = lookup.values.flat_map { |item| [item.word.not_nil!] }
        flat_mapped.first.upcase

        compacted = lookup.values.compact_map { |item| item.word }
        compacted.first.upcase

        indexed = lookup.values.index_by { |item| item.word.not_nil! }
        indexed["primary"].shout

        grouped = lookup.values.group_by { |item| item.word.not_nil! }
        grouped["primary"].first.shout

        found_value = lookup.values.find_value { |item| item.word }
        found_value.not_nil!.upcase

        resolved = lookup.values.first?.try { |item| item.word.not_nil! }
        resolved.not_nil!.upcase

        lookup.dig.shout

        items = [Greeter.new]
        items.find!.shout
        items.compact_map
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)

    key_line_number = lines.index! { |item| item.strip == "key" }
    key_column_number = lines[key_line_number].index("key").not_nil! + 1
    key_hover = Marmennill::Lightweight::Hover.hover(source, key_line_number, key_column_number, query)
    key_hover.should_not be_nil
    hover_value(key_hover.not_nil!).should contain("key : String")

    value_line_number = lines.index! { |item| item.strip == "value" }
    value_column_number = lines[value_line_number].index("value").not_nil! + 1
    value_hover = Marmennill::Lightweight::Hover.hover(source, value_line_number, value_column_number, query)
    value_hover.should_not be_nil
    hover_value(value_hover.not_nil!).should contain("value : Greeter")

    memo_line_number = lines.index! { |item| item.strip == "memo" }
    memo_column_number = lines[memo_line_number].index("memo").not_nil! + 1
    memo_hover = Marmennill::Lightweight::Hover.hover(source, memo_line_number, memo_column_number, query)
    memo_hover.should_not be_nil
    hover_value(memo_hover.not_nil!).should contain("memo : Int32")

    item_line_number = lines.index! { |item| item.strip == "item" }
    item_column_number = lines[item_line_number].index("item").not_nil! + 1
    item_hover = Marmennill::Lightweight::Hover.hover(source, item_line_number, item_column_number, query)
    item_hover.should_not be_nil
    hover_value(item_hover.not_nil!).should contain("item : Int32")

    each_with_object_item_line_number = lines.index! { |item| item.strip == "collected_item" }
    each_with_object_item_column_number = lines[each_with_object_item_line_number].index("collected_item").not_nil! + 1
    each_with_object_item_hover = Marmennill::Lightweight::Hover.hover(source, each_with_object_item_line_number, each_with_object_item_column_number, query)
    each_with_object_item_hover.should_not be_nil
    hover_value(each_with_object_item_hover.not_nil!).should contain("collected_item : Greeter")

    each_with_object_memo_line_number = lines.index! { |item| item.strip == "collected_memo" }
    each_with_object_memo_column_number = lines[each_with_object_memo_line_number].index("collected_memo").not_nil! + 1
    each_with_object_memo_hover = Marmennill::Lightweight::Hover.hover(source, each_with_object_memo_line_number, each_with_object_memo_column_number, query)
    each_with_object_memo_hover.should_not be_nil
    hover_value(each_with_object_memo_hover.not_nil!).should contain("collected_memo : Array(String)")

    collected_line_number = lines.index! { |item| item.strip == "collected.first.upcase" }
    collected_column_number = lines[collected_line_number].rindex("upcase").not_nil! + 2
    collected_hover = Marmennill::Lightweight::Hover.hover(source, collected_line_number, collected_column_number, query)
    collected_hover.should_not be_nil
    hover_value(collected_hover.not_nil!).should contain("# String\ndef upcase(")

    mapped_line_number = lines.index! { |item| item.strip == "mapped.first.upcase" }
    mapped_column_number = lines[mapped_line_number].rindex("upcase").not_nil! + 2
    mapped_hover = Marmennill::Lightweight::Hover.hover(source, mapped_line_number, mapped_column_number, query)
    mapped_hover.should_not be_nil
    hover_value(mapped_hover.not_nil!).should contain("# String\ndef upcase(")

    flat_mapped_line_number = lines.index! { |item| item.strip == "flat_mapped.first.upcase" }
    flat_mapped_column_number = lines[flat_mapped_line_number].rindex("upcase").not_nil! + 2
    flat_mapped_hover = Marmennill::Lightweight::Hover.hover(source, flat_mapped_line_number, flat_mapped_column_number, query)
    flat_mapped_hover.should_not be_nil
    hover_value(flat_mapped_hover.not_nil!).should contain("# String\ndef upcase(")

    compacted_line_number = lines.index! { |item| item.strip == "compacted.first.upcase" }
    compacted_column_number = lines[compacted_line_number].rindex("upcase").not_nil! + 2
    compacted_hover = Marmennill::Lightweight::Hover.hover(source, compacted_line_number, compacted_column_number, query)
    compacted_hover.should_not be_nil
    hover_value(compacted_hover.not_nil!).should contain("# String\ndef upcase(")

    indexed_line_number = lines.index! { |item| item.strip == "indexed[\"primary\"].shout" }
    indexed_column_number = lines[indexed_line_number].rindex("shout").not_nil! + 2
    indexed_hover = Marmennill::Lightweight::Hover.hover(source, indexed_line_number, indexed_column_number, query)
    indexed_hover.should_not be_nil
    hover_value(indexed_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    grouped_line_number = lines.index! { |item| item.strip == "grouped[\"primary\"].first.shout" }
    grouped_column_number = lines[grouped_line_number].rindex("shout").not_nil! + 2
    grouped_hover = Marmennill::Lightweight::Hover.hover(source, grouped_line_number, grouped_column_number, query)
    grouped_hover.should_not be_nil
    hover_value(grouped_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    found_value_line_number = lines.index! { |item| item.strip == "found_value.not_nil!.upcase" }
    found_value_column_number = lines[found_value_line_number].rindex("upcase").not_nil! + 2
    found_value_hover = Marmennill::Lightweight::Hover.hover(source, found_value_line_number, found_value_column_number, query)
    found_value_hover.should_not be_nil
    hover_value(found_value_hover.not_nil!).should contain("# String\ndef upcase(")

    resolved_line_number = lines.index! { |item| item.strip == "resolved.not_nil!.upcase" }
    resolved_column_number = lines[resolved_line_number].rindex("upcase").not_nil! + 2
    resolved_hover = Marmennill::Lightweight::Hover.hover(source, resolved_line_number, resolved_column_number, query)
    resolved_hover.should_not be_nil
    hover_value(resolved_hover.not_nil!).should contain("# String\ndef upcase(")

    dig_line_number = lines.index! { |item| item.strip == "lookup.dig.shout" }
    dig_column_number = lines[dig_line_number].rindex("shout").not_nil! + 2
    dig_hover = Marmennill::Lightweight::Hover.hover(source, dig_line_number, dig_column_number, query)
    dig_hover.should_not be_nil
    hover_value(dig_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    find_bang_line_number = lines.index! { |item| item.strip == "items.find!.shout" }
    find_bang_column_number = lines[find_bang_line_number].rindex("shout").not_nil! + 2
    find_bang_hover = Marmennill::Lightweight::Hover.hover(source, find_bang_line_number, find_bang_column_number, query)
    find_bang_hover.should_not be_nil
    hover_value(find_bang_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    inherited_line_number = lines.index! { |item| item.strip == "items.compact_map" }
    inherited_column_number = lines[inherited_line_number].rindex("compact_map").not_nil! + 2
    inherited_hover = Marmennill::Lightweight::Hover.hover(source, inherited_line_number, inherited_column_number, query)
    inherited_hover.should_not be_nil
    hover_value(inherited_hover.not_nil!).should contain("compact_map")
  end

  it "hovers methods on receivers from calls with arguments" do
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
        Greeter.new("hi").shout
        factory.build("hi").shout
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)

    new_line_number = lines.index! { |item| item.strip == "Greeter.new(\"hi\").shout" }
    new_column_number = lines[new_line_number].rindex("shout").not_nil! + 2
    new_hover = Marmennill::Lightweight::Hover.hover(source, new_line_number, new_column_number, query)
    new_hover.should_not be_nil
    hover_value(new_hover.not_nil!).should contain("# Greeter\ndef shout() : String")

    build_line_number = lines.index! { |item| item.strip == "factory.build(\"hi\").shout" }
    build_column_number = lines[build_line_number].rindex("shout").not_nil! + 2
    build_hover = Marmennill::Lightweight::Hover.hover(source, build_line_number, build_column_number, query)
    build_hover.should_not be_nil
    hover_value(build_hover.not_nil!).should contain("# Greeter\ndef shout() : String")
  end

  it "hovers namespace-relative type names" do
    source = <<-CRYSTAL
      module Outer
        class Inner
        end

        def demo
          Inner.new
        end
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "Inner.new" }
    column_number = lines[line_number].index("Inner").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("Outer::Inner")
  end

  it "does not resolve tokens inside comments" do
    source = <<-CRYSTAL
      def demo
        # requests that are pending
        x = 1
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("requests") }
    column_number = lines[line_number].index("requests").not_nil! + 2

    Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query).should be_nil
  end

  it "does not resolve tokens inside string literals" do
    source = <<-CRYSTAL
      require "./workspace"

      def demo
        x = 1
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("workspace") }
    column_number = lines[line_number].index("workspace").not_nil! + 2

    Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query).should be_nil
  end

  it "hovers a bare getter self-call" do
    source = <<-CRYSTAL
      class Clazz
        getter! workspace : Clazz

        def demo
          workspace
        end
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.strip == "workspace" }
    column_number = lines[line_number].index("workspace").not_nil! + 2

    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("workspace")
  end

  it "hovers a method whose receiver sits inside an unclosed paren group" do
    source = <<-CRYSTAL
      class Project
        def entry_point? : String
          "x"
        end
      end

      def demo(project : Project)
        return unless (target = project.entry_point?)
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("entry_point?") }
    column_number = lines[line_number].index("entry_point?").not_nil! + 1
    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("entry_point?")
  end

  it "hovers compiler-intrinsic predicates like nil? even when the receiver is untyped" do
    source = <<-CRYSTAL
      def demo(path : String)
        if path.nil?
          ""
        end
      end
    CRYSTAL

    query = build_lightweight_hover_query(source)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |item| item.includes?("path.nil?") }
    column_number = lines[line_number].index("nil?").not_nil! + 1
    hover = Marmennill::Lightweight::Hover.hover(source, line_number, column_number, query)
    hover.should_not be_nil
    hover_value(hover.not_nil!).should contain("nil? : Bool")
  end

  it "hovers binary operators across spacing, grouping, multiline, inherited self returns, overrides, and overloads" do
    source = <<-CRYSTAL
      class Parent
        def +(other : Int32) : self
          self
        end

        def <<(other) : self
          self
        end
      end

      class Child < Parent
      end

      class OverrideChild < Parent
        def +(other : Int32) : self
          self
        end
      end

      class OverloadChild < Parent
        def +(other : String) : String
          other
        end
      end

      class Outer
        private class Buffer < Parent
        end

        def write(io : Buffer)
          io << "a" << 1 << "b"
        end
      end

      def demo(x : Child, o : OverrideChild, v : OverloadChild, u)
        x+1
        x + 1
        (x + 1) + 2
        (x + 1) +
          2
        (o + 1) +
          2
        (v + 1) + "a"
        u+1
      end
    CRYSTAL

    query = build_syntax_hover_query(source)
    lines = source.lines(chomp: false)

    chain_line = lines.index! { |line| line.includes?(%(io << "a" << 1 << "b")) }
    compact_line = lines.index! { |line| line.strip == "x+1" }
    spaced_line = lines.index! { |line| line.strip == "x + 1" }
    grouped_line = lines.index! { |line| line.strip == "(x + 1) + 2" }
    multiline_line = lines.index! { |line| line.strip == "(x + 1) +" }
    override_line = lines.index! { |line| line.strip == "(o + 1) +" }
    overload_line = lines.index! { |line| line.strip == %((v + 1) + "a") }
    untyped_line = lines.index! { |line| line.strip == "u+1" }

    {
      {chain_line, lines[chain_line].index("<<").not_nil!, "# Parent\ndef <<(other) : Outer::Buffer"},
      {chain_line, lines[chain_line].rindex("<<").not_nil!, "# Parent\ndef <<(other) : Outer::Buffer"},
      {compact_line, lines[compact_line].index("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {spaced_line, lines[spaced_line].index("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {grouped_line, lines[grouped_line].index("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {grouped_line, lines[grouped_line].rindex("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {multiline_line, lines[multiline_line].index("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {multiline_line, lines[multiline_line].rindex("+").not_nil!, "# Parent\ndef +(other : Int32) : Child"},
      {override_line, lines[override_line].index("+").not_nil!, "# OverrideChild\ndef +(other : Int32) : OverrideChild"},
      {override_line, lines[override_line].rindex("+").not_nil!, "# OverrideChild\ndef +(other : Int32) : OverrideChild"},
      {overload_line, lines[overload_line].index("+").not_nil!, "# Parent\ndef +(other : Int32) : OverloadChild"},
      {overload_line, lines[overload_line].rindex("+").not_nil!, "# OverloadChild\ndef +(other : String) : String"},
    }.each do |line_num, col, expected|
      hover = Marmennill::Lightweight::Hover.hover(source, line_num, col, query)
      hover.should_not be_nil
      hover_value(hover.not_nil!).should contain(expected)
    end

    Marmennill::Lightweight::Hover.hover(source, untyped_line, lines[untyped_line].index("+").not_nil!, query).should be_nil
  end

  it "does not hover non-new constant calls with their receiver type" do
    Marmennill::EnvironmentConfig.run
    early_index = Marmennill::Lightweight::PreludeIndex.available[0].not_nil!

    source = <<-CRYSTAL
      class Product
        def run : String
          "ok"
        end
      end

      class Builder
        def self.build : Product
          Product.new
        end

        def run : String
          "wrong"
        end
      end

      module App
        RESULT = Builder.build
        COUNT = "hello".size

        def self.demo
          RESULT.run
          COUNT.to_s
          COUNT + 1
        end
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    result_line = lines.index! { |line| line.includes?("RESULT.run") }
    count_to_s_line = lines.index! { |line| line.includes?("COUNT.to_s") }
    count_plus_line = lines.index! { |line| line.includes?("COUNT + 1") }

    cold_index = Marmennill::Lightweight::Index.from_source(source).not_nil!
    cold_query = Marmennill::Lightweight::Query.new(cold_index, secondary: early_index)
    cold_result = Marmennill::Lightweight::Hover.hover(source, result_line, lines[result_line].index("run").not_nil!, cold_query)
    if cold_result
      hover_value(cold_result).should contain("# Product\ndef run() : String")
      hover_value(cold_result).should_not contain("# Builder\ndef run")
    end
    cold_to_s = Marmennill::Lightweight::Hover.hover(source, count_to_s_line, lines[count_to_s_line].index("to_s").not_nil!, cold_query)
    if cold_to_s
      hover_value(cold_to_s).should_not contain("# String\ndef to_s")
    end
    cold_plus = Marmennill::Lightweight::Hover.hover(source, count_plus_line, lines[count_plus_line].index("+").not_nil!, cold_query)
    if cold_plus
      hover_value(cold_plus).should_not contain("# String\ndef +")
    end

    compiled_index = Marmennill::Lightweight::Index.from_source(source).not_nil!
    compiled_index.types["App::RESULT"].parent_types << "Product"
    compiled_index.types["App::COUNT"].parent_types << "Int32"
    dirty_source = source + "\n"
    overlay_index = Marmennill::Lightweight::Index.from_source(dirty_source).not_nil!
    dirty_query = Marmennill::Lightweight::Query.new(compiled_index, overlay: overlay_index, secondary: early_index)

    result_hover = Marmennill::Lightweight::Hover.hover(dirty_source, result_line, lines[result_line].index("run").not_nil!, dirty_query)
    result_hover.should_not be_nil
    hover_value(result_hover.not_nil!).should contain("# Product\ndef run() : String")
    hover_value(result_hover.not_nil!).should_not contain("# Builder\ndef run")

    to_s_hover = Marmennill::Lightweight::Hover.hover(dirty_source, count_to_s_line, lines[count_to_s_line].index("to_s").not_nil!, dirty_query)
    if to_s_hover
      hover_value(to_s_hover).should_not contain("# String\ndef to_s")
    end

    plus_hover = Marmennill::Lightweight::Hover.hover(dirty_source, count_plus_line, lines[count_plus_line].index("+").not_nil!, dirty_query)
    if plus_hover
      hover_value(plus_hover).should_not contain("# String\ndef +")
    end
  end

  it "hovers class-valued receivers, modules, constants, generics, aliases, and type annotations consistently with the compiler" do
    Marmennill::EnvironmentConfig.run
    early_index = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!

    source = [
      %(require "uri"),
      %(require "json"),
      %(require "http/headers"),
      %(),
      %(class A),
      %(end),
      %(),
      %(\x23 Root error docs),
      %(class Error < Exception),
      %(end),
      %(),
      %(class Wrapper(Element)),
      %(  def initialize(@value : Element)),
      %(  end),
      %(end),
      %(),
      %(NUM = "root"),
      %(),
      %(module Helper),
      %(  def self.ping : Int32),
      %(    1),
      %(  end),
      %(end),
      %(),
      %(struct Money),
      %(  @cents : Int32),
      %(  def initialize(@cents : Int32)),
      %(  end),
      %(end),
      %(),
      %(lib LibSample),
      %(  type SampleInt = Int32),
      %(  struct Point),
      %(    x : Int32),
      %(  end),
      %(  fun calc(p : Point) : Int32),
      %(end),
      %(),
      %(module Domain),
      %(  \x23 Domain error docs),
      %(  class Error < Exception),
      %(  end),
      %(),
      %(  class TimeoutFault < Exception),
      %(  end),
      %(),
      %(  class SubError < Error),
      %(    include Helper),
      %(    extend Helper),
      %(    @ivar : Error?),
      %(    @@cvar : Error?),
      %(  end),
      %(),
      %(  class Wrapper(Value)),
      %(    def initialize(@value : Value)),
      %(    end),
      %(  end),
      %(),
      %(  enum Color : UInt8),
      %(    Red),
      %(    Blue),
      %(  end),
      %(),
      %(  record Entry, err : Error = Error.new),
      %(),
      %(  alias ErrAlias = Error),
      %(  NUM = 42),
      %(  ERR = Error.new),
      %(),
      %(  def self.demo(param : Error, meta : Error.class, box : Wrapper(Int32), union_arg : Error | TimeoutFault, fn : Error -> TimeoutFault, opt : Error = Error.new) : Color),
      %(    local_err = Error.new),
      %(    local_err),
      %(    typed_local : Error = Error.new),
      %(    uninit_err = uninitialized Error),
      %(    root_err = ::Error.new),
      %(    nested_w = Wrapper.new(A.new)),
      %(    root_w = ::Wrapper.new(A.new)),
      %(    arr = Array(Int32).new),
      %(    bare_arr = Array.new(1, 0)),
      %(    m = Money.new(100)),
      %(    h = Helper.ping),
      %(    c_type = Color.parse("Red")),
      %(    c_val = Color::Red),
      %(    n = NUM),
      %(    rn = ::NUM),
      %(    e_const = ERR),
      %(    a_err = ErrAlias.new),
      %(    u = URI.parse("https://example.com")),
      %(    j = JSON.parse("{}")),
      %(    hdr = HTTP::Headers{"A" => "B"}),
      %(    checked = local_err.is_a?(Error)),
      %(    cast_err = local_err.as(Error)),
      %(    casted = local_err.as?(Error)),
      %(    sz1 = sizeof(Error)),
      %(    sz2 = instance_sizeof(Error)),
      %(    al1 = alignof(Error)),
      %(    al2 = instance_alignof(Error)),
      %(    off = offsetof(Money, @cents)),
      %(    typed_arr = [] of Error),
      %(    typed_hash = {} of String => TimeoutFault),
      %(    proc_lit = ->(px : Error) : TimeoutFault { TimeoutFault.new }),
      %(    proc_ptr = ->Error.new),
      %(    typeof_val = typeof(Error)),
      %(    case local_err),
      %(    when Error),
      %(      nil),
      %(    when TimeoutFault.class),
      %(      nil),
      %(    end),
      %(    case {local_err, local_err}),
      %(    when {Error, TimeoutFault}),
      %(      nil),
      %(    end),
      %(    case),
      %(    when Error.new.is_a?(Error)),
      %(      nil),
      %(    end),
      %(    begin),
      %(      raise Error.new),
      %(    rescue problem : Error),
      %(      raise TimeoutFault.new),
      %(    rescue multi : Error | TimeoutFault),
      %(      nil),
      %(    rescue alias_ex : ErrAlias),
      %(      nil),
      %(    rescue mod_ex : Helper),
      %(      nil),
      %(    rescue Error),
      %(      nil),
      %(    end),
      %(    Color::Red),
      %(  end),
      %(),
      %(  def self.unused),
      %(    flag = LATE_FLAG),
      %(  end),
      %(),
      %(  private LATE_FLAG = 0x01u8),
      %(end),
      %(),
      %(ctrl_class = Domain::Error),
      %(ctrl_instance = Domain::Error.new),
      %(ctrl_const = Domain::NUM),
      %(ctrl_generic = Array),
      %(ctrl_module = Helper),
      %(ctrl_enum_val = Domain::Color::Red),
      %(begin),
      %(  raise Domain::Error.new),
      %(rescue ctrl_rescued : Domain::Error),
      %(  ctrl_rescued),
      %(end),
      %(begin),
      %(  raise Domain::TimeoutFault.new),
      %(rescue ctrl_leaf : Domain::TimeoutFault),
      %(  ctrl_leaf),
      %(end),
      %(Domain.demo(Domain::Error.new, Domain::Error, Domain::Wrapper.new(1), Domain::Error.new, ->(e : Domain::Error) { Domain::TimeoutFault.new })),
      %(Wrapper.new(A.new)),
      %(Domain::Wrapper.new(A.new)),
    ].join("\n") + "\n"

    path = File.join(Dir.tempdir, "marmennill-type-hover-#{Random::Secure.hex(8)}.cr")
    File.write(path, source)
    begin
      output = IO::Memory.new
      Process.run("crystal", ["tool", "types", path], output: output).success?.should be_true
      compiler_types = output.to_s
      compiler_types.should contain("ctrl_class : Domain::Error.class")
      compiler_types.should contain("ctrl_instance : Domain::Error\n")
      compiler_types.should contain("ctrl_const : Int32")
      compiler_types.should contain("ctrl_generic : Array(T).class")
      compiler_types.should contain("ctrl_module : Helper:Module")
      compiler_types.should contain("ctrl_enum_val : Domain::Color\n")
      compiler_types.should contain("ctrl_rescued : Domain::Error+\n")
      compiler_types.should contain("ctrl_leaf : Domain::TimeoutFault\n")

      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      result = Marmennill::Analysis.compile(
        server,
        Marmennill::Utils.parse_file_uri(path),
        lib_path: File.join(Dir.current, "lib"),
        ignore_diagnostics: true,
        wants_doc: true,
      ).not_nil!

      cold_query = Marmennill::Lightweight::Query.new(
        Marmennill::Lightweight::Index.from_source(source, path).not_nil!,
        secondary: early_index,
      )
      published_query = Marmennill::Lightweight::Query.new(
        Marmennill::Lightweight::Index.from_program(result.program),
        Marmennill::Lightweight::Summary.from_result(result),
        secondary: prelude_index,
      )

      lines = source.lines(chomp: false)
      cases = [
        {"local_err = Error.new", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"    local_err\n", "local_err", 0, "local_err : Domain::Error", nil},
        {"typed_local : Error = Error.new", "Error", 0, "Domain::Error", "Domain error docs"},
        {"typed_local : Error = Error.new", "Error", 1, "Domain::Error.class", "Domain error docs"},
        {"uninit_err = uninitialized Error", "Error", 0, "Domain::Error", "Domain error docs"},
        {"root_err = ::Error.new", "::Error", 0, "Error.class", "Root error docs"},
        {"nested_w = Wrapper.new(A.new)", "Wrapper", 0, "Domain::Wrapper(Value).class", nil},
        {"root_w = ::Wrapper.new(A.new)", "::Wrapper", 0, "Wrapper(Element).class", nil},
        {"arr = Array(Int32).new", "Array", 0, "Array(T).class", nil},
        {"arr = Array(Int32).new", "Int32", 0, "Int32", nil},
        {"bare_arr = Array.new(1, 0)", "Array", 0, "Array(T).class", nil},
        {"m = Money.new(100)", "Money", 0, "Money.class", nil},
        {"h = Helper.ping", "Helper", 0, "Helper:Module", nil},
        {"c_type = Color.parse", "Color", 0, "Domain::Color.class", nil},
        {"c_val = Color::Red", "Red", 0, "Domain::Color", nil},
        {"c_val = Color::Red", "Color", 0, "Domain::Color.class", nil},
        {"n = NUM", "NUM", 0, "Int32", nil},
        {"rn = ::NUM", "::NUM", 0, "String", nil},
        {"e_const = ERR", "ERR", 0, "Domain::Error", nil},
        {"flag = LATE_FLAG", "LATE_FLAG", 0, "UInt8", nil},
        {"a_err = ErrAlias.new", "ErrAlias", 0, "Domain::Error.class", "Domain error docs"},
        {"u = URI.parse", "URI", 0, "URI.class", nil},
        {"j = JSON.parse", "JSON", 0, "JSON:Module", nil},
        {"hdr = HTTP::Headers", "Headers", 0, "HTTP::Headers.class", nil},
        {"hdr = HTTP::Headers", "HTTP", 0, "HTTP:Module", nil},
        {"checked = local_err.is_a?(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"cast_err = local_err.as(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"casted = local_err.as?(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"sz1 = sizeof(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"sz2 = instance_sizeof(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"al1 = alignof(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"al2 = instance_alignof(Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"off = offsetof(Money, @cents)", "Money", 0, "Money", nil},
        {"typed_arr = [] of Error", "Error", 0, "Domain::Error", "Domain error docs"},
        {"typed_hash = {} of String => TimeoutFault", "TimeoutFault", 0, "Domain::TimeoutFault", nil},
        {"proc_lit = ->(px : Error)", "Error", 0, "Domain::Error", "Domain error docs"},
        {"proc_lit = ->(px : Error)", "TimeoutFault", 0, "Domain::TimeoutFault", nil},
        {"proc_lit = ->(px : Error)", "TimeoutFault", 1, "Domain::TimeoutFault.class", nil},
        {"proc_ptr = ->Error.new", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"typeof_val = typeof(Error)", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"when Error\n", "Error", 0, "Domain::Error", "Domain error docs"},
        {"when TimeoutFault.class", "TimeoutFault", 0, "Domain::TimeoutFault", nil},
        {"when {Error, TimeoutFault}", "Error", 0, "Domain::Error", "Domain error docs"},
        {"when {Error, TimeoutFault}", "TimeoutFault", 0, "Domain::TimeoutFault", nil},
        {"when Error.new.is_a?(Error)", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"when Error.new.is_a?(Error)", "Error", 1, "Domain::Error", "Domain error docs"},
        {"rescue problem : Error", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"raise TimeoutFault.new", "TimeoutFault", 0, "Domain::TimeoutFault.class", nil},
        {"rescue multi : Error | TimeoutFault", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"rescue multi : Error | TimeoutFault", "TimeoutFault", 0, "Domain::TimeoutFault.class", nil},
        {"rescue alias_ex : ErrAlias", "ErrAlias", 0, "Domain::Error.class", "Domain error docs"},
        {"rescue mod_ex : Helper", "Helper", 0, "Helper:Module", nil},
        {"rescue Error\n", "Error", 0, "Domain::Error.class", "Domain error docs"},
        {"class SubError < Error", "SubError", 0, "Domain::SubError", nil},
        {"class SubError < Error", "Error", 1, "Domain::Error", "Domain error docs"},
        {"include Helper", "Helper", 0, "Helper", nil},
        {"extend Helper", "Helper", 0, "Helper", nil},
        {"@ivar : Error?", "Error", 0, "Domain::Error", "Domain error docs"},
        {"@@cvar : Error?", "Error", 0, "Domain::Error", "Domain error docs"},
        {"enum Color : UInt8", "Color", 0, "Domain::Color", nil},
        {"enum Color : UInt8", "UInt8", 0, "UInt8", nil},
        {"record Entry, err : Error = Error.new", "Entry", 0, "Domain::Entry", nil},
        {"record Entry, err : Error = Error.new", "Error", 0, "Domain::Error", "Domain error docs"},
        {"record Entry, err : Error = Error.new", "Error", 1, "Domain::Error.class", "Domain error docs"},
        {"alias ErrAlias = Error", "Error", 0, "Domain::Error", "Domain error docs"},
        {"type SampleInt = Int32", "Int32", 0, "Int32", nil},
        {"x : Int32", "Int32", 0, "Int32", nil},
        {"fun calc(p : Point) : Int32", "Int32", 0, "Int32", nil},
        {"def self.demo(param : Error", "Error", 0, "Domain::Error", "Domain error docs"},
        {"def self.demo(param : Error", "Error", 1, "Domain::Error", "Domain error docs"},
        {"def self.demo(param : Error", "Wrapper", 0, "Domain::Wrapper(Value)", nil},
        {"def self.demo(param : Error", "Int32", 0, "Int32", nil},
        {"def self.demo(param : Error", "TimeoutFault", 0, "Domain::TimeoutFault", nil},
        {"def self.demo(param : Error", "TimeoutFault", 1, "Domain::TimeoutFault", nil},
        {"def self.demo(param : Error", "Error", 4, "Domain::Error", "Domain error docs"},
        {"def self.demo(param : Error", "Error", 5, "Domain::Error.class", "Domain error docs"},
        {"def self.demo(param : Error", "Color", 0, "Domain::Color", nil},
      ]

      [cold_query, published_query].each_with_index do |query, idx|
        phase = idx == 0 ? "cold" : "published"
        cases.each do |needle, token, occurrence, expected_type, expected_doc|
          row = lines.index! { |item| item.includes?(needle) }
          col = 0
          (occurrence + 1).times do |step|
            col = lines[row].index!(token, step == 0 ? 0 : col + 1)
          end
          hover = Marmennill::Lightweight::Hover.hover(source, row, col, query)
          hover.should_not be_nil, "#{phase}: missing hover for #{token}##{occurrence} on #{needle.strip}"
          value = hover_value(hover.not_nil!)
          value.lines[1]?.should eq(expected_type), "#{phase}: wrong hover for #{token}##{occurrence} on #{needle.strip}"
          value.should_not contain("Domain error docs") if token == "local_err"
          if expected_doc
            value.should contain(expected_doc), "#{phase}: missing doc for #{token}##{occurrence} on #{needle.strip}"
          end
        end
      end

      fun_row = lines.index! { |item| item.includes?("fun calc(p : Point) : Int32") }
      point_hover = Marmennill::Lightweight::Hover.hover(source, fun_row, lines[fun_row].index!("Point"), published_query)
      point_hover.should_not be_nil
      hover_value(point_hover.not_nil!).lines[1]?.should eq("LibSample::Point")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "handles invalid typeof aliases cleanly without crashing" do
    source = <<-CRYSTAL
      alias Quantity = typeof(1)
      value = Quantity
      typed : Quantity = 1
      CRYSTAL
    indexed = Marmennill::Lightweight::Index.from_source(source).not_nil!
    query = Marmennill::Lightweight::Query.new(indexed)

    value_hover = Marmennill::Lightweight::Hover.hover(source, 1, 8, query)
    value_hover.should_not be_nil
    hover_value(value_hover.not_nil!).lines[1]?.should eq("typeof(1)")

    typed_hover = Marmennill::Lightweight::Hover.hover(source, 2, 8, query)
    typed_hover.should_not be_nil
    hover_value(typed_hover.not_nil!).lines[1]?.should eq("typeof(1)")
  end

  it "keeps owner and method parameters lexical in fields, returns and type tokens" do
    source = <<-CRYSTAL
      module Away
        class Payload
          def mark : Bool
            true
          end
        end
        enum Category
          Tag
        end
      end

      module App
        class Box(Payload)
          @nested = {} of String => Array(Payload)

          def initialize(@value : Payload)
          end

          def read : Payload
            @value
          end

          def check
            @value.mark
          end

          def echo(item : Tag) : Tag forall Tag
            item
          end

          def replace(item : Payload) : Payload forall Payload
            item
          end

          def qualified
            ::Away::Category::Tag
          end
        end

        class Envelope(T)
          def initialize(@item : T)
          end
        end

        struct Pair(K, V)
          def initialize(@left : K, @right : V)
          end
        end
      end
      CRYSTAL

    path = File.join(Dir.tempdir, "marmennill-lexical-#{Random::Secure.hex(8)}.cr")
    File.write(path, source)
    begin
      Marmennill::EnvironmentConfig.run
      uri = Marmennill::Utils.parse_file_uri(path)
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      result = Marmennill::Analysis.compile(server, uri, lib_path: File.join(Dir.current, "lib"), ignore_diagnostics: true).not_nil!
      early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
      index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
      compiled = Marmennill::Lightweight::Index.from_program(result.program)
      summary = Marmennill::Lightweight::Summary.from_result(result)
      queries = [
        Marmennill::Lightweight::Query.new(index, secondary: early),
        Marmennill::Lightweight::Query.new(compiled, summary, secondary: early),
        Marmennill::Lightweight::Query.new(compiled, summary, overlay: index, secondary: early),
      ]

      queries.each do |query|
        hover = ->(fragment : String, token : String) do
          row = source.lines.index!(&.includes?(fragment))
          col = source.lines[row].index!(token)
          value = Marmennill::Lightweight::Hover.hover(source, row, col, query, filename: path)
          value.try { |h| hover_value(h).split("```")[1].lines.skip(1).join("\n") }
        end
        hover.call("@item : T", "@item").should eq("@item : T")
        hover.call("@right : V", "@right").should eq("@right : V")
        hover.call("@value : Payload", "@value").should eq("@value : Payload")
        hover.call("@value : Payload", "Payload").should be_nil
        hover.call("def read", "read").should eq("# App::Box(Payload)\ndef read() : Payload")
        hover.call("@value.mark", "mark").should be_nil
        hover.call("def echo", "item").should eq("item : Tag")
        hover.call("def echo", "Tag").should be_nil
        hover.call("::Away::Category::Tag", "Tag").should eq("Away::Category")

        {"Int32", "Away::Payload", "Int32"}.each do |actual|
          owner = "App::Box(#{actual})"
          vars = query.instance_vars_for(owner)
          vars["@value"].should eq([actual])
          vars["@nested"].should eq(["Hash(String, Array(#{actual}))"])
          query.backing_ivar_types(owner, "@nested").should eq(vars["@nested"])
          query.methods_named(owner, "read", class_method: false).first.return_type.should eq(actual)
          query.methods_named(owner, "replace", class_method: false).first.return_type.should eq("Payload")
        end
        query.instance_vars_for("App::Box(Payload)")["@nested"].should eq(["Hash(String, Array(Payload))"])
        {"@value : Payload", "@value.mark", "def echo"}.each do |fragment|
          row = source.lines.index!(&.includes?(fragment))
          col = source.lines[row].index!(fragment == "def echo" ? "Tag" : "@value")
          targets = Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, col, query, filename: path)
          targets.try(&.empty?).should_not be_false
        end
      end
    ensure
      File.delete?(path)
    end
  end

  it "binds inherited initializers and collection receivers without changing template declarations" do
    source = <<-CRYSTAL
      abstract class Resource
        def close
          return if @closed
          @closed = true
        end

        def closed? : Bool
          @closed
        end
      end

      class Lost(Item)
        def initialize(@resource : Item)
          @resource.close
        end
      end

      class ConnectionLost < Lost(Resource)
      end

      class Pool(Item)
        @total = [] of Item

        def checkout : Item
          @total.first
        end

        def dispose
          @total.each &.close
        end

        def release(resource : Item)
          resource.closed?
        rescue Lost(Item)
        end
      end

      class Cache(T)
        @contents = {} of String => T

        def copies : Array(Hash(String, T))
          [@contents]
        end

        def each_value(&)
          @contents.each { |_, value| yield value }
        end
      end

      class Client
        @pool : Pool(Resource)
        @cache = Cache(Resource).new

        def initialize
          @pool = Pool(Resource).new
        end

        def run
          value = @pool.checkout
          @pool.release(value)
          @pool.dispose
          snapshots = @cache.copies
          @cache.each_value &.close
        end
      end
      CRYSTAL

    path = File.join(Dir.tempdir, "marmennill-owners-#{Random::Secure.hex(8)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    File.write(path, source)
    begin
      prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
      summary = Marmennill::Lightweight::Summary.new
      cache = Marmennill::Lightweight::SummaryType.new("Cache(T)")
      cache.instance_vars["@contents"] = ["Hash(String, T)"]
      summary.types[cache.name] = cache
      query = member_hover_query(source, path, prelude, summary)
      hover = ->(fragment : String, token : String) do
        row = source.lines.index!(&.includes?(fragment))
        col = source.lines[row].index!(token)
        value = Marmennill::Lightweight::Hover.hover(source, row, col, query, filename: path)
        value.try { |h| hover_value(h).split("```")[1].lines.skip(1).join("\n") }
      end

      hover.call("def initialize(@resource", "@resource").should eq("@resource : Resource+")
      hover.call("@resource.close", "@resource").should eq("@resource : Resource+")
      hover.call("value = @pool", "value").should eq("value : Resource+")
      hover.call("@total.first", "@total").should eq("@total : Array(Item)")
      hover.call("@contents.each", "@contents").should eq("@contents : Hash(String, T)")
      hover.call("resource.closed?", "closed?").should eq("# Resource\ndef closed?() : Bool")
      hover.call("snapshots = @cache", "snapshots").should eq("snapshots : Array(Hash(String, Resource))")
      hover.call("snapshots = @cache", "copies").should eq("# Cache(Resource)\ndef copies() : Array(Hash(String, Resource))")
      query.methods_named("Cache(Resource)", "copies", class_method: false).first.return_type.should eq("Array(Hash(String, Resource+))")
      query.instance_var_types_for("Cache(Resource)", "@contents").should eq(["Hash(String, Resource+)"])
      query.instance_var_types_for("Cache(String)", "@contents").should eq(["Hash(String, String)"])
      cache.instance_vars["@contents"].should eq(["Hash(String, T)"])

      close = source.lines.index!(&.includes?("def close"))
      {"@resource.close", "@total.each", "@cache.each_value"}.each do |fragment|
        hover.call(fragment, "close").should eq("# Resource\ndef close() : Bool | Nil")
        row = source.lines.index!(&.includes?(fragment))
        line = source.lines[row]
        col = line.index!("close")
        targets, _ = Marmennill::Lightweight::Definitions.definitions_and_reason(source, uri, row, col, query, filename: path)
        targets.not_nil!.map(&.range.start.line).should eq([close])
        context = Marmennill::CompletionContext.detect(line, col + 2, nil).not_nil!
        items, _ = Marmennill::Lightweight::Completion.complete_and_reason(source, row, context, query, filename: path)
        items.not_nil!.any?(&.insert_text.==("close")).should be_true
      end
      row = source.lines.index!(&.includes?("@resource.close"))
      col = source.lines[row].index!("@resource")
      types = Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, col, query, filename: path)
      types.not_nil!.map(&.range.start.line).should eq([0])
    ensure
      File.delete?(path)
    end
  end

  it "replays selected inherited methods inside a collection without leaking the block receiver" do
    source = <<-CRYSTAL
      class Part
        def ping : Bool
          true
        end
      end

      class Crate(Element)
        def initialize(@item : Element)
        end

        def visit
          @item.ping
        end

        def unused
          @item.ping
        end
      end

      class Child < Crate(Part)
      end

      child = Child.new(Part.new)
      [child].each { |entry| entry.visit }
      CRYSTAL
    path = File.join(Dir.tempdir, "marmennill-collection.cr")
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    {"Child", "Crate(Part)", "Crate"}.each do |constructor|
      contents = source.sub("Child.new", "#{constructor}.new")
      query = member_hover_query(contents, path, prelude)
      visit = contents.lines.index!(&.includes?("def visit")) + 1
      unused = contents.lines.index!(&.includes?("def unused")) + 1
      col = contents.lines[visit].index!("ping")
      selected = Marmennill::Lightweight::Hover.hover(contents, visit, col, query, filename: path)
      selected.try { |h| hover_value(h).lines[1..2] }.should eq(["# Part", "def ping() : Bool"]), constructor
      Marmennill::Lightweight::Hover.hover(contents, unused, col, query, filename: path).should be_nil
    end

    template = source.partition("class Child").first
    {
      "class Child < Crate(Part)\nend\nclass Other < Crate(String)\nend",
      "class Child < Crate(Part)\n  def initialize\n    @item = Part.new\n  end\nend",
    }.each do |subclasses|
      contents = template + subclasses
      query = member_hover_query(contents, path, prelude)
      row = template.lines.index!(&.includes?("def initialize"))
      col = template.lines[row].index!("@item")
      item = Marmennill::Lightweight::Hover.hover(contents, row, col, query, filename: path)
      item.try { |h| hover_value(h).lines[1] }.should eq("@item : Element")
    end
  end
end

describe "Virtual value reads" do
  it "keeps a library field contract separate from a virtual getter result without an instantiated body" do
    source = <<-CRYSTAL
      abstract class Job
      end
      class Worker
        getter job
        def initialize(@job : Job)
        end
        def run
          consume(@job)
          consume(job)
        end
      end
      CRYSTAL
    path = "/tmp/jobs.cr"
    summary = Marmennill::Lightweight::Summary.new
    worker = Marmennill::Lightweight::SummaryType.new("Worker")
    worker.instance_vars["@job"] = ["Job+"]
    summary.types["Worker"] = worker
    {source, source + "\nclass MailJob < Job\nend\n"}.each_with_index do |text, index|
      query = member_hover_query(text, path, nil, summary)
      {"@job" => "@job : Job#{index == 0 ? "" : "+"}", "job" => "# Worker\ndef job() : Job+"}.each do |token, expected|
        row = text.lines.index!(&.includes?("consume(#{token})"))
        hover = Marmennill::Lightweight::Hover.hover(text, row, text.lines[row].index!(token), query, filename: path)
        hover.try(&.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n")).should eq(expected)
      end
    end
    worker.instance_vars["@job"].should eq(["Job+"])
  end

  it "narrows an abstract struct block argument and preserves written return types" do
    source = <<-CRYSTAL
      abstract struct Frame
      end
      struct Packet < Frame
      end
      struct Header < Frame
      end
      abstract struct Empty
      end
      abstract class Item
        abstract def next_item : Item
        def read
          current = next_item
          consume(current)
        end
      end
      class Stream
        def each_frame(& : Frame ->)
        end
      end
      def process(stream : Stream)
        stream.each_frame do |frame|
          observe(frame)
          kind = frame.class
          case frame
          when Packet
            publish(frame)
            concrete = frame.class
          when Header
            decode(frame)
          end
        end
      rescue error : Exception
        report(error)
      end
      CRYSTAL
    path = "/tmp/virtual_values.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    query.virtual_type_name("Empty").should eq("Empty")
    lines = source.lines
    {
      {"next_item : Item", "Item", "Item"},
      {"current = next_item", "next_item", "# Item\ndef next_item() : Item+"},
      {"consume(current)", "current", "current : Item+"},
      {"observe(frame)", "frame", "frame : Frame+"},
      {"kind = frame.class", "class", "# Object\ndef class() : Frame+.class"},
      {"kind = frame.class", "kind", "kind : Frame+.class"},
      {"publish(frame)", "frame", "frame : Packet"},
      {"concrete = frame.class", "class", "# Object\ndef class() : Packet.class"},
      {"decode(frame)", "frame", "frame : Header"},
      {"error : Exception", "Exception", "Exception.class"},
      {"report(error)", "error", "error : Exception+"},
    }.each do |fragment, name, expected|
      row = lines.index!(&.includes?(fragment))
      column = lines[row].index!(name)
      hover = Marmennill::Lightweight::Hover.hover(source, row, column, query, filename: path)
      hover.try(&.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n")).should eq(expected)
    end
  end

  it "formats union, overload, class, macro, and top-level method hovers as valid Crystal syntax" do
    source = <<-CRYSTAL
      class Dog
        def speak : String
          "woof"
        end
      end

      class Cat
        def speak : String
          "meow"
        end
      end

      class Printer
        def print(x : Int32) : Nil
        end

        def print(x : String) : Nil
        end

        def self.version : String
          "1"
        end

        macro tag(name)
        end
      end

      def top_helper(x : Int32) : String
        x.to_s
      end

      def demo(pet : Dog | Cat, printer : Printer, unknown)
        pet.speak
        printer.print(unknown)
        Printer.version
        Printer.tag(ok)
        top_helper(1)
      end
      CRYSTAL
    query = build_syntax_hover_query(source)
    lines = source.lines
    code_block = ->(fragment : String, token : String) do
      row = lines.index!(&.includes?(fragment))
      col = lines[row].rindex!(token)
      hover = Marmennill::Lightweight::Hover.hover(source, row, col, query).not_nil!
      hover_value(hover).split("```")[1].lines.skip(1)
    end

    code_block.call("pet.speak", "speak").should eq([
      "# Dog",
      "def speak() : String",
      "# Cat",
      "def speak() : String",
    ])
    code_block.call("printer.print(unknown)", "print").should eq([
      "# Printer",
      "def print(x : Int32) : Nil",
      "def print(x : String) : Nil",
    ])
    code_block.call("Printer.version", "version").should eq([
      "# Printer",
      "def self.version() : String",
    ])
    code_block.call("Printer.tag(ok)", "tag").should eq([
      "# Printer",
      "macro tag(name)",
    ])
    code_block.call("top_helper(1)", "top_helper").should eq([
      "def top_helper(x : Int32) : String",
    ])
  end
end

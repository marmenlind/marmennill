require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::TypeDefinition do
  it "navigates unwitnessed positional rest bindings without inferring a tuple shape" do
    source = <<-'CRYSTAL'
      struct Tuple
      end
      class Wrapper
        struct Tuple
        end
        def pack(head, *parts : Int32, **options)
          forward(*parts)
          visit { |parts| consume(parts) }
          visit { consume(parts) }
          forward(parts: parts)
          parts = transform(parts)
          consume(parts)
        end
        def replace(*values)
          values = Wrapper.new
          values
        end
        def ordinary(parts, *, label)
          consume(parts, label)
        end
        def keywords(**parts)
          consume(parts)
        end
      end
      CRYSTAL
    file = File.join(Dir.tempdir, "rest_navigation.cr")
    uri = Marmennill::Utils.parse_file_uri(file)
    query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_source(source, file).not_nil!)
    lines = source.lines
    targets = ->(row : Int32, token : String) {
      column = lines[row].index!(token)
      locations = Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, column, query, filename: file)
      locations.try(&.map(&.range.start.line)) || [] of Int32
    }

    {5, 6, 8}.each do |row|
      targets.call(row, "parts").should eq([0]), lines[row]
      Marmennill::Lightweight::Hover.hover(source, row, lines[row].index!("parts"), query, filename: file).should be_nil
    end
    {9, 10}.each do |row|
      targets.call(row, "parts)").should eq([0]), lines[row]
      targets.call(row, "parts").should be_empty, lines[row]
    end
    { {5, "head"}, {5, "options"}, {7, "parts"}, {7, "parts)"}, {11, "parts"},
     {17, "parts"}, {17, "label"}, {18, "parts"}, {20, "parts"}, {21, "parts"} }.each do |row, token|
      targets.call(row, token).should be_empty, lines[row]
    end
    targets.call(13, "values").should eq([0])
    targets.call(14, "values").should eq([2])
    targets.call(15, "values").should eq([2])
  end

  it "includes reachable generic reopenings without crossing namespaces or request scope" do
    root = File.join(Dir.tempdir, "tdef_reopenings_#{Random::Secure.hex(4)}")
    Dir.mkdir(root)
    files = {
      "main.cr"       => "def use(params : Hash(String, String))\n  params\nend\n",
      "hash.cr"       => "class Hash(K, V)\nend\n",
      "json_hash.cr"  => "class Hash\nend\n",
      "unused.cr"     => "class Hash\nend\n",
      "other_hash.cr" => "module Other\n  class Hash(K, V)\n  end\nend\n",
    }
    files.each { |name, source| File.write(File.join(root, name), source) }
    begin
      main_file = File.join(root, "main.cr")
      hash_file = File.join(root, "hash.cr")
      json_file = File.join(root, "json_hash.cr")
      indexes = ["hash.cr", "json_hash.cr", "unused.cr", "other_hash.cr"].map do |name|
        path = File.join(root, name)
        Marmennill::Lightweight::Index.from_source(files[name], path).not_nil!
      end
      secondary = Marmennill::Lightweight::Index.merge(indexes)
      primary = Marmennill::Lightweight::Index.from_source(files["main.cr"], main_file).not_nil!
      query = Marmennill::Lightweight::Query.new(primary, secondary: secondary)
      source = files["main.cr"]
      line = source.lines(chomp: false).index(&.strip.==("params")).not_nil!
      column = source.lines(chomp: false)[line].index("params").not_nil!
      scope = -> { Set{json_file} }
      declarations = query.type_declarations("Hash(String, String)", scope).not_nil!
      declarations.map(&.location.original_filename).should eq([json_file])

      locations = Marmennill::Lightweight::TypeDefinition.type_definitions(
        source, Marmennill::Utils.parse_file_uri(main_file), line, column, query, scope, filename: main_file
      ).not_nil!

      paths = locations.map { |location| Marmennill::Utils.uri_to_path(location.uri) }
      paths.sort.should eq([hash_file, json_file].sort)
      paths.uniq.size.should eq(2)
    ensure
      files.each_key do |name|
        path = File.join(root, name)
        File.delete(path) if File.exists?(path)
      end
      Dir.delete(root) if Dir.exists?(root)
    end
  end

  it "follows the 7-row cursor-to-target contract (aliases, generics, unions, literals, strings)" do
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    src = <<-'CRYSTAL'
    struct RecordA
      getter key : String
      def initialize(@key : String)
      end
    end

    struct RecordB
      getter total : Int64
      def initialize(@total : Int64)
      end
    end

    class BaseNode
    end

    class SubNode < BaseNode
    end

    alias Payload = RecordA | RecordB

    def inspect_vals(p : Payload, items : Array(RecordA), node : BaseNode, count : Int32?)
      num = 42
      flag = true
      label = "hello"
      nothing = nil
      p
    end
    CRYSTAL

    file = File.join(Dir.tempdir, "tdef_contract_#{Random::Secure.hex(4)}.cr")
    File.write(file, src)
    begin
      uri = Marmennill::Utils.parse_file_uri(file)
      idx = Marmennill::Lightweight::Index.from_source(src, file).not_nil!
      query = Marmennill::Lightweight::Query.new(idx, secondary: prelude)
      lines = src.lines(chomp: false)

      # Row 1: written alias name (`alias Payload = ...`) -> alias declaration line
      alias_line = lines.index(&.includes?("alias Payload")).not_nil!
      alias_col = lines[alias_line].index("Payload").not_nil!
      r_alias = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, alias_line, alias_col, query, filename: file).not_nil!
      r_alias.map(&.range.start.line).should eq([alias_line])

      # Row 2: value read of alias (`p` inside body) -> underlying arms RecordA & RecordB
      use_line = lines.index(&.strip.==("p")).not_nil!
      use_col = lines[use_line].index("p").not_nil!
      rec_a_line = lines.index(&.includes?("struct RecordA")).not_nil!
      rec_b_line = lines.index(&.includes?("struct RecordB")).not_nil!
      r_val = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, use_line, use_col, query, filename: file).not_nil!
      r_val.map(&.range.start.line).sort.should eq([rec_a_line, rec_b_line].sort)

      # Row 3: Array(RecordA) -> clicking Array jumps to stdlib Array, clicking RecordA jumps to RecordA
      sig_line = lines.index(&.includes?("def inspect_vals")).not_nil!
      arr_col = lines[sig_line].index("Array").not_nil!
      rec_col = lines[sig_line].index("RecordA").not_nil!
      r_arr = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, sig_line, arr_col, query, filename: file).not_nil!
      r_arr.any? { |l| l.uri.ends_with?("array.cr") }.should be_true
      r_rec = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, sig_line, rec_col, query, filename: file).not_nil!
      r_rec.map(&.range.start.line).should eq([rec_a_line])

      # Row 5: Int32? (`count`) -> Int32 (Nil stripped) vs `nothing = nil` -> Nil
      count_col = lines[sig_line].index("count").not_nil!
      r_nilable = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, sig_line, count_col, query, filename: file).not_nil!
      r_nilable.any? { |l| l.uri.ends_with?("nil.cr") }.should be_false
      r_nilable.any? { |l| l.uri.ends_with?("primitives.cr") || l.uri.ends_with?("int.cr") }.should be_true

      nil_line = lines.index(&.includes?("nothing = nil")).not_nil!
      nil_col = lines[nil_line].index("nil").not_nil!
      r_nil = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, nil_line, nil_col, query, filename: file).not_nil!
      r_nil.any? { |l| l.uri.ends_with?("nil.cr") }.should be_true

      # Row 6: numeric/bool literals -> stdlib Int32 / Bool; string/comment -> []
      num_line = lines.index(&.includes?("num = 42")).not_nil!
      num_col = lines[num_line].index("42").not_nil!
      r_num = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, num_line, num_col, query, filename: file).not_nil!
      r_num.any? { |l| l.uri.ends_with?("int.cr") || l.uri.ends_with?("primitives.cr") }.should be_true

      str_line = lines.index(&.includes?("hello")).not_nil!
      str_col = lines[str_line].index("hello").not_nil!
      r_str = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, str_line, str_col, query, filename: file).not_nil!
      r_str.should be_empty
    ensure
      File.delete(file) if File.exists?(file)
    end
  end

  it "resolves ivars, locals, and self-calls in files with string interpolations and skips unbound generic constants" do
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    src = <<-'CRYSTAL'
    struct Money
      getter cents : Int64

      def initialize(@cents : Int64)
      end

      def formatted : String
        "#{@cents} cents"
      end

      def doubled : Money
        helper_double(self)
      end

      private def helper_double(other : Money) : Money
        Money.new(@cents + other.cents)
      end
    end

    class Box(T)
      def initialize(@value : T)
      end
    end
    CRYSTAL

    file = File.join(Dir.tempdir, "tdef_interp_#{Random::Secure.hex(4)}.cr")
    File.write(file, src)
    begin
      uri = Marmennill::Utils.parse_file_uri(file)
      idx = Marmennill::Lightweight::Index.from_source(src, file).not_nil!
      query = Marmennill::Lightweight::Query.new(idx, secondary: prelude)
      lines = src.lines(chomp: false)

      money_line = lines.index(&.includes?("struct Money")).not_nil!

      # Ivar in initialize inside a file containing string interpolation
      init_line = lines.index(&.includes?("def initialize(@cents")).not_nil!
      init_ivar_col = lines[init_line].index("@cents").not_nil!
      r_ivar = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, init_line, init_ivar_col, query, filename: file).not_nil!
      r_ivar.any? { |l| l.uri.ends_with?("int.cr") || l.uri.ends_with?("primitives.cr") }.should be_true

      # Local/parameter `other` inside a file containing string interpolation
      add_line = lines.index(&.includes?("Money.new(@cents + other.cents)")).not_nil!
      other_col = lines[add_line].index("other").not_nil!
      r_local = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, add_line, other_col, query, filename: file).not_nil!
      r_local.map(&.range.start.line).should eq([money_line])

      # Bare self-call `helper_double`
      call_line = lines.index(&.includes?("helper_double(self)")).not_nil!
      call_col = lines[call_line].index("helper_double").not_nil!
      r_self_call = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, call_line, call_col, query, filename: file).not_nil!
      r_self_call.map(&.range.start.line).should eq([money_line])

      # Unbound generic type param `@value : T` should NOT jump to String::Grapheme::Property::T
      box_line = lines.index(&.includes?("def initialize(@value")).not_nil!
      val_col = lines[box_line].index("@value").not_nil!
      r_generic = Marmennill::Lightweight::TypeDefinition.type_definitions(src, uri, box_line, val_col, query, filename: file)
      if r_generic
        r_generic.any? { |l| l.uri.includes?("grapheme/properties.cr") }.should be_false
      end
    ensure
      File.delete(file) if File.exists?(file)
    end
  end
end

require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/definitions"
require "../../src/marmennill/lightweight/hover"
require "../../src/marmennill/lightweight/completion"
require "../../src/marmennill/lightweight/signature_help"
require "../../src/marmennill/lightweight/prelude_index"

private def build_constructor_queries(source : String, path : String, *, secondary : Marmennill::Lightweight::Index? = nil)
  source_index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
  cold_query = Marmennill::Lightweight::Query.new(source_index, secondary: secondary)

  Marmennill::EnvironmentConfig.run
  server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
  File.write(path, source)
  begin
    result = Marmennill::Analysis.compile(
      server,
      Marmennill::Utils.parse_file_uri(path),
      lib_path: File.join(Dir.current, "lib"),
      top_level: true,
      ignore_diagnostics: true,
    ).not_nil!
    compiled_index = Marmennill::Lightweight::Index.from_program(result.program)
    summary = Marmennill::Lightweight::Summary.from_result(result)
    compiled_query = Marmennill::Lightweight::Query.new(compiled_index, summary: summary, secondary: secondary)
    {cold_query, compiled_query}
  ensure
    File.delete(path) if File.exists?(path)
  end
end

private def dot_completion_items(source : String, line_number : Int32, col : Int32, query : Marmennill::Lightweight::Query)
  line = source.lines(chomp: false)[line_number]
  context = Marmennill::CompletionContext.detect(line, col, ".").not_nil!
  Marmennill::Lightweight::Completion.complete(source, line_number, context, query) || [] of LSP::CompletionItem
end

describe "Crystal constructor synthesis, inheritance, and generic new typing" do
  it "coexists explicit self.new and initialize across positional and keyword-differentiated overloads" do
    path = File.join(Dir.tempdir, "ctor-coexist-#{Random::Secure.hex(8)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    source = <<-CRYSTAL
      class Product
        def self.new(value : Int32) : Symbol
          :int
        end

        def initialize(text : String)
          @text = text
        end
      end

      class Choice
        def self.new(*, number : Int32) : Symbol
          :number
        end

        def initialize(*, count : Int32)
          @count = count
        end
      end

      def demo
        sym = Product.new(42)
        prod = Product.new("text")
        sym
        prod
        a = Choice.new(number: 1)
        b = Choice.new(count: 1)
        a
        b
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    prod_self_new_line = lines.index! { |l| l.includes?("def self.new(value : Int32)") }
    prod_init_line = lines.index! { |l| l.includes?("def initialize(text : String)") }
    choice_self_new_line = lines.index! { |l| l.includes?("def self.new(*, number : Int32)") }
    choice_init_line = lines.index! { |l| l.includes?("def initialize(*, count : Int32)") }

    prod_int_line = lines.index! { |l| l.includes?("Product.new(42)") }
    prod_str_line = lines.index! { |l| l.includes?("Product.new(\"text\")") }
    choice_num_line = lines.index! { |l| l.includes?("Choice.new(number: 1)") }
    choice_cnt_line = lines.index! { |l| l.includes?("Choice.new(count: 1)") }
    sym_var_line = lines.index! { |l| l.strip == "sym" }
    prod_var_line = lines.index! { |l| l.strip == "prod" }

    cold_query, compiled_query = build_constructor_queries(source, path)
    {cold_query, compiled_query}.each do |query|
      prod_int_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, prod_int_line, lines[prod_int_line].index("new").not_nil!, query).not_nil!
      prod_int_defs.map(&.range.start.line).should eq([prod_self_new_line])

      prod_str_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, prod_str_line, lines[prod_str_line].index("new").not_nil!, query).not_nil!
      prod_str_defs.map(&.range.start.line).should eq([prod_init_line])

      prod_int_hover = Marmennill::Lightweight::Hover.hover(source, prod_int_line, lines[prod_int_line].index("new").not_nil!, query).not_nil!
      prod_int_hover.contents.as(LSP::MarkupContent).value.should contain("# Product\ndef self.new(value : Int32) : Symbol")

      prod_str_hover = Marmennill::Lightweight::Hover.hover(source, prod_str_line, lines[prod_str_line].index("new").not_nil!, query).not_nil!
      prod_str_hover.contents.as(LSP::MarkupContent).value.should contain("# Product\ndef self.new(text : String) : Product")

      sym_hover = Marmennill::Lightweight::Hover.hover(source, sym_var_line, lines[sym_var_line].index("sym").not_nil!, query).not_nil!
      sym_hover.contents.as(LSP::MarkupContent).value.should contain("sym : Symbol")

      prod_hover = Marmennill::Lightweight::Hover.hover(source, prod_var_line, lines[prod_var_line].index("prod").not_nil!, query).not_nil!
      prod_hover.contents.as(LSP::MarkupContent).value.should contain("prod : Product")

      choice_num_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, choice_num_line, lines[choice_num_line].index("new").not_nil!, query).not_nil!
      choice_num_defs.map(&.range.start.line).should eq([choice_self_new_line])

      choice_cnt_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, choice_cnt_line, lines[choice_cnt_line].index("new").not_nil!, query).not_nil!
      choice_cnt_defs.map(&.range.start.line).should eq([choice_init_line])

      choice_num_hover = Marmennill::Lightweight::Hover.hover(source, choice_num_line, lines[choice_num_line].index("new").not_nil!, query).not_nil!
      choice_num_hover.contents.as(LSP::MarkupContent).value.should contain(" : Symbol")

      choice_cnt_hover = Marmennill::Lightweight::Hover.hover(source, choice_cnt_line, lines[choice_cnt_line].index("new").not_nil!, query).not_nil!
      choice_cnt_hover.contents.as(LSP::MarkupContent).value.should contain(" : Choice")

      sig_num = Marmennill::Lightweight::SignatureHelp.help(source, choice_num_line, lines[choice_num_line].index("number:").not_nil!, query).not_nil!
      sig_labels = sig_num.signatures.map(&.label)
      sig_labels.should contain("new(*, number : Int32) : Symbol")
      sig_labels.should contain("new(*, count : Int32) : Choice")

      comp_source = source.sub("Product.new(42)", "Product.")
      prod_items = dot_completion_items(comp_source, prod_int_line, comp_source.lines(chomp: false)[prod_int_line].index("Product.").not_nil! + "Product.".size, query)
      prod_details = prod_items.select { |i| i.insert_text == "new" }.compact_map(&.detail)
      prod_details.should contain("Product.new(value : Int32) : Symbol")
      prod_details.should contain("Product.new(text : String) : Product")

      choice_comp = source.sub("Choice.new(number: 1)", "Choice.")
      choice_items = dot_completion_items(choice_comp, choice_num_line, choice_comp.lines(chomp: false)[choice_num_line].index("Choice.").not_nil! + "Choice.".size, query)
      choice_details = choice_items.select { |i| i.insert_text == "new" }.compact_map(&.detail)
      choice_details.should contain("Choice.new(*, number : Int32) : Symbol")
      choice_details.should contain("Choice.new(*, count : Int32) : Choice")
    end
  end

  it "synthesizes every initialize overload without truncation" do
    path = File.join(Dir.tempdir, "ctor-multi-#{Random::Secure.hex(8)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    source = <<-CRYSTAL
      class Multi
        def initialize
          @tag = "empty"
        end

        def initialize(n : Int32)
          @tag = n.to_s
        end

        def initialize(s : String)
          @tag = s
        end

        def self.new(flag : Bool) : Symbol
          flag ? :yes : :no
        end
      end

      def demo
        Multi.new
        Multi.new(1)
        Multi.new("hi")
        Multi.new(true)
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    init0 = lines.index! { |l| l.strip == "def initialize" }
    init1 = lines.index! { |l| l.includes?("def initialize(n : Int32)") }
    init2 = lines.index! { |l| l.includes?("def initialize(s : String)") }
    self_new = lines.index! { |l| l.includes?("def self.new(flag : Bool)") }

    call0 = lines.index! { |l| l.strip == "Multi.new" }
    call1 = lines.index! { |l| l.strip == "Multi.new(1)" }
    call2 = lines.index! { |l| l.strip == "Multi.new(\"hi\")" }
    call3 = lines.index! { |l| l.strip == "Multi.new(true)" }

    cold_query, compiled_query = build_constructor_queries(source, path)
    {cold_query, compiled_query}.each do |query|
      Marmennill::Lightweight::Definitions.definitions(source, uri, call0, lines[call0].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([init0])
      Marmennill::Lightweight::Definitions.definitions(source, uri, call1, lines[call1].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([init1])
      Marmennill::Lightweight::Definitions.definitions(source, uri, call2, lines[call2].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([init2])
      Marmennill::Lightweight::Definitions.definitions(source, uri, call3, lines[call3].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([self_new])
    end
  end

  it "follows Crystal MRO include precedence, qualified inherited paths, and own-initialize shadowing" do
    dir = File.join(Dir.tempdir, "ctor-mro-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(dir)
    mods_path = File.join(dir, "mods.cr")
    main_path = File.join(dir, "main.cr")
    mods_source = <<-CRYSTAL
      module WithNumber
        def initialize(value : Int32)
          @value = value
        end
      end

      module WithText
        def initialize(text : String)
          @text = text
        end
      end

      module Catalog
        class Record
          def initialize(code : Int32)
            @code = code
          end
        end
      end

      module Imports
        include Catalog
      end

      module First
        class Item
          def first_only : Int32
            1
          end
        end
      end

      module Second
        class Item
          def second_only : Int32
            2
          end
        end
      end

      class ParentExplicit
        def self.new(s : String) : Symbol
          :parent
        end

        def initialize(n : Int32)
          @n = n
        end
      end
    CRYSTAL

    main_source = <<-CRYSTAL
      require "./mods"

      class Combined
        include WithNumber
        include WithText
      end

      class Reversed
        include WithText
        include WithNumber
      end

      class Own
        include WithText

        def initialize(flag : Bool)
          @flag = flag
          @text = ""
        end
      end

      class Receipt < Imports::Record
      end

      module Shelf
        include First
        include Second
      end

      class ChildWithInit < ParentExplicit
        def initialize(flag : Bool)
          @flag = flag
          @n = 0
        end
      end

      class ChildWithExplicit < ParentExplicit
        def self.new(f : Float64) : Char
          'f'
        end
      end

      def demo
        Combined.new("text")
        Reversed.new(1)
        Own.new(true)
        Receipt.new(9)
        Shelf::Item.new.second_only
        ChildWithInit.new(true)
        ChildWithExplicit.new(1)
        ChildWithExplicit.new("a")
        ChildWithExplicit.new(1.5)
      end
    CRYSTAL

    File.write(mods_path, mods_source)
    File.write(main_path, main_source)
    begin
      mods_lines = mods_source.lines(chomp: false)
      main_lines = main_source.lines(chomp: false)
      main_uri = Marmennill::Utils.parse_file_uri(main_path)

      with_num_line = mods_lines.index! { |l| l.includes?("def initialize(value : Int32)") }
      with_txt_line = mods_lines.index! { |l| l.includes?("def initialize(text : String)") }
      catalog_init_line = mods_lines.index! { |l| l.includes?("def initialize(code : Int32)") }
      second_item_line = mods_lines.index! { |l| l.includes?("def second_only") } - 1
      parent_self_new_line = mods_lines.index! { |l| l.includes?("def self.new(s : String)") }
      parent_init_line = mods_lines.index! { |l| l.includes?("def initialize(n : Int32)") }
      own_init_line = main_lines.index! { |l| l.includes?("def initialize(flag : Bool)") }

      mods_idx = Marmennill::Lightweight::Index.from_source(mods_source, mods_path).not_nil!
      main_idx = Marmennill::Lightweight::Index.from_source(main_source, main_path).not_nil!
      cold_query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([mods_idx, main_idx]))

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      result = Marmennill::Analysis.compile(
        server,
        main_uri,
        lib_path: File.join(Dir.current, "lib"),
        top_level: true,
        ignore_diagnostics: true,
      ).not_nil!
      compiled_query = Marmennill::Lightweight::Query.new(
        Marmennill::Lightweight::Index.from_program(result.program),
        summary: Marmennill::Lightweight::Summary.from_result(result),
      )

      {cold_query, compiled_query}.each do |query|
        comb_line = main_lines.index! { |l| l.includes?("Combined.new(\"text\")") }
        comb_defs = Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, comb_line, main_lines[comb_line].index("new").not_nil!, query).not_nil!
        comb_defs.map { |d| {File.basename(Marmennill::Utils.uri_to_path(d.uri)), d.range.start.line} }.should eq([{"mods.cr", with_txt_line}])
        comb_hover = Marmennill::Lightweight::Hover.hover(main_source, comb_line, main_lines[comb_line].index("new").not_nil!, query).not_nil!
        comb_hover.contents.as(LSP::MarkupContent).value.should contain("# Combined\ndef self.new(text : String) : Combined")
        query.methods_named("Combined", "new", class_method: true).size.should eq(1)

        rev_line = main_lines.index! { |l| l.includes?("Reversed.new(1)") }
        rev_defs = Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, rev_line, main_lines[rev_line].index("new").not_nil!, query).not_nil!
        rev_defs.map { |d| {File.basename(Marmennill::Utils.uri_to_path(d.uri)), d.range.start.line} }.should eq([{"mods.cr", with_num_line}])

        own_line = main_lines.index! { |l| l.includes?("Own.new(true)") }
        own_defs = Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, own_line, main_lines[own_line].index("new").not_nil!, query).not_nil!
        own_defs.map(&.range.start.line).should eq([own_init_line])
        query.methods_named("Own", "new", class_method: true).size.should eq(1)

        rcpt_line = main_lines.index! { |l| l.includes?("Receipt.new(9)") }
        rcpt_defs = Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, rcpt_line, main_lines[rcpt_line].index("new").not_nil!, query).not_nil!
        rcpt_defs.map { |d| {File.basename(Marmennill::Utils.uri_to_path(d.uri)), d.range.start.line} }.should eq([{"mods.cr", catalog_init_line}])
        rcpt_hover = Marmennill::Lightweight::Hover.hover(main_source, rcpt_line, main_lines[rcpt_line].index("new").not_nil!, query).not_nil!
        rcpt_hover.contents.as(LSP::MarkupContent).value.should contain("# Receipt\ndef self.new(code : Int32) : Receipt")

        shelf_line = main_lines.index! { |l| l.includes?("Shelf::Item.new.second_only") }
        shelf_defs = Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, shelf_line, main_lines[shelf_line].index("Item").not_nil!, query).not_nil!
        shelf_defs.map { |d| {File.basename(Marmennill::Utils.uri_to_path(d.uri)), d.range.start.line} }.should eq([{"mods.cr", second_item_line}])

        query.methods_named("ChildWithInit", "new", class_method: true).map(&.return_type).should eq(["ChildWithInit"])

        ce_int_line = main_lines.index! { |l| l.includes?("ChildWithExplicit.new(1)") }
        ce_str_line = main_lines.index! { |l| l.includes?("ChildWithExplicit.new(\"a\")") }
        ce_flt_line = main_lines.index! { |l| l.includes?("ChildWithExplicit.new(1.5)") }
        Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, ce_int_line, main_lines[ce_int_line].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([parent_init_line])
        Marmennill::Lightweight::Definitions.definitions(main_source, main_uri, ce_str_line, main_lines[ce_str_line].index("new").not_nil!, query).not_nil!.map(&.range.start.line).should eq([parent_self_new_line])
        Marmennill::Lightweight::Hover.hover(main_source, ce_int_line, main_lines[ce_int_line].index("new").not_nil!, query).not_nil!.contents.as(LSP::MarkupContent).value.should contain(" : ChildWithExplicit")
        Marmennill::Lightweight::Hover.hover(main_source, ce_str_line, main_lines[ce_str_line].index("new").not_nil!, query).not_nil!.contents.as(LSP::MarkupContent).value.should contain(" : Symbol")
        Marmennill::Lightweight::Hover.hover(main_source, ce_flt_line, main_lines[ce_flt_line].index("new").not_nil!, query).not_nil!.contents.as(LSP::MarkupContent).value.should contain(" : Char")
      end
    ensure
      File.delete(mods_path) if File.exists?(mods_path)
      File.delete(main_path) if File.exists?(main_path)
      Dir.delete(dir) if Dir.exists?(dir)
    end
  end

  it "specializes generic constructors, generic inheritance, and qualified generic arguments" do
    path = File.join(Dir.tempdir, "ctor-generic-#{Random::Secure.hex(8)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    source = <<-CRYSTAL
      class Parent(T)
        def initialize(@value : T)
        end

        def self.new(a : T, b : String) : Symbol
          :sym
        end
      end

      class Child < Parent(Int32)
      end

      module App
        class OperatorPolicy
        end

        class ParameterStore(T)
          def initialize(@dir : String)
          end
        end

        class VHost
          def demo
            store = ParameterStore(OperatorPolicy).new("/tmp")
            store
          end
        end
      end

      def run
        Child.new(7)
        Child.new(7, "ok")
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    parent_init_line = lines.index! { |l| l.includes?("def initialize(@value : T)") }
    store_init_line = lines.index! { |l| l.includes?("def initialize(@dir : String)") }
    child_call_line = lines.index! { |l| l.includes?("Child.new(7)") }
    store_call_line = lines.index! { |l| l.includes?("ParameterStore(OperatorPolicy).new") }
    store_var_line = lines.index! { |l| l.strip == "store" }

    cold_query, compiled_query = build_constructor_queries(source, path)
    {cold_query, compiled_query}.each do |query|
      child_ctors = query.methods_named("Child", "new", class_method: true)
      child_ctors.size.should eq(2)

      sig = Marmennill::Lightweight::SignatureHelp.help(source, child_call_line, lines[child_call_line].index("7").not_nil!, query).not_nil!
      sig.signatures.map(&.label).should contain("new(value : Int32) : Child")
      sig.signatures.map(&.label).should contain("new(a : Int32, b : String) : Symbol")

      child_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, child_call_line, lines[child_call_line].index("new").not_nil!, query).not_nil!
      child_defs.map(&.range.start.line).should eq([parent_init_line])

      child_hover = Marmennill::Lightweight::Hover.hover(source, child_call_line, lines[child_call_line].index("new").not_nil!, query).not_nil!
      child_hover.contents.as(LSP::MarkupContent).value.should contain("# Child\ndef self.new(value : Int32) : Child")

      store_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, store_call_line, lines[store_call_line].index("new").not_nil!, query).not_nil!
      store_defs.map(&.range.start.line).should eq([store_init_line])

      store_hover = Marmennill::Lightweight::Hover.hover(source, store_call_line, lines[store_call_line].index("new").not_nil!, query).not_nil!
      store_hover.contents.as(LSP::MarkupContent).value.should contain("# App::ParameterStore(App::OperatorPolicy)\ndef self.new(dir : String) : App::ParameterStore(App::OperatorPolicy)")

      store_var_hover = Marmennill::Lightweight::Hover.hover(source, store_var_line, lines[store_var_line].index("store").not_nil!, query).not_nil!
      store_var_hover.contents.as(LSP::MarkupContent).value.should contain("store : App::ParameterStore(App::OperatorPolicy)")
    end
  end

  it "resolves global :: paths, aliases, case/when branches, external labels, and stdlib generic constructors" do
    Marmennill::EnvironmentConfig.run
    early = Marmennill::Lightweight::PreludeIndex.available[0].not_nil!
    path = File.join(Dir.tempdir, "ctor-misc-#{Random::Secure.hex(8)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    source = <<-CRYSTAL
      module GlobalPkg
        class Table
          def initialize(val : Int32)
            @val = val
          end
        end

        alias Arguments = Table
      end

      class Parcel
        def initialize(code value : Int32)
          @code = value
        end

        def initialize(code : Int32, label : String)
          @code = code
        end

        def initialize(code : String)
          @code = code.size
        end
      end

      def demo(tag : Int32)
        ::GlobalPkg::Arguments.new(1)
        Parcel.new(code: 5)
        Array(String).new(0)
        Array(URI).new
        Atomic(UInt64).new(0_u64)
        case tag
        when 1
          Bytes.new(4)
        end
      end
    CRYSTAL

    lines = source.lines(chomp: false)
    table_init_line = lines.index! { |l| l.includes?("def initialize(val : Int32)") }
    parcel_ext_line = lines.index! { |l| l.includes?("def initialize(code value : Int32)") }
    global_call_line = lines.index! { |l| l.includes?("::GlobalPkg::Arguments.new(1)") }
    parcel_call_line = lines.index! { |l| l.includes?("Parcel.new(code: 5)") }
    arr_str_line = lines.index! { |l| l.includes?("Array(String).new(0)") }
    arr_uri_line = lines.index! { |l| l.includes?("Array(URI).new") }
    atomic_line = lines.index! { |l| l.includes?("Atomic(UInt64).new(0_u64)") }
    bytes_line = lines.index! { |l| l.includes?("Bytes.new(4)") }

    cold_query, compiled_query = build_constructor_queries(source, path, secondary: early)
    {cold_query, compiled_query}.each do |query|
      global_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, global_call_line, lines[global_call_line].index("new").not_nil!, query).not_nil!
      global_defs.map(&.range.start.line).should eq([table_init_line])

      global_hover = Marmennill::Lightweight::Hover.hover(source, global_call_line, lines[global_call_line].index("new").not_nil!, query).not_nil!
      global_hover.contents.as(LSP::MarkupContent).value.should contain("# GlobalPkg::Table\ndef self.new(val : Int32) : GlobalPkg::Table")

      parcel_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, parcel_call_line, lines[parcel_call_line].index("new").not_nil!, query).not_nil!
      parcel_defs.map(&.range.start.line).should eq([parcel_ext_line])

      arr_str_hover = Marmennill::Lightweight::Hover.hover(source, arr_str_line, lines[arr_str_line].index("new").not_nil!, query).not_nil!
      arr_str_hover.contents.as(LSP::MarkupContent).value.should contain("# Array(String)\ndef self.new(initial_capacity : Int) : Array(String)")

      arr_uri_hover = Marmennill::Lightweight::Hover.hover(source, arr_uri_line, lines[arr_uri_line].index("new").not_nil!, query).not_nil!
      arr_uri_hover.contents.as(LSP::MarkupContent).value.should contain("# Array(URI)\ndef self.new() : Array(URI)")

      atomic_hover = Marmennill::Lightweight::Hover.hover(source, atomic_line, lines[atomic_line].index("new").not_nil!, query).not_nil!
      atomic_hover.contents.as(LSP::MarkupContent).value.should contain("# Atomic(UInt64)\ndef self.new(value : UInt64) : Atomic(UInt64)")

      bytes_defs = Marmennill::Lightweight::Definitions.definitions(source, uri, bytes_line, lines[bytes_line].index("new").not_nil!, query).not_nil!
      bytes_defs.map { |d| {File.basename(Marmennill::Utils.uri_to_path(d.uri)), d.range.start.line + 1} }.should eq([{"slice.cr", 86}])
    end
  end

  it "synthesizes default argless new only when no ancestor defines initialize and no explicit self.new exists" do
    source = <<-CRYSTAL
      class Bare
      end

      class MissingSuper < UnknownParent
      end

      struct OnlyExplicit
        def self.new(x : String) : Symbol
          :ok
        end
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_source(source).not_nil!)
    bare_ctors = query.methods_named("Bare", "new", class_method: true)
    bare_ctors.size.should eq(1)
    bare_ctors.first.args.should be_empty
    bare_ctors.first.return_type.should eq("Bare")

    query.methods_named("MissingSuper", "new", class_method: true).should be_empty

    explicit_ctors = query.methods_named("OnlyExplicit", "new", class_method: true)
    explicit_ctors.size.should eq(1)
    explicit_ctors.first.return_type.should eq("Symbol")
  end
end

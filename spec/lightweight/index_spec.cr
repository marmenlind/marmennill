require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/query"

private def build_lightweight_index(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-index-#{Random::Secure.hex(8)}.cr")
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

describe Marmennill::Lightweight::Index do
  it "indexes lib declarations and C binding members from source" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      lib NativeSample
        struct Entry
          value : Int32
        end
        type Handle = Void*
        fun open(path : UInt8*) : Int32
      end
    CRYSTAL

    index.types["NativeSample"].kind.should eq(Marmennill::Lightweight::TypeKind::Lib)
    index.types["NativeSample"].subtypes.should contain("NativeSample::Entry")
    index.types["NativeSample"].subtypes.should contain("NativeSample::Handle")
    index.types["NativeSample"].methods.map(&.name).should contain("open")
    index.types["NativeSample::Entry"].kind.should eq(Marmennill::Lightweight::TypeKind::Struct)
    index.types["NativeSample::Handle"].kind.should eq(Marmennill::Lightweight::TypeKind::Alias)
  end

  it "replaces stale same-file type declarations with the dirty overlay" do
    open_path = "/tmp/marmennill-open-type.cr"
    other_path = "/tmp/marmennill-other-type.cr"
    opened = Marmennill::Lightweight::Index.from_source("class Edited\nend\nclass Edited\nend\n", open_path).not_nil!
    other = Marmennill::Lightweight::Index.from_source("class Edited\nend\n", other_path).not_nil!
    overlay = Marmennill::Lightweight::Index.from_source("class Edited\nend\n", open_path).not_nil!
    query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([opened, other]), overlay: overlay)

    declarations = query.type_declarations("Edited").not_nil!
    declarations.size.should eq(2)
    declarations.select { |entry| entry.location.filename == open_path }.map(&.location.line_number).should eq([1])
  end

  it "indexes and queries nested types and top-level methods from semantic results" do
    index = build_lightweight_index <<-CRYSTAL
      module Foo
        class Bar
          def baz(x : Int32) : String
            x.to_s
          end

          def self.make(name : String) : Foo::Bar
            new
          end
        end
      end

      def top_level(value : Bool) : Int32
        value ? 1 : 0
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(index)

    query.find_type("Foo::Bar").should_not be_nil
    query.subtypes_for("Foo").should contain("Foo::Bar")

    instance_methods = query.methods_for("Foo::Bar")
    instance_methods.map(&.name).should contain("baz")
    instance_methods.any?(&.macro).should be_false

    class_methods = query.methods_for("Foo::Bar", class_method: true)
    class_methods.map(&.name).should contain("make")

    query.top_level_methods.map(&.name).should contain("top_level")

    foo = index.types["Foo"]?
    foo.should_not be_nil
    foo.not_nil!.kind.should eq(Marmennill::Lightweight::TypeKind::Module)
    foo.not_nil!.subtypes.should contain("Foo::Bar")

    bar = index.types["Foo::Bar"]?
    bar.should_not be_nil
    bar = bar.not_nil!
    bar.kind.should eq(Marmennill::Lightweight::TypeKind::Class)

    baz = bar.methods.find { |method| method.name == "baz" && !method.class_method && !method.macro }
    baz.should_not be_nil
    baz = baz.not_nil!
    baz.return_type.should eq("String")
    baz.args.map(&.restriction).should eq(["Int32"])

    make = bar.methods.find { |method| method.name == "make" && method.class_method }
    make.should_not be_nil
    make = make.not_nil!
    make.return_type.should eq("Foo::Bar")
    make.args.map(&.restriction).should eq(["String"])

    top_level = index.top_level_methods.find(&.name.==("top_level"))
    top_level.should_not be_nil
    top_level.not_nil!.return_type.should eq("Int32")
    top_level.not_nil!.args.map(&.restriction).should eq(["Bool"])
  end

  it "indexes nested types from single-member source bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class Foo
        class Inner; end
      end
      class WithMethods
        def bar : Int32
          1
        end
      end
    CRYSTAL

    foo = index.types["Foo"]?
    foo.should_not be_nil
    foo.not_nil!.subtypes.should contain("Foo::Inner")
    index.types["Foo::Inner"]?.should_not be_nil

    with_methods = index.types["WithMethods"]?
    with_methods.should_not be_nil
    with_methods.not_nil!.methods.map(&.name).should contain("bar")
  end

  it "indexes accessor macros from source bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class User
        getter name : String
        property age : Int32
        getter? active : Bool
        class_property @@count : Int32
        setter raw
      end
    CRYSTAL

    user = index.types["User"]?.should_not be_nil

    getter = user.methods.find { |m| m.name == "name" && !m.class_method }
    getter.should_not be_nil
    getter.not_nil!.return_type.should eq("String")
    getter.not_nil!.args.should be_empty

    user.methods.map(&.name).should contain("age")
    user.methods.map(&.name).should contain("age=")
    user.methods.map(&.name).should contain("active?")

    class_getter = user.methods.find { |m| m.name == "count" && m.class_method }
    class_getter.should_not be_nil
    class_getter.not_nil!.return_type.should eq("Int32")

    setter = user.methods.find(&.name.==("raw="))
    setter.should_not be_nil
    setter.not_nil!.args.map(&.name).should eq(["value"])
  end

  it "keeps a handwritten reader over a generated getter without declaring the field it reads" do
    fields = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "fields.cr").not_nil!
      class Box(T)
        property value : Int32 = 0
        getter stored
        setter label : String = ""

        def initialize(@stored : T)
        end
      end
      CRYSTAL
    reader = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "reader.cr").not_nil!
      class Box(T)
        def value
          @stored
        end

        def label=(text : String)
          @label = text
        end
      end
      CRYSTAL

    [[fields, reader], [reader, fields]].each do |parts|
      query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge(parts))
      methods = query.methods_for("Box(String)")
      readers = methods.select(&.name.==("value"))
      readers.map(&.name_location.try(&.filename)).should eq(["reader.cr"])
      value = readers.first
      value.origin.accessor?.should be_false
      value.backing_ivar.should eq("@stored")
      value.return_type.should eq("String")
      methods.find(&.name.==("stored")).not_nil!.return_type.should eq("String")
      methods.find(&.name.==("value=")).not_nil!.args.first.restriction.should eq("Int32")
      methods.select(&.name.==("label=")).map(&.args.first.name).should eq(["text"])
    end
    fields.types["Box(T)"].methods_named("value").first.origin.accessor?.should be_true
    fields.types["Box(T)"].defines_var?("@value", class_var: false).should be_true
    reader.types["Box(T)"].defines_var?("@stored", class_var: false).should be_false
  end

  it "updates the declaration when an overlay replaces a class getter with a reader at the same position" do
    source = "class Counter\n  class_getter count\nend"
    edited = source.sub("class_getter count", "def self.count\n    @@count\n  end")
    base = Marmennill::Lightweight::Index.from_source(source, "counter.cr").not_nil!
    overlay = Marmennill::Lightweight::Index.from_source(edited, "counter.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(base, overlay: overlay)
    method = query.methods_named("Counter", "count", class_method: true).first

    method.origin.accessor?.should be_false
    method.name_location.try(&.column_number).should eq(12)
    method.backing_ivar.should eq("@@count")
    base.types["Counter"].defines_var?("@@count", class_var: true).should be_true
    overlay.types["Counter"].defines_var?("@@count", class_var: true).should be_false
  end

  it "indexes classes defined in macro bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module LSP
        macro finished
          class HoverRequest < RequestMessage(Hover?)
            property params : HoverParams
          end
        end
      end
    CRYSTAL

    hover = index.types["LSP::HoverRequest"]?.should_not be_nil
    hover.methods.map(&.name).should contain("params")
    hover.superclass.should eq("RequestMessage(Hover | ::Nil)")
  end

  it "types accessor initializers from their of-clause" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class Store
        getter entries = {} of String => Int32
        getter items = [] of String
        getter count = 42
      end
    CRYSTAL

    store = index.types["Store"]?.should_not be_nil

    entries = store.methods.find(&.name.==("entries"))
    entries.should_not be_nil
    entries.not_nil!.return_type.should eq("Hash(String, Int32)")
    store.ivars["@entries"]?.should eq(["Hash(String, Int32)"])

    items = store.methods.find(&.name.==("items"))
    items.should_not be_nil
    items.not_nil!.return_type.should eq("Array(String)")

    count = store.methods.find(&.name.==("count"))
    count.should_not be_nil
    count.not_nil!.return_type.should be_nil
    count.not_nil!.origin.accessor?.should be_true
    count.not_nil!.backing_ivar.should be_nil
  end

  it "indexes private and protected defs from source bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class User
        private def secret : String
          "s"
        end

        protected def helper(name : String) : Int32
          name.size
        end
      end
    CRYSTAL

    user = index.types["User"].should_not be_nil

    secret = user.methods.find(&.name.==("secret"))
    secret.should_not be_nil
    secret.not_nil!.return_type.should eq("String")

    helper = user.methods.find(&.name.==("helper"))
    helper.should_not be_nil
    helper.not_nil!.args.map(&.name).should eq(["name"])
  end

  it "indexes records as types with field getters from source bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module Compiler
        record Result, program : Program, node : ASTNode
      end
    CRYSTAL

    result = index.types["Compiler::Result"]?.should_not be_nil
    result.kind.should eq(Marmennill::Lightweight::TypeKind::Struct)

    node = result.methods.find(&.name.==("node"))
    node.should_not be_nil
    node.not_nil!.origin.accessor?.should be_true
    node.not_nil!.return_type.should eq("ASTNode")
    node.not_nil!.args.should be_empty

    program = result.methods.find(&.name.==("program"))
    program.should_not be_nil
    program.not_nil!.return_type.should eq("Program")
  end

  it "indexes aliases inside module and class bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module Dispatcher
        alias Handler = Proc(String, URI, String)

        class Registry
          alias Item = Hash(String, Int32)
        end
      end
    CRYSTAL

    handler = index.types["Dispatcher::Handler"]?.should_not be_nil
    handler.kind.should eq(Marmennill::Lightweight::TypeKind::Alias)
    handler.parent_types.should contain("Proc(String, URI, String)")

    item = index.types["Dispatcher::Registry::Item"]?.should_not be_nil
    item.parent_types.should contain("Hash(String, Int32)")
  end

  it "merges split definitions into a union of methods, parents and subtypes" do
    index_a = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module Crystal
        class ASTNode
          def at : Location?
            nil
          end

          def no_returns? : Bool
            false
          end
        end
      end
    CRYSTAL

    index_b = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module Crystal
        class ASTNode
          def accept(visitor)
          end

          def accept_children(visitor)
          end
        end
      end
    CRYSTAL

    merged = Marmennill::Lightweight::Index.merge([index_a, index_b])
    ast_node = merged.types["Crystal::ASTNode"]?.should_not be_nil

    ast_node.methods.map(&.name).should contain("at")
    ast_node.methods.map(&.name).should contain("accept")
    ast_node.methods.map(&.name).should contain("accept_children")
  end

  it "records superclasses and includes as parents from source bodies" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module Mixin
      end

      class Base
      end

      class Sub < Base
        include Mixin
      end
    CRYSTAL

    sub = index.types["Sub"]?.should_not be_nil
    sub.superclass.should eq("Base")
    sub.parent_types.should contain("Mixin")
  end

  it "records the implicit Reference superclass for superclass-less classes" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class Plain
      end

      record Pair, left : Int32, right : Int32
    CRYSTAL

    plain = index.types["Plain"]?.should_not be_nil
    plain.superclass.should be_nil
    query = Marmennill::Lightweight::Query.new(index)
    query.parent_types_for(plain.name).should eq(["Reference"])

    pair = index.types["Pair"]?.should_not be_nil
    query.parent_types_for(pair.name).should eq(["Struct"])
  end

  it "synthesizes a class-method new from initialize" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class WithArgs
        def initialize(name : String, count : Int32)
        end
      end

      class Bare
      end
    CRYSTAL

    with_args = index.types["WithArgs"]?.should_not be_nil
    new_method = with_args.methods.find { |m| m.class_method && m.name == "new" }.should_not be_nil
    new_method.not_nil!.args.map(&.name).should eq(["name", "count"])
    new_method.not_nil!.args.map(&.restriction).should eq(["String", "Int32"])
    new_method.not_nil!.return_type.should eq("WithArgs")

    bare_new = index.types["Bare"].not_nil!.methods.find { |m| m.class_method && m.name == "new" }
    bare_new.should_not be_nil
    bare_new.not_nil!.args.should be_empty
  end

  it "records getter-backed ivars with their restrictions" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class User
        getter root_uri : URI?
        property age : Int32
      end
    CRYSTAL

    user = index.types["User"]?.should_not be_nil
    # `URI?` parses as a union whose to_s expands to `URI | ::Nil`.
    user.ivars["@root_uri"].should eq(["URI | ::Nil"])
    user.ivars["@age"].should eq(["Int32"])
  end

  it "infers the return type of untyped defs from the body's last expression" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class Store
        @cache : Hash(String, {Crystal::Compiler::Result?, Time::Instant?}) = {} of String => {Crystal::Compiler::Result?, Time::Instant?}

        def get(entry : String)
          @cache[entry]?.try &.[0]
        end

        def name
          "hello"
        end

        def count
          42
        end

        def empty
          @cache.empty?
        end

        def make
          Foo.new
        end
      end
    CRYSTAL

    store = index.types["Store"]?.should_not be_nil

    get = store.methods.find(&.name.==("get")).should_not be_nil
    get.not_nil!.return_type.should eq("Crystal::Compiler::Result | ::Nil")

    name = store.methods.find(&.name.==("name")).should_not be_nil
    name.not_nil!.return_type.should eq("String")

    count = store.methods.find(&.name.==("count")).should_not be_nil
    count.not_nil!.return_type.should eq("Int32")

    empty = store.methods.find(&.name.==("empty")).should_not be_nil
    empty.not_nil!.return_type.should eq("Bool")

    make = store.methods.find(&.name.==("make")).should_not be_nil
    make.not_nil!.return_type.should eq("Foo")
  end

  it "restricts source constant value typing to literals and .new constructors" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      module App
        RESULT = Builder.build
        COUNT = "hello".size
        DIRECT = Product.new
        LIMIT = 42
      end
    CRYSTAL

    index.types["App::RESULT"].parent_types.should be_empty
    index.types["App::COUNT"].parent_types.should be_empty
    index.types["App::DIRECT"].parent_types.should eq(["Product"])
    index.types["App::LIMIT"].parent_types.should eq(["Int32"])
  end

  it "does not record bogus subtypes for non-macro record calls" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).should_not be_nil
      class Recorder
        record("boot")
        logger.record(Entry)
      end
    CRYSTAL

    index.types["Recorder"].subtypes.should be_empty
  end
end

describe "Marmennill::Lightweight::Index merge" do
  it "keeps the declared signature when a specialization expanded a splat" do
    # The compiler turns `push(*values)` into `push(value : Int32)` when it
    # specializes a method: the merged index keeps the declaration.
    compiled = Marmennill::Lightweight::Index.from_source("class MergeBox; def push(value : Int32); end; end", "compiled.cr").not_nil!
    declared = Marmennill::Lightweight::Index.from_source("class MergeBox; def push(*values : Int32); end; end", "declared.cr").not_nil!

    merged = Marmennill::Lightweight::Index.merge([compiled, declared])
    method = merged.types["MergeBox"].methods.find { |candidate| candidate.name == "push" }.not_nil!

    method.args.map(&.splat).should eq([true])
  end

  it "isolates merged type entries when reusing a base index across replacement overlays" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "base.cr").not_nil!
      module BaseMixin; end

      class BaseWidget
        def base_only : Int32
          1
        end
      end

      class Widget < BaseWidget
        include BaseMixin
        class BaseNested; end
        @items : Array(String) = [] of String
        @@count : Int32 = 0
        delegate size, to: @items

        def own_method : Int32
          1
        end
      end
    CRYSTAL

    overlay_a = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "overlay_a.cr").not_nil!
      module AlphaMixin; end

      class Widget
        include AlphaMixin
        class AlphaNested; end
        @items : Array(Int32) = [] of Int32
        @@count : String = ""
        delegate push, to: @items
        forward_missing_to @items

        def alpha_only : String
          "a"
        end
      end

      class AlphaExtra
        @tag : Int32 = 1
      end
    CRYSTAL

    overlay_b = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "overlay_b.cr").not_nil!
      module BetaMixin; end

      class Widget
        include BetaMixin
        class BetaNested; end
        @items : Array(Bool) = [] of Bool
        @@count : Float64 = 0.0
        delegate pop, to: @items
        forward_missing_to @other

        def beta_only : Bool
          true
        end
      end
    CRYSTAL

    base_widget = base.types["Widget"]
    orig_methods = base_widget.methods.map(&.name)
    orig_parents = base_widget.parent_types.dup
    orig_subtypes = base_widget.subtypes.dup
    orig_ivars = base_widget.ivars.transform_values(&.dup)
    orig_class_vars = base_widget.class_vars.transform_values(&.dup)
    orig_delegates = base_widget.delegates.dup

    first = Marmennill::Lightweight::Index.merge([base, overlay_a])
    second = Marmennill::Lightweight::Index.merge([base, overlay_b])

    base_widget.methods.map(&.name).should eq(orig_methods)
    base_widget.parent_types.should eq(orig_parents)
    base_widget.superclass.should eq("BaseWidget")
    base_widget.subtypes.should eq(orig_subtypes)
    base_widget.ivars.should eq(orig_ivars)
    base_widget.class_vars.should eq(orig_class_vars)
    base_widget.delegates.should eq(orig_delegates)
    base_widget.forward_missing_to.should be_nil

    first_widget = first.types["Widget"]
    first_widget.superclass.should eq("BaseWidget")
    first_widget.parent_types.should eq(["AlphaMixin", "BaseMixin"])
    first_widget.methods.map(&.name).should eq(["alpha_only", "own_method", "new"])
    first_widget.subtypes.should eq(["Widget::BaseNested", "Widget::AlphaNested"])
    first_widget.ivars["@items"].should eq(["Array(String)", "Array(Int32)"])
    first_widget.class_vars["@@count"].should eq(["Int32", "String"])
    first_widget.delegates.should eq({"size" => "@items", "push" => "@items"})
    first_widget.forward_missing_to.should eq("@items")

    second_widget = second.types["Widget"]
    second_widget.superclass.should eq("BaseWidget")
    second_widget.parent_types.should eq(["BetaMixin", "BaseMixin"])
    second_widget.methods.map(&.name).should eq(["beta_only", "own_method", "new"])
    second_widget.subtypes.should eq(["Widget::BaseNested", "Widget::BetaNested"])
    second_widget.ivars["@items"].should eq(["Array(String)", "Array(Bool)"])
    second_widget.class_vars["@@count"].should eq(["Int32", "Float64"])
    second_widget.delegates.should eq({"size" => "@items", "pop" => "@items"})
    second_widget.forward_missing_to.should eq("@other")

    first.types["AlphaExtra"].ivars["@tag"] << "String"
    overlay_a.types["AlphaExtra"].ivars["@tag"].should eq(["Int32"])
  end

  it "distinguishes shorthand instance/class fields from lookalikes, later writes, and preserves merged ownership" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "base_fields.cr").not_nil!
      class Service
        getter host
        getter kept
        getter overwritten
        getter conditional
        getter lookalike
        class_getter shared

        def initialize(@host : String, @kept : Int32, @overwritten : String, @conditional : Int32, @@shared : Bool, lookalike : Symbol)
          @lookalike = lookalike
          @overwritten = "fallback"
          if true
            @conditional = 0
          end
        end
      end
    CRYSTAL

    extra = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "extra_fields.cr").not_nil!
      class Service
        class_getter extra_cvar

        def self.configure(@@extra_cvar : Float64)
        end

        def reset_kept
          @kept = 1
        end
      end
    CRYSTAL

    base_service = base.types["Service"]
    base_service.shorthand_ivars.should eq({
      "@host"        => ["String"],
      "@kept"        => ["Int32"],
      "@overwritten" => ["String"],
      "@conditional" => ["Int32"],
      "@@shared"     => ["Bool"],
    })
    base_service.unverified_ivars.should eq(Set{"@lookalike", "@overwritten", "@conditional"})

    base_query = Marmennill::Lightweight::Query.new(base)
    base_methods = base_query.methods_for("Service")
    base_methods.find(&.name.==("host")).not_nil!.return_type.should eq("String")
    base_methods.find(&.name.==("kept")).not_nil!.return_type.should eq("Int32")
    base_methods.find(&.name.==("overwritten")).not_nil!.return_type.should be_nil
    base_methods.find(&.name.==("conditional")).not_nil!.return_type.should be_nil
    base_methods.find(&.name.==("lookalike")).not_nil!.return_type.should be_nil
    base_query.methods_for("Service", class_method: true).find(&.name.==("shared")).not_nil!.return_type.should eq("Bool")

    merged = Marmennill::Lightweight::Index.merge([base, extra])
    merged_service = merged.types["Service"]
    merged_service.shorthand_ivars.should eq({
      "@host"        => ["String"],
      "@kept"        => ["Int32"],
      "@overwritten" => ["String"],
      "@conditional" => ["Int32"],
      "@@shared"     => ["Bool"],
      "@@extra_cvar" => ["Float64"],
    })
    merged_service.unverified_ivars.should eq(Set{"@lookalike", "@overwritten", "@conditional", "@kept"})

    base_service.shorthand_ivars.try(&.has_key?("@@extra_cvar")).should be_false
    base_service.unverified_ivars.try(&.includes?("@kept")).should be_false

    merged_query = Marmennill::Lightweight::Query.new(merged)
    merged_query.methods_for("Service").find(&.name.==("kept")).not_nil!.return_type.should be_nil
    merged_query.methods_for("Service").find(&.name.==("host")).not_nil!.return_type.should eq("String")
    merged_query.methods_for("Service", class_method: true).find(&.name.==("extra_cvar")).not_nil!.return_type.should eq("Float64")
  end

  it "skips invalid UTF-8 string literals when collecting MemberSources type references" do
    source = <<-'CRYSTAL'
      class ValidHolder
        BAD_SURROGATE = "\xed\xa0\x80SkippedType"
        BAD_BYTE = "\xffOtherSkipped"
        GOOD = "KeptType"
      end
    CRYSTAL
    members = Marmennill::Lightweight::MemberSources.new
    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/utf8_member_sources.cr", members: members).not_nil!
    index.types.has_key?("ValidHolder").should be_true
    names = members.files["/tmp/utf8_member_sources.cr"].names
    names.should contain("ValidHolder")
    names.should contain("KeptType")
    names.should_not contain("SkippedType")
    names.should_not contain("OtherSkipped")
  end
end

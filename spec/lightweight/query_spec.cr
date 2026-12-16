require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/inference"
require "../../src/marmennill/lightweight/query"

private def index_from_source(source : String) : Marmennill::Lightweight::Index
  Marmennill::Lightweight::Index.from_source(source).should_not be_nil
end

private def build_lightweight_index(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-query-#{Random::Secure.hex(8)}.cr")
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

describe Marmennill::Lightweight::Query do
  it "keeps compiled backing unions until the owning type is overlaid" do
    source = <<-CRYSTAL
      class Before; end
      class After; end

      class Application
        getter entry

        def initialize
          @entry = Before.new
        end
      end
      CRYSTAL
    path = "/tmp/backing_union.cr"
    base = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    summary = Marmennill::Lightweight::Summary.new
    compiled = Marmennill::Lightweight::SummaryType.new("Application")
    compiled.instance_vars["@entry"] = ["Before+", "Nil"]
    getter = base.types["Application"].methods_named("entry").first
    compiled.methods << getter.copy_with(backing_ivar: nil, return_type: "Before+ | Nil")
    summary.types[compiled.name] = compiled
    summary.prepare_lookup_tables

    query = Marmennill::Lightweight::Query.new(base, summary)
    query.methods_named("Application", "entry", class_method: false).map(&.return_type).should eq(["Before+ | Nil"])

    overlay = Marmennill::Lightweight::Index.from_source(source.sub("Before.new", "After.new"), path).not_nil!
    query = Marmennill::Lightweight::Query.new(base, summary, overlay: overlay)
    query.methods_named("Application", "entry", class_method: false).map(&.return_type).should eq(["After"])
  end

  it "overlays a dirty-buffer index on top of the base index" do
    base = index_from_source(<<-CRYSTAL)
      class Greeter
        def hello : Int32
          1
        end

        def old_method : Int32
          1
        end
      end

      def top_level_old : Int32
        1
      end

      def top_level_shared : String
        "base"
      end
    CRYSTAL

    # The leading comment shifts every location by one line, so the
    # redefined methods live at different locations than the base ones.
    overlay = index_from_source(<<-CRYSTAL)
      # overlay

      class Greeter
        def hello : String
          "hi"
        end

        def new_method : Bool
          true
        end
      end

      def top_level_new : Float64
        1.0
      end

      def top_level_shared : String
        "overlay"
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(base, overlay: overlay)

    # A same-signature redefinition at a different location wins.
    hello = query.methods_for("Greeter").find(&.name.==("hello")).should_not be_nil
    hello.not_nil!.return_type.should eq("String")

    # Base methods that are not redefined are preserved, and overlay-only
    # methods are added.
    query.methods_for("Greeter").map(&.name).should contain("old_method")
    query.methods_for("Greeter").map(&.name).should contain("new_method")

    # A type defined only in the overlay resolves.
    query.find_type("Greeter").should_not be_nil

    # Top-level methods: the overlay adds new ones, same-signature base wins.
    query.top_level_methods.map(&.name).should contain("top_level_new")
    query.top_level_methods.map(&.name).should contain("top_level_old")
    shared = query.top_level_methods.find(&.name.==("top_level_shared")).should_not be_nil
    shared.not_nil!.return_type.should eq("String")
  end

  it "keeps the editor override across a specialized abstract parent" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/tmp/dispatch_base.cr").not_nil!
      class Parent(T)
        def label(value : T) : Int32
          1
        end
      end

      abstract class Middle < Parent(String)
        abstract def label(value : String) : Int32
      end

      class Leaf < Middle
      end
    CRYSTAL
    overlay = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/tmp/dispatch_base.cr").not_nil!
      class Parent(T)
        def label(value : T) : String
          value.to_s
        end
      end

      abstract class Middle < Parent(String)
        abstract def label(value : String) : Int32
      end

      class Leaf < Middle
      end
    CRYSTAL
    secondary = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/tmp/dispatch_secondary.cr").not_nil!
      class Parent(T)
        def label(value : Bool) : Bool
          value
        end
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(base, overlay: overlay, secondary: secondary)
    raw = query.methods_for("Parent(String)").select(&.name.==("label"))
    concrete = query.dispatch_methods("Middle", "label", class_method: false) { |methods, _| methods }
    {raw, concrete}.each do |methods|
      methods.map { |m| {m.owner, m.args.first.restriction, m.return_type, m.abstract_def} }.should eq([
        {"Parent(String)", "String", "String", false},
        {"Parent(String)", "Bool", "Bool", false},
      ])
    end
  end

  it "resolves types and methods from the secondary index" do
    base = index_from_source("class Base\nend\n")
    secondary = index_from_source("class Side\n  def side_method : Int32\n    1\n  end\nend\n")

    query = Marmennill::Lightweight::Query.new(base, secondary: secondary)
    query.find_type("Side").should_not be_nil
    query.methods_for("Side").map(&.name).should contain("side_method")
    query.resolve_type_name("Side").should eq("Side")
  end

  it "follows secondary aliases without adding secondary subtypes to a compiled hierarchy" do
    base = index_from_source(<<-CRYSTAL)
      class Object
      end

      class Parent
      end

      class Child < Parent
      end
      CRYSTAL
    secondary = index_from_source(<<-CRYSTAL)
      alias ChildAlias = Child
      alias ChainedAlias = ChildAlias

      class SecondaryChild < Parent
      end
      CRYSTAL

    query = Marmennill::Lightweight::Query.new(base, secondary: secondary)
    query.type_family(["Parent"]).should eq(Set{"Parent", "Child"})
    query.class_method_receiver_short_names(["Parent"]).should eq(Set{"Parent", "Child", "ChildAlias", "ChainedAlias"})
  end

  it "resolves methods through overlay-redefined parent types" do
    # Parent/child relationships are only recorded by the compiled program
    # index, so the base index comes from a top-level semantic pass.
    base = build_lightweight_index(<<-CRYSTAL)
      class Parent
        def base_method : Int32
          1
        end
      end

      class Child < Parent
      end
    CRYSTAL

    # The leading comment shifts every location by one line, so the
    # redefined parent methods live at different locations than the base.
    overlay = index_from_source(<<-CRYSTAL)
      # overlay

      class Parent
        def overlay_method : String
          "o"
        end
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(base, overlay: overlay)
    names = query.methods_for("Child").map(&.name)
    names.should contain("base_method")
    names.should contain("overlay_method")
  end
end

describe "splat arguments through specialization" do
  it "keeps splat, double splat and block arguments when specializing a generic method" do
    index = Marmennill::Lightweight::Index.from_source(<<-SRC, "/tmp/specialize_spec.cr").not_nil!
    class Box(T)
      def fill(*values : T, **options, &block : T -> Nil)
      end
    end
    SRC
    query = Marmennill::Lightweight::Query.new(index)

    method = query.methods_for("Box(Int32)").find { |candidate| candidate.name == "fill" }.not_nil!

    method.args.map(&.splat).should eq([true])
    method.double_splat.not_nil!.name.should eq("options")
    method.block_arg.not_nil!.name.should eq("block")
  end
end

describe "query lookup caching and delegation" do
  it "keeps caller-derived argument types separate across sources in a shared query" do
    source = "def unwrap(value)\n  value\nend\nunwrap(1)\n"
    second_source = source.sub("unwrap(1)", %(unwrap("hello")))
    query = Marmennill::Lightweight::Query.new(index_from_source(source))

    Marmennill::Lightweight::Inference.for(source, 2, 3, query).not_nil!.types_for("value").should eq(["Int32"])
    Marmennill::Lightweight::Inference.for(second_source, 2, 3, query).not_nil!.types_for("value").should eq(["String"])
  end

  it "reuses parsed yield_body defs per query and ignores invalid yield_body syntax" do
    index = Marmennill::Lightweight::Index.from_source("class Box\nend\n").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    body = "def each\n  yield 1\nend"

    first = query.parsed_yield_def(body)
    second = query.parsed_yield_def(body)
    first.should_not be_nil
    second.should be(first)
    query.parsed_yield_def("def broken(").should be_nil
  end

  it "resolves multiple delegates to one target without leaking onto class methods or looping on cycles" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Backing
        def alpha : String
          "a"
        end

        def beta : Int32
          1
        end
      end

      class Store
        @backing = Backing.new
        delegate alpha, beta, to: @backing
      end

      class Cyclic
        @other : Cyclic?
        delegate ping, to: @other

        def ping : Bool
          true
        end
      end
    CRYSTAL
    query = Marmennill::Lightweight::Query.new(index)

    instance_names = query.methods_for("Store").map(&.name)
    instance_names.should contain("alpha")
    instance_names.should contain("beta")

    class_names = query.methods_for("Store", class_method: true).map(&.name)
    class_names.should_not contain("alpha")
    class_names.should_not contain("beta")

    query.methods_for("Cyclic").map(&.name).should contain("ping")
  end

  it "resolves nested generic templates and short-name suffix lookups through TypeLookup" do
    index = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      module Outer
        class GenericBox(T)
          class Inner(U)
            def value : U
              raise ""
            end
          end
        end
      end
    CRYSTAL
    query = Marmennill::Lightweight::Query.new(index)

    query.resolve_type_name("GenericBox", namespace: "Outer").should eq("Outer::GenericBox(T)")
    query.resolve_type_name("GenericBox(T)").should eq("Outer::GenericBox(T)")
    query.resolve_type_name("Outer::GenericBox").should eq("Outer::GenericBox(T)")
    query.resolve_type_name("self").should be_nil
    query.resolve_type_name("(Int32 -> String)").should be_nil
    query.resolve_type_name("Inner(String)", namespace: "Outer::GenericBox(Int32)").should eq("Outer::GenericBox::Inner(String)")
    query.methods_for("Outer::GenericBox(Int32)::Inner(String)").find!(&.name.==("value")).return_type.should eq("String")
    query.methods_for("Outer::GenericBox(String)::Inner(Int32)").find!(&.name.==("value")).return_type.should eq("Int32")
  end

  it "dispatches through an edited hierarchy without leaking a same-named sibling" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/tmp/edited_hierarchy.cr").not_nil!
      module App
        abstract class Base
          abstract def render : Int32
        end

        class Child < Base
          def render : Int32
            1
          end
        end
      end

      module Other
        class Child
          def render : Bool
            true
          end
        end
      end
    CRYSTAL

    overlay = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/tmp/edited_hierarchy.cr").not_nil!

      module App
        class Child < Base
          def render : String
            "edited"
          end
        end
      end
    CRYSTAL

    query = Marmennill::Lightweight::Query.new(base, overlay: overlay)
    dispatched = query.dispatch_methods("App::Base", "render", class_method: false) { |methods, _| methods }
    dispatched.map { |m| {m.owner, m.return_type} }.should eq([{"App::Child", "String"}])
    query.subtype_of?("App::Child", "App::Base").should be_true
    query.subtype_of?("Other::Child", "App::Base").should be_false
    query.type_family(["App::Base"]).should eq(Set{"App::Base", "App::Child"})
  end

  it "narrows an abstract class through a single abstract subclass and keeps class-method contracts separate" do
    source = <<-CRYSTAL
      abstract class BaseExchange
      end

      abstract class ProtocolExchange < BaseExchange
        def default_exchange? : Bool
          false
        end
      end

      class DirectExchange < ProtocolExchange
      end

      class TopicExchange < ProtocolExchange
      end

      abstract class BranchRoot
      end

      class BranchA < BranchRoot
      end

      class BranchB < BranchRoot
      end
    CRYSTAL

    index = index_from_source(source)
    query = Marmennill::Lightweight::Query.new(index)
    query.unique_concrete_subclass("BaseExchange").should eq("ProtocolExchange")
    query.unique_concrete_subclass("BranchRoot").should be_nil

    Marmennill::EnvironmentConfig.run
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    file_query = Marmennill::Lightweight::Query.new(prelude)
    types, class_method = Marmennill::Lightweight::Resolver.receiver_types("File.read(\"a\").", 0, 14, "File.read", file_query)
    types.should eq(["String"])
    class_method.should be_false
  end

  it "captures yield bodies containing non-yielding block calls and interpolated strings" do
    Marmennill::EnvironmentConfig.run
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    source = <<-CRYSTAL
      class Item
      end

      class Controller
        private def items : Array(Item)
          [] of Item
        end

        private def halt(msg : String)
          msg
        end

        private def with_item(target : String, &)
          found = items.find { |entry| entry.to_s == target }
          halt("Missing \#{target}") unless found
          yield found
        end

        def handle(io : IO)
          with_item("a") do |entry|
            entry.to_json(io)
          end
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/yield_capture.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    lines = source.lines
    row = lines.index!(&.includes?("entry.to_json(io)"))
    hover = Marmennill::Lightweight::Hover.hover(source, row, lines[row].index!("to_json"), query, filename: "/tmp/yield_capture.cr")
    hover.should_not be_nil
    hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain(": Nil")
  end

  it "reuses cached base hierarchy on body-only overlays and refreshes on hierarchy edits" do
    base_source = <<-CRYSTAL
      class Base
        def run
          1
        end
      end

      class ExistingSub < Base
        def run
          2
        end
      end

      class Other
      end

      alias Chosen = Base

      class Indirect < Chosen
      end
    CRYSTAL

    body_edit = base_source.sub("1", "10")
    alias_edit = base_source.sub("Chosen = Base", "Chosen = Other")
    hierarchy_edit = <<-CRYSTAL
      class Base
        def run
          1
        end
      end

      class NewSub < Base
        def run
          3
        end
      end
    CRYSTAL

    base_index = Marmennill::Lightweight::Index.from_source(base_source, "/tmp/base.cr").not_nil!
    cache = Marmennill::Lightweight::Query::BaseHierarchyCache.new

    alias_overlay = Marmennill::Lightweight::Index.from_source(alias_edit, "/tmp/base.cr").not_nil!
    alias_query = Marmennill::Lightweight::Query.new(base_index, overlay: alias_overlay, base_hierarchy: cache)
    alias_query.type_family(["Base"], include_aliases: true).should eq(Set{"Base", "ExistingSub"})
    alias_query.type_family(["Other"]).should eq(Set{"Other", "Indirect"})
    alias_query.type_family(["Other"], include_aliases: true).should eq(Set{"Other", "Chosen", "Indirect"})

    body_overlay = Marmennill::Lightweight::Index.from_source(body_edit, "/tmp/base.cr").not_nil!
    body_query = Marmennill::Lightweight::Query.new(base_index, overlay: body_overlay, base_hierarchy: cache)
    body_query.virtual_type_name("Base").should eq("Base+")
    body_query.dispatch_methods("Base", "run", class_method: false) { |c, _| c }.map(&.owner).sort.should eq(["Base", "ExistingSub"])

    hierarchy_overlay = Marmennill::Lightweight::Index.from_source(hierarchy_edit, "/tmp/new_sub.cr").not_nil!
    hierarchy_query = Marmennill::Lightweight::Query.new(base_index, overlay: hierarchy_overlay, base_hierarchy: cache)
    hierarchy_query.dispatch_methods("Base", "run", class_method: false) { |c, _| c }.map(&.owner).sort.should eq(["Base", "ExistingSub", "NewSub"])

    restored = Marmennill::Lightweight::Query.new(base_index, base_hierarchy: cache)
    restored.virtual_type_name("Base").should eq("Base+")
    restored.type_family(["Base"], include_aliases: true).should eq(Set{"Base", "ExistingSub", "Chosen", "Indirect"})
    restored.type_family(["Other"], include_aliases: true).should eq(Set{"Other"})
  end

  it "skips caller-witness seeding when untyped parameters are unused at the cursor" do
    source = <<-CRYSTAL
      class Worker
        @count : Int32 = 0

        def ack(sp)
          unacked = @count
          unacked == 1
          sp
        end

        def forward(value)
          pick(
            value
          )
        end

        def pick(item : String)
          item.size
        end
      end
    CRYSTAL

    caller_source = <<-CRYSTAL
      Worker.new.ack("token")
      Worker.new.forward("hello")
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/worker.cr").not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    caller_lookups = 0

    make_query = -> do
      q = Marmennill::Lightweight::Query.new(index, secondary: prelude)
      q.source_callers = ->(_filename : String, _method : String) do
        caller_lookups += 1
        {"/tmp/caller.cr" => caller_source}
      end
      q
    end

    lines = source.lines
    eq_row = lines.index!(&.includes?("unacked == 1"))
    eq_col = lines[eq_row].index!("==")
    inf_unused = Marmennill::Lightweight::Inference.for(source, eq_row + 1, eq_col + 1, make_query.call, filename: "/tmp/worker.cr")
    inf_unused.should_not be_nil
    caller_lookups.should eq(0)

    sp_row = lines.index!(&.strip.==("sp"))
    inf_used = Marmennill::Lightweight::Inference.for(source, sp_row + 1, lines[sp_row].index!("sp") + 1, make_query.call, filename: "/tmp/worker.cr")
    inf_used.should_not be_nil
    inf_used.not_nil!.types_for("sp").should eq(["String"])
    caller_lookups.should be > 0

    caller_lookups = 0
    pick_row = lines.index!(&.includes?("pick("))
    inf_multiline = Marmennill::Lightweight::Inference.for(source, pick_row + 1, lines[pick_row].index!("pick") + 1, make_query.call, filename: "/tmp/worker.cr")
    inf_multiline.should_not be_nil
    inf_multiline.not_nil!.types_for("value").should eq(["String"])
    caller_lookups.should be > 0
  end

  it "resolves variable owner families and seeds &-> proc block arguments into callees" do
    source = <<-CRYSTAL
      module Mixin
        def touch
          @shared
          @mixin_only = 1
        end
      end

      class DefiningBase
        @shared : String = "ok"
      end

      class FirstChild < DefiningBase
        include Mixin
      end

      class SiblingChild < DefiningBase
      end

      class PlainBase
      end

      class PlainFirst < PlainBase
        include Mixin
      end

      class PlainSibling < PlainBase
      end

      class Parcel
      end

      class Runner
        def with_parcel(&)
          yield Parcel.new
        end

        def inspect_item(value)
          value
        end

        def run
          with_parcel &->(item) { inspect_item(item) }
        end
      end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/family.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)

    shared_family = query.var_owner_family("Mixin", "@shared", class_var: false)
    shared_family.should contain("DefiningBase")
    shared_family.should contain("SiblingChild")

    mixin_only_family = query.var_owner_family("Mixin", "@mixin_only", class_var: false)
    mixin_only_family.should contain("PlainFirst")
    mixin_only_family.should_not contain("PlainSibling")

    lines = source.lines
    row = lines.index!(&.strip.==("value"))
    inf = Marmennill::Lightweight::Inference.for(source, row + 1, lines[row].index!("value") + 1, query, filename: "/tmp/family.cr")
    inf.should_not be_nil
    inf.not_nil!.types_for("value").should eq(["Parcel"])
  end
end

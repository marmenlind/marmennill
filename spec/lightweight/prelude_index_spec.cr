require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/prelude_index"

describe Marmennill::Lightweight::PreludeIndex do
  it "provides a source-derived stdlib index before semantic generation" do
    index = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    index.should_not be_nil
    index.not_nil!.types["URI"]?.should_not be_nil
    index.not_nil!.types["String"]?.should_not be_nil
    index.not_nil!.types["JSON::Any"]?.should_not be_nil
    index.not_nil!.types["File"]?.should_not be_nil
    index.not_nil!.types["FileUtils"]?.should_not be_nil
    index.not_nil!.types["Indexable(T)"]?.should_not be_nil
    index.not_nil!.types["IO"]?.should_not be_nil

    source = "store = {} of UInt32 => String\nstore.each_key.find { |id| id.odd? }"
    query = Marmennill::Lightweight::Query.new(index.not_nil!)
    column = source.lines[1].index!("id.odd?")
    hover = Marmennill::Lightweight::Hover.hover(source, 1, column, query)
    hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]).should eq("id : UInt32")
  end

  it "does not overwrite a published prelude with an empty-only early index" do
    previous = Marmennill::Lightweight::PreludeIndex.snapshot[0]
    begin
      Marmennill::Lightweight::PreludeIndex.replace_for_test(nil)

      early = Marmennill::Lightweight::Index.new
      early.types["EarlyOnly"] = Marmennill::Lightweight::TypeInfo.new("EarlyOnly", Marmennill::Lightweight::TypeKind::Class)
      published, early_gen = Marmennill::Lightweight::PreludeIndex.replace_for_test(early, only_if_empty: true)
      published.should be(early)

      full = Marmennill::Lightweight::Index.new
      full.types["FullPrelude"] = Marmennill::Lightweight::TypeInfo.new("FullPrelude", Marmennill::Lightweight::TypeKind::Class)
      published_full, full_gen = Marmennill::Lightweight::PreludeIndex.replace_for_test(full)
      published_full.should be(full)
      full_gen.should be > early_gen

      late_early = Marmennill::Lightweight::Index.new
      late_early.types["LateEarly"] = Marmennill::Lightweight::TypeInfo.new("LateEarly", Marmennill::Lightweight::TypeKind::Class)
      after, after_gen = Marmennill::Lightweight::PreludeIndex.replace_for_test(late_early, only_if_empty: true)
      after.should be(full)
      after_gen.should eq(full_gen)
    ensure
      Marmennill::Lightweight::PreludeIndex.replace_for_test(previous)
    end
  end

  it "round-trips the prelude index through the cache format" do
    original = Marmennill::Lightweight::PreludeIndex.generate
    original.should_not be_nil
    original = original.not_nil!
    original.types.size.should be > 500
    original.types["String"]?.should_not be_nil

    path = File.join(Dir.tempdir, "marmennill-prelude-test-#{Random::Secure.hex(8)}.bin")
    begin
      Marmennill::Lightweight::PreludeIndex.save_to_cache_for_test(original, path)
      loaded = Marmennill::Lightweight::PreludeIndex.load_from_cache_for_test(path)
      loaded.should_not be_nil
      loaded = loaded.not_nil!

      loaded.types.size.should eq(original.types.size)
      loaded.top_level_methods.size.should eq(original.top_level_methods.size)
      loaded.macro_sources.should eq(original.macro_sources)
      loaded.types["String"].declaration_locations.should eq(original.types["String"].declaration_locations)
      loaded.imports.should eq(original.imports)
      uri = Crystal::CrystalPath.new.find("uri").first
      loaded.imports.not_nil![uri].should contain("./uri/encoding")

      string_type = loaded.types["String"].should_not be_nil
      string_type.methods.map(&.name).should contain("upcase")
      string_type.methods.map(&.name).should contain("split")
      string_type.superclass.should eq("Reference")
      string_type.abstract_type.should be_false
      loaded.types["IO"].not_nil!.abstract_type.should be_true

      # Restrictions and return types survive the round trip.
      to_i = string_type.methods.find(&.name.==("to_i"))
      to_i.should_not be_nil
      to_i.not_nil!.args.first.name.should eq("base")
      to_i.not_nil!.args.first.restriction.should eq("Int")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "indexes aliases with the aliased type as their parent" do
    index = Marmennill::Lightweight::PreludeIndex.generate
    index.should_not be_nil
    index = index.not_nil!

    mutex = index.types["Mutex"]?
    mutex.should_not be_nil
    mutex.not_nil!.kind.should eq(Marmennill::Lightweight::TypeKind::Alias)
    mutex.not_nil!.parent_types.should contain("Sync::Mutex")
  end
end

describe "Marmennill::Lightweight::PreludeIndex cache" do
  it "round trips splat, double splat and block arguments" do
    source = <<-CRYSTAL
      class CacheProbe
        getter label
        def maybe(key, & : String -> _)
          result = nil
          result = yield key if key
          result
        end
      end
    CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source).not_nil!
    type = index.types["CacheProbe"]
    type.methods << Marmennill::Lightweight::MethodInfo.new(
      name: "each_entry",
      owner: "CacheProbe",
      args: [
        Marmennill::Lightweight::ArgInfo.new(name: "name", restriction: "String", optional: true, external_name: "with"),
        Marmennill::Lightweight::ArgInfo.new(name: "values", restriction: "Int32", splat: true),
      ],
      return_type: "Nil",
      yields: true,
      block_result: Marmennill::Lightweight::BlockResult::Forwarded,
      double_splat: Marmennill::Lightweight::ArgInfo.new(name: "options", restriction: "String"),
      block_arg: Marmennill::Lightweight::ArgInfo.new(name: "block", restriction: "Int32"),
    )
    index.top_level_methods << Marmennill::Lightweight::MethodInfo.new(
      name: "top_level_probe",
      owner: "::",
      args: [] of Marmennill::Lightweight::ArgInfo,
      return_type: nil,
      location: Crystal::Location.new("/source.cr", 1, 1),
      name_location: Crystal::Location.new("/source.cr", 1, 5),
      yields: true,
      yield_body: "def top_level_probe\n  yield \"café\"\nend",
      double_splat: Marmennill::Lightweight::ArgInfo.new(name: "kwargs", restriction: nil),
      block_arg: Marmennill::Lightweight::ArgInfo.new(name: "block", restriction: nil),
    )

    path = File.join(Dir.tempdir, "marmennill-prelude-cache-#{Random::Secure.hex(8)}.bin")
    begin
      Marmennill::Lightweight::PreludeIndex.save_to_cache_for_test(index, path)
      loaded = Marmennill::Lightweight::PreludeIndex.load_from_cache_for_test(path).not_nil!

      cached = loaded.types["CacheProbe"]
      cached.methods_named("label").first.origin.accessor?.should be_true
      cached.methods_named("maybe").first.block_result.nilable?.should be_true
      cached.methods_named("new").first.generated_new.should be_true
      method = cached.methods_named("each_entry").first
      method.origin.definition?.should be_true
      method.args.map { |arg| {arg.name, arg.splat} }.should eq([{"name", false}, {"values", true}])
      method.args.first.optional.should be_true
      method.args.first.external_name.should eq("with")
      method.yields.should be_true
      method.block_result.forwarded?.should be_true
      method.double_splat.not_nil!.name.should eq("options")
      method.double_splat.not_nil!.restriction.should eq("String")
      method.block_arg.not_nil!.name.should eq("block")

      top_level = loaded.top_level_methods.first
      Marmennill::Lightweight::MethodSite.for(top_level).should eq(Marmennill::Lightweight::MethodSite.new("/source.cr", 1, 5, "top_level_probe"))
      top_level.yield_body.should eq(index.top_level_methods.first.yield_body)
      top_level.double_splat.not_nil!.name.should eq("kwargs")
      top_level.double_splat.not_nil!.restriction.should be_nil
      top_level.block_arg.not_nil!.name.should eq("block")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end
end

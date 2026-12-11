require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/query"

describe Marmennill::Lightweight::Query do
  it "bounds allocations for unsuccessful lookups across large index layers" do
    base = Marmennill::Lightweight::Index.new
    overlay = Marmennill::Lightweight::Index.new
    secondary = Marmennill::Lightweight::Index.new
    summary = Marmennill::Lightweight::Summary.new
    [base, overlay, secondary].each_with_index do |index, layer|
      2000.times do |number|
        name = "Layer#{layer}::Type#{number}(T)"
        index.types[name] = Marmennill::Lightweight::TypeInfo.new(name, Marmennill::Lightweight::TypeKind::Class)
      end
    end
    2000.times do |number|
      name = "Compiled::Type#{number}(T)"
      summary.types[name] = Marmennill::Lightweight::SummaryType.new(name)
    end
    query = Marmennill::Lightweight::Query.new(base, summary, overlay, secondary)
    query.resolve_type_name("Absent").should be_nil

    allocated_before = GC.stats.total_bytes
    20.times { query.resolve_type_name("Absent").should be_nil }
    allocated = GC.stats.total_bytes - allocated_before
    allocated.should be < 1_000_000
  end

  it "preserves generic candidate priority and qualified suffix resolution" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(T)
        def value : T
        end
      end
      class Boxed(T)
      end
      class Outer::Item
      end
    CRYSTAL
    overlay = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(U)
        def other : U
        end
      end
    CRYSTAL
    secondary = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(V)
        def secondary : V
        end
      end
    CRYSTAL
    query = Marmennill::Lightweight::Query.new(base, overlay: overlay, secondary: secondary)

    2.times do
      query.find_type_info("Box").not_nil!.name.should eq("Box(T)")
      query.resolve_type_name("Item").should eq("Outer::Item")
      method = query.methods_for("Box(Int32)").find { |candidate| candidate.name == "value" }.not_nil!
      method.return_type.should eq("Int32")
    end
  end

end

class Marmennill::Lightweight::Query
  def candidate_names_for_spec(name : String)
    generic_candidate_names(name)
  end

  def candidates_by_size_for_spec(name : String)
    generic_candidates_by_size(name)
  end
end

describe Marmennill::Lightweight::Query do
  it "reuses ordered candidates from every snapshot layer including misses" do
    base = Marmennill::Lightweight::Index.new
    overlay = Marmennill::Lightweight::Index.new
    secondary = Marmennill::Lightweight::Index.new
    summary = Marmennill::Lightweight::Summary.new
    [base, overlay, secondary].each_with_index do |index, layer|
      ["Box(T)", "Box(T#{layer}, U)", "Boxed(T)"].each do |name|
        index.types[name] = Marmennill::Lightweight::TypeInfo.new(name, Marmennill::Lightweight::TypeKind::Class)
      end
    end
    summary.types["Box(T)"] = Marmennill::Lightweight::SummaryType.new("Box(T)")
    summary.types["Box(*T, R)"] = Marmennill::Lightweight::SummaryType.new("Box(*T, R)")
    query = Marmennill::Lightweight::Query.new(base, summary, overlay, secondary)
    candidates = query.candidate_names_for_spec("Box")
    candidates.should eq(["Box(T)", "Box(T0, U)", "Box(T1, U)", "Box(T2, U)", "Box(*T, R)"])
    missing = query.candidate_names_for_spec("Missing")
    missing.should be_empty
    20.times do
      query.candidate_names_for_spec("Box").should be(candidates)
      query.candidate_names_for_spec("Missing").should be(missing)
    end
  end

  it "discovers fresh candidates and overlay definitions in replacement queries" do
    base = Marmennill::Lightweight::Index.from_source("class Box(T)\n def value : T\n end\nend").not_nil!
    first = Marmennill::Lightweight::Query.new(base)
    first.find_type_info("Added").should be_nil
    first.methods_for("Box(Int32)").find(&.name.==("value")).not_nil!.return_type.should eq("Int32")
    overlay = Marmennill::Lightweight::Index.from_source("class Box(T)\n def value : String\n end\nend\nclass Added(U)\nend", "changed.cr").not_nil!
    second = Marmennill::Lightweight::Query.new(base, overlay: overlay)
    2.times do
      second.find_type_info("Added").not_nil!.name.should eq("Added(U)")
      method = second.methods_for("Box(Int32)").find(&.name.==("value")).not_nil!
      method.return_type.should eq("String")
      method.location.not_nil!.filename.should eq("changed.cr")
      first.find_type_info("Added").should be_nil
      first.methods_for("Box(Int32)").find(&.name.==("value")).not_nil!.return_type.should eq("Int32")
    end
  end

  it "preserves insertion order for specialization while caching shortest-first candidates" do
    base = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(First, Second)
        def pair : First
        end
      end
    CRYSTAL
    overlay = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(T)
        def short : T
        end
      end
    CRYSTAL
    secondary = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(A, B)
        def fallback : A
        end
      end
    CRYSTAL
    query = Marmennill::Lightweight::Query.new(base, overlay: overlay, secondary: secondary)

    insertion = query.candidate_names_for_spec("Box")
    insertion.should eq(["Box(First, Second)", "Box(T)", "Box(A, B)"])

    by_size = query.candidates_by_size_for_spec("Box")
    by_size.should eq(["Box(T)", "Box(A, B)", "Box(First, Second)"])

    query.resolve_type_name("Box").should eq("Box(T)")
    query.find_type_info("Box").not_nil!.name.should eq("Box(T)")
    query.methods_for("Box").map(&.name).should eq(["short"])
    query.methods_for("Box(Int32, String)").map(&.name).should eq(["pair"])

    20.times do
      query.candidate_names_for_spec("Box").should be(insertion)
      query.candidates_by_size_for_spec("Box").should be(by_size)
    end
  end

  it "falls back to generic class methods when a bare type has empty parents" do
    base = Marmennill::Lightweight::Index.new
    base.types["Parent"] = Marmennill::Lightweight::TypeInfo.new("Parent", Marmennill::Lightweight::TypeKind::Class)
    box_bare = Marmennill::Lightweight::TypeInfo.new("Box", Marmennill::Lightweight::TypeKind::Class)
    box_bare.superclass = "Parent"
    base.types["Box"] = box_bare
    box_generic = Marmennill::Lightweight::TypeInfo.new("Box(T)", Marmennill::Lightweight::TypeKind::Class)
    box_generic.superclass = "Parent"
    box_generic.methods << Marmennill::Lightweight::MethodInfo.new(
      name: "make",
      owner: "Box(T)",
      args: [] of Marmennill::Lightweight::ArgInfo,
      return_type: "Box(T)",
      class_method: true,
    )
    base.types["Box(T)"] = box_generic

    query = Marmennill::Lightweight::Query.new(base)
    query.methods_for("Box", class_method: true).reject(&.generated_new).map(&.name).should eq(["make"])
  end
end

require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"
require "../../src/crystalline/lightweight/query"

describe Crystalline::Lightweight::Query do
  it "bounds allocations for unsuccessful lookups across large index layers" do
    base = Crystalline::Lightweight::Index.new
    overlay = Crystalline::Lightweight::Index.new
    secondary = Crystalline::Lightweight::Index.new
    summary = Crystalline::Lightweight::Summary.new
    [base, overlay, secondary].each_with_index do |index, layer|
      2000.times do |number|
        name = "Layer#{layer}::Type#{number}(T)"
        index.types[name] = Crystalline::Lightweight::TypeInfo.new(name, Crystalline::Lightweight::TypeKind::Class)
      end
    end
    2000.times do |number|
      name = "Compiled::Type#{number}(T)"
      summary.types[name] = Crystalline::Lightweight::SummaryType.new(name)
    end
    query = Crystalline::Lightweight::Query.new(base, summary, overlay, secondary)
    query.resolve_type_name("Absent").should be_nil

    allocated_before = GC.stats.total_bytes
    20.times { query.resolve_type_name("Absent").should be_nil }
    allocated = GC.stats.total_bytes - allocated_before
    allocated.should be < 1_000_000
  end

  it "preserves generic candidate priority and qualified suffix resolution" do
    base = Crystalline::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(T)
        def value : T
        end
      end
      class Boxed(T)
      end
      class Outer::Item
      end
    CRYSTAL
    overlay = Crystalline::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(U)
        def other : U
        end
      end
    CRYSTAL
    secondary = Crystalline::Lightweight::Index.from_source(<<-CRYSTAL).not_nil!
      class Box(V)
        def secondary : V
        end
      end
    CRYSTAL
    query = Crystalline::Lightweight::Query.new(base, overlay: overlay, secondary: secondary)

    2.times do
      query.find_type_info("Box").not_nil!.name.should eq("Box(T)")
      query.resolve_type_name("Item").should eq("Outer::Item")
      method = query.methods_for("Box(Int32)").find { |candidate| candidate.name == "value" }.not_nil!
      method.return_type.should eq("Int32")
    end
  end

end

require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"
require "../../src/crystalline/lightweight/query"

private def source_index(source : String) : Crystalline::Lightweight::Index
  Crystalline::Lightweight::Index.from_source(source).should_not be_nil
end

private PROTOCOL = <<-CRYSTAL
  module Proto
    module Frame
      struct Ok
        def initialize(@size : UInt32 = 0_u32)
        end
      end
    end
  end

  module Other
    module Frame
      struct Ok
      end
    end
  end
  CRYSTAL

describe "qualified lookup through included modules" do
  it "resolves a qualified path through an include of the enclosing module" do
    index = source_index(PROTOCOL + "\n" + <<-CRYSTAL)
      module App
        module Wire
          include Proto
        end

        module Wire
          class Client
          end
        end
      end
      CRYSTAL
    query = Crystalline::Lightweight::Query.new(index)
    query.resolve_type_name("Wire::Frame::Ok", namespace: "App::Wire::Client").should eq("Proto::Frame::Ok")
  end

  it "lets the last include win on a colliding nested type" do
    forward = source_index(PROTOCOL + "\n" + <<-CRYSTAL)
      module App
        include Proto
        include Other
      end
      CRYSTAL
    reversed = source_index(PROTOCOL + "\n" + <<-CRYSTAL)
      module App
        include Other
        include Proto
      end
      CRYSTAL
    Crystalline::Lightweight::Query.new(forward).resolve_type_name("App::Frame::Ok").should eq("Other::Frame::Ok")
    Crystalline::Lightweight::Query.new(reversed).resolve_type_name("App::Frame::Ok").should eq("Proto::Frame::Ok")
  end

  it "keeps indexed parent edges when an unsaved buffer reopens the module" do
    indexed = source_index(PROTOCOL + "\n" + <<-CRYSTAL)
      module App
        include Proto
      end
      CRYSTAL
    overlay = source_index(<<-CRYSTAL)
      module App
        class Client
        end
      end
      CRYSTAL
    with_overlay = Crystalline::Lightweight::Query.new(indexed, overlay: overlay)
    without_overlay = Crystalline::Lightweight::Query.new(indexed)
    with_overlay.resolve_type_name("App::Frame::Ok", namespace: "App::Client").should eq("Proto::Frame::Ok")
    without_overlay.resolve_type_name("App::Frame::Ok", namespace: "App::Client").should eq("Proto::Frame::Ok")
  end

  it "merges parent edges from every layer in effective include order" do
    indexed = source_index(PROTOCOL + "\n" + <<-CRYSTAL)
      module App
        include Proto
      end
      CRYSTAL
    overlay = source_index(<<-CRYSTAL)
      module App
        include Other
      end
      CRYSTAL
    query = Crystalline::Lightweight::Query.new(indexed, overlay: overlay)
    query.parent_types_for("App").should eq(["Other", "Proto"])
    query.resolve_type_name("App::Frame::Ok").should eq("Other::Frame::Ok")
  end

  it "resolves lexically shadowed and root-qualified generic templates over shorter summary instances" do
    indexed = source_index(<<-CRYSTAL)
      class A
      end

      class Wrapper(Element)
        def initialize(@value : Element)
        end
      end

      module Domain
        class Wrapper(Value)
          def initialize(@value : Value)
          end
        end
      end
      CRYSTAL
    summary = Crystalline::Lightweight::Summary.new
    ["Wrapper(A)", "Wrapper(A).class", "Domain::Wrapper(A)", "Domain::Wrapper(A).class"].each do |name|
      summary.types[name] = Crystalline::Lightweight::SummaryType.new(name)
    end
    query = Crystalline::Lightweight::Query.new(indexed, summary)
    query.resolve_type_name("Wrapper").should eq("Wrapper(Element)")
    query.resolve_type_name("Wrapper", namespace: "Domain").should eq("Domain::Wrapper(Value)")
    query.resolve_type_name("::Wrapper", namespace: "Domain").should eq("Wrapper(Element)")
    query.resolve_type_name("Domain::Wrapper").should eq("Domain::Wrapper(Value)")
    query.resolve_type_name("::Domain::Wrapper", namespace: "Domain").should eq("Domain::Wrapper(Value)")
  end
end

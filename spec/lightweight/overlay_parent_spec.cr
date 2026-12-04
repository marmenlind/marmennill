require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"
require "../../src/crystalline/lightweight/query"

private def source_index(source : String) : Crystalline::Lightweight::Index
  Crystalline::Lightweight::Index.from_source(source).should_not be_nil
end

private BASE_FILE = <<-CRYSTAL
  module Greeting
    def greet : String
      "hi"
    end
  end

  module Loud
    def greet : Int32
      1
    end
  end

  class Base(T)
    def initialize(@value : T, *, label : String)
    end

    def value : T
      @value
    end
  end

  class Child(T) < Base(T)
  end

  class Plain
    def plain_base : Int32
      1
    end
  end

  class PlainChild < Plain
  end
  CRYSTAL

private REOPEN_FILE = <<-CRYSTAL
  class Child(T)
    include Greeting
  end

  class PlainChild
    include Greeting
    include Loud
  end
  CRYSTAL

private def method_names(query, type_name, class_method = false)
  query.methods_for(type_name, class_method: class_method).map(&.name)
end

describe "parent edges across an unsaved reopening" do
  saved = source_index(BASE_FILE + "\n" + REOPEN_FILE)
  indexed_without_reopen = source_index(BASE_FILE)
  overlay = source_index(REOPEN_FILE)

  it "keeps the generic superclass of a specialized child reopened in an overlay" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    names = method_names(query, "Child(Int32)")
    names.should contain("value")
    names.should contain("greet")
  end

  it "specializes the inherited method return through the merged parent" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    value = query.methods_for("Child(Int32)").find(&.name.==("value")).should_not be_nil
    value.return_type.should eq("Int32")
  end

  it "keeps inherited constructors of a specialized child reopened in an overlay" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    method_names(query, "Child(Int32)", class_method: true).should contain("new")
  end

  it "matches the saved index when the overlay mirrors the saved reopening" do
    with_overlay = Crystalline::Lightweight::Query.new(saved, overlay: overlay)
    without = Crystalline::Lightweight::Query.new(saved)
    method_names(with_overlay, "Child(Int32)").sort.should eq(method_names(without, "Child(Int32)").sort)
  end

  it "specializes the inherited initializer signature with its required keyword" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    initializer = query.methods_for("Child(Int32)").find(&.name.==("initialize")).should_not be_nil
    initializer.args.map(&.restriction).should contain("Int32")
    initializer.args.map(&.name).should contain("label")
  end

  it "keeps the non-generic superclass and last include precedence" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    names = method_names(query, "PlainChild")
    names.should contain("plain_base")
    greet = query.methods_for("PlainChild").find(&.name.==("greet")).should_not be_nil
    greet.return_type.should eq("Int32")
  end

  it "ranks parents of an overlay reopening by hierarchy depth" do
    query = Crystalline::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    depths = query.type_hierarchy_depths("PlainChild")
    depths["Plain"]?.should eq(1)
    depths["Greeting"]?.should eq(1)
  end
end

require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/query"

private def source_index(source : String) : Marmennill::Lightweight::Index
  Marmennill::Lightweight::Index.from_source(source).should_not be_nil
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
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    names = method_names(query, "Child(Int32)")
    names.should contain("value")
    names.should contain("greet")
  end

  it "specializes the inherited method return through the merged parent" do
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    value = query.methods_for("Child(Int32)").find(&.name.==("value")).should_not be_nil
    value.return_type.should eq("Int32")
  end

  it "keeps inherited constructors of a specialized child reopened in an overlay" do
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    method_names(query, "Child(Int32)", class_method: true).should contain("new")
  end

  it "matches the saved index when the overlay mirrors the saved reopening" do
    with_overlay = Marmennill::Lightweight::Query.new(saved, overlay: overlay)
    without = Marmennill::Lightweight::Query.new(saved)
    method_names(with_overlay, "Child(Int32)").sort.should eq(method_names(without, "Child(Int32)").sort)
  end

  it "specializes the inherited initializer signature with its required keyword" do
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    initializer = query.methods_for("Child(Int32)").find(&.name.==("initialize")).should_not be_nil
    initializer.args.map(&.restriction).should contain("Int32")
    initializer.args.map(&.name).should contain("label")
  end

  it "keeps the non-generic superclass and last include precedence" do
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    names = method_names(query, "PlainChild")
    names.should contain("plain_base")
    greet = query.methods_for("PlainChild").find(&.name.==("greet")).should_not be_nil
    greet.return_type.should eq("Int32")
  end

  it "ranks parents of an overlay reopening by hierarchy depth" do
    query = Marmennill::Lightweight::Query.new(indexed_without_reopen, overlay: overlay)
    depths = query.type_hierarchy_depths("PlainChild")
    depths["Plain"]?.should eq(1)
    depths["Greeting"]?.should eq(1)
  end
end

describe "a superclass declared in another file" do
  it "resolves to_s through saved and dirty reopenings" do
    directory = File.expand_path("../fixtures/inherited_dispatch", __DIR__)
    base = File.join(directory, "base.cr")
    path = File.join(directory, "reopening.cr")
    source = File.read(path)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.chomp.should eq("base")

    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    read_index = ->(file : String) { Marmennill::Lightweight::Index.from_source(File.read(file), file).not_nil! }
    reopen = read_index.call(path)
    uri = Marmennill::Utils.parse_file_uri(path)
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(server, uri).not_nil!
    compiled = Marmennill::Lightweight::Index.from_program(result.program)
    summary = Marmennill::Lightweight::Summary.from_result(result)
    queries = [
      Marmennill::Lightweight::Query.new(compiled, summary, overlay: reopen, secondary: early),
      Marmennill::Lightweight::Query.new(read_index.call(base), overlay: reopen, secondary: early),
      Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([base, path].map(&read_index)), secondary: early),
      Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([path, base].map(&read_index)), secondary: early),
    ]
    queries.each do |query|
      query.parent_types_for("Sub").should eq(["Base"])
      row = source.lines.index!("puts Sub.new.to_s")
      column = source.lines[row].index!("to_s")
      locations = Marmennill::Lightweight::Definitions.definitions(source, uri, row, column, query).not_nil!
      locations.map { |loc| {Marmennill::Utils.uri_to_path(loc.uri), loc.range.start.line + 1} }.should eq([{base, 2}])
      hover = Marmennill::Lightweight::Hover.hover(source, row, column, query).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("# Base\ndef to_s() : String")
    end
  end
end

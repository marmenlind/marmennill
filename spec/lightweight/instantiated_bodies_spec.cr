require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"

describe "instantiated method bodies" do
  it "uses only the receivers and argument types for the selected declaration in a clean snapshot" do
    path = File.expand_path("../fixtures/instantiated_bodies.cr", __DIR__)
    source = File.read(path)
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    uri = URI.parse("file://#{path}")
    result = Crystalline::Analysis.compile(server, uri, fail_fast: true).not_nil!
    index = Crystalline::Lightweight::Index.from_program(result.program)
    summary = Crystalline::Lightweight::Summary.from_result(result)
    query = Crystalline::Lightweight::Query.new(index, summary)
    lines = source.lines
    {
      {"def initialize(@item", "@item"} => ["Bool", "String"],
      {"yield key, entry", "entry"}     => ["Bool", "String"],
      {"yield key, entry", "key"}       => ["Char", "Int32"],
      {"pairs = Hash", "pairs"}         => ["Hash(Char, Bool)", "Hash(Int32, String)"],
      {"tags = []", "tags"}             => ["Array(Int64)"],
      {"result = []", "result"}         => ["Array(Int32)"],
      {"input.label", "input"}          => ["ChildEvent"],
      {"    @value", "@value"}          => ["T"],
    }.each do |(fragment, token), expected|
      row = lines.index!(&.includes?(fragment))
      col = lines[row].index!(token)
      hover = Crystalline::Lightweight::Hover.hover(source, row, col, query, filename: path).not_nil!
      rendered = hover.contents.as(LSP::MarkupContent).value.lines[1]
      rendered.lchop("#{token} : ").split(" | ").sort.should eq(expected), rendered
    end

    label = lines.index!(&.includes?("input.label"))
    definitions, _ = Crystalline::Lightweight::Definitions.definitions_and_reason(source, uri, label, lines[label].index!("label"), query, filename: path)
    declarations = lines.each_index.select { |i| lines[i].strip == "def label" }
    definitions.not_nil!.map(&.range.start.line).should eq([declarations.to_a[1]])

    edited = source.sub("Dispatch.use(ChildEvent.new)", "Dispatch.use(ParentEvent.new)")
    overlay = Crystalline::Lightweight::Index.from_source(edited, path).not_nil!
    dirty = Crystalline::Lightweight::Query.new(index, summary, overlay: overlay)
    row = lines.index!(&.includes?("input.label"))
    col = lines[row].index!("input")
    hover = Crystalline::Lightweight::Hover.hover(edited, row, col, dirty, filename: path).not_nil!
    hover.contents.as(LSP::MarkupContent).value.should contain("input : ParentEvent")
  end
end

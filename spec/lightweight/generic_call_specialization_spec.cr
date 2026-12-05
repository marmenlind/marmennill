require "spec"
require "../../src/crystalline/requires"
require "../../src/crystalline/main"

private def generic_hover(source, query, line_fragment, token, *, filename : String? = nil)
  lines = source.lines
  row = lines.index!(&.includes?(line_fragment))
  col = lines[row].index!(token)
  hover = Crystalline::Lightweight::Hover.hover(source, row, col, query, filename: filename).not_nil!
  hover.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1)
end

describe "generic call specialization" do
  it "specializes constructors, methods, blocks, and compiled generic overloads while preserving nilable try" do
    path = File.expand_path("../fixtures/generic_call_specialization.cr", __DIR__)
    source = File.read(path)
    uri = URI.parse("file://#{path}")
    syntax = Crystalline::Lightweight::Index.from_source(source, path).not_nil!
    prelude = Crystalline::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Crystalline::Analysis.compile(server, uri, fail_fast: true).not_nil!
    compiled = Crystalline::Lightweight::Index.from_program(result.program)
    summary = Crystalline::Lightweight::Summary.from_result(result)

    [{syntax, nil}, {compiled, summary}].each do |base, summaries|
      query = Crystalline::Lightweight::Query.new(base, summaries, secondary: prelude)
      active_file = summaries ? path : nil

      generic_hover(source, query, "numbers = Shelf::Box.new(1)", "new", filename: active_file).should eq(["Shelf::Box(T).new(item : T) : Shelf::Box(Int32)"])
      generic_hover(source, query, "words = Shelf::Box.new(\"x\")", "new", filename: active_file).should eq(["Shelf::Box(T).new(item : T) : Shelf::Box(String)"])
      generic_hover(source, query, "echoed_str =", "echo(", filename: active_file).should eq(["Shelf::Box(Int32)#echo(value : U) : String"])
      generic_hover(source, query, "echoed_str =", "echoed_str", filename: active_file).should eq(["echoed_str : String"])
      generic_hover(source, query, "echoed_int =", "echo(", filename: active_file).should eq(["Shelf::Box(String)#echo(mode : Int32 | Symbol, value : U) : Int32"])
      generic_hover(source, query, "echoed_int =", "echoed_int", filename: active_file).should eq(["echoed_int : Int32"])
      generic_hover(source, query, "mapped_list =", "map(", filename: active_file).should eq(["Array(Int32)#map() : Array(String)"])
      generic_hover(source, query, "mapped_list =", "mapped_list", filename: active_file).should eq(["mapped_list : Array(String)"])

      {
        "labeled" => {"Shelf::Box(Int32)", "Shelf::Box(Label)"},
        "sized"   => {"Shelf::Box(String)", "Shelf::Box(Int32)"},
        "again"   => {"Shelf::Box(String)", "Shelf::Box(String)"},
        "mixed"   => {"Shelf::Box(String)", "Shelf::Box(Int32 | String)"},
      }.each do |local, (owner, type)|
        row = "#{local} ="
        generic_hover(source, query, row, local, filename: active_file).should eq(["#{local} : #{type}"])
        generic_hover(source, query, row, "convert", filename: active_file).should eq(["#{owner}#convert(mode : Int32 | Symbol) : #{type}"])
      end

      generic_hover(source, query, "via_proc =", "via_proc", filename: active_file).should eq(["via_proc : Shelf::Box(String)"])
      generic_hover(source, query, "nested =", "unpack", filename: active_file).should eq(["Shelf::Box(String)#unpack() : Shelf::Box(Int32)"])
      generic_hover(source, query, "inherited =", "convert", filename: active_file).should eq(["Shelf::Box(String)#convert(mode : Int32 | Symbol) : Shelf::Box(Int32)"])
      generic_hover(source, query, "stable =", "stable =", filename: active_file).should eq(["stable : Shelf::Box(Label)"])
      generic_hover(source, query, "captured =", "rebind", filename: active_file).should eq(["Shelf::Box(Int32)#rebind() : Shelf::Box(String)"])
      generic_hover(source, query, "captured =", "number|", filename: active_file).should eq(["number : Int32"])
      generic_hover(source, query, "flagged =", "flagged", filename: active_file).should eq(["flagged : Shelf::Box(Bool)"])
      generic_hover(source, query, "maybe =", "maybe", filename: active_file).should eq(["maybe : Shelf::Box(String | Nil)"])
      generic_hover(source, query, "labeled =", "number|", filename: active_file).should eq(["number : Int32"])
      generic_hover(source, query, "again =", "number|", filename: active_file).should eq(["number : String"])
      generic_hover(source, query, "chosen =", "convert", filename: active_file).sort.should eq([
        "Shelf::Box(String)#convert(mode : Char) : Array(String)",
        "Shelf::Box(String)#convert(mode : Int32 | Symbol) : Shelf::Box(String)",
      ])
      generic_hover(source, query, "chosen =", "chosen", filename: active_file).first.lchop("chosen : ").split(" | ").sort.should eq(["Array(String)", "Shelf::Box(String)"])

      generic_hover(source, query, "tried = maybe.try", "val|", filename: active_file).should eq(["val : String"])
      generic_hover(source, query, "tried = maybe.try", "try", filename: active_file).first.should eq("try : String | Nil")
      generic_hover(source, query, "tried = maybe.try", "tried", filename: active_file).should eq(["tried : String | Nil"])
      generic_hover(source, query, "short_tried =", "try", filename: active_file).first.should eq("try : Int32 | Nil")
      generic_hover(source, query, "short_tried =", "short_tried", filename: active_file).should eq(["short_tried : Int32 | Nil"])
      generic_hover(source, query, "plain_tried =", "val|", filename: active_file).should eq(["val : String"])
      generic_hover(source, query, "plain_tried =", "try", filename: active_file).should eq(["Object#try() : Int32"])
      generic_hover(source, query, "plain_tried =", "plain_tried", filename: active_file).should eq(["plain_tried : Int32"])

      generic_hover(source, query, "|unbound,", "unbound", filename: active_file).should eq(["unbound : T"])
      entry = generic_hover(source, query, "|entry,", "entry", filename: active_file).first.lchop("entry : ").split(" | ").sort
      entry.should eq(summaries ? ["Int32", "Int64", "String"] : ["T"])
      generic_hover(source, query, "|only,", "only", filename: active_file).should eq([summaries ? "only : String" : "only : T"])

      edited = source.sub("{ |number| Label.new }", "{ |number| unavailable }")
      overlay = Crystalline::Lightweight::Index.from_source(edited, path).not_nil!
      dirty = Crystalline::Lightweight::Query.new(base, summaries, overlay: overlay, secondary: prelude)
      generic_hover(edited, dirty, "labeled =", "labeled", filename: active_file).should eq(["labeled : Shelf::Box(U)"])
      generic_hover(edited, dirty, "|only,", "only", filename: active_file).should eq(["only : T"])
    end
  end
end

require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

private def check_yielded_member(source, uri, query, row, expression, receiver_type, owner, target, target_line)
  line = source.lines[row - 1]
  start = line.index!(expression)
  local, member = expression.split('.', 2)
  hover = Marmennill::Lightweight::Hover.hover(source, row - 1, start, query)
  hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]).should eq("#{local} : #{receiver_type}"), line
  column = start + local.size + 1
  definitions = Marmennill::Lightweight::Definitions.definitions(source, uri, row - 1, column, query)
  definitions.try(&.map { |loc| {File.basename(loc.uri), loc.range.start.line + 1} }).should eq([{target, target_line}]), line
  context = Marmennill::CompletionContext.detect(line, column + 1, ".").not_nil!
  items = Marmennill::Lightweight::Completion.complete(source, row - 1, context, query)
  owners = items.try(&.select(&.filter_text.==(member)).map(&.detail.to_s.partition('#').first).uniq)
  owners.should eq([owner]), line
end

describe "yielded receivers" do
  it "binds each input in the selected declaration and follows forwarded yields across snapshots and edits" do
    path = File.expand_path("../fixtures/yielded_receivers.cr", __DIR__)
    source = File.read(path)
    uri = Marmennill::Utils.parse_file_uri(path)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.lines.should eq(%w(fine broad broad fine broad fine URI::Params::Builder String::Builder))
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(server, uri, fail_fast: true).not_nil!
    compiled = Marmennill::Lightweight::Index.from_program(result.program)
    summary = Marmennill::Lightweight::Summary.from_result(result)
    [{index, nil}, {compiled, summary}].each do |base, summaries|
      query = Marmennill::Lightweight::Query.new(base, summaries, secondary: early)
      {
        60 => {"tip.mark", "Nib", 5},
        61 => {"tip.mark", "Broad", 11},
        62 => {"spare.mark", "Broad", 11},
        63 => {"tip.mark", "Nib", 5},
        65 => {"ink.mark", "Broad", 11},
        66 => {"nib.mark", "Nib", 5},
      }.each do |row, (expression, type, target)|
        owner = "Printer::#{type}"
        check_yielded_member(source, uri, query, row, expression, owner, owner, File.basename(path), target)
      end
      check_yielded_member(source, uri, query, 73, "params.add", "URI::Params::Builder", "URI::Params::Builder", "params.cr", 497)
      row = source.lines.index! { |line| line.includes?("stream <<") }
      line = source.lines[row]
      hover = Marmennill::Lightweight::Hover.hover(source, row, line.index!("stream"), query)
      hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]).should eq("stream : String::Builder")
      member_hover = Marmennill::Lightweight::Hover.hover(source, row, line.rindex!("<<"), query)
      member_hover.try(&.contents.as(LSP::MarkupContent).value.lines[1..2].join("\n")).should match(/\A# IO\ndef <<.* : String::Builder\z/)
      operator = Marmennill::Lightweight::Definitions.definitions(source, uri, row, line.rindex!("<<"), query)
      operator.try(&.map { |loc| {File.basename(loc.uri), loc.range.start.line + 1} }).should eq([{"io.cr", 178}])

      edited = source.sub("Nib, Broad ->", "Broad, Nib ->")
        .sub("yield Nib.new, Broad.new", "yield Broad.new, Nib.new")
        .sub("nib = Nib.new", "nib = Broad.new")
      overlay = Marmennill::Lightweight::Index.from_source(edited, path).not_nil!
      dirty = Marmennill::Lightweight::Query.new(base, summaries, overlay: overlay, secondary: early)
      {60 => "tip.mark", 66 => "nib.mark"}.each do |row, expression|
        check_yielded_member(edited, uri, dirty, row, expression, "Printer::Broad", "Printer::Broad", File.basename(path), 11)
      end

      changed_overloads = source.sub("select_ink(number : Int32", "select_ink(number : Int64")
        .sub("select_ink(text : String", "select_ink(text")
      {"", "ma"}.each do |prefix|
        lines = changed_overloads.lines
        lines[59] = "      tip.#{prefix}"
        buffer = lines.join("\n")
        fixed = Marmennill::BrokenSourceFixer.fix(buffer)
        overlay = Marmennill::Lightweight::Index.from_source(fixed, path).not_nil!
        dirty = Marmennill::Lightweight::Query.new(base, summaries, overlay: overlay, secondary: early)
        context = Marmennill::CompletionContext.detect(lines[59], lines[59].size, ".").not_nil!
        items = Marmennill::Lightweight::Completion.complete(fixed, 59, context, dirty)
        items.try(&.select(&.filter_text.==("mark")).map(&.detail.to_s)).should eq(["Printer::Broad#mark() : String"])
      end
    end
  end
end

require "spec"
require "file_utils"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::DocumentFacts do
  it "normalizes UTF-16 columns inside surrogate pairs and at token ends" do
    line = "\u{1F680} token!  "
    facts = Marmennill::Lightweight::DocumentFacts

    facts.normalized_column(line, 1).should be_nil
    facts.normalized_column(line, 3).should eq(2)
    facts.normalized_column(line, 9).should eq(7)
    facts.normalized_column(line, 10).should be_nil
    facts.normalized_column(line.rstrip, 9).should eq(7)
  end

  it "splits leading ! prefix from ivar/cvar/local while preserving method bangs and !=" do
    line = "  if !@ready && !@@global_ok && !local_ok && save! && a != b"

    ready_col = line.index("ready").not_nil!
    span = Marmennill::Lightweight::DocumentFacts.token_span(line, ready_col)
    span.should_not be_nil
    s, e = span.not_nil!
    line[s, e - s].should eq("@ready")

    # Cursor directly on the unary `!` operator does not resolve the operand token
    bang_col = line.index("!@ready").not_nil!
    Marmennill::Lightweight::DocumentFacts.token_span(line, bang_col).should be_nil

    cvar_col = line.index("global_ok").not_nil!
    s2, e2 = Marmennill::Lightweight::DocumentFacts.token_span(line, cvar_col).not_nil!
    line[s2, e2 - s2].should eq("@@global_ok")

    local_col = line.index("local_ok").not_nil!
    s3, e3 = Marmennill::Lightweight::DocumentFacts.token_span(line, local_col).not_nil!
    line[s3, e3 - s3].should eq("local_ok")

    save_col = line.index("save!").not_nil!
    s4, e4 = Marmennill::Lightweight::DocumentFacts.token_span(line, save_col).not_nil!
    line[s4, e4 - s4].should eq("save!")
  end

  it "slices qualified paths to the clicked prefix segment across all segments" do
    line = "  err = ::LavinMQ::AMQP::Queue::ClosedError.new"
    facts = Marmennill::Lightweight::DocumentFacts.new("file:///tmp/test.cr", line)

    p0 = facts.path_prefix_at(0, line.index("LavinMQ").not_nil!).not_nil!
    p0.prefix.should eq("::LavinMQ")
    p0.segment.should eq("LavinMQ")
    p0.segment_index.should eq(0)
    p0.global.should be_true

    p1 = facts.path_prefix_at(0, line.index("AMQP").not_nil!).not_nil!
    p1.prefix.should eq("::LavinMQ::AMQP")
    p1.segment.should eq("AMQP")
    p1.segment_index.should eq(1)

    p2 = facts.path_prefix_at(0, line.index("Queue").not_nil!).not_nil!
    p2.prefix.should eq("::LavinMQ::AMQP::Queue")
    p2.segment.should eq("Queue")
    p2.segment_index.should eq(2)

    p3 = facts.path_prefix_at(0, line.index("ClosedError").not_nil!).not_nil!
    p3.prefix.should eq("::LavinMQ::AMQP::Queue::ClosedError")
    p3.segment.should eq("ClosedError")
    p3.segment_index.should eq(3)
  end

  it "resolves qualified path segments accurately in Definitions and Hover with astral Unicode offsets" do
    src = <<-CRYSTAL
    module Alpha
      module Beta
        class Gamma
          def ping : Int32
            42
          end
        end
      end
    end

    def probe
      tag = "ðŸš€"; x = Alpha::Beta::Gamma.new
      x.ping
    end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(src, "/tmp/alpha_beta.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    uri = URI.parse("file:///tmp/alpha_beta.cr")

    lines = src.lines(chomp: false)
    call_line_idx = lines.index(&.includes?("Alpha::Beta::Gamma")).not_nil!
    call_line = lines[call_line_idx]

    # Compute UTF-16 columns with astral emoji ðŸš€ preceding the path
    alpha_utf16 = Marmennill::PositionUtils.char_to_utf16_index(call_line, call_line.index("Alpha").not_nil!)
    beta_utf16 = Marmennill::PositionUtils.char_to_utf16_index(call_line, call_line.index("Beta").not_nil!)
    gamma_utf16 = Marmennill::PositionUtils.char_to_utf16_index(call_line, call_line.index("Gamma").not_nil!)

    def_alpha = Marmennill::Lightweight::Definitions.definitions(src, uri, call_line_idx, alpha_utf16, query).not_nil!
    def_alpha.first.range.start.line.should eq(0)

    def_beta = Marmennill::Lightweight::Definitions.definitions(src, uri, call_line_idx, beta_utf16, query).not_nil!
    def_beta.first.range.start.line.should eq(1)

    def_gamma = Marmennill::Lightweight::Definitions.definitions(src, uri, call_line_idx, gamma_utf16, query).not_nil!
    def_gamma.first.range.start.line.should eq(2)

    hov_beta = Marmennill::Lightweight::Hover.hover(src, call_line_idx, beta_utf16, query, filename: "/tmp/alpha_beta.cr").not_nil!
    hov_beta.contents.as(LSP::MarkupContent).value.should contain("Alpha::Beta:Module")

    resolution = Marmennill::Lightweight::Resolution.new(src, uri, query, filename: "/tmp/alpha_beta.cr")
    res_beta = resolution.resolve_cursor(call_line_idx, beta_utf16).not_nil!
    res_beta.symbol_id.kind.should eq(Marmennill::Lightweight::SymbolKind::Module)
    res_beta.symbol_id.name.should eq("Beta")
    res_beta.value_type.not_nil!.module_type.should be_true
    res_beta.targets.first.start_line.should eq(1)
  end

  it "distinguishes selected declarations with unknown return from unresolved symbols" do
    src = <<-CRYSTAL
    class UnknownRet
      def opaque_step(raw)
        raw
      end

      def run(arg)
        opaque_step(arg)
      end
    end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(src, "/tmp/unknown_ret.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    uri = URI.parse("file:///tmp/unknown_ret.cr")
    res = Marmennill::Lightweight::Resolution.new(src, uri, query, filename: "/tmp/unknown_ret.cr")

    line_idx = src.lines(chomp: false).index(&.includes?("opaque_step(arg)")).not_nil!
    col = src.lines(chomp: false)[line_idx].index("opaque_step").not_nil!

    # Direct `self.` resolution via `.opaque_step`
    src_self = src.gsub("opaque_step(arg)", "self.opaque_step(arg)")
    index2 = Marmennill::Lightweight::Index.from_source(src_self, "/tmp/unknown_ret.cr").not_nil!
    query2 = Marmennill::Lightweight::Query.new(index2)
    res2 = Marmennill::Lightweight::Resolution.new(src_self, uri, query2, filename: "/tmp/unknown_ret.cr")
    l_idx = src_self.lines(chomp: false).index(&.includes?("self.opaque_step")).not_nil!
    c_idx = src_self.lines(chomp: false)[l_idx].index("opaque_step").not_nil!

    sym = res2.resolve_cursor(l_idx, c_idx).not_nil!
    sym.selected_declaration.should be_true
    sym.value_type.should be_nil
    sym.targets.first.start_line.should eq(1)
    res.resolve_cursor(0, 0).should be_nil
  end

  it "slices Crystal::Path prefix in compiler fallback Utils.locations_from_path" do
    path_ast = Crystal::Path.new(["Outer", "Inner", "Leaf"], global: false)
    path_ast.location = Crystal::Location.new("/tmp/test.cr", 10, 5)

    p0 = Marmennill::Utils.path_prefix_at(path_ast, 5)
    p0.names.should eq(["Outer"])

    p1 = Marmennill::Utils.path_prefix_at(path_ast, 12)
    p1.names.should eq(["Outer", "Inner"])

    p2 = Marmennill::Utils.path_prefix_at(path_ast, 20)
    p2.names.should eq(["Outer", "Inner", "Leaf"])
  end
end

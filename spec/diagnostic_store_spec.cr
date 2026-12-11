require "spec"
require "../src/marmennill/requires"
require "../src/marmennill/main"

describe Marmennill::DiagnosticStore do
  it "keeps 4 lanes isolated, restores saved compiler errors on syntax repair, and isolates reopen tokens" do
    store = Marmennill::DiagnosticStore.new
    uri_a = "file:///proj/src/a.cr"
    uri_b = "file:///proj/src/b.cr"

    saved_a = LSP::Diagnostic.new(line: 2, column: 1, size: 3, message: "undefined method 'foo'", source: "/proj/src/a.cr")
    saved_b = LSP::Diagnostic.new(line: 4, column: 1, size: 3, message: "type error in b", source: "/proj/src/b.cr")
    syntax_a = LSP::Diagnostic.new(line: 1, column: 1, size: 1, message: "unexpected EOF", source: "/proj/src/a.cr")

    store.set_saved_compiler(uri_a, [saved_a])
    store.set_saved_compiler(uri_b, [saved_b])

    store.set_syntax(uri_a, [syntax_a])
    store.effective_diagnostics(uri_a).map(&.message).should eq(["unexpected EOF"])
    store.clear_syntax(uri_a).should be_true
    store.effective_diagnostics(uri_a).map(&.message).should eq(["undefined method 'foo'"])
    store.effective_diagnostics(uri_b).map(&.message).should eq(["type error in b"])

    uri = URI.parse(uri_a)
    doc1 = Marmennill::TextDocument.new(uri, nil, "puts 1\n", 1)
    doc2 = Marmennill::TextDocument.new(uri, nil, "puts 2\n", 1)
    doc2.open_token.should be > doc1.open_token

    snap = Marmennill::DiagnosticStore::DispatchSnapshot.new(
      1_u64,
      nil,
      [] of String,
      {uri_a => Marmennill::DiagnosticStore::DocumentVersion.new(doc1.open_token, 1, false)},
    )
    current = {uri_a => Marmennill::DiagnosticStore::DocumentVersion.new(doc2.open_token, 1, false)}
    store.snapshot_valid?(snap, 1_u64, current, uri_a).should be_false
  end

  it "detects mid-file literal call errors in non-entry files via index fallback without false positives" do
    prelude = Marmennill::Lightweight::Index.from_source(<<-CRYSTAL, "/stdlib/int.cr")
      class Int32
        def to_s : String
          ""
        end
      end
    CRYSTAL
    prelude = prelude.not_nil!
    checker = Marmennill::ProjectCallDiagnostics.from_indexes(nil, prelude).not_nil!

    saved = <<-CRYSTAL
      module MyLib
        def self.ok(n : Int32) : String
          n.to_s
        end
      end
    CRYSTAL
    broken = <<-CRYSTAL
      module MyLib
        def self.ok(n : Int32) : String
          123.__nonexistent_mid_file_call
          n.to_s
        end
      end
    CRYSTAL
    valid_edit = <<-CRYSTAL
      module MyLib
        def self.ok(n : Int32) : String
          123.to_s
        end
      end
    CRYSTAL

    ast_broken = Crystal::Parser.new(broken).tap { |p| p.filename = "/lib/src/sub.cr" }.parse
    res_bad = checker.check("/lib/src/sub.cr", ast_broken, saved, [] of {String, String, String?}).not_nil!
    res_bad.diagnostics.size.should eq(1)
    res_bad.diagnostics.first.message.should contain("undefined method '__nonexistent_mid_file_call' for Int32")

    ast_ok = Crystal::Parser.new(valid_edit).tap { |p| p.filename = "/lib/src/sub.cr" }.parse
    res_ok = checker.check("/lib/src/sub.cr", ast_ok, saved, [] of {String, String, String?}).not_nil!
    res_ok.diagnostics.should be_empty
  end
end

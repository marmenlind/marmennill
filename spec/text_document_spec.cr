require "spec"
require "lsp/server"
require "../src/marmennill/text_document"

private def doc(contents : String)
  Marmennill::TextDocument.new(URI.parse("file:///tmp/test.cr"), nil, contents)
end

describe Marmennill::TextDocument do
  it "reuses text until an applied change, ignoring older notifications" do
    document = doc("a😀b\r\n")
    original = document.contents
    document.contents.should be(original)
    range = LSP::Range.new(
      start: LSP::Position.new(line: 0, character: 3),
      end: LSP::Position.new(line: 0, character: 4),
    )
    document.update_contents([{"c", range}], version: 1)
    applied = document.contents
    applied.should eq("a😀c\r\n")
    applied.should_not be(original)
    document.contents.should be(applied)

    document.update_contents([{"d", range}], version: 3)
    latest = document.contents
    latest.should eq("a😀d\r\n")
    latest.should_not be(applied)
    document.update_contents([{"e", range}], version: 2)
    document.update_contents([{"obsolete", nil}], version: 1)
    document.contents.should be(latest)
    document.version.should eq(3)

    document.update_contents([{"full\n", nil}], version: 4)
    document.contents.should eq("full\n")
    document.contents.should_not be(latest)
    document.contents = "direct\n"
    document.contents.should eq("direct\n")
    document.contents.should be(document.contents)
  end

  it "computes EOF position for empty contents" do
    document = doc("")

    document.eof_position.line.should eq(0)
    document.eof_position.character.should eq(0)
  end

  it "computes EOF position for contents ending with a newline" do
    document = doc("foo\nbar\n")

    document.eof_position.line.should eq(2)
    document.eof_position.character.should eq(0)
  end

  it "computes EOF position for contents without a trailing newline" do
    document = doc("foo\nbar")

    document.eof_position.line.should eq(1)
    document.eof_position.character.should eq(3)
  end

  it "preserves the exact line prefix during partial updates" do
    document = doc("foo\nbar\n")

    document.update_contents([
      {"", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 4),
        end: LSP::Position.new(line: 1, character: 0),
      )},
    ], version: 1)

    document.contents.should eq("foo\nbar\n")
  end

  it "clamps out of range update columns to the line content" do
    document = doc("abc\ndef\n")

    document.update_contents([
      {"X", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 3),
        end: LSP::Position.new(line: 0, character: 999),
      )},
    ], version: 1)

    document.contents.should eq("abcX\ndef\n")
  end

  it "clamps an out of range end column when replacing across lines" do
    document = doc("abc\ndef\n")

    document.update_contents([
      {"Z", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 1),
        end: LSP::Position.new(line: 1, character: 999),
      )},
    ], version: 1)

    document.contents.should eq("aZ\n")
  end

  it "counts update columns as UTF-16 code units after an astral character" do
    document = doc("a😀b\n")

    document.update_contents([
      {"!", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 3),
        end: LSP::Position.new(line: 0, character: 4),
      )},
    ], version: 1)

    document.contents.should eq("a😀!\n")
  end

  it "counts update columns as UTF-16 code units when replacing an astral character" do
    document = doc("a😀b\n")

    document.update_contents([
      {"?", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 1),
        end: LSP::Position.new(line: 0, character: 3),
      )},
    ], version: 1)

    document.contents.should eq("a?b\n")
  end

  it "keeps carriage returns out of the updated line content" do
    document = doc("abc\r\ndef\r\n")

    # End of line 0, where an LSP position stops before the terminator.
    document.update_contents([
      {"X", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 3),
        end: LSP::Position.new(line: 0, character: 3),
      )},
    ], version: 1)

    document.contents.should eq("abcX\r\ndef\r\n")

    # Replacing the whole of line 1 must keep its own terminator.
    document.update_contents([
      {"Z", LSP::Range.new(
        start: LSP::Position.new(line: 1, character: 0),
        end: LSP::Position.new(line: 1, character: 3),
      )},
    ], version: 2)

    document.contents.should eq("abcX\r\nZ\r\n")
  end

  it "updates the version on full document updates" do
    document = doc("foo\n")

    document.update_contents([
      {"bar\n", nil},
    ], version: 7)

    document.contents.should eq("bar\n")
    document.version.should eq(7)
  end

  it "applies skipped versions and sequential batch ranges in UTF-16" do
    document = doc("first\r\na🎉b")
    range = ->(left : Int32, right : Int32) {
      LSP::Range.new(start: LSP::Position.new(line: 1, character: left),
        end: LSP::Position.new(line: 1, character: right))
    }
    document.eof_position.line.should eq(1)
    document.eof_position.character.should eq(4)
    document.update_contents([{"!", range.call(3, 4)}], version: 4)
    document.update_contents([{"🎉", range.call(1, 1)}, {"?", range.call(5, 6)}], version: 6)
    document.contents.should eq("first\r\na🎉🎉?")
    document.version.should eq(6)
    document.eof_position.character.should eq(6)
    document.update_contents([{"b", range.call(1, 3)}], version: 7)
    document.contents.should eq("first\r\nab🎉?")
    document.version.should eq(7)
  end

  it "applies equal and absent versions without losing the high water mark" do
    document = doc("")
    range = LSP::Range.new(start: LSP::Position.new(line: 0, character: 0),
      end: LSP::Position.new(line: 0, character: 1))
    document.update_contents([{"a", nil}, {"b", range}], version: 4)
    document.contents.should eq("b")
    document.update_contents([{"c", range}], version: 4)
    document.contents.should eq("c")
    document.update_contents([{"d", range}])
    document.contents.should eq("d")
    document.version.should eq(4)
  end

  it "tracks dirty state across edits and saves" do
    document = doc("foo\n")

    document.dirty?.should be_false

    document.update_contents([
      {"bar", LSP::Range.new(
        start: LSP::Position.new(line: 0, character: 0),
        end: LSP::Position.new(line: 0, character: 3),
      )},
    ], version: 1)

    document.dirty?.should be_true

    document.mark_saved

    document.dirty?.should be_false
  end
end

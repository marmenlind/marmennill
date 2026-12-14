require "spec"
require "lsp/server"
require "../src/marmennill/completion_context"

describe Marmennill::CompletionContext do
  it "returns nil inside comments" do
    context = Marmennill::CompletionContext.detect("foo # bar.", 10, ".")
    context.should be_nil
  end

  it "returns nil inside quoted strings" do
    context = Marmennill::CompletionContext.detect("\"foo.bar\"", 7, nil)
    context.should be_nil
  end

  it "returns nil inside regex literals" do
    context = Marmennill::CompletionContext.detect("/foo./", 5, nil)
    context.should be_nil
  end

  it "returns nil inside percent string literals" do
    context = Marmennill::CompletionContext.detect("%(foo.bar)", 8, nil)
    context.should be_nil
  end

  it "still completes after a closed string literal" do
    context = Marmennill::CompletionContext.detect("\"a\".up", 6, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(4)
    context.replace_end.should eq(6)
  end

  it "still completes after a closed regex literal" do
    context = Marmennill::CompletionContext.detect("/a/.up", 6, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(4)
    context.replace_end.should eq(6)
  end

  it "still completes after a closed percent string literal" do
    context = Marmennill::CompletionContext.detect("%(a).up", 7, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(4)
    context.replace_start.should eq(5)
    context.replace_end.should eq(7)
  end

  it "detects dot completion from an identifier fragment" do
    context = Marmennill::CompletionContext.detect("foo.ba", 6, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(4)
    context.replace_end.should eq(6)
  end

  it "detects namespace completion from a path fragment" do
    context = Marmennill::CompletionContext.detect("Foo::Ba", 7, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(":")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(5)
    context.replace_end.should eq(7)
  end

  it "detects ivar completion and includes the sigil in replacement" do
    context = Marmennill::CompletionContext.detect("@iv", 3, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq("@")
    context.analysis_column.should eq(0)
    context.replace_start.should eq(0)
    context.replace_end.should eq(3)
  end

  it "detects a lone @ as ivar completion" do
    context = Marmennill::CompletionContext.detect("    @", 5, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq("@")
    context.analysis_column.should eq(4)
    context.replace_start.should eq(4)
    context.replace_end.should eq(5)
  end

  it "does not let a placeholder after the sigil widen the replace range" do
    context = Marmennill::CompletionContext.detect("    @placeholder", 5, nil)
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq("@")
    context.replace_start.should eq(4)
    context.replace_end.should eq(5)
  end

  it "handles explicit dot triggers" do
    context = Marmennill::CompletionContext.detect("foo.", 4, ".")
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(4)
    context.replace_end.should eq(4)
  end

  it "recognizes partial and complete operator names directly after a receiver dot" do
    ["=", "==", "!=", "<<", "[", "[]?", "/", "%"].each do |operator|
      line = "foo.#{operator}(arg)"
      context = Marmennill::CompletionContext.detect(line, 4 + operator.size, nil).not_nil!
      context.trigger_character.should eq(".")
      context.analysis_prefix.should eq("foo")
      context.typed_fragment.should eq(operator)
    end

    infix = Marmennill::CompletionContext.detect("foo.bar <<", 10, nil).not_nil!
    infix.trigger_character.should be_nil
  end

  it "infers the dot trigger when the reported trigger is an identifier character" do
    # Clients register the identifier characters as completion triggers:
    # typing `foo.a` arrives with trigger "a", but the receiver analysis
    # must still end at the dot or the method list is replaced by context
    # items.
    context = Marmennill::CompletionContext.detect("foo.a", 5, "a")
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(".")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(4)
    context.replace_end.should eq(5)
  end

  it "infers the :: trigger from an identifier-character trigger" do
    context = Marmennill::CompletionContext.detect("Foo::B", 6, "B")
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq(":")
    context.analysis_column.should eq(3)
    context.replace_start.should eq(5)
    context.replace_end.should eq(6)
  end

  it "infers the sigil trigger from an identifier-character trigger" do
    context = Marmennill::CompletionContext.detect("@docu", 5, "u")
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq("@")
    context.analysis_column.should eq(0)
    context.replace_start.should eq(0)
    context.replace_end.should eq(5)
  end

  it "keeps plain-word completions in context mode for identifier triggers" do
    context = Marmennill::CompletionContext.detect("  greeter", 9, "r")
    context.should_not be_nil
    context = context.not_nil!

    context.trigger_character.should eq("r")
    context.analysis_column.should eq(9)
  end

  it "detects member completions inside unfinished interpolations and rejects literal prose" do
    open_dot = %(    @label = "😀 \#{receiver.)
    dot_ctx = Marmennill::CompletionContext.detect(open_dot, Marmennill::PositionUtils.char_to_utf16_index(open_dot, open_dot.size), ".").not_nil!
    dot_ctx.trigger_character.should eq(".")
    dot_range = dot_ctx.completion_range(0)
    dot_range.start.character.should eq(28)
    dot_range.end.character.should eq(28)

    open_prefix = %(    @label = "😀 \#{receiver.pro)
    prefix_ctx = Marmennill::CompletionContext.detect(open_prefix, Marmennill::PositionUtils.char_to_utf16_index(open_prefix, open_prefix.size), "o").not_nil!
    prefix_ctx.trigger_character.should eq(".")
    prefix_range = prefix_ctx.completion_range(0)
    prefix_range.start.character.should eq(28)
    prefix_range.end.character.should eq(31)

    braced = %(    @label = "😀 \#{ {k: 1}.si)
    braced_ctx = Marmennill::CompletionContext.detect(braced, Marmennill::PositionUtils.char_to_utf16_index(braced, braced.size), "i").not_nil!
    braced_ctx.trigger_character.should eq(".")

    escaped = %(    @label = "😀 \\\#{receiver.pro")
    Marmennill::CompletionContext.detect(escaped, Marmennill::PositionUtils.char_to_utf16_index(escaped, escaped.size - 1), "o").should be_nil

    comment = %(# note \#{receiver.pro)
    Marmennill::CompletionContext.detect(comment, comment.size, "o").should be_nil

    inner_string = %[    @label = "😀 \#{foo("receiver.pro]
    Marmennill::CompletionContext.detect(inner_string, Marmennill::PositionUtils.char_to_utf16_index(inner_string, inner_string.size), "o").should be_nil

    trailing_prose = %(    @label = "😀 \#{receiver.ok} prose.pro")
    Marmennill::CompletionContext.detect(trailing_prose, Marmennill::PositionUtils.char_to_utf16_index(trailing_prose, trailing_prose.size - 1), "o").should be_nil
  end

  it "detects dot and prefix completions after a closed string interpolation" do
    after_dot = %(        Log.info { "Uploaded all \#{requested_files.size} files" } unless requested_files.)
    dot_ctx = Marmennill::CompletionContext.detect(after_dot, after_dot.size, ".").not_nil!
    dot_ctx.trigger_character.should eq(".")
    dot_ctx.analysis_column.should eq(after_dot.size - 1)
    dot_ctx.replace_start.should eq(after_dot.size)

    after_prefix = %(        Log.info { "Uploaded all \#{requested_files.size} files" } unless requested_files.em)
    prefix_ctx = Marmennill::CompletionContext.detect(after_prefix, after_prefix.size, "m").not_nil!
    prefix_ctx.trigger_character.should eq(".")
    prefix_ctx.analysis_column.should eq(after_prefix.size - 3)
    prefix_ctx.replace_start.should eq(after_prefix.size - 2)
    prefix_ctx.replace_end.should eq(after_prefix.size)

    after_hash_string = %(puts "a \# b" unless items.)
    hash_ctx = Marmennill::CompletionContext.detect(after_hash_string, after_hash_string.size, ".").not_nil!
    hash_ctx.trigger_character.should eq(".")

    after_division = %(x = (a + b)/c; items.)
    div_ctx = Marmennill::CompletionContext.detect(after_division, after_division.size, ".").not_nil!
    div_ctx.trigger_character.should eq(".")
  end
end

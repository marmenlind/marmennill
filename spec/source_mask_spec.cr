require "spec"
require "../src/crystalline/source_mask"

describe Crystalline::SourceMask do
  it "masks comments" do
    mask = Crystalline::SourceMask.new("x = 1 # the end\n")
    mask.comment_or_string?(0, 6).should be_true
    mask.comment_or_string?(0, 4).should be_false
  end

  it "masks string and char literals but not surrounding code" do
    source = %(x = "foo" + 'c' + "bar"\n)
    mask = Crystalline::SourceMask.new(source)
    mask.comment_or_string?(0, 5).should be_true  # inside "foo"
    mask.comment_or_string?(0, 13).should be_true # inside 'c'
    mask.comment_or_string?(0, 20).should be_true # inside "bar"
    mask.comment_or_string?(0, 2).should be_false # code
  end

  it "masks heredoc bodies until the terminator" do
    source = <<-SRC
      def demo
        text = <<-CRYSTAL
      hello world
        CRYSTAL
        text
      end
    SRC
    mask = Crystalline::SourceMask.new(source)
    mask.comment_or_string?(2, 0).should be_true # heredoc body
    mask.comment_or_string?(2, 6).should be_true
    mask.comment_or_string?(3, 0).should be_false # terminator line
    mask.comment_or_string?(4, 4).should be_false # code after
  end

  it "does not mistake shift-left expressions for heredocs" do
    mask = Crystalline::SourceMask.new("x << y\nz = 1\n")
    mask.comment_or_string?(1, 0).should be_false
  end

  it "unmasks code inside closed and unfinished interpolations while masking adjacent prose" do
    open_line = %(x = "prefix \#{receiver.pro)
    open_mask = Crystalline::SourceMask.new(open_line)
    open_mask.comment_or_string?(0, 6).should be_true
    open_mask.comment_or_string?(0, 12).should be_true
    open_mask.comment_or_string?(0, 13).should be_true
    open_mask.comment_or_string?(0, 14).should be_false
    open_mask.comment_or_string?(0, open_line.index('.').not_nil!).should be_false
    open_mask.inside_interpolation?(0, open_line.size).should be_true

    closed_line = %(x = "prefix \#{receiver.pro} suffix")
    closed_mask = Crystalline::SourceMask.new(closed_line)
    closed_mask.comment_or_string?(0, 12).should be_true
    closed_mask.comment_or_string?(0, closed_line.index('.').not_nil!).should be_false
    closed_mask.inside_interpolation?(0, closed_line.index('}').not_nil!).should be_true
    closed_mask.comment_or_string?(0, closed_line.index("suffix").not_nil!).should be_true
    closed_mask.inside_interpolation?(0, closed_line.index("suffix").not_nil!).should be_false

    escaped_line = %(x = "prefix \\\#{receiver.pro")
    escaped_mask = Crystalline::SourceMask.new(escaped_line)
    escaped_mask.comment_or_string?(0, escaped_line.index('.').not_nil!).should be_true
    escaped_mask.inside_interpolation?(0, escaped_line.index('.').not_nil!).should be_false

    nested_line = %[x = "a \#{foo("prose}text", {k: 1}.si]
    nested_mask = Crystalline::SourceMask.new(nested_line)
    nested_mask.comment_or_string?(0, nested_line.index("prose").not_nil!).should be_true
    nested_mask.comment_or_string?(0, nested_line.rindex('.').not_nil!).should be_false
    nested_mask.inside_interpolation?(0, nested_line.size).should be_true

    inner_unclosed = %[x = "a \#{foo("prose]
    inner_mask = Crystalline::SourceMask.new(inner_unclosed)
    inner_mask.comment_or_string?(0, inner_unclosed.size).should be_true
    inner_mask.inside_interpolation?(0, inner_unclosed.size).should be_false
  end
end

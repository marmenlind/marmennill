require "digest/sha256"
require "uri"
require "./position_utils"
require "./project"

class Marmennill::TextDocument
  getter uri : URI
  getter path : String
  @inner_contents : Array(String) = [] of String
  @contents : String?
  @content_sha256 : String? = nil
  @saved_sha256 : String?
  getter! version : Int32
  # Only the original, unrepaired editor parse may certify a read.
  getter parsed_ast : Crystal::ASTNode?
  getter? syntax_error = false

  # Share the overlay parse with diagnostics and read-only features. An
  # opened file may already differ from disk, even at version one.
  def parse_syntax : Crystal::SyntaxException?
    parser = Crystal::Parser.new(contents)
    parser.filename = @path
    parser.wants_doc = true
    @parsed_ast = parser.parse
    nil
  rescue error : Crystal::SyntaxException
    @syntax_error = true
    error
  end

  def release_clean_ast : Nil
    @parsed_ast = nil unless unsaved?
  end

  # The client-assigned version, or 0 when the client never sent one.
  def version_number : Int32
    @version || 0
  end

  getter? project : Project?
  @@next_open_token = Atomic(UInt64).new(0_u64)

  getter? dirty = false
  getter open_token : UInt64 = @@next_open_token.add(1_u64) + 1_u64
  getter saved_contents : String?
  getter? disk_overlay = false

  # A disk-backed overlay has already been saved by the host. Its editor
  # baseline stays pinned to the compiled revision until publication.
  def anchor_disk_overlay(baseline : String)
    mark_saved(baseline)
    @disk_overlay = unsaved?
  end

  def initialize(@uri, @project, contents : String, @version : Int32? = nil)
    @path = Utils.uri_to_path(@uri)
    self.contents = contents
    @dirty = false
    @saved_contents = read_saved_contents(contents)
  end

  private def read_saved_contents(contents : String) : String?
    return unless @uri.scheme == "file"
    return unless (info = File.info?(path)) && info.file?
    saved = File.read(path)
    contents == saved ? contents : saved
  rescue File::Error
    nil
  end

  def unsaved? : Bool
    contents != @saved_contents
  end

  def contents=(contents : String)
    @inner_contents = contents.lines(chomp: false)
    @contents = contents
    @content_sha256 = nil
    @parsed_ast = nil
    @syntax_error = false
  end

  def contents : String
    @contents ||= @inner_contents.join
  end

  def contents(range : LSP::Range) : String
    lines = @inner_contents[range.start.line...range.end.line]
    if range.end.character > 0
      last = @inner_contents[range.end.line].chomp
      lines << last[...PositionUtils.utf16_to_char_index(last, range.end.character)]
    end
    if range.start.character > 0
      first = lines.first
      lines[0] = first[PositionUtils.utf16_to_char_index(first.chomp, range.start.character)..]
    end
    lines.join
  end

  def content_sha256 : String
    @content_sha256 ||= Digest::SHA256.hexdigest(contents)
  end

  def saved_sha256 : String?
    return unless saved = @saved_contents
    @saved_sha256 ||= saved == contents ? content_sha256 : Digest::SHA256.hexdigest(saved)
  end

  def lines_nb : Int32
    @inner_contents.size
  end

  def eof_position : LSP::Position
    if (last_line = @inner_contents.last?)
      if last_line.ends_with?("\n")
        LSP::Position.new(line: @inner_contents.size, character: 0)
      else
        LSP::Position.new(line: @inner_contents.size - 1, character: PositionUtils.char_to_utf16_index(last_line, last_line.size))
      end
    else
      LSP::Position.new(line: 0, character: 0)
    end
  end

  def update_contents(content_changes : Array({String, LSP::Range?}), version : Int32? = nil)
    # The reader serializes notifications. Client versions can skip ticks.
    return false if version && (current = @version) && version < current
    @version = version if version
    content_changes.each do |text, range|
      range ? partial_update(text, range) : full_update(text)
    end
    @dirty = unsaved?
    true
  end

  record SaveSnapshot, open_token : UInt64, version : Int32?, dirty : Bool,
    unsaved : Bool, saved_contents : String?, contents : String

  def save_snapshot : SaveSnapshot
    SaveSnapshot.new(open_token, version?, dirty?, unsaved?, saved_contents, contents)
  end

  def mark_saved(saved : String? = contents)
    @disk_overlay = false
    @saved_contents = saved
    @saved_sha256 = nil
    @dirty = contents != saved
    @parsed_ast = nil unless @dirty
  end

  private def partial_update(contents : String, range : LSP::Range)
    start_line = @inner_contents[range.start.line]? || ""
    end_line = @inner_contents[range.end.line]? || ""
    # LSP columns are UTF-16 code units, unlike Crystal string indices.
    #
    # The end column is clamped to the line content: slicing out of range would
    # include the line terminator or duplicate the whole line. The start column
    # is deliberately left as is: a column past the line end keeps the whole
    # prefix, which is what an edit spanning the line break expects.
    prefix = start_line[...PositionUtils.utf16_to_char_index(start_line, range.start.character)]
    end_column = PositionUtils.utf16_to_char_index(end_line, range.end.character).clamp(0, end_line.chomp.size)
    suffix = end_line[end_column..]
    replacement_lines = String.build { |str|
      str << prefix << contents << suffix
    }.lines(chomp: false)
    @inner_contents = (@inner_contents[...range.start.line]? || [] of String) + replacement_lines + (@inner_contents[range.end.line + 1...]? || [] of String)
    @contents = nil
    @content_sha256 = nil
    @parsed_ast = nil
    @syntax_error = false
  end

  private def full_update(contents : String)
    self.contents = contents
  end
end

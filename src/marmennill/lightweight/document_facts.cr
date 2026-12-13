require "lsp/server"
require "compiler/crystal/syntax"
require "../position_utils"
require "../source_mask"
require "../utils"

module Marmennill::Lightweight
  # Canonical half-open source span `[start, end)` carrying both character
  # offsets (for Crystal syntax/AST locations) and UTF-16 code-unit columns (for
  # LSP wire boundaries).
  record TextSpan,
    line : Int32,
    start_char : Int32,
    end_char : Int32,
    start_utf16 : Int32,
    end_utf16 : Int32

  enum CursorRole
    Declaration
    Read
    Write
    Call
    TypeUse
    CommentOrString
    NamedTupleKey
    Unknown
  end

  record PathPrefix,
    prefix : String,
    full_path : String,
    segment : String,
    segment_index : Int32,
    global : Bool,
    prefix_span : TextSpan,
    segment_span : TextSpan,
    full_span : TextSpan

  record CursorToken,
    text : String,
    span : TextSpan,
    role : CursorRole,
    path_prefix : PathPrefix? = nil,
    origin : String? = nil

  # Versioned syntax-level facts for a single Crystal document buffer.
  #
  # Centralizes canonical UTF-16 <-> character coordinate translation,
  # leading-`!` operand splitting (`!@name`, `!@@name`, `!local`), and
  # qualified constant/type path prefix slicing (`::A::B::C`) so hover,
  # definitions, occurrences, typeDefinition, references, and compiler
  # fallbacks agree on every cursor position.
  class DocumentFacts
    QUALIFIED_PATH_RE = /\A(?:::)?[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)+(\?)?\z/

    getter uri : String
    getter version : Int32
    getter source : String
    getter lines : Array(String)

    @mask : SourceMask? = nil

    def initialize(@uri : String, @source : String, @version : Int32 = 0)
      @lines = @source.lines(chomp: false)
    end

    def mask : SourceMask
      @mask ||= SourceMask.new(@source)
    end

    def self.token_char?(char : Char) : Bool
      char.ascii_alphanumeric? || char.in?('_', '?', '!', '@', ':')
    end

    def self.normalized_column(line : String, utf16_col : Int32) : Int32?
      return nil if line.empty?

      index = PositionUtils.utf16_to_char_index(line, utf16_col)
      index = line.size - 1 if index >= line.size
      return nil if index < 0

      return index if token_char?(line[index])
      return index - 1 if index > 0 && token_char?(line[index - 1])

      nil
    end

    # Returns the canonical character-indexed half-open `[start, end)` token span
    # under UTF-16 *column_number*, handling leading `!` prefix operators and
    # qualified `::A::B::C` segment prefixes.
    def self.token_span(line : String, column_number : Int32) : {Int32, Int32}?
      index = normalized_column(line, column_number)
      return nil unless index
      return nil unless token_char?(line[index])

      start_index = index
      while start_index > 0 && token_char?(line[start_index - 1])
        start_index -= 1
      end

      end_index = index + 1
      while (char = line[end_index]?) && token_char?(char)
        end_index += 1
      end

      start_index, end_index = split_leading_bang(line, start_index, end_index, index) || return nil

      if prefix = qualified_prefix_bounds(line, start_index, end_index, index)
        return {prefix[0], prefix[1]}
      end

      {start_index, end_index}
    end

    protected def self.split_leading_bang(line : String, start_index : Int32, end_index : Int32, index : Int32) : {Int32, Int32}?
      return {start_index, end_index} unless line[start_index]? == '!'

      bang_end = start_index
      while bang_end < end_index && line[bang_end] == '!'
        bang_end += 1
      end
      return {start_index, end_index} if bang_end >= end_index

      after = line[bang_end]
      if after == '@' || after == ':' || after.ascii_letter? || after == '_'
        # Cursor sitting directly on unary `!` does not resolve the operand token.
        return nil if index < bang_end
        return {bang_end, end_index}
      end

      {start_index, end_index}
    end

    protected def self.qualified_prefix_bounds(line : String, start_index : Int32, end_index : Int32, index : Int32) : {Int32, Int32, Int32, Int32, Int32, Bool}?
      slice = line[start_index, end_index - start_index]?
      return nil unless slice && QUALIFIED_PATH_RE.matches?(slice)

      global = line[start_index, 2]? == "::"
      pos = global ? start_index + 2 : start_index
      segment_index = 0

      while pos < end_index
        seg_start = pos
        seg_end = pos
        while seg_end < end_index && !(line[seg_end] == ':' && line[seg_end + 1]? == ':')
          seg_end += 1
        end

        if index < seg_end || seg_end >= end_index || index < seg_end + 2
          return {start_index, seg_end, seg_start, seg_end, segment_index, global}
        end

        segment_index += 1
        pos = seg_end + 2
      end

      nil
    end

    def char_column(line_number : Int32, utf16_col : Int32) : Int32
      line = @lines[line_number]? || ""
      PositionUtils.utf16_to_char_index(line, utf16_col)
    end

    def text_span(line_number : Int32, start_char : Int32, end_char : Int32) : TextSpan
      line = @lines[line_number]? || ""
      TextSpan.new(
        line: line_number,
        start_char: start_char,
        end_char: end_char,
        start_utf16: PositionUtils.char_to_utf16_index(line, start_char),
        end_utf16: PositionUtils.char_to_utf16_index(line, end_char),
      )
    end

    def lsp_range(span : TextSpan) : LSP::Range
      LSP::Range.new(
        start: LSP::Position.new(line: span.line, character: span.start_utf16),
        end: LSP::Position.new(line: span.line, character: span.end_utf16),
      )
    end

    def path_prefix_at(line_number : Int32, utf16_col : Int32) : PathPrefix?
      line = @lines[line_number]?
      return nil unless line

      index = DocumentFacts.normalized_column(line, utf16_col)
      return nil unless index

      start_index = index
      while start_index > 0 && DocumentFacts.token_char?(line[start_index - 1])
        start_index -= 1
      end

      end_index = index + 1
      while (char = line[end_index]?) && DocumentFacts.token_char?(char)
        end_index += 1
      end

      start_index, end_index = DocumentFacts.split_leading_bang(line, start_index, end_index, index) || return nil
      bounds = DocumentFacts.qualified_prefix_bounds(line, start_index, end_index, index)
      return nil unless bounds

      p_start, p_end, s_start, s_end, seg_idx, global = bounds
      PathPrefix.new(
        prefix: line[p_start, p_end - p_start],
        full_path: line[start_index, end_index - start_index],
        segment: line[s_start, s_end - s_start],
        segment_index: seg_idx,
        global: global,
        prefix_span: text_span(line_number, p_start, p_end),
        segment_span: text_span(line_number, s_start, s_end),
        full_span: text_span(line_number, start_index, end_index),
      )
    end

    # Token-end normalization is useful in whitespace. On punctuation it
    # must not steal an operator from the adjacent left-hand operand.
    def authored_token_at(line_number : Int32, utf16_col : Int32) : CursorToken?
      line = @lines[line_number]? || return
      col = char_column(line_number, utf16_col)
      if char = line[col]?
        if mask.comment_or_string?(line_number, col)
          return CursorToken.new(char.to_s, text_span(line_number, col, col + 1), CursorRole::CommentOrString, origin: @uri)
        end
        if char.in?('[', '<', '>', '=', '+', '-', '*', '/', '%', '&', '|', '^', '~') || (char == '!' && line[col + 1]?.try(&.in?('=', '~')))
          start = col
          finish = col + 1
          unless char == '['
            while start > 0 && "<>=!+-*/%&|^~".includes?(line[start - 1])
              start -= 1
            end
            while (next_char = line[finish]?) && "<>=!+-*/%&|^~".includes?(next_char)
              finish += 1
            end
          end
          return CursorToken.new(line[start...finish], text_span(line_number, start, finish), CursorRole::Call, origin: @uri)
        end
      end
      token_at(line_number, utf16_col)
    end

    def token_at(line_number : Int32, utf16_col : Int32) : CursorToken?
      line = @lines[line_number]?
      return nil unless line

      span_pair = DocumentFacts.token_span(line, utf16_col)
      return nil unless span_pair

      start_index, end_index = span_pair
      token = line[start_index, end_index - start_index]?
      return nil unless token && !token.empty?

      span = text_span(line_number, start_index, end_index)
      if mask.comment_or_string?(line_number, start_index)
        return CursorToken.new(token, span, CursorRole::CommentOrString, origin: @uri)
      end

      prefix = path_prefix_at(line_number, utf16_col)
      role = classify_role(line, start_index, end_index, token, prefix)
      CursorToken.new(token, span, role, path_prefix: prefix, origin: @uri)
    end

    private def classify_role(line : String, start_index : Int32, end_index : Int32, token : String, prefix : PathPrefix?) : CursorRole
      return CursorRole::NamedTupleKey if token.ends_with?(':') && !token.includes?("::") && !token.starts_with?(':')

      if start_index > 0 && line[start_index - 1] == '.' && !(start_index > 1 && line[start_index - 2] == '.')
        return CursorRole::Call
      end

      leading = line[0, start_index]
      if leading.matches?(/\A\s*(?:(?:private|protected)\s+)?def\s+(?:self\.)?\z/) ||
         leading.matches?(/\A\s*(?:(?:abstract\s+)?(?:class|struct)|module|enum|alias|annotation|lib)\s+\z/)
        return CursorRole::Declaration unless prefix && prefix.prefix != prefix.full_path
      end

      type_candidate = token.rchop('?').lchop("::")
      if prefix || type_candidate.matches?(/\A[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*\z/)
        return CursorRole::TypeUse
      end

      tail = line[end_index..]?.try(&.lstrip) || ""
      if tail.starts_with?('=') && !tail.starts_with?("==") && !tail.starts_with?("=>") && !tail.starts_with?("=~")
        return CursorRole::Write
      end

      CursorRole::Read
    end
  end
end

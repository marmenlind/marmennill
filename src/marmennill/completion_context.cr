require "compiler/crystal/syntax"
require "./position_utils"
require "./source_mask"

class Marmennill::CompletionContext
  record TokenSpan,
    type : Crystal::Token::Kind,
    start_char : Int32,
    end_char : Int32

  getter trigger_character : String?
  getter analysis_column : Int32
  getter replace_start : Int32
  getter replace_end : Int32

  def self.detect(line : String, cursor : Int32, trigger_character : String?, mask : SourceMask? = nil, row = 0) : self?
    new(line, cursor, trigger_character).detect(mask, row)
  end

  def initialize(@line : String, @cursor : Int32, @trigger_character : String?)
    @analysis_column = cursor
    @replace_start = cursor
    @replace_end = cursor
  end

  def detect(mask : SourceMask? = nil, row = 0) : self?
    # The LSP cursor column is UTF-16-based; everything computed from it
    # (fragments, token spans, analysis column) is character-based.
    @cursor = PositionUtils.utf16_to_char_index(@line, @cursor)

    tokens, in_delimited_literal = lex_line
    mask ||= SourceMask.new(@line)
    return if mask.comment_or_string?(row, @cursor)
    return if !mask.inside_interpolation?(row, @cursor) && (inside_comment?(tokens) || in_delimited_literal)

    if token = receiver_operator(tokens)
      @trigger_character = "."
      @analysis_column = token.start_char - 1
      @replace_start = token.start_char
      @replace_end = token.end_char
      return self
    end

    fragment_start, fragment_end = identifier_fragment_bounds
    @replace_start = fragment_start
    @replace_end = fragment_end

    trigger = @trigger_character
    if trigger.nil? || trigger.matches?(/\A[A-Za-z]\z/) || trigger == "_"
      # Older clients may still report identifier characters as triggers
      # (per-keystroke completions), so typing `foo.a` arrives with
      # trigger "a" — but the receiver is still `foo`, and the analysis
      # must end at the trigger dot (or `::`/sigil) or the method list is
      # replaced by plain context items. Infer the structural trigger from
      # the line when the reported one is an identifier character.
      if inferred = inferred_trigger(tokens, fragment_start)
        @trigger_character = inferred
      end
    end

    case @trigger_character
    when "."
      if operator = preceding_period(tokens, fragment_start)
        @analysis_column = operator.start_char
        @replace_start = operator.end_char
      elsif fragment_start > 0 && @line[fragment_start - 1] == '.'
        # The tokenizer could not identify the period (mid-edit lexer
        # failures on regex/string-heavy lines): the character before
        # the fragment is still the trigger, so the analysis prefix
        # must end there — otherwise the fragment is dragged into the
        # receiver chain (`foo.scan(/x/).placeholde`) and resolution
        # fails on it.
        @analysis_column = fragment_start - 1
        @replace_start = fragment_start
      end
    when ":"
      if operator = preceding_colon_colon(tokens, fragment_start)
        @analysis_column = operator.start_char
        @replace_start = operator.end_char
      elsif fragment_start >= 2 && @line[fragment_start - 2, 2] == "::"
        @analysis_column = fragment_start - 2
        @replace_start = fragment_start
      end
    when "@"
      # The replace range covers the sigil (`@documents_`), so the edit
      # text carries the full name and VSCode's filter word matches the
      # filterText as a clean prefix. Keep a real suffix in the edit but
      # do not consume the fixer's synthetic placeholder after a bare sigil.
      if sigil = current_sigiled_token(tokens)
        @analysis_column = sigil.start_char
        @replace_start = sigil.start_char
        @replace_end = @line[@cursor...fragment_end] == "placeholder" ? @cursor : fragment_end
      elsif @cursor > 1 && @line[@cursor - 2, 2]? == "@@"
        @analysis_column = @cursor - 2
        @replace_start = @cursor - 2
        @replace_end = @cursor
      elsif @cursor > 0 && @line[@cursor - 1] == '@'
        @analysis_column = @cursor - 1
        @replace_start = @cursor - 1
        @replace_end = @cursor
      end
    else
      @analysis_column = @cursor
    end

    self
  rescue Crystal::SyntaxException
    nil
  end

  def mid_token? : Bool
    @replace_end > @cursor
  end

  # Filter only by the characters already typed. The replacement can
  # additionally cover an existing suffix to the right of the cursor.
  def typed_fragment : String
    @line[@replace_start...@cursor]? || ""
  end

  def analysis_prefix : String
    @line[0...@analysis_column]
  end

  def completion_range(line_number : Int32, *, include_suffix : Bool = false) : LSP::Range
    finish = include_suffix ? identifier_fragment_bounds.last : @replace_end
    LSP::Range.new(
      start: LSP::Position.new(line: line_number, character: PositionUtils.char_to_utf16_index(@line, @replace_start)),
      end: LSP::Position.new(line: line_number, character: PositionUtils.char_to_utf16_index(@line, finish)),
    )
  end

  private def identifier_fragment_bounds
    start_char = @cursor
    while start_char > 0 && ident_char?(@line[start_char - 1])
      start_char -= 1
    end

    end_char = @cursor
    while (char = @line[end_char]?) && ident_char?(char)
      end_char += 1
    end

    {start_char, end_char}
  end

  private def receiver_operator(tokens : Array(TokenSpan)) : TokenSpan?
    token = tokens.reverse_each.find { |span| span.start_char < @cursor }
    return unless token && @cursor <= token.end_char && token.type.operator?
    return unless token.type.op_eq? || Crystal::Parser::AtomicWithMethodCheck.includes?(token.type)
    token if preceding_period(tokens, token.start_char)
  end

  private def lex_line : {Array(TokenSpan), Bool}
    lexer = Crystal::Lexer.new(@line)
    lexer.comments_enabled = true

    spans = [] of TokenSpan
    interp_stack = [] of {Crystal::Token::DelimiterState, Int32}
    in_literal = false
    prev_type : Crystal::Token::Kind? = nil

    begin
      loop do
        token = if prev_type.try(&.op_period?)
                  lexer.wants_def_or_macro_name { lexer.next_token }
                else
                  lexer.next_token
                end
        break if token.type.eof? || token.type.newline?

        if token.type.delimiter_start? || token.type.string_array_start? || token.type.symbol_array_start?
          delimiter_state = token.delimiter_state
          is_division = delimiter_state.kind.regex? &&
                        prev_type.try { |kind| kind.op_rparen? || kind.op_rsquare? || kind.op_rcurly? }
          unless delimiter_state.kind.heredoc? || is_division
            in_literal = true if consume_delimited_literal(lexer, delimiter_state, token.column_number - 1, interp_stack)
            prev_type = Crystal::Token::Kind::DELIMITER_END
            next
          end
        end

        if !interp_stack.empty?
          if token.type.op_lcurly?
            state, depth = interp_stack.pop
            interp_stack << {state, depth + 1}
          elsif token.type.op_rcurly?
            state, depth = interp_stack.pop
            if depth > 0
              interp_stack << {state, depth - 1}
            else
              in_literal = true if consume_delimited_literal(lexer, state, token.column_number - 1, interp_stack)
              prev_type = Crystal::Token::Kind::DELIMITER_END
              next
            end
          end
        end

        length = token_length(token)
        if length > 0
          spans << TokenSpan.new(
            type: token.type,
            start_char: token.column_number - 1,
            end_char: token.column_number - 1 + length,
          )
        end
        prev_type = token.type unless token.type.space?
      end
    rescue Crystal::SyntaxException
    end

    {spans, in_literal}
  end

  private def consume_delimited_literal(
    lexer : Crystal::Lexer,
    delimiter_state : Crystal::Token::DelimiterState,
    literal_start : Int32,
    interp_stack : Array({Crystal::Token::DelimiterState, Int32}),
  ) : Bool
    loop do
      token = lexer.next_string_token(delimiter_state)
      delimiter_state = token.delimiter_state
      case token.type
      when .interpolation_start?
        interp_code_start = token.column_number + 1
        interp_stack << {delimiter_state, 0}
        return @cursor > literal_start && @cursor < interp_code_start
      when .delimiter_end?, .string_array_end?
        end_col = token.column_number - 1
        return @cursor > literal_start && @cursor <= end_col
      when .eof?
        return @cursor > literal_start
      end
    end
  rescue Crystal::SyntaxException
    @cursor > literal_start
  end

  private def token_length(token)
    case token.type
    when .ident?, .const?, .instance_var?, .class_var?, .comment?, .global?, .symbol?, .number?
      token.value.to_s.size
    when .op_colon_colon?
      2
    when .op_period?
      1
    else
      token.type.to_s.size
    end
  end

  private def inside_comment?(tokens : Array(TokenSpan))
    tokens.any? { |token| token.type.comment? && @cursor >= token.start_char }
  end

  private def inferred_trigger(tokens : Array(TokenSpan), fragment_start : Int32)
    if token = current_sigiled_token(tokens)
      return "@" if token.type.instance_var? || token.type.class_var?
    elsif @cursor > 0 && @line[@cursor - 1] == '@'
      return "@"
    end

    return "." if preceding_period(tokens, fragment_start)
    return ":" if preceding_colon_colon(tokens, fragment_start)

    # Fallback for mid-edit lines the lexer cannot tokenize as code (a `#{`
    # inside a string lexes as a comment): the character before the fragment
    # still tells us the trigger.
    if fragment_start > 0
      return "." if @line[fragment_start - 1] == '.'
      return ":" if fragment_start >= 2 && @line[fragment_start - 2, 2] == "::"
    end
  end

  private def current_sigiled_token(tokens : Array(TokenSpan))
    tokens.find do |token|
      (token.type.instance_var? || token.type.class_var?) &&
        @cursor >= token.start_char &&
        @cursor <= token.end_char
    end
  end

  private def preceding_period(tokens : Array(TokenSpan), fragment_start : Int32)
    tokens.reverse_each.find do |token|
      token.type.op_period? && token.end_char == fragment_start
    end
  end

  private def preceding_colon_colon(tokens : Array(TokenSpan), fragment_start : Int32)
    tokens.reverse_each.find do |token|
      token.type.op_colon_colon? && token.end_char == fragment_start
    end
  end

  private def ident_char?(char : Char)
    char.ascii_alphanumeric? || char == '_' || char == '?' || char == '!'
  end
end

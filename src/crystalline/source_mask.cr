module Crystalline
  # Records which parts of a source file are comments, string literals or
  # heredoc bodies, so interactive features do not try to resolve prose as
  # code (hovering the word "requests" inside a comment must be a graceful
  # miss, not a resolution attempt).
  class SourceMask
    @ranges = {} of Int32 => Array(Range(Int32, Int32))
    @interpolations = {} of Int32 => Array(Range(Int32, Int32))
    @comment_starts = {} of Int32 => Int32
    @heredoc_terminators = [] of String

    def initialize(source : String)
      scan(source)
    end

    def comment_or_string?(line : Int32, column : Int32) : Bool
      @ranges[line]?.try(&.any? { |range| range.covers?(column) }) || false
    end

    def inside_interpolation?(line : Int32, column : Int32) : Bool
      return false if comment_or_string?(line, column)
      @interpolations[line]?.try(&.any? { |range| range.covers?(column) }) || false
    end

    # The character index where a comment starts on *line*, or nil. Only a `#`
    # outside a literal starts a comment: the mask knows which ones do.
    def comment_start(line : Int32) : Int32?
      @comment_starts[line]?
    end

    private def scan(source : String)
      source.lines(chomp: false).each_with_index do |line, line_index|
        # Heredoc bodies span lines: mask everything until the terminator.
        if terminator = @heredoc_terminators.first?
          if line.strip == terminator
            @heredoc_terminators.delete_at(0)
          else
            (@ranges[line_index] ||= [] of Range(Int32, Int32)) << (0...line.size)
            next
          end
        end

        mask_line(line, line_index)
        detect_heredoc(line)
      end
    end

    # Masks comments, double-quoted strings and char literals on one line.
    private def mask_line(line : String, line_index : Int32)
      ranges = [] of Range(Int32, Int32)
      scan_code(line, line_index, 0, ranges, stop_on_brace: false)
      @ranges[line_index] = ranges unless ranges.empty?
    end

    private def scan_code(line : String, line_index : Int32, index : Int32, ranges : Array(Range(Int32, Int32)), stop_on_brace : Bool) : Int32
      brace_depth = 0
      while index < line.size
        case line[index]
        when '#'
          @comment_starts[line_index] ||= index
          ranges << (index...(line.size + 1))
          return line.size
        when '"'
          index = scan_double_quoted_string(line, line_index, index, ranges)
        when '\''
          start = index
          index += 1
          closed = false
          while index < line.size
            if line[index] == '\\'
              index += 2
              next
            end
            if line[index] == '\''
              closed = true
              index += 1
              break
            end
            index += 1
          end
          ranges << (start...(closed ? index : line.size + 1))
        when '{'
          brace_depth += 1 if stop_on_brace
          index += 1
        when '}'
          if stop_on_brace
            return index if brace_depth == 0
            brace_depth -= 1
          end
          index += 1
        else
          index += 1
        end
      end
      index
    end

    private def scan_double_quoted_string(line : String, line_index : Int32, start : Int32, ranges : Array(Range(Int32, Int32))) : Int32
      string_start = start
      index = start + 1
      while index < line.size
        if line[index] == '\\'
          index += 2
          next
        end
        if line[index] == '#' && line[index + 1]? == '{'
          ranges << (string_start...(index + 2))
          interp_start = index + 2
          index = scan_code(line, line_index, interp_start, ranges, stop_on_brace: true)
          (@interpolations[line_index] ||= [] of Range(Int32, Int32)) << (interp_start..index)
          return line.size if index >= line.size
          string_start = index + 1
          index += 1
          next
        end
        if line[index] == '"'
          index += 1
          ranges << (string_start...index) if string_start < index
          return index
        end
        index += 1
      end
      ranges << (string_start...(line.size + 1))
      line.size
    end

    # Detects `<<-IDENT` / `<<~IDENT` heredoc openers (the unambiguous forms;
    # a bare `<<IDENT` is indistinguishable from a shift-left expression).
    private def detect_heredoc(line : String)
      if match = line.match(/\<\<[-~]([A-Za-z_]\w*)\s*$/)
        @heredoc_terminators << match[1]
      end
    end
  end
end

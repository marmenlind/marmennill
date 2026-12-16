module Marmennill
  # Records which parts of a source file are comments, string literals or
  # heredoc bodies, so interactive features do not try to resolve prose as
  # code (hovering the word "requests" inside a comment must be a graceful
  # miss, not a resolution attempt).
  class SourceMask
    @ranges = {} of Int32 => Array(Range(Int32, Int32))
    @interpolations = {} of Int32 => Array(Range(Int32, Int32))
    @comment_starts = {} of Int32 => Int32
    @heredoc_terminators = [] of {String, Bool}
    @heredoc_depth : Int32?

    def initialize(source : String)
      scan(source.lines(chomp: false))
    end

    def initialize(lines : Array(String))
      scan(lines)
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

    private def scan(lines)
      lines.each_with_index do |line, line_index|
        if heredoc = @heredoc_terminators.first?
          if line.strip == heredoc[0]
            @heredoc_terminators.shift
            @heredoc_depth = nil
          else
            mask_heredoc(line, line_index, heredoc[1])
          end
          next
        end

        # Only a quote or a comment can start a masked span in ordinary
        # code. Heredoc detection is independent of literal scanning.
        mask_line(line, line_index) if line.includes?('#') || line.includes?('"') || line.includes?('\'')
        next unless line.includes?("<<")
        line.scan(/<<[-~](?:'([A-Za-z_]\w*)'|([A-Za-z_]\w*))/) do |match|
          next if comment_or_string?(line_index, match.begin)
          @heredoc_terminators << {match[1]? || match[2], match[1]?.nil?}
        end
      end
    end

    private def mask_heredoc(line, row, interpolates)
      ranges = @ranges[row] = [] of Range(Int32, Int32)
      index = 0
      if interpolates
        while index < line.size
          unless @heredoc_depth
            start = index
            while index < line.size
              if line[index] == '\\'
                index += 2
              elsif line[index] == '#' && line[index + 1]? == '{'
                index += 2
                @heredoc_depth = 0
                break
              else
                index += 1
              end
            end
            ranges << (start...(@heredoc_depth ? index : line.size + 1))
            break unless @heredoc_depth
          end
          start = index
          index = scan_code(line, row, start, ranges, stop_on_brace: true, heredoc: true)
          (@interpolations[row] ||= [] of Range(Int32, Int32)) << (start..index)
          break if index >= line.size
          @heredoc_depth = nil
          index += 1
        end
      else
        ranges << (0..line.size)
      end
    end

    # Masks comments, double-quoted strings and char literals on one line.
    private def mask_line(line : String, line_index : Int32)
      ranges = [] of Range(Int32, Int32)
      scan_code(line, line_index, 0, ranges, stop_on_brace: false)
      @ranges[line_index] = ranges unless ranges.empty?
    end

    private def scan_code(line : String, line_index : Int32, index : Int32, ranges : Array(Range(Int32, Int32)), stop_on_brace : Bool, heredoc = false) : Int32
      brace_depth = heredoc ? (@heredoc_depth || 0) : 0
      while index < line.size
        case line[index]
        when '#'
          @heredoc_depth = brace_depth if heredoc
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
      @heredoc_depth = brace_depth if heredoc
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
  end
end

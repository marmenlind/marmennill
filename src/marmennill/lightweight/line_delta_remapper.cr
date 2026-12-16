require "./document_facts"

module Marmennill::Lightweight
  # The two coordinate systems are always those of the consumed file and the
  # full live buffer. Never accumulate deltas from a sequence of didChanges.
  class LineDeltaRemapper
    alias Point = Tuple(Int32, Int32)
    record Segment, saved_bytes : Range(Int32, Int32), current_bytes : Range(Int32, Int32),
      saved_start : Point, saved_end : Point, current_start : Point, current_end : Point

    # Byte offsets are needed only at construction. Positions within a run
    # translate by a constant line delta and, on its first line, a column delta.
    private class Coordinates
      getter facts : DocumentFacts
      @starts = [0]
      @widths = [] of Int32
      @split_surrogates = Set(Point).new

      def initialize(@facts)
        @facts.lines.each_with_index do |line, row|
          @starts << @starts.last + line.bytesize
          if line.ascii_only?
            # Avoid allocating a chomped copy of each ordinary source line.
            width = line.bytesize
            width -= 1 if line.ends_with?('\n')
            width -= 1 if width > 0 && line.byte_at(width - 1) == 13
          else
            width = 0
            line.chomp.each_char do |char|
              width += 1
              if char.ord > 0xffff
                @split_surrogates << {row, width}
                width += 1
              end
            end
          end
          @widths << width
        end
        @widths << 0 if @facts.source.empty? || @facts.source.ends_with?('\n')
      end

      def valid?(point)
        row, col = point
        row >= 0 && col >= 0 && row < @widths.size && col <= @widths[row] && !@split_surrogates.includes?(point)
      end

      def row_at(byte)
        (@starts.bsearch_index { |start| start > byte } || @widths.size) - 1
      end

      def point(byte) : Point
        row = row_at(byte)
        offset = byte - @starts[row]
        line = @facts.lines[row]?
        return {row, offset} if !line || line.ascii_only?
        prefix = line.byte_slice(0, offset)
        {row, PositionUtils.char_to_utf16_index(prefix, prefix.size)}
      end

      # Crystal locations count characters and are one-based, inclusive.
      def byte_at(loc : Crystal::Location, *, after = false)
        row = loc.line_number - 1
        line = @facts.lines[row]
        @starts[row] + line.char_index_to_byte_index(loc.column_number - (after ? 0 : 1)).not_nil!
      end

      # Only consume comments that start in code. In particular a '#' in a
      # heredoc or an interpolation literal is not a license to skip the line.
      def skip_trivia(index, limit)
        bytes = @facts.source.to_slice
        while index < limit
          if bytes[index].in?(9, 10, 13, 32)
            index += 1
          else
            row = row_at(index)
            break unless @facts.lines[row].includes?('#')
            start = @facts.mask.comment_start(row)
            break unless start && @starts[row] + @facts.lines[row].char_index_to_byte_index(start).not_nil! <= index
            index = Math.min(@starts[row + 1], limit)
          end
        end
        index
      end
    end

    getter segments = [] of Segment
    getter? trivia = true

    def zero_shift? : Bool
      @segments.all? { |s| s.saved_start == s.current_start && s.saved_end == s.current_end }
    end

    getter saved : DocumentFacts
    getter current : DocumentFacts
    @before : Coordinates
    @after : Coordinates

    def initialize(saved : String, current : String)
      initialize(DocumentFacts.new("", saved), DocumentFacts.new("", current))
    end

    # Paired exclusions start after the declaration name. Effects are proved
    # separately. They are holes, even where individual bytes still agree.
    def initialize(@saved : DocumentFacts, @current : DocumentFacts,
                   exclusions = [] of Tuple(Crystal::Def, Crystal::Def))
      @before = Coordinates.new(@saved)
      @after = Coordinates.new(@current)
      left = right = 0
      exclusions.each do |old, live|
        finish = @before.byte_at(old.name_location.not_nil!) + old.name.bytesize
        stop = @after.byte_at(live.name_location.not_nil!) + live.name.bytesize
        raise ArgumentError.new("overlapping exclusions") if finish < left || stop < right
        align(left, finish, right, stop)
        left = @before.byte_at(old.end_location.not_nil!, after: true)
        right = @after.byte_at(live.end_location.not_nil!, after: true)
      end
      align(left, @saved.source.bytesize, right, @current.source.bytesize)
    end

    # Ordered scan, never search for the nearest occurrence of a name.
    # A non-trivia gap disqualifies this map from semantic reuse.
    private def align(a, last_a, b, last_b)
      old, live = @saved.source.to_slice, @current.source.to_slice
      loop do
        start = a
        while a < last_a && b < last_b && old[a] == live[b]
          a += 1
          b += 1
        end
        add(start, b - (a - start), a - start)
        break if a == last_a && b == last_b
        x = @before.skip_trivia(a, last_a)
        y = @after.skip_trivia(b, last_b)
        if x == a && y == b
          @trivia = false
          align_edits(a, last_a, b, last_b)
          break
        end
        a, b = x, y
      end
    end

    # For arbitrary replacements retain interior runs only around a
    # unique, ordered common chunk. Reordered or repeated chunks give no
    # independent anchor. The proof path instead supplies paired exclusions.
    private def unique_chunks(source, first, last)
      chunks = {} of String => Int32
      source.scan(/\S+/) do |match|
        next if match.byte_begin < first
        break if match.byte_end > last
        text = match[0]
        chunks[text] = chunks.has_key?(text) ? -1 : match.byte_begin
      end
      chunks
    end

    private def align_edits(a, last_a, b, last_b)
      old, live = @saved.source.to_slice, @current.source.to_slice
      left = unique_chunks(@saved.source, a, last_a)
      right = unique_chunks(@current.source, b, last_b)
      anchors = left.compact_map do |chunk, i|
        next if i < 0
        next unless (j = right[chunk]?) && j >= 0
        {i, j}
      end
      ordered = true
      anchors.each_cons_pair { |x, y| ordered = false unless x[1] < y[1] }
      anchors.clear unless ordered
      anchors << {last_a, last_b}
      anchors.each do |i, j|
        next if i < a || j < b
        while i > a && j > b && old[i - 1] == live[j - 1]
          i -= 1
          j -= 1
        end
        a, b = i, j
        while a < last_a && b < last_b && old[a] == live[b]
          a += 1
          b += 1
        end
        add(i, j, a - i)
      end
    end

    private def add(a, b, size)
      return if size <= 0
      # A common byte prefix or suffix can stop inside a Unicode scalar.
      bytes = @saved.source.to_slice
      while size > 0 && bytes[a] & 0xc0 == 0x80
        a += 1
        b += 1
        size -= 1
      end
      while size > 0 && a + size < bytes.size && bytes[a + size] & 0xc0 == 0x80
        size -= 1
      end
      return if size <= 0
      @segments << Segment.new(a...(a + size), b...(b + size), @before.point(a), @before.point(a + size),
        @after.point(b), @after.point(b + size))
    end

    private def translate(point, from, to)
      row, col = point
      {row + to[0] - from[0], row == from[0] ? col + to[1] - from[1] : col}
    end

    # Right affinity at a start, left at an end. The entire half-open
    # interval must fit in ONE run, even if both endpoints are individually valid.
    private def project(first : Point, last : Point, forward : Bool)
      source = forward ? @before : @after
      return unless first <= last && source.valid?(first) && source.valid?(last)
      segment = @segments.bsearch { |s| (forward ? s.saved_end : s.current_end) > first } || return
      from, stop, to = forward ? {segment.saved_start, segment.saved_end, segment.current_start} : {segment.current_start, segment.current_end, segment.saved_start}
      return unless from <= first && last <= stop
      {translate(first, from, to), translate(last, from, to)}
    end

    def current_to_saved(line : Int32, col : Int32) : Point?
      project({line, col}, {line, col}, false).try(&.[0])
    end

    def current_to_saved(position : LSP::Position)
      current_to_saved(position.line, position.character).try { |point| position_at(point) }
    end

    def saved_to_current(range : LSP::Range) : LSP::Range?
      first = {range.start.line, range.start.character}
      last = {range.end.line, range.end.character}
      a, b = project(first, last, true) || return
      return unless project(a, b, false) == {first, last}
      LSP::Range.new(start: position_at(a), end: position_at(b))
    end

    private def position_at(point)
      LSP::Position.new(line: point[0], character: point[1])
    end

    def verified_token(line, col, live : CursorToken)
      return if live.role.comment_or_string?
      row, column = current_to_saved(line, col) || return
      old = @saved.authored_token_at(row, column) || return
      return unless old.text == live.text && old.role == live.role
      span = project({row, old.span.start_utf16}, {row, old.span.end_utf16}, true)
      return unless span == { {line, live.span.start_utf16}, {line, live.span.end_utf16} }
      {row, column, old}
    end

    def verified_target(range : LSP::Range)
      mapped = saved_to_current(range) || return
      token = @current.authored_token_at(mapped.start.line, mapped.start.character) || return
      return unless verified_token(mapped.start.line, mapped.start.character, token)
      mapped
    end
  end
end

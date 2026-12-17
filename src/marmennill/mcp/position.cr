module Marmennill::Mcp
  class Tools
    # Keep offsets in characters until the final conversion to LSP coordinates.
    # Longest operators go first so e.g. + never selects += or &+.
    private TOKEN = /@@?[\p{L}_][\p{L}\p{N}_]*|[\p{L}\p{N}_]+(?:[!?](?!=|~))?|\[\][?=]?|<=>|===|\.\.\.?|(?:&\*\*|\*\*|\/\/|<<|>>|&&|\|\||&[+\-*]|[+\-*\/%&|^])=?|=>|[!<>=][=~]?|[~\[\]]/

    private def resolve_position(doc, args, *, declarations = nil)
      line = args["line"]?.try(&.as_i)
      column = args["column"]?.try(&.as_i)
      return position(doc, line, column) if line && column
      symbol = args["symbol"].as_s
      occurrence = args["occurrence"]?.try(&.as_i)
      rows = lines(doc.path)
      raise ToolError.new("Line #{line} out of range.") if line && line <= 0
      mask = SourceMask.new(rows)
      code = [] of Tuple(Int32, Int32)
      prose = [] of Tuple(Int32, Int32)
      rows.each_with_index(1) do |source, number|
        next if line && (number - line).abs > 3
        source.scan(TOKEN) do |match|
          word = match[0]
          col = match.begin + 1
          next if column && column != col
          next unless word == symbol || (symbol == "[]" && word == "[") ||
                      (symbol.ends_with?('=') && word == symbol.rchop('=') && source[match.end]? == '=')
          matches = mask.comment_or_string?(number - 1, col - 1) ? prose : code
          matches << {number, col}
        end
      end
      matches = code.empty? ? prose : code
      if line
        exact = matches.select { |row, _| row == line }
        matches = exact.empty? ? matches.sort_by { |row, col| {(row - line).abs, row, col} } : exact
      end
      if declarations
        named = matches.select { |point| declarations.includes?(point) }
        matches = named unless named.empty?
      end
      if matches.empty?
        raise ToolError.new("No match for #{symbol.inspect} in #{relative(doc.path)}#{line ? " within 3 lines of line #{line}" : ""}.")
      end
      if occurrence
        unless 1 <= occurrence <= matches.size
          raise ToolError.new("Occurrence #{occurrence} out of range for #{symbol.inspect} (1..#{matches.size}).")
        end
      elsif matches.size > 1
        details = matches.map_with_index(1) do |(row, col), i|
          "occurrence #{i} -> #{relative(doc.path)}:#{row}:#{col}: #{rows[row - 1].strip}"
        end
        raise ToolError.new("Multiple matches for #{symbol.inspect}. Specify occurrence or a more precise position.\n#{details.join('\n')}")
      end
      row, col = matches[(occurrence || 1) - 1]
      position(doc, row, col)
    end
  end
end

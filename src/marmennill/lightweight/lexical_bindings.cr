module Marmennill::Lightweight
  # The parser stores rescue names and generic parameters as strings.
  # Recover their token positions only within the declaring AST header.
  def self.rescue_location(node : Crystal::Rescue, lines : Array(String)) : Crystal::Location?
    return unless (name = node.name) && (start = node.location)
    line = lines[start.line_number - 1]? || return
    header = line[start.column_number - 1..]? || return
    return unless match = header.match(/\Arescue\s+(\w+)/)
    return unless match[1] == name
    Crystal::Location.new(start.filename, start.line_number, start.column_number + match.begin(1))
  end

  class TypeParameterBinding < Crystal::Visitor
    @scope : Array(Crystal::Location)?
    getter selected : Array(Crystal::Location)?

    def self.at(ast, lines, name, row, col)
      visitor = new(lines, name, row, col)
      ast.accept(visitor)
      visitor.selected
    end

    def initialize(@lines : Array(String), @name : String, @row : Int32, @col : Int32)
    end

    def visit(node : Crystal::ASTNode)
      case node
      when Crystal::ClassDef, Crystal::ModuleDef
        visit_scope(node, node.type_vars)
      when Crystal::Def
        visit_scope(node, node.free_vars)
      when Crystal::Path
        if @scope && !node.global? && node.names.first == @name && (loc = node.location)
          record(loc)
        end
        false
      else
        true
      end
    end

    private def visit_scope(node, params)
      return true unless params.try(&.includes?(@name))
      outer = @scope
      @scope = nil
      if declaration = header_location(node)
        @scope = [] of Crystal::Location
        record(declaration)
      end
      node.accept_children(self)
      @scope = outer
      false
    end

    private def record(loc)
      scope = @scope.not_nil!
      scope << loc unless scope.includes?(loc)
      @selected = scope if loc.line_number == @row + 1 && loc.column_number == @col + 1
    end

    private def header_location(node)
      start = node.name_location || return
      last = node.body.location || node.end_location || start
      marker = node.is_a?(Crystal::Def) ? /\bforall\b/ : /\(/
      pattern = Regex.new("\\b#{Regex.escape(@name)}\\b")
      found = false
      (start.line_number..last.line_number).each do |number|
        line = @lines[number - 1]? || return
        offset = number == start.line_number ? start.column_number - 1 : 0
        unless found
          next unless match = line.match(marker, offset)
          found = true
          offset = match.end
        end
        if match = line.match(pattern, offset)
          return Crystal::Location.new(start.filename, number, match.begin + 1)
        end
      end
      nil
    end
  end
end

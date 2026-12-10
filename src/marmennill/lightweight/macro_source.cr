require "compiler/crystal/syntax"

module Marmennill::Lightweight
  private class MacroSource < Crystal::Visitor
    private record Piece, line : Int32, column : Int32, node : Crystal::ASTNode

    getter name_ends = Hash(Crystal::Location, Crystal::Location).new.compare_by_identity

    getter text : String
    @pieces = [] of Piece

    def initialize(body : Crystal::ASTNode, variable : String? = nil, word : String? = nil)
      nodes = body.is_a?(Crystal::Expressions) ? body.expressions : [body]
      line = column = 1
      @text = String.build do |io|
        nodes.each do |node|
          part = case node
                 when Crystal::MacroLiteral
                   node.value
                 when Crystal::MacroExpression
                   next unless variable && word
                   case node.exp.to_s
                   when "#{variable}.id"            then word
                   when "#{variable}.camelcase.id"  then word.camelcase
                   when "#{variable}.underscore.id" then word.underscore
                   else                                  node.to_s
                   end
                 else
                   next
                 end
          next if part.empty?
          @pieces << Piece.new(line, column, node)
          io << part
          if newline = part.rindex('\n')
            line += part.count('\n')
            column = part.size - newline
          else
            column += part.size
          end
        end
      end
    end

    def parse
      Crystal::Parser.parse(text).tap(&.accept(self))
    end

    def visit(node : Crystal::ASTNode)
      size = node.name_size
      if node.responds_to?(:name_location=) && (name = node.name_location)
        if node.responds_to?(:name) && size.zero?
          size = node.name.to_s.size
        end
        node.name_location = project_name(name, size)
      end
      if start = node.location
        node.location = node.name_location ? project(start) : project_name(start, size)
      end
      node.end_location = project(node.end_location, finish: true)
      true
    end

    private def project_name(location, size)
      start = project(location)
      return start unless start && size > 0
      finish = project(location, size - 1, finish: true)
      return start unless finish && finish.filename == start.filename
      @name_ends[start] = finish
      start
    end

    private def project(location : Crystal::Location?, offset = 0, *, finish = false) : Crystal::Location?
      return unless location
      if location.filename != ""
        return Crystal::Location.new(location.filename, location.line_number, location.column_number + offset)
      end
      line = location.line_number
      column = location.column_number + offset
      piece = @pieces.reverse_each.find { |part| {part.line, part.column} <= {line, column} }
      return unless piece
      node = piece.node
      return finish ? node.end_location : node.location unless node.is_a?(Crystal::MacroLiteral)
      return unless origin = node.location
      column += origin.column_number - piece.column if line == piece.line
      Crystal::Location.new(origin.filename, origin.line_number + line - piece.line, column)
    end
  end
end

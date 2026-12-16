require "compiler/crystal/syntax"

module Marmennill::Lightweight
  # Parse only literal branch text, projecting its coordinates back onto
  # the authored source. Outline requests never execute user macros.
  def self.parse_macro_branch(body : Crystal::ASTNode) : Crystal::ASTNode?
    source = MacroSource.new(body)
    source.parse unless source.text.blank?
  rescue Crystal::SyntaxException
    nil
  end

  private class MacroSource < Crystal::Visitor
    private record Piece, line : Int32, column : Int32, node : Crystal::ASTNode
    alias Bindings = Hash(String, Crystal::ASTNode)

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

    def self.expand_members(definition : Crystal::Macro, bindings : Bindings, origin : Crystal::Location?) : Array(Crystal::Def)?
      return unless text = expansion_text(definition, bindings)
      parser = Crystal::Parser.new(text)
      parser.wants_doc = true
      parser.type_nest = 1
      parser.filename = Crystal::VirtualFile.new(definition, text, origin)
      ast = parser.parse
      nodes = ast.is_a?(Crystal::Expressions) ? ast.expressions : {ast}
      nodes.map do |node|
        member = node.is_a?(Crystal::VisibilityModifier) ? node.exp : node
        return unless member.is_a?(Crystal::Def)
        receiver = member.receiver
        return if receiver && !(receiver.is_a?(Crystal::Var) && receiver.name == "self")
        member
      end.to_a
    rescue Crystal::SyntaxException
      nil
    end

    def self.method_name_origin(loop : Crystal::MacroFor, name : String) : Crystal::Location?
      each_method_origin(loop) do |definition|
        return definition.name_location if definition.name == name
      end
      nil
    end

    def self.each_method_origin(loop : Crystal::MacroFor, &) : Nil
      return unless variable = loop.vars.first?
      return unless words = loop.exp.as?(Crystal::ArrayLiteral)

      words.elements.each do |word|
        next unless word.is_a?(Crystal::StringLiteral)
        source = new(loop.body, variable.name, word.value)
        ast = source.parse
        nodes = ast.is_a?(Crystal::Expressions) ? ast.expressions : {ast}
        nodes.each do |node|
          member = node.is_a?(Crystal::VisibilityModifier) ? node.exp : node
          yield member if member.is_a?(Crystal::Def)
        end
      end
    rescue Crystal::SyntaxException
      nil
    end

    def self.expand_call(definition : Crystal::Macro, call : Crystal::Call, locals : Array(String)) : Crystal::ASTNode?
      return unless definition.args.size == call.args.size && !call.named_args && !call.block && !call.block_arg
      bindings = definition.args.map(&.name).zip(call.args).to_h
      return unless text = expansion_text(definition, bindings)
      Crystal::Parser.parse(text, var_scopes: [locals.to_set])
    rescue Crystal::SyntaxException
      nil
    end

    private def self.expansion_text(definition, bindings) : String?
      body = definition.body
      parts = body.is_a?(Crystal::Expressions) ? body.expressions : {body}
      String.build do |io|
        parts.each do |part|
          case part
          when Crystal::MacroLiteral
            io << part.value
          when Crystal::MacroExpression
            return unless value = value_of(part.exp, bindings)
            io << value if part.output?
          else
            return
          end
        end
      end
    end

    private def self.value_of(node : Crystal::ASTNode, bindings : Bindings) : Crystal::ASTNode?
      node = node.single_expression
      case node
      when Crystal::Var
        bindings[node.name]?
      when Crystal::Assign
        if (target = node.target.as?(Crystal::Var)) && (value = value_of(node.value, bindings))
          bindings[target.name] = value
        end
      when Crystal::StringLiteral, Crystal::SymbolLiteral, Crystal::NumberLiteral, Crystal::BoolLiteral, Crystal::NilLiteral
        node
      when Crystal::Call
        if node.name == "+" && node.args.size == 1 && (left = node.obj.as?(Crystal::StringLiteral)) && (right = node.args.first.as?(Crystal::StringLiteral))
          return Crystal::StringLiteral.new(left.value + right.value)
        end
        return unless (obj = node.obj) && node.args.empty? && !node.named_args && !node.block && !node.block_arg
        return unless receiver = value_of(obj, bindings)
        return Crystal::MacroId.new(receiver.to_macro_id) if node.name == "id"
        if receiver.is_a?(Crystal::StringLiteral | Crystal::MacroId)
          value = case node.name
                  when "camelcase"  then receiver.value.camelcase
                  when "underscore" then receiver.value.underscore
                  else                   return
                  end
          receiver.is_a?(Crystal::MacroId) ? Crystal::MacroId.new(value) : Crystal::StringLiteral.new(value)
        end
      end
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

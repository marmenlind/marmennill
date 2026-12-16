module Marmennill::Analysis
  class DocumentSymbolsVisitor < Crystal::Visitor
    getter symbols = Array(LSP::DocumentSymbol).new
    @parent_symbol : LSP::DocumentSymbol? = nil
    @parent_macro_call : Crystal::Call? = nil

    def initialize(@lines : Array(String)? = nil)
    end

    private def create_symbol_from_node(node : Crystal::ASTNode, kind : LSP::SymbolKind, detail : String? = nil, name : String? = nil)
      origin = @parent_macro_call || node
      range = if (lines = @lines) && (start = origin.location) && (finish = origin.end_location || start)
                last = Crystal::Location.new(finish.filename, finish.line_number, finish.column_number + 1)
                Utils.lsp_range(lines, start, last)
              else
                Utils.lsp_range_from_node(origin)
              end
      name ||= node.responds_to?(:name) ? node.name.to_s : node.to_s
      LSP::DocumentSymbol.new(
        name: name,
        detail: detail,
        kind: kind,
        range: range,
        selection_range: range,
        children: [] of LSP::DocumentSymbol,
      )
    end

    private def append_symbol(symbol : LSP::DocumentSymbol)
      (@parent_symbol.try(&.children) || @symbols) << symbol
    end

    private def with_parent(symbol : LSP::DocumentSymbol, &)
      append_symbol(symbol)
      old_parent = @parent_symbol
      @parent_symbol = symbol
      yield
      @parent_symbol = old_parent
    end

    def visit(node)
      true
    end

    def visit(node : Crystal::ClassDef)
      symbol = create_symbol_from_node(node, node.struct? ? LSP::SymbolKind::Struct : LSP::SymbolKind::Class)
      with_parent(symbol) do
        node.body.accept self
      end
      false
    end

    def visit(node : Crystal::ModuleDef)
      symbol = create_symbol_from_node(node, :module)
      with_parent(symbol) do
        node.body.accept self
      end
      false
    end

    def visit(node : Crystal::AnnotationDef)
      symbol = create_symbol_from_node(node, :property)
      append_symbol(symbol)
      false
    end

    def visit(node : Crystal::EnumDef)
      symbol = create_symbol_from_node(node, :enum)
      with_parent(symbol) do
        node.members.each &.accept self
      end
      false
    end

    def visit(node : Crystal::LibDef)
      symbol = create_symbol_from_node(node, :module)
      with_parent(symbol) do
        node.body.accept self
      end
      false
    end

    def visit(node : Crystal::Alias)
      symbol = create_symbol_from_node(node, :type_parameter)
      append_symbol(symbol)
      false
    end

    def visit(node : Crystal::Def)
      kind = @parent_symbol || node.receiver ? LSP::SymbolKind::Method : LSP::SymbolKind::Function
      symbol = create_symbol_from_node(node, kind, detail: Utils.format_def(node))
      append_symbol(symbol)
      false
    end

    def visit(node : Crystal::Macro)
      symbol = create_symbol_from_node(node, :method, detail: Utils.format_def(node))
      append_symbol(symbol)
      visit_branch(node.body) if node.name == "finished"
      false
    end

    def visit(node : Crystal::MacroIf)
      visit_branch(node.then)
      visit_branch(node.else)
      false
    end

    private def visit_branch(body)
      Lightweight.parse_macro_branch(body).try(&.accept(self))
      if body.is_a?(Crystal::MacroIf)
        body.accept(self)
      elsif body.is_a?(Crystal::Expressions)
        body.expressions.each { |part| part.accept(self) if part.is_a?(Crystal::MacroIf) }
      end
    end

    def visit(node : Crystal::FunDef)
      append_symbol(create_symbol_from_node(node, :function))
      false
    end

    def visit(node : Crystal::TypeDef)
      append_symbol(create_symbol_from_node(node, :type_parameter))
      false
    end

    def visit(node : Crystal::Assign)
      if target = node.target.as?(Crystal::Path)
        append_symbol(create_symbol_from_node(node, :constant, name: target.to_s))
        false
      else
        true
      end
    end

    def visit(node : Crystal::Arg)
      if @parent_symbol.try &.kind.enum?
        symbol = create_symbol_from_node(node, :enum_member)
        append_symbol(symbol)
      end
      false
    end

    def visit(node : Crystal::Call)
      if path = Lightweight.record_type_path(node)
        with_parent(create_symbol_from_node(node, :struct, name: path.to_s)) do
          add_properties(node)
          node.block.try(&.body.accept(self))
        end
      elsif Lightweight.accessor_call?(node)
        add_properties(node)
      elsif expanded = node.expanded
        previous = @parent_macro_call
        @parent_macro_call = node
        expanded.accept(self)
        @parent_macro_call = previous
      end
      false
    end

    private def add_properties(call)
      call.args.each do |arg|
        next unless field = Lightweight.field_token(arg)
        append_symbol(create_symbol_from_node(arg, :property, name: field[0]))
      end
    end

    def visit(node : Crystal::Require)
      false
    end

    def visit(node : Crystal::InstanceVar)
      symbol = create_symbol_from_node(node, :field)
      append_symbol(symbol)
      false
    end

    def visit(node : Crystal::ClassVar)
      symbol = create_symbol_from_node(node, :field)
      append_symbol(symbol)
      false
    end

    def end_visit(node)
    end
  end
end

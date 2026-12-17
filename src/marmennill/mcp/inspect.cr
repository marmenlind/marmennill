module Marmennill::Mcp
  class Tools
    private def inspect_range(doc, args)
      syntax = InspectionSyntax.new(doc)
      if args["symbol"]?
        pos = resolve_position(doc, args, declarations: syntax.names)
        decl = syntax.enclosing(pos.line + 1) || raise ToolError.new("No enclosing declaration at #{location(doc.path, pos)}.")
        first, last = decl.first, decl.last
      else
        first, last = args["start_line"].as_i, args["end_line"].as_i
      end
      unless 1 <= first <= last && first <= doc.lines_nb
        raise ToolError.new("Invalid range #{first}-#{last} in #{relative(doc.path)} (#{doc.lines_nb} lines).")
      end
      last = Math.min(last, doc.lines_nb)
      last = first + 149 if last - first >= 150
      range = LSP::Range.new(start: LSP::Position.new(line: first - 1, character: 0),
        end: LSP::Position.new(line: last, character: 0))
      workspace.with_inspection(doc.uri, range, syntax.ast, @read) do |query, filename, view, hints, snapshot|
        Inspection.new(doc, syntax, query, filename, view, @session.root).render(first, last, hints, snapshot)
      end || raise ToolError.new("Document closed during inspection")
    rescue ex : Crystal::SyntaxException
      raise ToolError.new("Cannot inspect invalid syntax: #{ex.message}")
    end
  end

  private class InspectionSyntax < Crystal::Visitor
    alias Declaration = Crystal::ClassDef | Crystal::ModuleDef | Crystal::Def
    record Region, node : Declaration, first : Int32, last : Int32
    getter ast : Crystal::ASTNode
    getter regions = [] of Region
    getter names = Set(Tuple(Int32, Int32)).new
    getter bindings = [] of Tuple(String, Crystal::Location)
    getter calls = [] of Tuple(Crystal::Call, Crystal::Location)

    def initialize(doc)
      @ast = doc.parsed_ast || begin
        parser = Crystal::Parser.new(doc.contents)
        parser.filename = doc.path
        parser.parse
      end
      @ast.accept(self)
    end

    def enclosing(line)
      @regions.reverse_each.find { |r| r.first <= line <= r.last }
    end

    def visit(node : Crystal::ASTNode)
      case node
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::Def
        if loc = node.name_location || node.location
          @names << {loc.line_number, loc.column_number}
          @regions << Region.new(node, node.location.try(&.line_number) || loc.line_number,
            node.end_location.try(&.line_number) || loc.line_number)
        end
      when Crystal::Var, Crystal::Arg, Crystal::InstanceVar, Crystal::ClassVar
        if (loc = node.location) && !node.name.empty? && !node.name.starts_with?("__arg") && node.name != "self"
          @bindings << {node.name, loc}
        end
      when Crystal::Call
        @calls << {node, loc} if loc = node.name_location
      when Crystal::Macro, Crystal::MacroIf, Crystal::MacroFor, Crystal::MacroExpression
        return false
      end
      true
    end
  end

  private class Inspection
    @facts : Lightweight::DocumentFacts
    @targets : Lightweight::Definitions
    @arguments = {} of Tuple(Int32, String) => String

    def initialize(@doc : TextDocument, @syntax : InspectionSyntax, @query : Lightweight::Query?, @filename : String?,
                   @view : Lightweight::ReadView, @root : String)
      @facts = Lightweight::DocumentFacts.new(@doc.uri.to_s, @doc.contents, @doc.version_number)
      @targets = Lightweight::Definitions.new(@doc.contents, @doc.uri, @query, filename: @filename,
        parsed_ast: @syntax.ast, lines: @facts.lines)
    end

    def render(first, last, hints, snapshot)
      rows = ["Enclosing declarations (L#{first}-#{last})"]
      @syntax.regions.each do |region|
        next if region.first > last || region.last < first
        node = region.node
        label = node.is_a?(Crystal::Def) ? signature(node, snapshot) : @facts.lines[region.first - 1].strip
        rows << "L#{region.first}: #{label}"
      end
      rows << "Bindings in range"
      types = {} of String => Set(String)
      @syntax.bindings.each do |name, loc|
        line = loc.line_number
        next unless first <= line <= last
        next unless @facts.lines[line - 1]?.try(&.[loc.column_number - 1, name.size]?) == name
        entries = types[name] ||= Set(String).new
        if (match = lookup(loc)) && !match.type_names.empty?
          entries.concat(match.type_names)
        elsif arg = @arguments[{line, name}]?
          entries << arg
        elsif hint = hints.find { |h| h.kind == 1 && h.position.line == line - 1 && h.position.character == column(loc, name.size) }
          entries << hint.label.lchop(": ")
        elsif entries.empty? && (frame = inference(loc))
          entries.concat(name.starts_with?('@') ? frame.field_types_at_cursor(name) : frame.types_for(name, at_cursor: true))
        end
      end
      types.each { |name, names| rows << "#{name} : #{names.join(" | ").presence || "?"}" }
      rows << "Outgoing calls in range"
      calls = Set(String).new
      @syntax.calls.each do |call, loc|
        next unless first <= loc.line_number <= last
        collect_calls(calls, call, loc)
      end
      rows.concat(calls).join('\n')
    end

    private def signature(node, snapshot)
      site = Lightweight::MethodSite.for(node, @doc.path)
      seeds = @view.signature_seeds(snapshot, site)
      params = node.args.map_with_index do |arg, i|
        types = seeds.try { |family| type_label(family.map(&.param_bindings[i][1])) } || arg.restriction.try(&.to_s)
        if loc = arg.location
          types ||= lookup(loc).try(&.type_names.join(" | ").presence)
          @arguments[{loc.line_number, arg.name}] = types if types
        end
        "#{arg.name} : #{types || "?"}"
      end
      result = seeds.try { |family| type_label(family.map(&.return_type)) } || node.return_type.try(&.to_s)
      receiver = node.receiver.try { |obj| "#{obj}." }
      "def #{receiver}#{node.name}(#{params.join(", ")}) : #{result || "?"}"
    end

    private def type_label(types)
      expanded = types.flat_map { |type| Lightweight::TypeUtils.expand_type_names(type) }
      Lightweight::TypeUtils.join_results(expanded).join(" | ")
    end

    private def column(loc, offset = 0)
      PositionUtils.char_to_utf16_index(@facts.lines[loc.line_number - 1], loc.column_number - 1 + offset)
    end

    private def lookup(loc)
      row, col = loc.line_number - 1, column(loc)
      @view.lookup(@doc.path, row, col, @facts.authored_token_at(row, col))
    end

    private def inference(loc)
      if query = @query
        Lightweight::Inference.for(@doc.contents, loc.line_number, loc.column_number, query, filename: @filename, ast: @syntax.ast)
      end
    end

    private def collect_calls(calls, call, loc)
      receiver = case obj = call.obj
                 when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar, Crystal::Path, Crystal::Generic
                   obj.to_s.starts_with?("__arg") ? "&." : "#{obj}."
                 when Crystal::Call
                   text = obj.to_s
                   "#{text}." if text.size <= 60 && !text.includes?('\n')
                 end
      prefix = "L#{loc.line_number}: #{receiver}#{call.name} -> "
      resolved = false
      if match = lookup(loc)
        @view.each_call_target(match) do |owner, side, path, row, types|
          calls << prefix + target(owner, side, call.name, path, row, types)
          resolved = true
        end
      end
      return if resolved
      targets = @targets.method_targets_at(loc.line_number - 1, column(loc))
      types = match.try(&.type_names)
      types = inference(loc).try(&.infer_types(call)) if !types || types.empty?
      targets.each do |item|
        calls << prefix + target(item.owner, item.class_method, item.name, item.file, item.line, types)
      end
      calls << "#{prefix}? : #{types.try(&.join(" | ").presence) || "?"}" if targets.empty?
    end

    private def target(owner, side, name, path, row, types)
      relative = path.lchop(Utils.directory_prefix(@root)).gsub('\\', '/')
      label = owner && owner != "::" ? "#{owner}#{side ? "." : "#"}" : ""
      "#{label}#{name} (#{relative}:#{row + 1}) : #{types.try(&.join(" | ").presence) || "?"}"
    end
  end
end

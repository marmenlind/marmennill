require "lsp/server"
require "compiler/crystal/syntax"
require "../source_mask"
require "../utils"
require "./query"
require "./resolver"
require "./lexical_bindings"

module Marmennill::Lightweight
  class Definitions
    record TypeDefInfo, name : String, location : Crystal::Location?, name_location : Crystal::Location?, name_size : Int32, name_end_location : Crystal::Location? = nil
    record DefInfo, owner : String?, definition : Crystal::Def, class_method : Bool

    def self.definitions(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?) : Array(LSP::Location)?
      definitions_and_reason(source, file_uri, line_number, column_number, query)[0]
    end

    def self.diagnose(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?) : String
      definitions_and_reason(source, file_uri, line_number, column_number, query)[1]
    end

    # Computes the definitions and their miss reason in a single pass, so
    # that workspace logging does not double the cost of a miss.
    def self.definitions_and_reason(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?, scope : Proc(Set(String))? = nil, *, filename : String? = nil, read_source : Proc(String, String?)? = nil, ast : Crystal::ASTNode? = nil) : {Array(LSP::Location)?, String}
      new(source, file_uri, query, scope, filename, parsed_ast: ast, read_source: read_source).definitions_or_reason(line_number, column_number)
    end

    # References need the selected declarations before LSP range conversion
    # loses owner, overload and method side.
    @method_targets : Array(DetachedSymbolId)?

    def method_targets_at(line, column)
      targets = @method_targets = [] of DetachedSymbolId
      definitions_or_reason(line, column)
      targets
    ensure
      @method_targets = nil
    end

    @line_number = 0
    @column_number = 0
    @lines : Array(String)
    @mask : SourceMask?

    def initialize(@source : String, @file_uri : URI, @query : Query?, @scope : Proc(Set(String))? = nil, @filename : String? = nil, *, lines : Array(String)? = nil, @parsed_ast : Crystal::ASTNode? = nil, @read_source : Proc(String, String?)? = nil)
      @lines = lines || @source.lines(chomp: false)
    end

    def definitions_or_reason(@line_number : Int32, @column_number : Int32) : {Array(LSP::Location)?, String}
      line = @lines[@line_number]?
      return {nil, "no line at cursor"} unless line

      # `require "uri"` — jump to the required file.
      if (require_match = line.match(/\A\s*require\s+["']([^"']+)["']/))
        string_start = line.index(require_match[1]).not_nil!
        string_end = string_start + require_match[1].size
        char_col = PositionUtils.utf16_to_char_index(line, @column_number)
        if char_col >= string_start && char_col <= string_end
          if locations = locations_for_require(require_match[1])
            return {locations, "resolved require"}
          end
          return {nil, "no lightweight require definition for '#{require_match[1]}'"}
        end
      end

      span = Resolver.token_span(line, @column_number)
      mask = @mask ||= SourceMask.new(@source)
      if query = @query
        if op_result = Resolver.binary_operator_at_cursor(@source, line, @line_number, @column_number, query, mask, allow_preceding: span.nil?, filename: @filename, ast: @parsed_ast, read_source: @read_source)
          return binary_operator_definitions(op_result[0], op_result[1])
        end
      end

      return {nil, "no token at cursor"} unless span

      start_index, end_index = span
      if mask.comment_or_string?(@line_number, start_index)
        return {nil, "token inside comment or string"}
      end

      token = line[start_index, end_index - start_index]?
      return {nil, "empty token at cursor"} unless token && !token.empty?

      if start_index > 0 && line[start_index - 1] == '.'
        receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line[0, start_index - 1])
        return {nil, "missing query for method definitions"} unless query = @query
        definitions = locations_for_method(receiver, token, start_index - 1, query)
        return {definitions, definitions ? "resolved" : "no lightweight method definitions for receiver '#{receiver}' and method '#{token}'"}
      end

      if token == "select" && (query = @query)
        finder = SelectAt.new(@line_number + 1, start_index + 1)
        parsed_ast.accept(finder)
        if node = finder.node
          method = node.else ? "non_blocking_select" : "select"
          channel = query.resolve_type_name("::Channel") || "Channel"
          methods = query.methods_named(channel, method, class_method: true)
          actions = Crystal::TupleLiteral.new(node.whens.map(&.conds.first))
          call = Crystal::Call.new(Crystal::Path.global("Channel"), method, actions)
          matches = query.applicable_methods(methods, channel, call) { ["Tuple"] }
          return {build_locations(matches), "select expression"}
        end
      end

      if token == "super"
        method = @query.try { |query| Resolver.super_at(@source, @line_number, start_index, query, filename: @filename, ast: @parsed_ast) }
        locations = method.try { |target| build_locations([target]) }
        return {locations, locations ? "resolved super" : "no matching ancestor method"}
      end

      type_token = token.rchop('?')
      if Resolver.type_name?(type_token.lchop("::"))
        definitions = locations_for_type(type_token, start_index)
        return {definitions, definitions ? "resolved" : "no lightweight type definition for '#{token}'"}
      end

      if Resolver.instance_var_name?(token) || Resolver.class_var_name?(token)
        definitions = locations_for_instance_var(token, start_index)
        return {definitions, definitions ? "resolved" : "no lightweight ivar definition for '#{token}'"}
      end

      if Resolver.local_name?(token)
        cursor = Crystal::Location.new(Utils.uri_to_path(@file_uri), @line_number + 1, start_index + 1)
        finder = DeclarationAtCursor.new(token, cursor, @lines)
        parsed_ast.accept(finder)
        if declaration = finder.method_declaration
          range = Utils.lsp_range(@lines, cursor, declaration.name_size)
          return {[LSP::Location.new(uri: @file_uri.to_s, range: range)], "resolved method declaration"}
        end
        if location = finder.location
          range = Utils.lsp_range(@lines, location, token.size)
          return {[LSP::Location.new(uri: @file_uri.to_s, range: range)], "resolved local"}
        end

        # A bare method name may be a self-call: resolve it against the
        # enclosing type before falling back to top-level methods.
        if query = @query
          context = Inference.new(@source, @line_number + 1, start_index + 1, query, @filename, @read_source)
          if locations = build_locations(context.self_call_declarations(token, parsed_ast, virtual: true))
            return {locations, "resolved self-call"}
          end
          inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, ast: @parsed_ast, read_source: @read_source)
        end

        definitions = locations_for_top_level_method(token, inference, start_index)
        return {definitions, definitions ? "resolved" : "no lightweight top-level method definition for '#{token}'"}
      end

      {nil, "unsupported definitions token '#{token}'"}
    end

    private def binary_operator_definitions(op_call : Resolver::OperatorCall, matches : Array({String, Array(MethodInfo)})) : {Array(LSP::Location)?, String}
      locations = build_locations(matches.flat_map(&.[1]))
      {locations, locations ? "resolved" : "no lightweight binary operator definitions for '#{op_call.name}'"}
    end

    private def locations_for_method(receiver : String, method_name : String, analysis_column : Int32, query : Query) : Array(LSP::Location)?
      type_names, class_method, call, inference = Resolver.receiver_call(@source, @line_number, analysis_column, receiver, query, filename: @filename, ast: @parsed_ast, read_source: @read_source)
      return if type_names.empty?

      if call && class_method && (macros = query.callable_macros(type_names.first, call))
        return build_locations(macros)
      end
      effective_name = Resolver.call_name(method_name, call)
      exact_types = class_method ? Set(String).new : Resolver.exact_receiver_types(receiver, effective_name, call, inference, query)
      enclosing_name = receiver == "self" ? inference.try(&.current_def).try(&.name) : nil
      method_infos = type_names.flat_map do |type_name|
        virtual = !exact_types.includes?(type_name)
        found = query.dispatch_methods(
          type_name,
          effective_name,
          class_method: class_method,
          virtual: virtual,
          enclosing_def_name: enclosing_name,
        ) do |candidates, owner|
          call && inference && call.name == effective_name ? inference.applicable_methods(candidates, owner, call) : candidates
        end
        if found.empty? && !effective_name.ends_with?("=")
          found = query.dispatch_methods(
            type_name,
            "#{effective_name}=",
            class_method: class_method,
            virtual: virtual,
            enclosing_def_name: enclosing_name,
          ) { |candidates, _| candidates }
        end
        found
      end
      locations = build_locations(method_infos)
      return locations if locations

      matches = def_infos.select do |info|
        type_names.includes?(info.owner) && info.class_method == class_method && info.definition.name == effective_name
      end
      if targets = @method_targets
        matches.each do |info|
          DetachedSymbolId.for_def(info.definition, info.owner || "::", info.class_method).try { |id| targets << id }
        end
      end
      build_locations(matches.map(&.definition))
    end

    private def locations_for_type(type_name : String, analysis_column : Int32 = -1) : Array(LSP::Location)?
      if analysis_column >= 0 && !type_name.includes?("::") &&
         (binding = TypeParameterBinding.at(parsed_ast, @lines, type_name, @line_number, analysis_column))
        return named_location(binding.first, type_name.size).try { |target| [target] }
      end
      # Resolve the token against the enclosing namespace first, so a bare
      # `Workspace` inside `Marmennill::Controller` jumps to the type's
      # indexed definition in another file.
      if query = @query
        col = analysis_column >= 0 ? analysis_column : PositionUtils.utf16_to_char_index(@lines[@line_number]? || "", @column_number)
        if inference = Inference.for(@source, @line_number + 1, col + 1, query, filename: @filename, ast: @parsed_ast, read_source: @read_source)
          return if inference.type_parameter?(type_name)
          if resolved = query.resolve_type_name(type_name, namespace: inference.current_type_name)
            if type_info = query.find_type(resolved)
              if declarations = query.type_declarations(resolved, @scope)
                name_size = resolved.partition('(').first.rpartition("::").last.size
                infos = declarations.map do |entry|
                  TypeDefInfo.new(resolved, entry.location, entry.name_location, name_size, entry.name_end_location)
                end
                return build_locations(infos)
              elsif start_location = type_info.location
                return build_locations([
                  TypeDefInfo.new(resolved, start_location, type_info.name_location || start_location, resolved.split("::").last.size),
                ])
              end
            end
          end
        end
      end

      return if type_name.includes?("::")
      matches = type_defs.select do |info|
        info.name == type_name || info.name.split("::").last == type_name
      end
      build_locations(matches)
    end

    # Jumps to the ivar/class-var declaration in this file (`@server : T`,
    # or the `@server` shorthand argument of initialize). When the variable
    # is never declared, falls back to the definition of its type, which is
    # what hover shows.
    private def locations_for_instance_var(var_name : String, analysis_column : Int32 = -1) : Array(LSP::Location)?
      cursor = Crystal::Location.new(Utils.uri_to_path(@file_uri), @line_number + 1, analysis_column + 1)
      if field = Definitions.record_field_at(parsed_ast, var_name, cursor)
        return named_location(field.location, field.name.size).try { |target| [target] }
      end
      if location = visit_ivar_declarations(parsed_ast, var_name)
        if target = named_location(location, var_name.size)
          return [target]
        end
      end

      if query = @query
        col = analysis_column >= 0 ? analysis_column : PositionUtils.utf16_to_char_index(@lines[@line_number]? || "", @column_number)
        if inference = Inference.for(@source, @line_number + 1, col + 1, query, filename: @filename, ast: @parsed_ast, read_source: @read_source)
          type_names = if Resolver.class_var_name?(var_name)
                         inference.types_for_class_var(var_name)
                       else
                         inference.types_for_instance_var(var_name)
                       end
          type_names = type_names.reject(&.==("Nil"))
          if type_names.size == 1
            if locations = locations_for_type(type_names.first, analysis_column)
              return locations
            end
          end
        end
      end

      nil
    end

    private def visit_ivar_declarations(node : Crystal::ASTNode, var_name : String) : Crystal::Location?
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          if location = visit_ivar_declarations(expression, var_name)
            return location
          end
        end
      when Crystal::ClassDef, Crystal::ModuleDef
        return visit_ivar_declarations(node.body, var_name)
      when Crystal::Def
        # The `@server` shorthand in `def initialize(@server : T)` parses as
        # an arg named "server" plus a leading `@server = server` assignment
        # in the body; the declaration is the signature argument itself.
        if var_name.starts_with?('@')
          body = node.body
          body_expressions = case body
                             when Crystal::Expressions then body.expressions
                             else                           [body]
                             end
          body_expressions.each do |expression|
            next unless expression.is_a?(Crystal::Assign)
            target = expression.target
            next unless target.is_a?(Crystal::InstanceVar) && target.name == var_name
            if arg = node.args.find(&.name.==(var_name.lchop('@')))
              return arg.location
            end
          end
        end
        return visit_ivar_declarations(node.body, var_name)
      when Crystal::TypeDeclaration
        case var = node.var
        when Crystal::InstanceVar, Crystal::ClassVar
          return node.location if var.name == var_name
        end
      when Crystal::Assign
        # An ivar that is never declared (e.g. `@workspace = Workspace.new`)
        # is defined by its first assignment.
        case target = node.target
        when Crystal::InstanceVar, Crystal::ClassVar
          return target.location if target.name == var_name
        end
      end
      nil
    end

    def self.record_field_at(ast, name, cursor)
      finder = RecordFieldAt.new(name, cursor)
      ast.accept(finder)
      finder.field
    end

    private class RecordFieldAt < Crystal::Visitor
      getter field : Crystal::Var?

      def initialize(@name : String, @cursor : Crystal::Location)
      end

      def visit_any(node)
        @cursor.between?(node.location, node.end_location || node.location)
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef)
        @field = nil
        true
      end

      def visit(node : Crystal::Call)
        if (block = node.block) && @cursor.between?(block.body.location, block.body.end_location) && Lightweight.record_type_path(node)
          @field = node.args.compact_map(&.as?(Crystal::TypeDeclaration).try(&.var.as?(Crystal::Var))).find { |var| "@#{var.name}" == @name }
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    private class SelectAt < Crystal::Visitor
      getter node : Crystal::Select?

      def initialize(@line : Int32, @column : Int32)
      end

      def visit(node : Crystal::ASTNode)
        @node.nil?
      end

      def visit(node : Crystal::Select)
        if (loc = node.location) && loc.line_number == @line && loc.column_number == @column
          @node = node
        end
        @node.nil?
      end
    end

    private class RaiseArgument < Crystal::Visitor
      getter argument : Crystal::ASTNode?

      def initialize(@line : Int32, @column : Int32)
      end

      def visit(node : Crystal::ASTNode)
        @argument.nil?
      end

      def visit(node : Crystal::Call)
        location = node.name_location || node.location
        if node.name == "raise" && !node.obj && location && location.line_number == @line && location.column_number == @column &&
           node.args.size == 1 && !node.named_args && !node.block && !node.block_arg
          @argument = node.args.first
        end
        @argument.nil?
      end
    end

    private def stdlib_raise_overload(methods : Array(MethodInfo), inference : Inference, column : Int32, query : Query) : MethodInfo?
      return unless methods.size > 1 && methods.all? { |method| Lightweight.stdlib_raise_source?(method.location.try(&.original_filename)) }
      finder = RaiseArgument.new(@line_number + 1, column + 1)
      parsed_ast.accept(finder)
      return unless argument = finder.argument
      types = inference.infer_types(argument)
      return unless types.size == 1
      restriction = query.stdlib_raise_restriction(types.first)
      methods.find { |method| method.args.first?.try(&.restriction) == restriction } if restriction
    end

    private def locations_for_top_level_method(method_name : String, inference : Inference?, column : Int32) : Array(LSP::Location)?
      if query = @query
        methods = query.top_level_methods.select(&.name.==(method_name))
        if method_name == "raise" && inference && (overload = stdlib_raise_overload(methods, inference, column, query))
          methods = [overload]
        elsif inference && (call = Resolver.call_at(inference, @line_number + 1, column + 1)) && call.name == method_name
          accepted = methods.select(&.accepts?(call))
          if !accepted.empty?
            methods = inference.applicable_methods(accepted, "::", call)
          elsif methods.size > 1
            methods = accepted
          end
        end
        method_locations = build_locations(methods)
        return method_locations if method_locations
      end

      matches = def_infos.select do |info|
        info.owner.nil? && info.definition.name == method_name && (!call || call.name != method_name ||
          MethodInfo.new(method_name, "::", Index.arguments_for(info.definition), nil, yields: !!info.definition.block_arity).accepts?(call))
      end
      if targets = @method_targets
        matches.each do |info|
          DetachedSymbolId.for_def(info.definition, info.owner || "::", info.class_method).try { |id| targets << id }
        end
      end
      build_locations(matches.map(&.definition))
    end

    # Resolves a `require "path"` to the required file, relative to the
    # requiring file first, then through the crystal path (lib + stdlib).
    private def locations_for_require(require_name : String) : Array(LSP::Location)?
      candidates = [] of String
      file_dir = File.dirname(Utils.uri_to_path(@file_uri))
      if require_name.starts_with?("./") || require_name.starts_with?("../")
        candidates << File.expand_path(require_name, file_dir)
        candidates << File.join(File.expand_path(File.dirname(require_name), file_dir), "#{File.basename(require_name)}.cr")
      else
        (Crystal::CrystalPath.expanded_paths + [file_dir]).each do |base|
          candidates << File.join(base, "#{require_name}.cr")
          candidates << File.join(base, require_name, "#{File.basename(require_name)}.cr")
          # Shard layout: `require "foo"` resolves to `lib/foo/src/foo.cr`.
          candidates << File.join(base, require_name, "src", "#{File.basename(require_name)}.cr")
        end
      end

      if path = candidates.find { |candidate| File.exists?(candidate) }
        location = Crystal::Location.new(File.expand_path(path), 1, 1)
        return named_location(location, 1).try { |target| [target] }
      end
      nil
    end

    private class DeclarationAtCursor < Crystal::Visitor
      getter location : Crystal::Location?
      getter method_declaration : Crystal::Def?
      @declaration : Crystal::Location?

      @in_method = false

      def initialize(@name : String, @cursor : Crystal::Location, @lines : Array(String))
      end

      def visit_any(node)
        !@location && !@method_declaration && !((start = node.location) && start > @cursor)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def | Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::LibDef | Crystal::FunDef)
        if node.is_a?(Crystal::Def) && node.name_location == @cursor
          @method_declaration = node
          return false
        end
        return false unless @cursor.between?(node.location, node.end_location)
        @declaration = nil
        @in_method = node.is_a?(Crystal::Def | Crystal::FunDef)
        true
      end

      def visit(node : Crystal::Macro | Crystal::MacroExpression | Crystal::MacroIf | Crystal::MacroFor)
        false
      end

      def visit(node : Crystal::TypeOf)
        @cursor.between?(node.location, node.end_location)
      end

      def visit(node : Crystal::ProcLiteral)
        if @cursor.between?(node.location, node.end_location)
          node.def.accept_children(self)
        end
        false
      end

      def visit(node : Crystal::Block)
        return false unless @cursor.between?(node.location, node.end_location || node.body.end_location)
        node.args.each { |arg| bind_target(arg, parameter: true) }
        node.unpacks.try &.each_value { |unpack| bind_target(unpack, parameter: true) }
        true
      end

      def visit(node : Crystal::Rescue)
        return true unless node.name == @name
        return false unless @cursor.between?(node.location, node.end_location)
        @declaration = Lightweight.rescue_location(node, @lines)
        @location = @declaration if @cursor == @declaration
        true
      end

      def visit(node : Crystal::Arg)
        if node.name == @name && (start = node.location)
          @declaration = argument_name_location(node, start)
        end
        true
      end

      private def argument_name_location(arg, start)
        if arg.external_name != arg.name
          row = start.line_number - 1
          parser = Crystal::Parser.new(@lines[row..].join)
          parser.current_pos = @lines[row][0, start.column_number - 1].bytesize
          parser.set_location(start.filename, start.line_number, start.column_number)
          parser.next_token
          if parser.string_literal_start?
            parser.parse_string_without_interpolation("external name")
          else
            parser.next_token_skip_space
          end
          start = parser.token.location
        end
        line = @lines[start.line_number - 1]
        column = start.column_number
        while line[column - 1]? == '@'
          column += 1
        end
        column == start.column_number ? start : Crystal::Location.new(start.filename, start.line_number, column)
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign)
        target = node.target
        if node.is_a?(Crystal::Assign) && (target.is_a?(Crystal::Path) || (!@in_method && target.is_a?(Crystal::InstanceVar | Crystal::ClassVar)))
          return false unless @cursor.between?(node.location, node.end_location)
          @declaration = nil
        else
          bind_target(target)
        end
        true
      end

      def visit(node : Crystal::MultiAssign)
        node.targets.each { |target| bind_target(target) }
        true
      end

      def visit(node : Crystal::TypeDeclaration | Crystal::UninitializedVar)
        bind_target(node.var)
        true
      end

      private def bind_target(target, *, parameter = false)
        case target
        when Crystal::TupleLiteral
          target.elements.each { |element| bind_target(element, parameter: parameter) }
        when Crystal::Expressions
          target.expressions.each { |exp| bind_target(exp, parameter: parameter) }
        when Crystal::Splat
          bind_target(target.exp, parameter: parameter)
        when Crystal::Var
          if target.name == @name && (start = target.location) && start <= @cursor
            @declaration = start if parameter || !@declaration
          end
        end
      end

      def visit(node : Crystal::Var)
        @location = @declaration if node.name == @name && node.location == @cursor
        false
      end
    end

    private def build_locations(definitions) : Array(LSP::Location)?
      locations = definitions.compact_map do |definition|
        if (targets = @method_targets) && definition.is_a?(MethodInfo)
          @query.try(&.reference_id(definition)).try { |id| targets << id }
        end
        size = definition.name_size.zero? ? definition.name.size : definition.name_size
        finish = definition.name_end_location if definition.responds_to?(:name_end_location)
        if name = definition.name_location
          named_location(name, size, finish) || named_location(definition.location, 1)
        else
          named_location(definition.location, size, finish)
        end
      end

      locations.empty? ? nil : locations.uniq { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
    end

    private def named_location(location : Crystal::Location?, size : Int32, finish : Crystal::Location? = nil) : LSP::Location?
      return unless location
      finish ||= Crystal::Location.new(location.filename, location.line_number, location.column_number + size - 1)
      # Overlay locations refer to the open buffer, which may have moved
      # the declaration onto a different line from the file on disk.
      if file = location.original_filename
        lines = file == Utils.uri_to_path(@file_uri) ? @lines : @read_source.try(&.call(file)).try(&.lines)
      end
      Utils.definition_location(location, finish, lines)
    end

    private def def_infos : Array(DefInfo)
      infos = [] of DefInfo
      visit_defs(parsed_ast, infos)
      infos
    end

    private def visit_defs(node : Crystal::ASTNode, infos : Array(DefInfo), namespace : String? = nil)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| visit_defs(expression, infos, namespace) }
      when Crystal::ClassDef, Crystal::ModuleDef
        visit_defs(node.body, infos, qualify_type_name(node.name.to_s, namespace))
      when Crystal::VisibilityModifier
        visit_defs(node.exp, infos, namespace)
      when Crystal::Def
        infos << DefInfo.new(owner: namespace, definition: node, class_method: !node.receiver.nil?)
      end
    end

    private def type_defs : Array(TypeDefInfo)
      infos = [] of TypeDefInfo
      visit_type_defs(parsed_ast, infos)
      infos
    end

    private def visit_type_defs(node : Crystal::ASTNode, infos : Array(TypeDefInfo), namespace : String? = nil)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| visit_type_defs(expression, infos, namespace) }
      when Crystal::ClassDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
        visit_type_defs(node.body, infos, type_name)
      when Crystal::ModuleDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
        visit_type_defs(node.body, infos, type_name)
      when Crystal::EnumDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
      when Crystal::AnnotationDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
      when Crystal::Alias
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
      when Crystal::LibDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
        visit_type_defs(node.body, infos, type_name)
      when Crystal::CStructOrUnionDef
        infos << TypeDefInfo.new(qualify_type_name(node.name, namespace), node.location, node.location, node.name.size)
      when Crystal::TypeDef
        infos << TypeDefInfo.new(qualify_type_name(node.name, namespace), node.location, node.name_location || node.location, node.name.size)
      end
    end

    # A single definitions request can walk defs, type defs and ivar
    # declarations: parse the source once and reuse the AST.
    private def parsed_ast : Crystal::ASTNode
      @parsed_ast ||= begin
        parser = Crystal::Parser.new(@source)
        parser.wants_doc = false
        parser.filename = Utils.uri_to_path(@file_uri)
        parser.parse
      end
    end

    private def qualify_type_name(name : String, namespace : String?) : String
      return name if namespace.nil? || name.includes?("::")
      "#{namespace}::#{name}"
    end
  end
end

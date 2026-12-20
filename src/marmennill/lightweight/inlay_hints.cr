require "lsp/server"
require "../text_document"
require "./compiled_site_index"
require "./dirty_snapshot_reuse"
require "./resolver"

module LSP
  struct InlayHintParams
    include Initializer
    include JSON::Serializable

    @[JSON::Field(key: "textDocument")]
    property text_document : TextDocumentIdentifier
    property range : Range
  end

  struct InlayHint
    include Initializer
    include JSON::Serializable

    property position : Position
    property label : String
    property kind : Int32
    @[JSON::Field(emit_null: false)]
    property tooltip : String? = nil
    @[JSON::Field(key: "paddingLeft")]
    property padding_left : Bool = false
    @[JSON::Field(key: "paddingRight")]
    property padding_right : Bool = false
  end

  class InlayHintRequest < RequestMessage(Array(InlayHint))
    @method = "textDocument/inlayHint"
    property params : InlayHintParams
  end
end

module Marmennill::Lightweight
  class InlayHints
    record Context, query : Query?, filename : String?, sites : CompiledSiteIndex? = nil, overlay : Project::OverlayState? = nil, view : ReadView? = nil

    private record Binding, var : Crystal::Var, value : Crystal::ASTNode?, scope : Crystal::Location?, namespace : String?, params : Hash(String, Array(String)), free_vars : Array(String)?
    private record Argument, call : Crystal::Call, index : Int32, scope : Crystal::Location?
    private record Anchor, line : Int32, column : Int32, target : Binding | Argument do
      def key
        {line, column}
      end
    end

    # Split editors can request visible ranges alternately. Reuse syntax only,
    # with a small bound independent of how many documents the client opens.
    private MAX_BUFFERS = 6
    @buffers = {} of String => Syntax

    def close(path : String)
      @buffers.delete(path)
    end

    def hints(document : TextDocument, range : LSP::Range, &) : Array(LSP::InlayHint)
      result = [] of LSP::InlayHint
      return result unless document.path.ends_with?(".cr")
      first = {range.start.line, range.start.character}
      last = {range.end.line, range.end.character}
      return result if first >= last || first[0] >= document.lines_nb

      syntax = @buffers.delete(document.path)
      syntax = Syntax.new(document) unless syntax && syntax.facts.source.same?(document.contents)
      @buffers.shift if @buffers.size >= MAX_BUFFERS
      @buffers[document.path] = syntax
      anchors = syntax.anchors
      i = anchors.bsearch_index { |anchor| anchor.key >= first }
      return result unless i && anchors[i].key < last

      context = yield syntax.ast
      return result unless query = context.query
      sites = context.sites
      view = context.view
      if (sites || view) && (facts = context.overlay.try(&.file_facts[document.path]?))
        unless facts.content_hash == document.content_sha256
          view.try(&.veto(:overlay))
          sites = view = nil
        end
      end
      request = Request.new(syntax, query, sites, context.filename, view)
      while (anchor = anchors[i]?) && anchor.key < last
        if hint = request.hint(anchor)
          result << hint
        end
        i += 1
      end
      result
    rescue Crystal::SyntaxException
      # Repairing an incomplete parse could move anchors in the editor.
      [] of LSP::InlayHint
    end

    private class Syntax < Crystal::Visitor
      getter ast : Crystal::ASTNode
      getter path : String
      getter facts : DocumentFacts
      getter anchors = [] of Anchor
      @params = {} of String => Array(String)
      @declared = Set(String).new
      @scope : Crystal::Location?
      @namespace : String?
      @free_vars : Array(String)?

      def initialize(document : TextDocument)
        @path = document.path
        @scope = Crystal::Location.new(@path, 0, 0) # Before the first top-level statement.
        @facts = DocumentFacts.new(document.uri.to_s, document.contents, document.version_number)
        @ast = document.parsed_ast || begin
          parser = Crystal::Parser.new(document.contents)
          parser.filename = @path
          parser.wants_doc = true
          parser.parse
        end
        @ast.accept(self)
        @anchors.sort_by!(&.key)
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::Macro, Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor, Crystal::Annotation
          return false
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::LibDef
          own_vars = node.type_vars if node.is_a?(Crystal::ClassDef | Crystal::ModuleDef)
          with_namespace(node.name, own_vars) { node.accept_children(self) }
          return false
        when Crystal::Def
          outer_vars = @free_vars
          @free_vars = node.free_vars || outer_vars
          with_scope(node.name_location, Set(String).new) do
            node.args.each { |arg| @declared << arg.name if arg.restriction }
            node.body.accept(self)
          end
          @free_vars = outer_vars
          return false
        when Crystal::TypeDeclaration
          if var = node.var.as?(Crystal::Var)
            @declared << var.name
          end
        when Crystal::Assign
          if (var = node.target.as?(Crystal::Var)) && !@declared.includes?(var.name) && !obvious?(node.value)
            binding(var, node.value)
          end
        when Crystal::Block
          with_scope(nil, @declared.dup) do
            node.args.each_with_index do |arg, i|
              binding(arg, nil) unless i == node.splat_index
            end
            node.body.accept(self)
          end
          return false
        when Crystal::Call
          if (block = node.block) && (path = Lightweight.record_type_path(node))
            params = node.args.first.as?(Crystal::Generic).try(&.type_vars.map(&.to_s.lchop('*')))
            with_namespace(path, params) { block.body.accept(self) }
            return false
          end
          arguments(node)
        end
        true
      end

      private def with_namespace(path, own_vars, &)
        parent, outer_params = @namespace, @params
        @namespace = namespace = Lightweight.qualify_type_name(path.to_s, parent)
        @params = {} of String => Array(String) if path.global?
        @params = @params.merge({namespace => own_vars}) if own_vars
        with_scope(nil, Set(String).new) { yield }
        @namespace, @params = parent, outer_params
      end

      private def with_scope(scope, declared, &)
        parent, outer = @scope, @declared
        @scope, @declared = scope, declared
        yield
        @scope, @declared = parent, outer
      end

      private def binding(var, value)
        name = var.name
        return if name.empty? || name.starts_with?('_') || var.special_var?
        return unless loc = var.location
        row, start = loc.line_number - 1, loc.column_number - 1
        # The parser can synthesize block variables for &.foo.
        return unless @facts.lines[row]?.try(&.[start, name.size]?) == name
        span = @facts.text_span(row, start, start + name.size)
        scope = @scope if independent?(value)
        @anchors << Anchor.new(row, span.end_utf16, Binding.new(var, value, scope, @namespace, @params, @free_vars))
      end

      # Literal-only calls do not need a replay of every earlier assignment.
      # Keep the enclosing method for self dispatch and generic bindings.
      private def independent?(node) : Bool
        return true if node.is_a?(Crystal::Path | Crystal::Generic) || literal?(node)
        return false unless node.is_a?(Crystal::Call)
        return false if node.block || node.block_arg || node.named_args || node.super?
        (!node.obj || independent?(node.obj)) && node.args.all? { |arg| independent?(arg) }
      end

      private def obvious?(node : Crystal::ASTNode) : Bool
        case node
        when Crystal::Cast, Crystal::NilableCast, Crystal::UninitializedVar, Crystal::Generic,
             Crystal::HashLiteral, Crystal::TupleLiteral, Crystal::NamedTupleLiteral, Crystal::RangeLiteral
          true
        when Crystal::ArrayLiteral
          first = node.elements.first?
          !!node.of || node.elements.all? do |element|
            if first.is_a?(Crystal::NumberLiteral)
              element.is_a?(Crystal::NumberLiteral) && element.kind == first.kind
            else
              literal?(element) && element.class == first.class
            end
          end
        when Crystal::Expressions
          node.expressions.size == 1 && obvious?(node.expressions.first)
        when Crystal::Assign
          obvious?(node.value)
        else
          literal?(node)
        end
      end

      private def literal?(node)
        node.is_a?(Crystal::NumberLiteral | Crystal::BoolLiteral | Crystal::NilLiteral | Crystal::StringLiteral |
                   Crystal::StringInterpolation | Crystal::CharLiteral | Crystal::RegexLiteral | Crystal::SymbolLiteral)
      end

      private def arguments(call)
        return if call.args.empty? || !call.name.matches?(/\A[a-z_]\w*[!?]?\z/) || call.super?
        single = call.args.size == 1
        return if single && (call.name.ends_with?('?') || call.name.in?("puts", "p", "pp", "print", "raise", "sleep", "require"))
        scope = @scope if !call.obj || independent?(call.obj)
        call.args.each_with_index do |arg, i|
          break if arg.is_a?(Crystal::Splat | Crystal::DoubleSplat)
          next if single && !literal?(arg)
          next unless loc = arg.location
          row, start = loc.line_number - 1, loc.column_number - 1
          next unless line = @facts.lines[row]?
          column = PositionUtils.char_to_utf16_index(line, start)
          @anchors << Anchor.new(row, column, Argument.new(call, i, scope))
        end
      end
    end

    private class Request
      @methods = {} of UInt64 => Array(MethodInfo)
      @top_level : Hash(String, Array(MethodInfo))?
      @scopes = {} of Crystal::Location => Inference

      def initialize(@syntax : Syntax, @query : Query, @sites : CompiledSiteIndex?, @filename : String?, @view : ReadView?)
      end

      def hint(anchor : Anchor) : LSP::InlayHint?
        position = LSP::Position.new(line: anchor.line, character: anchor.column)
        case target = anchor.target
        when Binding
          if type = type_label(target)
            label, tooltip = type
            LSP::InlayHint.new(position: position, label: ": #{label}", kind: 1, tooltip: tooltip)
          end
        when Argument
          if name = parameter_name(target)
            LSP::InlayHint.new(position: position, label: "#{name}:", kind: 2, padding_right: true)
          end
        end
      end

      private def inference(loc)
        Inference.for(@syntax.facts.source, loc.line_number, loc.column_number, @query,
          filename: @filename, ast: @syntax.ast)
      end

      private def scope_context(loc)
        @scopes[loc] ||= inference(loc) || return
      end

      # A containing expression or macro expansion is not evidence about the
      # authored name at this position.
      private def compiled(loc, name)
        view = @view
        return unless @sites || view.try(&.eligible?)
        row, start = loc.line_number - 1, loc.column_number - 1
        span = @syntax.facts.text_span(row, start, start + name.size)
        token = if view.try(&.dirty?)
                  authored = @syntax.facts.authored_token_at(row, span.start_utf16)
                  return unless authored && authored.text == name
                  authored
                else
                  CursorToken.new(name, span, :read)
                end
        return view.lookup(@syntax.path, row, span.start_utf16, token) if view
        @sites.try(&.lookup(@syntax.path, row, span.start_utf16, token))
      end

      private def type_label(binding)
        var = binding.var
        loc = var.location || return
        vars = effective_type_vars(binding)
        names = compiled(loc, var.name).try(&.type_names)
        value = binding.value
        if (!names || names.empty?) && value.is_a?(Crystal::Call) && (name_loc = value.name_location)
          names = compiled(name_loc, value.name).try(&.type_names)
        end
        if !names || names.empty?
          if value && (scope = binding.scope)
            context = scope_context(scope) || return
            names = context.infer_types(value)
          else
            context = inference(loc) || return
            names = context.types_for(var.name, at_cursor: true)
          end
          if names.empty? && value.is_a?(Crystal::Call)
            names = scoped_call_types(context, value, binding.namespace) || return
          end
        end
        return if names.empty?
        types = names.map { |name| TypeUtils.lookup_name(name.lchop("::")) }.uniq
        label = types.join(" | ")
        return if label.matches?(/\b(?:Unknown|_|NoReturn)\b|[^\w:(), |?]|\( *,|, *[,)]/)
        if vars && context
          unbound = vars.reject do |name|
            context.specialized_type_parameter?(name) ||
              (shadowed_in_scope?(name, binding.namespace, nil) && @query.find_type(name) &&
                !parameter_source?(value, name, context))
          end
        end
        return unless types.all? { |type| clean_type?(type, unbound) }

        if value.is_a?(Crystal::Call) && value.name == "new" && (obj = value.obj).is_a?(Crystal::Path | Crystal::Generic)
          head = obj.to_s.partition('(').first.lchop("::")
          actual = label.partition('(').first
          return if actual == head || actual.ends_with?("::#{head}")
        end
        label, full, shortened = format_union(types, binding.namespace, vars, unbound)
        return if label.size + ": ".size > 60
        {label, shortened ? full : nil}
      end

      private def parameter_source?(value, name, context) : Bool
        case value
        when Crystal::Var
          arg = context.current_def.try(&.args.find { |a| a.name == value.name })
          restriction = arg.try(&.restriction)
        when Crystal::InstanceVar
          return true
        when Crystal::Call
          if (!value.obj || value.obj.to_s == "self") && (owner = context.current_type_name)
            restriction = matching(owner, context.class_method_context?, value).first?.try(&.return_type)
          end
          return true if value.args.any? { |arg| parameter_source?(arg, name, context) }
        when Crystal::ArrayLiteral
          restriction = value.of
          return true if value.elements.any? { |item| parameter_source?(item, name, context) }
        end
        !!restriction.try(&.to_s.matches?(/(?<![\w:])#{Regex.escape(name)}\b/))
      end

      private def scoped_call_types(context, call, namespace)
        return if call.global?
        if (obj = call.obj) && !(obj.is_a?(Crystal::Var) && obj.name == "self")
          types = context.infer_types(obj)
          return unless types.size == 1 && context.type_parameter?(owner = types.first) && shadowed_in_scope?(owner, namespace, nil)
          side = false
        else
          owner = namespace || return
          side = !context.current_def || context.class_method_context?
          if context.current_def
            return if context.current_type_name.try(&.includes?('('))
            params = @query.generic_parameters(owner) || return
            owner = "#{owner}(#{params.join(", ")})"
          end
        end
        methods = context.applicable_methods(matching(owner, side, call), owner, call)
        context.method_return_types(methods.first, call, owner) if methods.size == 1
      end

      private def effective_type_vars(binding) : Array(String)?
        vars = binding.free_vars
        scope = binding.namespace || return vars
        until scope.empty?
          if params = binding.params[scope]? || @query.generic_parameters(scope)
            vars = vars ? vars | params : params
          end
          scope = scope.rpartition("::").first
        end
        vars
      end

      private def shorten(path, namespace, free_vars, full)
        return full unless namespace && path.includes?("::")
        prefix = namespace
        until prefix.empty?
          if path.starts_with?("#{prefix}::")
            candidate = path[(prefix.size + 2)..]
            if candidate != "Nil" && !shadowed_in_scope?(candidate, namespace, free_vars, prefix) &&
               @query.resolve_type_name(candidate, namespace, free_vars: free_vars).try(&.partition('(').first) == path
              return candidate
            end
          end
          prefix = prefix.rpartition("::").first
        end
        full
      end

      private def qualify_root(base, type, namespace, free_vars, unbound)
        return base if type == base && unbound.try(&.includes?(base))
        return base unless shadowed_in_scope?(base, namespace, free_vars)
        type.starts_with?("::") || @query.resolve_type_name("::#{base}") ? "::#{base}" : base
      end

      private def shadowed_in_scope?(path, namespace, free_vars, stop_prefix = "") : Bool
        return false unless path[0]?.try(&.ascii_uppercase?)
        head = path.partition("::").first
        return true if free_vars.try(&.includes?(head))
        scope = namespace || return false
        target_head = stop_prefix.empty? ? head : "#{stop_prefix}::#{head}"
        while !scope.empty? && scope != stop_prefix
          if found = @query.reference_path_item(head, scope, lexical: false, lookup_self: scope == namespace)
            return true if found.partition('(').first != target_head
          end
          return true if @query.resolve_type_name("::#{scope}::#{head}")
          return true if path != head && @query.resolve_type_name("::#{scope}::#{path}")
          scope = scope.rpartition("::").first
        end
        false
      end

      private def format_union(types, namespace, free_vars, unbound) : {String, String, Bool}
        types = types.map { |type| type == "::Nil" ? "Nil" : type }.uniq
        nilable = types.size == 2 && types.includes?("Nil")
        shortened = false
        short_arms = [] of String
        full_arms = [] of String
        types.each do |type|
          base = type.partition('(').first.lchop("::")
          full = qualify_root(base, type, namespace, free_vars, unbound)
          short = shorten(base, namespace, free_vars, full)
          shortened ||= short != full
          if type != base && (args = TypeUtils.generic_type_arguments(type, base, nil))
            rendered = args.map do |arg|
              field, value = field_value(base, arg)
              parts = TypeUtils.expand_type_names(value).uniq
              nested_short, nested_full, stripped = format_union(parts, namespace, free_vars, unbound)
              shortened ||= stripped
              {field + nested_short, field + nested_full}
            end
            short = "#{short}(#{rendered.join(", ", &.[0])})"
            full = "#{full}(#{rendered.join(", ", &.[1])})"
          end
          short_arms << short unless nilable && type == "Nil"
          full_arms << full
        end
        label = short_arms.join(" | ")
        {nilable ? "#{label}?" : label, full_arms.join(" | "), shortened}
      end

      private def field_value(base, arg)
        match = arg.match(/\A(\w+:)(?!:) *(.+)\z/) if base == "NamedTuple"
        match ? {"#{match[1]} ", match[2]} : {"", arg}
      end

      private def clean_type?(type, vars) : Bool
        return !!(vars.try(&.includes?(type)) || @query.find_type(type)) if type.size == 1
        return true if Resolver.type_name?(type)
        return false unless Resolver.generic_type_name?(type)
        base = type.partition('(').first.lchop("::")
        args = TypeUtils.generic_type_arguments(type, base, nil)
        return false unless args && !args.empty?
        args.all? do |arg|
          _, value = field_value(base, arg)
          value.matches?(/\A\d+\z/) || TypeUtils.expand_type_names(value).all? { |part| clean_type?(part, vars) }
        end
      end

      private def parameter_name(arg)
        call = arg.call
        methods = @methods[call.object_id] ||= candidates(call, arg.scope)
        name = nil
        methods.each do |method|
          formal = method.argument_for(arg.index, nil) || return
          return if formal.splat || (name && name != formal.keyword)
          name = formal.keyword
        end
        return unless name && name.matches?(/\A[a-zA-Z]\w+\z/)
        case actual = call.args[arg.index]
        when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar, Crystal::Call
          leaf = actual.name.lstrip('@').rchop('?').rchop('!').downcase
          key = name.downcase
          return if leaf == key || leaf.ends_with?("_#{key}") || leaf.starts_with?("#{key}_")
        end
        name
      end

      private def candidates(call, scope) : Array(MethodInfo)
        empty = [] of MethodInfo
        loc = call.name_location || call.location || return empty
        if match = compiled(loc, call.name)
          owners = match.variants.compact_map do |variant|
            next unless variant.role.call? && (owner = @sites.try(&.string(variant.owner)) || @view.try(&.owner(variant.owner)))
            {owner, variant.class_method}
          end.uniq
          unless owners.empty?
            return owners.flat_map { |owner, side| matching(owner, side, call) }
          end
        end
        return matching("::", false, call) if call.global?
        context = (scope ? scope_context(scope) : inference(loc)) || return empty
        if obj = call.obj
          side = context.class_receiver?(obj)
          return context.receiver_types(obj).flat_map { |owner| matching(owner, side, call) }
        end
        if owner = context.current_type_name
          methods = matching(owner, context.class_method_context?, call)
          return methods unless methods.empty?
        end
        matching("::", false, call)
      end

      # Compare every shape-compatible overload before committing to a name.
      # Different slots of the same call can have different levels of agreement.
      private def matching(owner, side, call)
        methods = if owner == "::"
                    top = @top_level ||= @query.top_level_methods.group_by(&.name)
                    top[call.name]? || [] of MethodInfo
                  else
                    @query.methods_named(owner, call.name, class_method: side)
                  end
        methods.select { |method| !method.macro && method.accepts?(call) }
      end
    end
  end
end

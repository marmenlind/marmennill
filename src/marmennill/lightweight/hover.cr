require "lsp/server"
require "../source_mask"
require "./query"
require "./resolver"
require "./call_result"
require "./hover_format"

module Marmennill::Lightweight
  class Hover
    def self.hover(source : String, line_number : Int32, column_number : Int32, query : Query, *, filename : String? = nil) : LSP::Hover?
      hover_and_reason(source, line_number, column_number, query, filename: filename)[0]
    end

    def self.diagnose(source : String, line_number : Int32, column_number : Int32, query : Query, *, filename : String? = nil) : String
      hover_and_reason(source, line_number, column_number, query, filename: filename)[1]
    end

    def self.hover_and_reason(source : String, line_number : Int32, column_number : Int32, query : Query, *, filename : String? = nil, read_source : Proc(String, String?)? = nil) : {LSP::Hover?, String}
      new(source, line_number, column_number, query, filename, read_source).hover_or_reason
    end

    def initialize(@source : String, @line_number : Int32, @column_number : Int32, @query : Query, @filename : String? = nil, @read_source : Proc(String, String?)? = nil)
    end

    def hover_or_reason : {LSP::Hover?, String}
      line = @source.lines(chomp: false)[@line_number]?
      return {nil, "no line at cursor"} unless line

      span = Resolver.token_span(line, @column_number)
      mask = SourceMask.new(@source)
      if op_result = Resolver.binary_operator_at_cursor(@source, line, @line_number, @column_number, @query, mask, allow_preceding: span.nil?, filename: @filename, read_source: @read_source)
        return binary_operator_hover(op_result[0], op_result[1])
      end

      return {nil, "no token at cursor"} unless span

      start_index, end_index = span
      if mask.comment_or_string?(@line_number, start_index)
        return {nil, "token inside comment or string"}
      end

      token = line[start_index, end_index - start_index]?
      return {nil, "empty token at cursor"} unless token && !token.empty?

      if line[0...start_index].matches?(/\b(?:def|(?:class_)?(?:getter|property|setter)[!?]?)\s/)
        if hover = declaration_hover(token, start_index)
          return {hover, "resolved declaration"}
        end
      end

      if start_index > 0 && line[start_index - 1] == '.' && !(start_index > 1 && line[start_index - 2] == '.')
        # The receiver may span lines: walk back over the whole source
        # when the single-line receiver suggests a block closer or a
        # continuation (see Resolver.receiver_from_line_prefix).
        # A token preceded by `..`/`...` is a range bound (`a..b`,
        # `c...d`), not a method call: fall through to the local/type
        # hovers instead of building a bogus receiver.
        line_prefix = line[0, start_index - 1]
        receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line_prefix)

        hover = hover_for_method(receiver, token, start_index - 1)
        return {hover, hover ? "resolved" : "no lightweight method hover for receiver '#{receiver}' and method '#{token}'"}
      end

      if token == "self"
        hover = hover_for_self(start_index)
        return {hover, hover ? "resolved" : "could not infer self type"}
      end

      if token == "super"
        method = Resolver.super_at(@source, @line_number, start_index, @query, filename: @filename)
        hover = method.try { |target| build_hover(Lightweight.format_hover_entries([format_method(target)]), target.doc, dedup: false) }
        return {hover, hover ? "resolved super" : "no matching ancestor method"}
      end

      type_token = token.rchop('?')
      if Resolver.type_name?(type_token.lchop("::"))
        hover = hover_for_type(type_token, start_index, end_index, line)
        return {hover, hover ? "resolved" : "unknown lightweight type '#{type_token}'"}
      end

      if Resolver.instance_var_name?(token) || Resolver.class_var_name?(token)
        hover = hover_for_variable(token, start_index) { |inference| inference.field_types_at_cursor(token) }
        return {hover, hover ? "resolved" : "could not infer field '#{token}'"}
      end

      if Resolver.local_name?(token)
        hover = hover_for_variable(token, start_index) do |inference|
          types = inference.local_at_cursor(token)
          return {nil, "unresolved parameter '#{token}'"} if types && types.empty?
          types || [] of String
        end
        hover ||= hover_for_method("self", token, start_index - 1) || hover_for_top_level_method(token)
        return {hover, hover ? "resolved" : "could not infer local or top-level method '#{token}'"}
      end

      {nil, "unsupported hover token '#{token}'"}
    end

    # A header identifies one specific overload, including an accessor
    # declared by a macro. Its arguments can otherwise look like locals.
    private def declaration_hover(token, column)
      inference = Inference.for(@source, @line_number + 1, column + 1, @query, filename: @filename)
      return unless inference
      owner = inference.current_type_name
      definition = inference.current_def
      if receiver = definition.try(&.receiver).as?(Crystal::Path)
        owner = @query.resolve_type_name(receiver.to_s, namespace: owner)
      end
      methods = if owner
                  [false, true].flat_map do |side|
                    [token, "#{token}?", "#{token}="].flat_map { |name| @query.methods_named(owner, name, class_method: side) }
                  end
                else
                  @query.top_level_methods.select(&.name.==(token))
                end
      method = methods.find do |candidate|
        loc = candidate.name_location
        !candidate.instantiated && loc && loc.line_number == @line_number + 1 && loc.column_number == column + 1 &&
          (!@filename || loc.original_filename == @filename)
      end
      return unless method
      lines = if method.origin.accessor? && method.return_type
                ["#{token} : #{format_return_type(method.return_type.not_nil!)}"]
              else
                Lightweight.format_hover_entries([format_method(method)])
              end
      build_hover(lines, method.doc, dedup: false)
    end

    # Compiler-intrinsic predicates lexed as token keywords (`nil?`,
    # `is_a?`, `as?`, `responds_to?`): they exist on every type but are
    # never real defs in the compiled program, so the index cannot contain
    # them. Hover with their known signatures instead of a miss.
    SPECIAL_METHOD_HOVERS = {
      "nil?"         => "nil? : Bool",
      "is_a?"        => "is_a?(type : T.class) : Bool",
      "responds_to?" => "responds_to?(name : String) : Bool",
      "as"           => "as(type : T.class) : T",
      "as?"          => "as?(type : T.class) : T | Nil",
    }

    private def build_method_hover(matches : Array({String, Array({MethodInfo, String?})}), call_result : String? = nil) : LSP::Hover?
      entries = [] of {String?, String}
      entries << {nil, call_result} if call_result
      docs = {} of String => String
      matches.each do |receiver_type, methods|
        methods.each do |method, inferred_return|
          owner, signature = format_method(method, receiver_type: receiver_type, inferred_return: inferred_return)
          entries << {owner, signature}
          if doc = method.doc
            doc_label = if owner
                          separator = method.class_method ? "." : "#"
                          body = signature.lchop("def ").lchop("self.").lchop("macro ")
                          "#{method.macro ? "macro " : ""}#{owner}#{separator}#{body}"
                        else
                          signature
                        end
            docs[doc_label] = doc
          end
        end
      end
      build_hover(Lightweight.format_hover_entries(entries), overload_docs(docs), dedup: false) unless entries.empty?
    end

    private def overload_docs(docs)
      return docs.values.first? if docs.values.uniq.size < 2
      docs.join("\n\n") { |label, doc| "`#{label}`\n\n#{doc}" }
    end

    private def binary_operator_hover(op_call : Resolver::OperatorCall, matches : Array({String, Array(MethodInfo)})) : {LSP::Hover?, String}
      inference = op_call.inference
      call = op_call.index_call || Crystal::Call.new(op_call.receiver, op_call.name, [op_call.argument]).at(op_call.location)
      entries = matches.map do |receiver_type, methods|
        mapped = methods.map do |method|
          inferred_return = if inference
                              types = inference.call_site_return_types(method, call, receiver_type, @read_source, single_method: methods.size == 1)
                              types.join(" | ") unless types.empty?
                            end
          {method, inferred_return}
        end
        {receiver_type, mapped}
      end
      hover = build_method_hover(entries)
      {hover, hover ? "resolved" : "no lightweight binary operator hover for '#{op_call.name}'"}
    end

    private def hover_for_method(receiver : String, method_name : String, analysis_column : Int32) : LSP::Hover?
      type_names, class_method, call, inference = Resolver.receiver_call(@source, @line_number, analysis_column, receiver, @query, filename: @filename, read_source: @read_source)
      if call && (!call.obj || class_method) && (macros = @query.callable_macros(type_names.first?, call))
        return build_hover(Lightweight.format_hover_entries(macros.map { |m| format_method(m) }), macros.first.doc, dedup: false)
      end
      effective_name = Resolver.call_name(method_name, call)
      block_call = call && call.name == effective_name && (call.block || call.block_arg)
      type_names = ["::"] if call && call.name == effective_name && !call.obj && (call.global? || type_names.empty?)
      arm_results = [] of Array(String)
      matches = type_names.map do |type_name|
        methods = if block_call && call && inference
                    @query.applicable_block_methods(type_name, call, class_method: class_method) { |arg| inference.infer_types(arg) }
                  else
                    found = if type_name == "::"
                              @query.top_level_methods.select { |method| method.name == effective_name }
                            elsif effective_name != method_name
                              @query.methods_named(type_name, effective_name, class_method: class_method)
                            else
                              @query.methods_named(type_name, method_name, class_method: class_method) +
                                @query.methods_named(type_name, "#{method_name}=", class_method: class_method)
                            end
                    found = Lightweight.declarations(found)
                    if call && inference && call.name == effective_name
                      if found.empty? && !class_method && call.obj
                        @query.result_implementations(type_name, call, class_method: false) { |arg| inference.infer_types(arg) }.map(&.[1])
                      else
                        inference.applicable_methods(found, type_name, call)
                      end
                    else
                      found
                    end
                  end
        methods = Lightweight.declarations(methods)
        single_target = !!(call && inference && call.name == effective_name && type_names.size > 1 && methods.size == 1 && methods.first.name == effective_name)
        entries = methods.map do |method|
          inferred_return = nil.as(String?)
          if call && inference && call.name == effective_name
            specialize = inference.specialize_call_return?(method, call, type_name)
            source_result = methods.size == 1 && method.return_type.nil?
            if specialize || single_target || source_result
              types = inference.call_site_return_types(method, call, type_name, @read_source, single_method: methods.size == 1, include_declared: single_target)
              arm_results << types if single_target
              inferred_return = types.join(" | ") if (specialize || source_result) && !types.empty?
            end
            owner = method.original_owner || method.owner
            if inference.type_parameter?(owner) || inference.specialized_type_parameter?(owner)
              method = method.copy_with(original_owner: "::#{owner}") if @query.find_type(owner).try { |type| @query.compiled_type?(type) }
            end
          end
          {method, inferred_return}
        end
        {type_name, entries}
      end
      if arm_results.size > 1 && arm_results.size == type_names.size && arm_results.none?(&.empty?)
        types = arm_results.flatten.map { |name| display_type(name) }.uniq
        call_result = "#{method_name} : #{types.join(" | ")}" if types.size > 1
      end
      build_method_hover(matches, call_result) || SPECIAL_METHOD_HOVERS[method_name]?.try { |signature| build_hover([signature], nil) }
    end

    class PathContext < Crystal::Visitor
      getter? found = false
      getter value_position : Bool? = nil
      getter namespace : String? = nil
      getter fallback_namespace : String? = nil
      getter free_vars : Array(String)? = nil

      def initialize(@line : Int32, @column : Int32)
        @in_type_args = 0
        @namespace_stack = [] of String
      end

      def visit(node : Crystal::ASTNode)
        return false if @found
        case node
        when Crystal::Path
          if (loc = node.location) && loc.line_number == @line
            end_col = node.end_location.try(&.column_number) || (loc.column_number + node.to_s.size - 1)
            if @column >= loc.column_number && @column <= end_col
              @found = true
              @value_position = (@in_type_args == 0)
              @namespace = @namespace_stack.last?
            end
          end
          false
        when Crystal::ClassDef, Crystal::ModuleDef
          return false if outside_line?(node)
          with_type_args { node.name.accept(self) }
          unless @found
            enter_namespace(TypeUtils.generic_type_name(node)) do
              with_type_args { node.superclass.try &.accept(self) } if node.is_a?(Crystal::ClassDef)
              node.body.accept(self)
            end
          end
          false
        when Crystal::LibDef
          return false if outside_line?(node)
          with_type_args { node.name.accept(self) }
          enter_namespace(node.name.to_s) { node.body.accept(self) } unless @found
          false
        when Crystal::CStructOrUnionDef
          return false if outside_line?(node)
          enter_namespace(node.name) { node.body.accept(self) }
          false
        when Crystal::EnumDef
          return false if outside_line?(node)
          with_type_args do
            node.name.accept(self)
            node.base_type.try &.accept(self)
          end
          enter_namespace(node.name.to_s) { node.members.each &.accept(self) } unless @found
          false
        when Crystal::AnnotationDef
          return false if outside_line?(node)
          with_type_args { node.name.accept(self) }
          false
        when Crystal::Alias
          with_type_args do
            node.name.accept(self)
            node.value.accept(self)
          end
          false
        when Crystal::Def
          return false if outside_line?(node)
          saved_free_vars = @free_vars
          @free_vars = node.free_vars
          with_type_args do
            node.receiver.try &.accept(self)
            node.return_type.try &.accept(self)
          end
          node.args.each &.accept(self)
          node.double_splat.try &.accept(self)
          node.block_arg.try &.accept(self)
          node.body.accept(self)
          @free_vars = saved_free_vars unless @found
          false
        when Crystal::Macro
          !outside_line?(node)
        when Crystal::Generic
          node.name.accept(self)
          with_type_args do
            node.type_vars.each &.accept(self)
            node.named_args.try &.each &.accept(self)
          end
          false
        when Crystal::ArrayLiteral
          node.name.try &.accept(self)
          node.elements.each &.accept(self)
          with_type_args { node.of.try &.accept(self) }
          false
        when Crystal::HashLiteral
          node.name.try &.accept(self)
          node.entries.each do |entry|
            entry.key.accept(self)
            entry.value.accept(self)
          end
          if of = node.of
            with_type_args do
              of.key.accept(self)
              of.value.accept(self)
            end
          end
          false
        when Crystal::Union, Crystal::ProcNotation, Crystal::Metaclass, Crystal::Include,
             Crystal::Extend, Crystal::TypeDef, Crystal::ExternalVar, Crystal::SizeOf,
             Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf
          with_type_args { node.accept_children(self) }
          false
        when Crystal::TypeDeclaration
          node.var.accept(self)
          with_type_args { node.declared_type.accept(self) }
          node.value.try &.accept(self)
          false
        when Crystal::UninitializedVar
          node.var.accept(self)
          with_type_args { node.declared_type.accept(self) }
          false
        when Crystal::Arg
          node.parsed_annotations.try &.each &.accept(self)
          node.default_value.try &.accept(self)
          with_type_args { node.restriction.try &.accept(self) }
          false
        when Crystal::IsA
          node.obj.accept(self)
          with_type_args { node.const.accept(self) }
          false
        when Crystal::Cast, Crystal::NilableCast
          node.obj.accept(self)
          with_type_args { node.to.accept(self) }
          false
        when Crystal::OffsetOf
          with_type_args { node.offsetof_type.accept(self) }
          node.offset.accept(self)
          false
        when Crystal::TypeOf
          saved = @in_type_args
          @in_type_args = 0
          node.expressions.each &.accept(self)
          @in_type_args = saved
          false
        when Crystal::FunDef
          with_type_args do
            node.args.each &.accept(self)
            node.return_type.try &.accept(self)
          end
          node.body.try &.accept(self)
          false
        when Crystal::Annotation
          with_type_args { node.path.accept(self) }
          node.args.each &.accept(self)
          node.named_args.try &.each &.accept(self)
          false
        when Crystal::ProcPointer
          node.obj.try &.accept(self)
          with_type_args { node.args.each &.accept(self) }
          false
        when Crystal::Case
          node.cond.try &.accept(self)
          if case_cond = node.cond
            tuple_case = case_cond.is_a?(Crystal::TupleLiteral)
            node.whens.each do |when_node|
              when_node.conds.each { |cond| visit_when_cond(cond, tuple_case) }
              when_node.body.accept(self)
            end
          else
            node.whens.each &.accept(self)
          end
          node.else.try &.accept(self)
          false
        when Crystal::Call
          if node.obj.nil? && node.name == "record" && ((first = node.args.first?).is_a?(Crystal::Path) || first.is_a?(Crystal::Generic))
            with_type_args { first.accept(self) }
            node.args[1..].each &.accept(self)
            node.named_args.try &.each &.accept(self)
            node.block_arg.try &.accept(self)
            node.block.try &.accept(self)
            false
          else
            true
          end
        else
          true
        end
      end

      private def enter_namespace(name : String, &)
        qualified = if name.starts_with?("::")
                      name.lchop("::")
                    elsif parent = @namespace_stack.last?
                      "#{TypeUtils.lexical_namespace(parent)}::#{name}"
                    else
                      name
                    end
        @fallback_namespace = qualified
        @namespace_stack.push(qualified)
        yield
        @namespace_stack.pop
      end

      private def outside_line?(node : Crystal::ASTNode) : Bool
        start = node.location
        finish = node.end_location
        !!((start && start.line_number > @line) || (finish && finish.line_number < @line))
      end

      private def with_type_args(&)
        @in_type_args += 1
        yield
        @in_type_args -= 1
      end

      private def visit_when_cond(cond : Crystal::ASTNode, tuple_case : Bool)
        case cond
        when Crystal::Path, Crystal::Generic
          with_type_args { cond.accept(self) }
        when Crystal::Call
          if cond.name == "class" && ((obj = cond.obj).is_a?(Crystal::Path) || obj.is_a?(Crystal::Generic))
            with_type_args { obj.accept(self) }
          else
            cond.accept(self)
          end
        when Crystal::TupleLiteral
          if tuple_case
            cond.elements.each { |el| visit_when_cond(el, false) }
          else
            cond.accept(self)
          end
        else
          cond.accept(self)
        end
      end
    end

    private def hover_for_type(type_name : String, start_index : Int32, end_index : Int32, line : String) : LSP::Hover?
      namespace, ast_value_position, free_vars = type_path_context(start_index + 1)
      resolved = @query.resolve_type_name(type_name, namespace: namespace, free_vars: free_vars)
      return unless resolved

      type = @query.find_type(resolved)
      return unless type

      value_position = if ast_value_position.nil?
                         tail = line[end_index..]?
                         !!(tail && tail.starts_with?('.') && !tail.starts_with?(".class"))
                       else
                         ast_value_position
                       end

      label, doc = render_type_hover(type, value_position, type_name, analysis_column: start_index)
      return unless label

      build_hover([label], doc)
    end

    private def type_path_context(column : Int32) : {String?, Bool?, Array(String)?}
      parser = Crystal::Parser.new(@source)
      parser.wants_doc = false
      ast = parser.parse
      finder = PathContext.new(@line_number + 1, column)
      ast.accept(finder)
      {finder.found? ? finder.namespace : finder.fallback_namespace, finder.value_position, finder.free_vars}
    rescue Crystal::SyntaxException
      {nil, nil, nil}
    end

    private def render_type_hover(
      type : TypeInfo,
      value_position : Bool,
      raw_name : String,
      visited : Set(String) = Set(String).new,
      analysis_column : Int32 = -1,
    ) : {String?, String?}
      case type.kind
      when TypeKind::Constant
        {constant_hover_type(type, raw_name, analysis_column), type.doc}
      when TypeKind::Alias
        if visited.add?(type.name)
          parents = @query.parent_types_for(type.name)
          if parents.size == 1 && (target_raw = parents.first) != type.name
            return render_alias_target(type, target_raw, value_position, visited, analysis_column)
          end
        end
        {value_position ? "#{type.name}.class" : type.name, type.doc}
      else
        {format_type_label(type.name, type.kind, value_position), type.doc}
      end
    end

    private def format_type_label(name : String, kind : TypeKind, value_position : Bool) : String
      return name unless value_position
      case kind
      when TypeKind::Module
        "#{name}:Module"
      when TypeKind::Class, TypeKind::Struct, TypeKind::Enum
        "#{name}.class"
      else
        name
      end
    end

    private def render_alias_target(
      alias_type : TypeInfo,
      target_raw : String,
      value_position : Bool,
      visited : Set(String),
      analysis_column : Int32 = -1,
    ) : {String?, String?}
      namespace = enclosing_namespace(alias_type.name)
      parts = TypeUtils.expand_type_names(target_raw)
      if parts.size > 1
        resolved_parts = parts.map { |part| resolve_non_constant_type(part, namespace) || part.lchop("::") }.uniq
        joined = resolved_parts.join(" | ")
        return {value_position ? "(#{joined}).class" : joined, alias_type.doc}
      end

      resolved_target = resolve_type_expression(target_raw, namespace)
      if resolved_target.includes?('(') || resolved_target.ends_with?('+')
        if target_info = @query.find_type_info(resolved_target)
          return {format_type_label(resolved_target, target_info.kind, value_position), alias_type.doc || target_info.doc}
        end
        return {resolved_target, alias_type.doc}
      end

      if target_info = @query.find_type(resolved_target)
        target_label, target_doc = render_type_hover(target_info, value_position, resolved_target, visited, analysis_column)
        return {target_label, alias_type.doc || target_doc}
      end

      {resolved_target, alias_type.doc}
    end

    private def resolve_type_expression(name : String, namespace : String?) : String
      normalized = name.strip
      if (open = normalized.index('(')) && normalized.ends_with?(')')
        base = normalized[0, open]
        resolved_base = (resolve_non_constant_type(base, namespace) || base.lchop("::")).partition('(').first
        return @query.resolve_type_name_deep(normalized, namespace) if resolved_base == "NamedTuple"
        resolved_args = TypeUtils.split_top_level(normalized[open + 1...-1], ',').map do |arg|
          resolve_type_expression(arg, namespace)
        end
        return "#{resolved_base}(#{resolved_args.join(", ")})"
      end
      resolve_non_constant_type(normalized, namespace) || normalized.lchop("::")
    end

    private def constant_hover_type(type : TypeInfo, raw_name : String, analysis_column : Int32 = -1) : String?
      parents = @query.parent_types_for(type.name)
      if raw_value_type = parents.first?
        return raw_value_type if @query.compiled_type?(type)
        return format_constant_value_type(raw_value_type, enclosing_namespace(type.name))
      end

      col = analysis_column >= 0 ? analysis_column : PositionUtils.utf16_to_char_index(@source.lines(chomp: false)[@line_number]? || "", @column_number)
      if inference = Inference.for(@source, @line_number + 1, col + 1, @query, filename: @filename, read_source: @read_source)
        types = inference.types_for(raw_name.lchop("::"))
        return types.uniq.join(" | ") unless types.empty?
      end

      nil
    end

    private def format_constant_value_type(raw_value_type : String, namespace : String?) : String
      return raw_value_type if raw_value_type.ends_with?(".class") || raw_value_type.ends_with?(":Module")
      parts = TypeUtils.expand_type_names(raw_value_type)
      if parts.size > 1
        return parts.map { |part| resolve_type_expression(part, namespace) }.uniq.join(" | ")
      end
      resolve_type_expression(raw_value_type, namespace)
    end

    private def resolve_non_constant_type(name : String, namespace : String?) : String?
      if resolved = @query.resolve_type_name(name, namespace: namespace)
        if @query.find_type_info(resolved).try(&.kind) != TypeKind::Constant
          return resolved
        end
      end
      if namespace && !name.starts_with?("::")
        if root = @query.resolve_type_name("::#{name}")
          if @query.find_type_info(root).try(&.kind) != TypeKind::Constant
            return root
          end
        end
      end
      nil
    end

    private def enclosing_namespace(full_name : String) : String?
      full_name.includes?("::") ? full_name.rpartition("::").first : nil
    end

    private def hover_for_self(analysis_column : Int32) : LSP::Hover?
      inference = Inference.for(@source, @line_number + 1, analysis_column + 1, @query, filename: @filename, read_source: @read_source)
      return unless inference

      type_names, class_method = inference.self_types
      return if type_names.empty?

      type_names = type_names.map { |name| @query.virtual_type_name(name, abstract_only: true) } unless class_method
      names = type_names.map { |name| display_type(name) }.uniq.join(" | ")
      label = class_method ? "self : #{names}.class" : "self : #{names}"
      doc = type_names.size == 1 ? @query.find_type(type_names.first).try(&.doc) : nil
      build_hover([label], doc)
    end

    private def hover_for_variable(name : String, column : Int32, & : Inference -> Array(String)) : LSP::Hover?
      return unless inference = Inference.for(@source, @line_number + 1, column + 1, @query, filename: @filename, read_source: @read_source)

      type_names = yield inference
      return if type_names.empty?

      names = type_names.map { |type| display_type(type) }.uniq
      build_hover(["#{name} : #{names.join(" | ")}"], nil)
    end

    private def hover_for_top_level_method(method_name : String) : LSP::Hover?
      methods = @query.top_level_methods.select { |method| method.name == method_name }
      return if methods.empty?

      build_method_hover([{"::", methods.map { |method| {method, nil.as(String?)} }}])
    end

    private def build_hover(signatures : Array(String), doc : String?, *, dedup = true) : LSP::Hover
      contents = [] of String
      lines = dedup ? signatures.uniq : signatures
      contents << code_markdown(lines.join("\n"), language: "crystal")

      if doc
        contents << "----------"
        contents << doc
      end

      LSP::Hover.new(
        contents: LSP::MarkupContent.new(
          kind: LSP::MarkupKind::MarkDown,
          value: contents.join("\n"),
        ),
      )
    end

    private def code_markdown(str : String, *, language = "") : String
      <<-MARKDOWN
      ```#{language}
      #{str}
      ```
      MARKDOWN
    end

    private def format_method(method : MethodInfo, *, receiver_type : String? = nil, inferred_return : String? = nil) : {String?, String}
      args = [] of String
      method.each_parameter do |arg, prefix|
        args << prefix + arg.label(arg.restriction.try { |type| display_type(type) })
      end

      owner = method.owner == "::" ? nil : display_type(method.original_owner || method.owner)
      return_type = if inferred_return
                      format_return_type(inferred_return)
                    elsif declared_return = method.return_type
                      namespace = method.original_owner || method.owner
                      qualified_return = TypeUtils.expand_type_names(declared_return).map do |part|
                        next receiver_type if receiver_type && part == "self"
                        resolved = @query.resolve_type_name_deep(part, namespace, method.free_vars, preserve_root: true)
                        next resolved if method.generated_new || @query.type_parameter?(resolved, namespace, method.free_vars)
                        @query.virtual_type_name(resolved, abstract_only: true)
                      end.join(" | ")
                      format_return_type(qualified_return)
                    end
      free_vars = method.free_vars.empty? ? nil : method.free_vars.join(", ")
      signature = Lightweight.format_hover_method(
        method.name, "(#{args.join(", ")})",
        class_method: method.class_method, is_macro: method.macro,
        return_type: return_type, free_vars: free_vars
      )
      {owner, signature}
    end

    private def format_return_type(return_type : String) : String
      TypeUtils.split_top_level(return_type, '|').flat_map do |part|
        part.includes?('|') ? TypeUtils.expand_type_names(part) : [part]
      end.map { |part| display_type(part.strip.lchop("::")) }.uniq.join(" | ")
    end

    private def display_type(name : String) : String
      return name unless name.includes?('+') && (open = name.byte_index('(')) && open > 0
      plain = name.rchop(".class").rchop('+')
      return name unless TypeUtils.simple_generic_suffix?(plain, open)
      base, _, contents = plain.partition('(')
      args = TypeUtils.split_top_level(contents.rchop(')'), ',')
      rendered = args.join(", ") do |arg|
        parts = TypeUtils.split_top_level(arg, '|')
        if parts.size == 1
          display_type(TypeUtils.lookup_name(arg))
        else
          parts.join(" | ") { |part| display_type(part) }
        end
      end
      "#{base}(#{rendered})#{name.lchop(plain)}"
    end
  end
end

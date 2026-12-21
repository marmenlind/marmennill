require "compiler/crystal/syntax"
require "./type_utils"
require "./query"
require "./exact_receiver_tracking"
require "./argument_seeding"
require "./method_bindings"

module Marmennill::Lightweight
  class Inference
    include ExactReceiverTracking
    include ArgumentSeeding

    getter local_types = {} of String => Array(String)
    @caller_witness_vars = Set(String).new
    getter instance_var_types = {} of String => Array(String)
    getter class_var_types = {} of String => Array(String)
    getter current_def : Crystal::Def?
    getter current_type_name : String?
    getter? class_method_context = false
    @method_body : Summary::MethodBody?
    @current_type_body : Crystal::ASTNode? = nil
    getter ast : Crystal::ASTNode? = nil
    @assignment_at_cursor : {String, Array(String)}? = nil
    @visiting_same_file_defs = Set(UInt64).new
    @read_source : Proc(String, String?)? = nil
    @implicit_obj_types : Array(String)? = nil

    def self.for(source : String, line : Int32, column : Int32, query : Query, *, filename : String? = nil, ast : Crystal::ASTNode? = nil, read_source : Proc(String, String?)? = nil, eager_args : Bool = false) : self?
      new(source, line, column, query, filename, read_source, eager_args: eager_args).run(ast)
    end

    def initialize(@source : String, @line : Int32, @column : Int32, @query : Query, @filename : String? = nil, @read_source : Proc(String, String?)? = nil, *, @eager_args : Bool = false)
    end

    def run(ast : Crystal::ASTNode? = nil, *, generic_records = false) : self?
      ast ||= begin
        parser = Crystal::Parser.new(@source)
        parser.wants_doc = false
        parser.parse
      end
      @ast = ast
      locate_context(ast, generic_records: generic_records)
      infer_locals(ast)
      self
    rescue Crystal::SyntaxException
      nil
    end

    def self_call_declarations(name : String, ast : Crystal::ASTNode, *, virtual : Bool) : Array(MethodInfo)
      @ast = ast
      locate_context(ast)
      site = Resolver.find_call(ast, @line, @column)
      call = site.call
      if call && (macros = @query.callable_macros(@current_type_name, call))
        return macros
      end
      inferred = false
      if call && !call.obj && !call.global? && site.in_block?
        infer_locals(ast)
        inferred = true
        if scope = @block_scope
          matches = @query.methods_named(scope.rchop(".class"), name, class_method: scope.ends_with?(".class")).select(&.accepts?(call))
          return matches unless matches.empty?
        end
      end
      return [] of MethodInfo unless receiver = @current_type_name
      argument_types = ->(arg : Crystal::ASTNode) do
        unless inferred
          infer_locals(ast)
          inferred = true
        end
        infer_types(arg)
      end
      if call && (implementations = contract_implementations(call, &argument_types))
        return implementations.map(&.[1])
      end
      @query.dispatch_methods(receiver, name, class_method: class_method_context?,
        virtual: virtual && !class_method_context?, enclosing_def_name: @current_def.try(&.name)) do |methods, owner|
        next methods unless call
        if methods.size > 1 && (id = @query.reference_id(methods.first)) && methods.all? { |method| @query.reference_id(method) == id }
          next [methods.first]
        end
        @query.applicable_methods(methods, owner, call, &argument_types)
      end
    rescue Crystal::SyntaxException
      [] of MethodInfo
    end

    private def infer_locals(ast)
      definition = @current_def
      return process_node(ast) unless definition || @current_type_name
      if definition
        if variants = @query.compiler_variants(definition, @filename, @source)
          if infer_variants(ast, definition, variants)
            @query.provenance.try { |read| read.source = :compiler_seeded_body }
            return
          end
        end
        @method_body = body = @query.method_body(definition, @filename, @current_type_name)
        seed_arg_types(definition, ast, body, respect_cursor: !@eager_args)
        @method_body = nil
      end
      seed_type_vars_from_summary
      seed_indexed_ivar_types if definition
      preserved_fields = indexed_instance_var_evidence
      process_initialize_defs(ast) unless class_method_context? || definition.try(&.name) == "initialize"
      # Include class-level statements before the cursor without entering defs.
      @current_type_body.try { |type_body| process_node(type_body, apply_cursor_bounds: true) }
      @instance_var_types.merge!(preserved_fields)
      if definition
        @method_body = body
        bind_body_fields(body)
        process_node(definition.body)
      end
    end

    def from_caller_witness?(name : String) : Bool
      @caller_witness_vars.includes?(name)
    end

    def types_for(name : String, *, at_cursor = false) : Array(String)
      types = if at_cursor && (assignment = @assignment_at_cursor) && assignment[0] == name
                assignment[1]
              else
                @local_types[name]? || [] of String
              end
      types = normalized_types(types)
      @variant_frames ? TypeUtils.join_results(types) : types
    end

    def parameter?(name : String) : Bool
      return false unless definition = @current_def
      definition.args.any? { |arg| arg.name == name } ||
        definition.block_arg.try(&.name) == name || definition.double_splat.try(&.name) == name
    end

    def local_at_cursor(name : String) : Array(String)?
      if parameter?(name)
        return if Resolver.call_at(self, @line, @column).try(&.name) == name
        return types_for(name, at_cursor: true)
      end
      types = types_for(name, at_cursor: true)
      types if !types.empty? || @local_types.has_key?(name) || @assignment_at_cursor.try(&.[0]) == name
    end

    def types_for_instance_var(name : String) : Array(String)
      # Recorded types may carry unions (`URI?`, `URI | ::Nil`): expand
      # them so receiver lookups see plain, known type names.
      normalized_types(@instance_var_types[name]? || [] of String)
    end

    def field_types_at_cursor(name : String) : Array(String)
      if (assignment = @assignment_at_cursor) && assignment[0] == name
        return normalized_types(assignment[1])
      end
      return types_for_class_var(name) if name.starts_with?("@@")
      return [] of String if class_method_context?
      types = instance_var_types_for(name, verified_only: true)
      if !@compiler_seed && !@variant_frames && !@method_body && @query.summary? && types.size == 1 && types.first.ends_with?('+') && (owner = @current_type_name)
        base = TypeUtils.lookup_name(types.first)
        if @query.find_type_info(base).try(&.abstract_type) &&
           (declared = @query.source_members.try(&.call).try(&.declared_field_types(owner, name))) &&
           declared.size == 1 && declared.first == base
          return declared
        end
      end
      types
    end

    def instance_var_types_for(name : String, *, verified_only : Bool = false) : Array(String)
      local_types = types_for_instance_var(name)
      unless local_types.empty?
        if !verified_only && (body = @method_body) && body.fields.empty? && !body.bindings.empty?
          return local_types.flat_map { |type| specialized_body_types(type) || [type] }.uniq
        end
        return local_types
      end

      return local_types if masked_field?(name)
      return local_types unless owner = @current_type_name
      inherited = @query.instance_var_types_for(owner, name, verified_only: verified_only)
      return normalized_types(inherited) if verified_only
      return inherited unless inherited.empty?
      field_reader_types(owner, name.lchop('@'), class_method: class_method_context?)
    end

    def class_var_types_for(name : String) : Array(String)
      local_types = types_for_class_var(name)
      return local_types if masked_field?(name)
      return local_types unless local_types.empty? && (owner = @current_type_name)
      field_reader_types(owner, name.lchop("@@"), class_method: true)
    end

    private def field_reader_types(owner : String, name : String, *, class_method : Bool) : Array(String)
      @query.methods_for(owner, class_method: class_method).each do |method|
        next unless method.name == name && (return_type = method.return_type)
        next unless class_method || method.owner == owner || @query.current_field_reader?(method)
        return resolve_type_names(return_type)
      end
      [] of String
    end

    def types_for_class_var(name : String) : Array(String)
      normalized_types(@class_var_types[name]? || [] of String)
    end

    def self_types : {Array(String), Bool}
      if frames = @variant_frames
        return {frames.flat_map(&.self_types[0]).uniq, class_method_context?}
      end
      if type_name = @yield_receiver || @result_self_type || @current_type_name
        if !@yield_receiver && !@result_self_type && type_name.includes?('(') && (types = specialized_body_types(type_name))
          return {types, class_method_context?}
        end
        {[type_name], class_method_context?}
      else
        {[] of String, false}
      end
    end

    def contract_implementations(call : Crystal::Call)
      contract_implementations(call) { |arg| infer_types(arg) }
    end

    private def contract_implementations(call : Crystal::Call, &infer : Crystal::ASTNode -> Array(String))
      return if class_method_context? || @yield_receiver || @result_self_type || call.global?
      return if call.obj && call.obj.as?(Crystal::Var).try(&.name) != "self"
      return unless (owner = @current_type_name) && owner.includes?('(') && (definition = @current_def)
      @query.contract_implementations(owner, definition.name, call, &infer)
    end

    def receiver_types(node : Crystal::ASTNode) : Array(String)
      types = normalized_types(infer_types(node)).reject! { |name| type_parameter?(name) }
      @query.receiver_arms(types.map!(&.lchop("::")).uniq)
    end

    def type_parameter?(name : String) : Bool
      @query.type_parameter?(name, @current_type_name, @current_def.try(&.free_vars))
    end

    def specialized_type_parameter?(name : String) : Bool
      @variant_frames.try { |frames| return frames.all? { |frame| frame.specialized_type_parameter?(name) } }
      return true if @method_body.try { |body| !body.bindings.empty? && body.bindings.all?(&.has_key?(name)) }
      return false unless owner = @current_type_name
      @query.generic_bindings_for(owner).fetch(name, name) != name
    end

    private def local_type_name(type)
      bare = type.lchop("::")
      type != bare && (type_parameter?(bare) || specialized_type_parameter?(bare)) ? type : bare
    end

    private def normalized_types(types : Array(String)) : Array(String)
      types.flat_map { |type| TypeUtils.expand_type_names(type) }.reject!(&.==("_")).map! { |type| local_type_name(type) }.uniq
    end

    def class_receiver?(node : Crystal::ASTNode?) : Bool
      return class_method_context? if !node || (node.is_a?(Crystal::Var) && node.name == "self")
      return true if metaclass_call?(node)
      return false unless name = type_expression_name(node)
      @query.find_type_info(name).try(&.kind) != TypeKind::Constant
    end

    private def metaclass_call?(node : Crystal::ASTNode) : Bool
      node.is_a?(Crystal::Call) && node.name == "class" &&
        node.args.empty? && node.named_args.nil? && node.block.nil? && node.block_arg.nil? && !node.obj.nil?
    end

    private def primitive_return_type(method : MethodInfo, receiver : String) : String?
      case method.name
      when "class"
        return if method.class_method
        return unless Lightweight.stdlib_source?(method.location.try(&.original_filename), "primitives.cr")
        "#{@query.virtual_type_name(receiver, abstract_only: true)}.class"
      when "malloc"
        return unless method.class_method && method.owner.starts_with?("Pointer(")
        return unless Lightweight.stdlib_source?(method.location.try(&.original_filename), "primitives.cr")
        receiver
      end
    end

    private def set_local_types(name : String, types : Array(String), exact : Set(String)? = nil)
      @local_types[name] = types
      if exact && !exact.empty?
        @exact_locals[name] = exact
      else
        @exact_locals.delete(name)
      end
    end

    private def record_assignment_types(target : Crystal::ASTNode, types : Array(String), exact : Set(String)? = nil)
      return if types.empty?

      case target
      when Crystal::Var
        set_local_types(target.name, types, exact)
      when Crystal::Path
        set_local_types(target.to_s, types, exact)
      when Crystal::InstanceVar
        @instance_var_types[target.name] = preserve_virtual_field_types(types, @instance_var_types[target.name]?)
      when Crystal::ClassVar
        @class_var_types[target.name] = preserve_virtual_field_types(types, @class_var_types[target.name]?)
      end
    end

    private def preserve_virtual_field_types(types : Array(String), previous : Array(String)?) : Array(String)
      return types unless previous && previous.any?(&.ends_with?('+'))
      types.map do |type|
        previous.find do |candidate|
          candidate.ends_with?('+') && (TypeUtils.lookup_name(candidate) == TypeUtils.lookup_name(type) || @query.subtype_of?(type, candidate))
        end || type
      end.uniq
    end

    private def process_node(node : Crystal::ASTNode, *, apply_cursor_bounds = true)
      return if pending_calls_resolved?

      case node
      when Crystal::Expressions
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.expressions.each do |expression|
          break if apply_cursor_bounds && !starts_before_or_at_cursor?(expression)
          process_node(expression, apply_cursor_bounds: apply_cursor_bounds)
        end
      when Crystal::Assign, Crystal::OpAssign
        target, value = node.target, node.value
        if apply_cursor_bounds
          if target.is_a?(Crystal::Var | Crystal::InstanceVar | Crystal::ClassVar) && (location = target.location) &&
             location.line_number == @line && location.column_number == @column
            types = with_saved_state { node.is_a?(Crystal::OpAssign) ? infer_types(node) : argument_value_types(value) }
            if target.is_a?(Crystal::Var) || node.is_a?(Crystal::OpAssign)
              @assignment_at_cursor = {target.name, types}
            elsif !types.empty?
              record_assignment_types(target, types)
            end
            return
          end
          if contains_cursor?(value)
            process_node(value, apply_cursor_bounds: true)
            return
          end
          return unless before_cursor?(node)
        end

        if @call_replay
          process_node(target, apply_cursor_bounds: false) if node.is_a?(Crystal::OpAssign)
          process_node(value, apply_cursor_bounds: false)
          return if pending_calls_resolved?
        elsif node.is_a?(Crystal::OpAssign) || value.is_a?(Crystal::Assign)
          process_node(value, apply_cursor_bounds: apply_cursor_bounds)
        elsif value.is_a?(Crystal::Call)
          # An assigned call normally only contributes its return value.
          bind_out_arguments(value)
        end
        exact = target.is_a?(Crystal::Var | Crystal::Path) ? exact_types(value) : nil
        if node.is_a?(Crystal::OpAssign) && node.op.in?("||", "&&")
          assigned = infer_types(node)
          exact = nil
        else
          assigned = argument_value_types(value)
        end
        if @call_replay && (unseeded = @unseeded_caller_args) && target.is_a?(Crystal::Var)
          if assigned.empty?
            unseeded << target.name if uses_unseeded_var?(value, unseeded)
          else
            unseeded.delete(target.name)
          end
        end
        record_assignment_types(target, assigned, exact)
      when Crystal::And, Crystal::Or
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        if apply_cursor_bounds && contains_cursor?(node.left)
          process_node(node.left, apply_cursor_bounds: true)
          return
        elsif apply_cursor_bounds && contains_cursor?(node.right)
          process_node(node.left, apply_cursor_bounds: false)
          apply_condition_refinement(node.left, truthy: node.is_a?(Crystal::And))
          process_node(node.right, apply_cursor_bounds: true)
          return
        end

        process_node(node.left, apply_cursor_bounds: apply_cursor_bounds)
        process_node(node.right, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::TypeDeclaration
        # `@pending : Array({String, Int32}) = ...` — an ivar/cvar declared
        # with a restriction (and often an initializer). Type it from the
        # initializer when present, falling back to the restriction. A
        # nil-only initializer (`@cache : Hash(...)? = nil`) still carries
        # the restriction's real type.
        if value = node.value
          if @call_replay
            process_node(value, apply_cursor_bounds: false)
            return if pending_calls_resolved?
          elsif apply_cursor_bounds && contains_cursor?(value)
            process_node(value, apply_cursor_bounds: apply_cursor_bounds)
          end
        end
        types = node.value.try { |value| argument_value_types(value) } || [] of String
        exact = node.var.is_a?(Crystal::Var) ? (node.value.try { |value| exact_types(value) } || Set(String).new) : Set(String).new
        if node.declared_type
          restriction_types = body_type_names(node.declared_type.to_s)
          if types.empty? || (types.all?(&.==("Nil")) && restriction_types.any?)
            types = restriction_types
            exact = Set(String).new
          end
        end
        record_assignment_types(node.var, types, exact)
      when Crystal::MultiAssign
        if apply_cursor_bounds
          node.targets.each do |target|
            next unless target.is_a?(Crystal::Var) && (location = target.location) &&
                        location.line_number == @line && location.column_number == @column
            with_saved_state do
              assign_multi_types(node)
              @assignment_at_cursor = {target.name, types_for(target.name)}
            end
            return
          end
        end
        if apply_cursor_bounds && node.values.any? { |value| contains_cursor?(value) }
          node.values.each do |value|
            process_node(value, apply_cursor_bounds: true) if contains_cursor?(value)
          end
          return
        end

        return unless !apply_cursor_bounds || before_cursor?(node)

        if @call_replay
          node.values.each { |value| process_node(value, apply_cursor_bounds: false) }
          return if pending_calls_resolved?
        end

        assign_multi_types(node)
      when Crystal::TupleLiteral, Crystal::NamedTupleLiteral
        # A tuple literal as a statement (`{ query.top_level_methods.select
        # {...}.flat_map {...}, false }`): descend into the elements so a
        # cursor inside a chain nested in the tuple still seeds block args.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        elements = node.is_a?(Crystal::TupleLiteral) ? node.elements : node.entries.map(&.value)
        elements.each do |element|
          break if apply_cursor_bounds && !starts_before_or_at_cursor?(element)
          process_node(element, apply_cursor_bounds: apply_cursor_bounds)
        end
      when Crystal::Call
        if @call_replay
          process_pending_call(node)
          return
        end
        # Descend when the cursor sits anywhere inside the call: its
        # block (whose `&.`-chained form may lack an end location), its
        # `&->` proc pointer, its object (`x.join { ... }` wraps the
        # block-carrying receiver), or one of its arguments.
        return unless !apply_cursor_bounds || before_cursor?(node) ||
                      node.block.try { |block| block_contains_cursor?(block) } ||
                      node.block_arg.try { |block_arg| contains_cursor?(block_arg) } ||
                      node.obj.try { |object| contains_cursor?(object) } ||
                      (node.args + (node.named_args || [] of Crystal::NamedArgument)).any? { |arg| contains_cursor?(arg) }

        process_call(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::NamedArgument
        # `foo(name: expr)` — the walk descends into the value like a
        # positional argument.
        return unless !apply_cursor_bounds || contains_cursor?(node.value)

        process_node(node.value, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Return
        # `return unless (x = expr)` still assigns x before returning:
        # process the returned expression like any other statement.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.exp.try { |exp| process_node(exp, apply_cursor_bounds: apply_cursor_bounds) }
      when Crystal::If, Crystal::Unless
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_conditional(node.cond, node.then, node.else, then_truthy: node.is_a?(Crystal::If), apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Case
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_case(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::ProcLiteral
        # `walker = ->(current : Crystal::ASTNode, ...) do ... end`:
        # seed the parameter restrictions and walk the body like a def.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        proc_def = node.def
        seed_proc_parameters(proc_def)
        process_node(proc_def.body, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::UninitializedVar
        if var = node.var.as?(Crystal::Var)
          if apply_cursor_bounds && contains_cursor?(var)
            @assignment_at_cursor = {var.name, body_type_names(node.declared_type.to_s)}
          elsif !apply_cursor_bounds || before_cursor?(node)
            set_local_types(var.name, body_type_names(node.declared_type.to_s))
          end
        end
      when Crystal::While, Crystal::Until
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_loop(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Select
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_select(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::ExceptionHandler
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_exception_handler(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::MacroIf
        # `{% if %}` / `{% else %}` branches are raw macro text: reparse
        # and walk both so locals assigned behind a compile-time flag
        # (`{% if flag?(:preview_mt) %}` scheduler/fiber code) type the
        # same as plain statements.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_macro_if(node, apply_cursor_bounds: apply_cursor_bounds)
      else
        visit_pending_children(node) if @call_replay
      end
    end

    def infer_types(node : Crystal::ASTNode) : Array(String)
      if frames = @variant_frames
        return TypeUtils.join_results(frames.flat_map(&.infer_types(node)))
      end
      case node
      when Crystal::Expressions
        # Parenthesized expressions: the value is the last expression.
        node.expressions.last?.try { |last| infer_expression_result_types(last) } || [] of String
      when Crystal::ExceptionHandler
        # `x = begin ... rescue ... end` types from the body's value.
        infer_expression_result_types(node.body)
      when Crystal::UninitializedVar
        # `x = uninitialized Proc(A, B, R)` declares the variable's
        # type: use the declared type name so proc-typed locals
        # (`walker.call`) resolve.
        body_type_names(node.declared_type.to_s)
      when Crystal::ProcLiteral
        # `x = ->(a : T, b : U) do ... end` — the literal's signature
        # names the proc type, so proc-typed locals resolve. The params
        # and body are proc-local: derive the body's value on a saved
        # state so nothing leaks into the enclosing scope.
        with_saved_state do
          inputs = seed_proc_parameters(node.def)
          output = infer_expression_result_types(node.def.body).first? || "Nil"
          ["Proc(#{inputs.join(", ")}, #{output})"]
        end
      when Crystal::ProcPointer
        # `x.try &->URI.parse(String)` — the `&->` form passes a proc
        # pointer (not a block): its value is the pointed-to method's
        # return type (`URI.parse` returns `URI`).
        if (object = node.obj) && (type_name = type_expression_name(object))
          if resolved = @query.resolve_type_name(type_name, namespace: @current_type_name)
            @query.methods_named(resolved, node.name, class_method: true).each do |method|
              if (return_type = method.return_type)
                return @query.expand_return(return_type, resolved, method.owner)
              end
            end
          end
        end
        [] of String
      when Crystal::Var
        if node.name == "self"
          self_types[0]
        else
          local_types = types_for(node.name)
          if local_types.empty? && !@local_types.has_key?(node.name) && !parameter?(node.name) && (type_name = @current_type_name)
            # A bare name may be a getter/method on the enclosing type
            # (`handlers.each` where `handlers` is a `getter`).
            @query.methods_for(type_name, class_method: class_method_context?).each do |method|
              if method.name == node.name && (return_type = method.return_type)
                local_types = resolve_type_names(TypeUtils.expand_type_names(return_type))
                break
              end
            end
          end
          local_types
        end
      when Crystal::InstanceVar
        instance_var_types_for(node.name)
      when Crystal::ClassVar
        class_var_types_for(node.name)
      when Crystal::Self
        self_types[0]
      when Crystal::Assign
        infer_types(node.value)
      when Crystal::Yield
        yield_result_types
      when Crystal::Path, Crystal::Generic
        if specialized = specialized_body_types(node.to_s)
          return specialized
        end
        if type_name = @query.resolve_type_name(node.to_s, namespace: @current_type_name, free_vars: @current_def.try(&.free_vars))
          if (type = @query.find_type_info(type_name)) && type.kind == TypeKind::Constant
            if values = @query.constant_types(type_name)
              values.flat_map do |name|
                roots = root_bindings(name, constant_namespace: type_name.rpartition("::").first)
                TypeUtils.expand_type_names(roots ? TypeUtils.substitute_generic_params(name, roots) : name)
              end
            else
              types_for(node.to_s)
            end
          else
            [type_name]
          end
        else
          [] of String
        end
      when Crystal::NilLiteral, Crystal::Nop
        ["Nil"]
      when Crystal::BoolLiteral
        ["Bool"]
      when Crystal::CharLiteral
        ["Char"]
      when Crystal::StringLiteral, Crystal::StringInterpolation
        ["String"]
      when Crystal::SymbolLiteral
        ["Symbol"]
      when Crystal::RegexLiteral
        ["Regex"]
      when Crystal::NumberLiteral
        [Lightweight.number_kind_name(node.kind)]
      when Crystal::ArrayLiteral, Crystal::HashLiteral
        if name = node.name
          infer_named_collection_types(name)
        elsif node.is_a?(Crystal::ArrayLiteral)
          infer_array_literal_types(node)
        else
          infer_hash_literal_types(node)
        end
      when Crystal::Not, Crystal::IsA, Crystal::RespondsTo
        ["Bool"]
      when Crystal::SizeOf, Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf, Crystal::OffsetOf
        ["Int32"]
      when Crystal::ImplicitObj
        @implicit_obj_types || [] of String
      when Crystal::RangeLiteral
        bounds = [node.from, node.to].map do |bound|
          next "Nil" if bound.is_a?(Crystal::Nop)
          types = normalized_types(argument_value_types(bound))
          return ["Range"] if types.empty?
          join_union_types(types)
        end
        ["Range(#{bounds.join(", ")})"]
      when Crystal::OpAssign
        case node.op
        when "||" then infer_or_types(Crystal::Or.new(node.target, node.value))
        when "&&" then infer_and_types(Crystal::And.new(node.target, node.value))
        else           infer_call_types(Crystal::Call.new(node.target, node.op, node.value))
        end
      when Crystal::NamedTupleLiteral
        infer_named_tuple_literal_types(node)
      when Crystal::Call
        infer_call_types(node)
      when Crystal::Cast, Crystal::NilableCast
        # `x.as(T)` / `x.as?(T)` are compiler specials that parse as
        # dedicated nodes: the target type names the result.
        target_name = node.to.to_s
        if specialized = specialized_body_types(target_name)
          return node.is_a?(Crystal::NilableCast) ? specialized | ["Nil"] : specialized
        end
        base = TypeUtils.split_top_level(target_name, '|').reject(&.==("Nil")).reject(&.==("::Nil")).first?
        if base
          resolved = @query.resolve_type_name(base, namespace: @current_type_name) || @query.find_type(base).try(&.name)
          if resolved
            nilable = node.is_a?(Crystal::NilableCast) || target_name.includes?("::Nil")
            return nilable ? ["#{resolved} | Nil"] : [resolved]
          end
        end
        [] of String
      when Crystal::If, Crystal::Unless
        if @compiler_seed && !(known = result_predicate(node.cond.single_expression)).nil?
          return infer_expression_result_types(known == node.is_a?(Crystal::If) ? node.then : node.else)
        end
        branch_result_types([infer_expression_result_types(node.then), infer_expression_result_types(node.else)])
      when Crystal::Case
        if @compiler_seed && (result = checked_expression_types(node))
          return result
        end
        branches = node.whens.map { |arm| infer_expression_result_types(arm.body) }
        if other = node.else
          branches << infer_expression_result_types(other)
        end
        branch_result_types(branches)
      when Crystal::Or
        infer_or_types(node)
      when Crystal::And
        infer_and_types(node)
      when Crystal::TupleLiteral
        tuple_literal_types(node.elements) { |element| argument_value_types(element) }
      else
        [] of String
      end
    end

    private def proc_parameter_type(node : Crystal::ASTNode) : String
      case node
      when Crystal::Path
        return node.to_s if node.global?
      when Crystal::Union
        return node.types.join(" | ") { |type| proc_parameter_type(type) }
      when Crystal::Generic
        base = proc_parameter_type(node.name).partition('(').first
        args = node.type_vars.map { |type| proc_parameter_type(type) }
        node.named_args.try &.each { |arg| args << "#{arg.name}: #{proc_parameter_type(arg.value)}" }
        return "#{base}(#{args.join(", ")})"
      when Crystal::ProcNotation
        args = node.inputs.try(&.map { |type| proc_parameter_type(type) }) || [] of String
        args << (node.output.try { |type| proc_parameter_type(type) } || "Nil")
        return "Proc(#{args.join(", ")})"
      end
      body_type_names(node.to_s).join(" | ")
    end

    private def seed_proc_parameters(definition : Crystal::Def) : Array(String)
      definition.args.compact_map do |arg|
        next unless restriction = arg.restriction
        type = proc_parameter_type(restriction)
        set_local_types(arg.name, TypeUtils.expand_type_names(type))
        type
      end
    end

    private def branch_result_types(branches)
      types = branches.flatten.uniq
      return [] of String if branches.any?(&.empty?) && types.any? { |type| TypeUtils.tuple_element_types(type) }
      types
    end

    private def tuple_literal_types(elements, &)
      parts = [] of String
      elements.each do |element|
        splat = element.as?(Crystal::Splat)
        types = normalized_types(yield (splat ? splat.exp : element))
        return types if types == ["NoReturn"]
        if splat
          slots = TypeUtils.tuple_element_types(types) || return ["Tuple"]
          slots.each { |slot| parts << (slot.empty? ? "_" : join_union_types(slot)) }
        else
          parts << (types.empty? ? "_" : types.join(" | "))
        end
      end
      ["Tuple(#{parts.join(", ")})"]
    end

    private def assign_multi_types(node : Crystal::MultiAssign)
      value_types = if node.values.size == 1
                      TypeUtils.tuple_element_types(normalized_types(argument_value_types(node.values.first))) || [] of Array(String)
                    else
                      node.values.map { |value| argument_value_types(value) }
                    end
      value_exact = if node.values.size == 1
                      if (tuple = node.values.first.as?(Crystal::TupleLiteral)) && !tuple.elements.any?(Crystal::Splat)
                        tuple.elements.map { |element| exact_types(element) }
                      else
                        [] of Set(String)
                      end
                    else
                      node.values.map { |value| exact_types(value) }
                    end

      value_types.clear if node.targets.any?(Crystal::Splat) || value_types.size < node.targets.size
      node.targets.each_with_index do |target, index|
        types = value_types[index]? || [] of String

        case target
        when Crystal::Var
          resolved_types = types.flat_map { |type| body_type_names(type) }.uniq
          resolved_exact = value_exact[index]?.try { |exact| exact.flat_map { |type| body_type_names(type) }.to_set }
          set_local_types(target.name, resolved_types, resolved_types.empty? ? nil : resolved_exact)
        when Crystal::InstanceVar
          @instance_var_types[target.name] = types
        when Crystal::ClassVar
          @class_var_types[target.name] = types
        end
      end
    end

    private def bind_out_arguments(call : Crystal::Call)
      return unless call.args.any?(Crystal::Out) || call.named_args.try(&.any? { |arg| arg.value.is_a?(Crystal::Out) })

      receivers, class_method = if object = call.obj
                                  TypeUtils.dispatch_receiver(receiver_types(object), class_receiver?(object))
                                else
                                  self_types
                                end
      candidates = receivers.flat_map { |owner| @query.methods_named(owner, call.name, class_method: class_method) }
      if !call.obj && (call.global? || candidates.empty?)
        candidates = @query.top_level_methods.select(&.name.==(call.name))
      end
      return if candidates.empty?
      methods = @query.applicable_methods(candidates, candidates.first.owner, call, require_signature: true) { |arg| argument_value_types(arg) }
      return if methods.empty?
      call.args.each_with_index do |arg, i|
        bind_out_argument(arg.exp, call, methods, i, nil) if arg.is_a?(Crystal::Out)
      end
      call.named_args.try &.each do |arg|
        if value = arg.value.as?(Crystal::Out)
          bind_out_argument(value.exp, call, methods, 0, arg.name)
        end
      end
    end

    private def bind_out_argument(target, call, methods, index, name)
      types = methods.map do |method|
        restriction = method.argument_for(index, name).try(&.restriction) || return
        element = restriction.ends_with?('*') ? restriction.rchop('*') : TypeUtils.generic_type_arguments(restriction, "Pointer", 1).try(&.first)
        return unless element
        if method.free_vars.includes?(element)
          next infer_free_var_bindings(method, call, method.free_vars)[element]? || return
        end
        @query.resolve_type_name_deep(element, method.original_owner || method.owner, method.free_vars)
      end
      record_assignment_types(target, types.uniq)
    end

    private def process_call(node : Crystal::Call, *, apply_cursor_bounds : Bool)
      bind_out_arguments(node)
      if apply_cursor_bounds
        if (object = node.obj) && contains_cursor?(object)
          process_node(object, apply_cursor_bounds: true)
          return
        end

        (node.args + (node.named_args || [] of Crystal::NamedArgument)).each do |arg|
          if contains_cursor?(arg)
            process_node(arg, apply_cursor_bounds: true)
            return
          end
        end

        if (block_arg = node.block_arg) && !block_arg.is_a?(Crystal::ProcLiteral) && contains_cursor?(block_arg)
          process_node(block_arg, apply_cursor_bounds: true)
          return
        end
      end

      with_call_block(node) do |block, body|
        in_block = block.is_a?(Crystal::Block) ? block_contains_cursor?(block) : contains_cursor?(block)
        return unless !apply_cursor_bounds || in_block || before_cursor?(node)
        if block.is_a?(Crystal::Block) && !(apply_cursor_bounds && in_block)
          effects = BlockEffects.new(@local_types, @call_replay.try(&.calls))
          block.accept(effects)
          return if effects.safe? && effects.writes.empty?
        end

        saved_local_types = @local_types.dup
        saved_exact_locals = @exact_locals.dup
        scopes = [] of String if apply_cursor_bounds && in_block
        seeded_arg_names = without_pending_calls { seed_block_arg_types(node, block, scopes: scopes) }
        if scopes && scopes.uniq!.size == 1 && !scopes.first.empty?
          @block_scope = scopes.first
        end
        process_node(body, apply_cursor_bounds: apply_cursor_bounds)
        unless apply_cursor_bounds && in_block
          seeded_arg_names.each do |name|
            @local_types.delete(name)
            @exact_locals.delete(name)
          end
          @local_types.select! { |name, _| saved_local_types.has_key?(name) }
          @exact_locals.select! { |name, _| saved_local_types.has_key?(name) }
          @exact_locals = merge_branch_exact_types(saved_local_types, saved_local_types, @local_types, saved_exact_locals, saved_exact_locals, @exact_locals)
          @local_types = saved_local_types.merge(@local_types) { |_, old_value, new_value| old_value | new_value }
        end
      end
    end

    private def infer_or_types(node : Crystal::Or) : Array(String)
      left_types = argument_value_types(node.left)
      right_types = argument_value_types(node.right)

      TypeUtils.join_results(left_types.reject(&.==("Nil")) + right_types)
    end

    private def infer_and_types(node : Crystal::And) : Array(String)
      left_types = infer_types(node.left)
      right_types = infer_types(node.right)
      nil_types = left_types.select(&.==("Nil"))

      (nil_types + right_types).uniq
    end

    def applicable_methods(methods : Array(MethodInfo), receiver : String, call : Crystal::Call)
      matches = @query.applicable_methods(methods, receiver, call) { |arg| infer_types(arg) }
      if matches.size == 1 && call.args.size == 1 && (arg = call.args.first.single_expression.as?(Crystal::Var)) &&
         (domain = @local_types[arg.name]?) && domain.size > 1 && (restriction = matches.first.argument_for(0, nil).try(&.restriction))
        return [] of MethodInfo unless @query.accepts_argument_types?(matches.first, receiver, restriction, domain)
      end
      matches
    end

    def specialize_call_return?(method : MethodInfo, call : Crystal::Call, receiver : String) : Bool
      has_block = !!(call.block || call.block_arg)
      return true if has_block && (!method.block_result.unknown? || enumerable_block_method?(method))
      return true if primitive_return_type(method, receiver)
      return true if method.generated_new && receiver.ends_with?('+')
      return true if method.returns_argument?
      !unbound_call_type_vars(method, call, receiver).empty?
    end

    def method_return_types(method : MethodInfo, call : Crystal::Call, receiver : String, *, single_method = true, returns : Array(String)? = nil) : Array(String)
      if @compiler_seed && single_method && !returns
        if result = @query.compiler_return(method, call, receiver) { |arg| normalized_types(argument_value_types(arg)) }
          return result
        end
      end
      if primitive = primitive_return_type(method, receiver)
        return [primitive]
      end
      if call.block || call.block_arg
        unless method.block_result.unknown?
          return method.block_result.apply(block_output_types(call, receiver, method))
        end
        if types = enumerable_block_result(method, call, receiver)
          return types
        end
      end
      if single_method && (types = returned_argument_types(method, call, receiver, returns))
        return types
      end
      return_type = method.return_type
      return [] of String unless return_type
      return [receiver] if method.generated_new && receiver.ends_with?('+') && return_type == TypeUtils.lookup_name(receiver)
      namespace = method.original_owner || method.owner
      type_vars = unbound_call_type_vars(method, call, receiver)
      unless type_vars.empty?
        bindings = infer_free_var_bindings(method, call, type_vars, receiver)
        if call.block || call.block_arg || !bindings.empty?
          return @query.expand_return(return_type, receiver, namespace, type_vars, root_bindings(return_type, bindings))
        end
        return_type = TypeUtils.substitute_free_vars(return_type, method.free_vars, receiver).not_nil!
      end
      types = @query.expand_return(return_type, receiver, namespace, bindings: root_bindings(return_type))
      return types unless method.abstract_def
      types.map { |type| @query.virtual_type_name(type, abstract_only: true) }
    end

    private def root_bindings(template, bindings = nil, *, constant_namespace = nil)
      {@current_def.try(&.free_vars), @current_type_name.try { |owner| @query.generic_parameters(owner) }}.each do |params|
        params.try &.each do |name|
          next if !template.includes?(name) || (constant_namespace && @query.type_parameter?(name, constant_namespace))
          root = "::#{name}"
          (bindings ||= {} of String => String)[constant_namespace ? name : root] = root
        end
      end
      bindings
    end

    private def returned_argument_types(method, call, receiver, returns)
      return unless method.returns_argument? && method.name == call.name && method.accepts?(call)
      return unless arg = method.returned_argument(call)
      types = if returns
                result_expression(arg, returns)
              elsif method.origin.accessor?
                checked_expression_types(arg)
              else
                argument_value_types(arg)
              end
      return if !types || types.empty?
      return types if types == ["NoReturn"]
      if method.origin.accessor? && (restriction = method.args.first.restriction)
        return unless @query.accepts_argument_types?(method, receiver, restriction, types)
      end
      types
    end

    private def unbound_call_type_vars(method : MethodInfo, call : Crystal::Call, receiver : String) : Array(String)
      vars = method.free_vars.dup
      if method.class_method && method.name == "new" && !call.obj.is_a?(Crystal::Generic)
        if (open = receiver.index('(')) && receiver.ends_with?(')')
          TypeUtils.split_top_level(receiver[open + 1...-1], ',').each do |param|
            clean = param.lchop('*').strip
            next if clean.empty? || vars.includes?(clean)
            vars << clean
          end
        end
      end
      vars
    end

    private def infer_free_var_bindings(method : MethodInfo, call : Crystal::Call, type_vars : Array(String), receiver : String? = nil) : Hash(String, String)
      bindings = {} of String => Array(String)
      call.args.each_with_index do |actual, i|
        break if actual.is_a?(Crystal::Splat | Crystal::DoubleSplat)
        bind_arg_type_vars(method.argument_for(i, nil), actual, type_vars, bindings)
      end
      call.named_args.try &.each { |named| bind_arg_type_vars(method.argument_for(0, named.name), named.value, type_vars, bindings) }
      if receiver && (call.block || call.block_arg) && (restriction = method.block_restriction)
        unbound = type_vars.reject { |name| bindings.has_key?(name) }
        if !unbound.empty?
          if !restriction.includes?("->") && TypeUtils.generic_type_arguments(restriction, "Proc", nil).nil?
            restriction = @query.resolve_alias_target(restriction, namespace: method.owner).try(&.[0]) || restriction
          end
          if signature = Contracts.split_proc_restriction(restriction)
            output = signature[1]
            unless output.empty? || output == "_"
              results = block_output_types(call, receiver, method)
              unless results.empty?
                match_type_vars(output, results, unbound, bindings, method.original_owner || method.owner)
              end
            end
          end
        end
      end
      bindings.transform_values { |types| join_union_types(types) }
    end

    private def block_output_types(call : Crystal::Call, receiver : String, method : MethodInfo) : Array(String)
      with_call_block(call) do |block, body|
        return infer_block_result_types(call, block, body, [receiver], method)
      end
      case arg = call.block_arg
      when Crystal::ProcPointer
        infer_types(arg)
      when Crystal::ASTNode
        infer_types(arg).flat_map do |type|
          output = TypeUtils.generic_type_arguments(type, "Proc", nil).try(&.last?)
          output ? TypeUtils.expand_type_names(output) : [] of String
        end.uniq
      else
        [] of String
      end
    end

    private def bind_arg_type_vars(formal : ArgInfo?, actual : Crystal::ASTNode, type_vars : Array(String), bindings : Hash(String, Array(String))) : Nil
      return unless formal && (restriction = formal.restriction)
      actual_types = infer_types(actual)
      match_type_vars(restriction, actual_types, type_vars, bindings) unless actual_types.empty?
    end

    private def match_type_vars(pattern : String, actual_types : Array(String), type_vars : Array(String), bindings : Hash(String, Array(String)), namespace : String? = nil) : Nil
      normalized = pattern.strip.lchop("::")
      if !pattern.starts_with?("::") && type_vars.includes?(normalized)
        (bindings[normalized] ||= [] of String).concat(actual_types)
        return
      end

      parts = TypeUtils.expand_type_names(normalized).map(&.lchop("::"))
      if parts.size > 1
        if parts.includes?("Nil")
          non_nil_p, non_nil_a = parts.reject(&.==("Nil")), actual_types.reject(&.==("Nil"))
          match_type_vars(non_nil_p.first, non_nil_a, type_vars, bindings, namespace) if non_nil_p.size == 1 && !non_nil_a.empty?
        end
        return
      end

      if pattern_slots = TypeUtils.tuple_element_types(normalized)
        slots = TypeUtils.tuple_element_types(actual_types) || return
        return unless pattern_slots.size == slots.size
        pattern_slots.zip(slots) do |p, a|
          match_type_vars(p.join(" | "), a, type_vars, bindings, namespace) unless a.empty? || p.empty?
        end
      elsif (open = normalized.index('(')) && normalized.ends_with?(')')
        p_base, p_args = normalized[0, open], TypeUtils.split_top_level(normalized[open + 1...-1], ',')
        if namespace && (base = @query.resolve_type_name(p_base, namespace: namespace))
          p_base = base.partition('(').first
        end
        actual_types.each do |actual|
          a = actual.strip.lchop("::")
          next unless (a_open = a.index('(')) && a.ends_with?(')') && a[0, a_open] == p_base
          a_args = TypeUtils.split_top_level(a[a_open + 1...-1], ',')
          p_args.zip(a_args) { |p, arg| match_type_vars(p, TypeUtils.expand_type_names(arg), type_vars, bindings, namespace) } if a_args.size == p_args.size
        end
      end
    end

    def super_method(node : Crystal::Call) : MethodInfo?
      return unless node.super? && (definition = @current_def)
      return unless node.name_location.try(&.between?(definition.location, definition.end_location))
      owner = (receiver = definition.receiver).is_a?(Crystal::Path) ? type_expression_name(receiver) : @current_type_name
      return unless owner
      call = super_call_arguments(node, definition)
      method = @query.match_super(owner, definition.name, class_method_context?, call) { |arg| argument_value_types(arg) }
      return unless method
      types = if arg = method.returned_argument(call)
                argument_value_types(arg)
              else
                method_return_types(method, call, owner)
              end
      result = if types.empty?
                 @query.instantiated_super_return(owner, class_method_context?, method, call) { |arg| argument_value_types(arg) }
               else
                 types.join(" | ")
               end
      method.copy_with(return_type: result)
    end

    def argument_value_types(arg : Crystal::ASTNode) : Array(String)
      types = infer_types(arg)
      class_receiver?(arg) ? types.map { |name| "#{name}.class" } : types
    end

    private def super_call_arguments(node : Crystal::Call, definition : Crystal::Def) : Crystal::Call
      return node if node.has_parentheses? || !node.args.empty? || node.named_args
      call = node.dup
      call.args = [] of Crystal::ASTNode
      splat = definition.splat_index
      definition.args.each_with_index do |arg, i|
        value = Crystal::Var.new(arg.name)
        if splat && i > splat
          (call.named_args ||= [] of Crystal::NamedArgument) << Crystal::NamedArgument.new(arg.external_name, value)
        elsif i == splat
          call.args << Crystal::Splat.new(value) unless arg.external_name.empty?
        else
          call.args << value
        end
      end
      if arg = definition.double_splat
        call.args << Crystal::DoubleSplat.new(Crystal::Var.new(arg.name))
      end
      call
    end

    private def infer_call_types(node : Crystal::Call) : Array(String)
      if node.super?
        type = super_method(node).try(&.return_type)
        return type ? TypeUtils.expand_type_names(type) : [] of String
      end
      if implementations = contract_implementations(node)
        results = [] of String
        implementations.each do |receiver, method|
          types = resolved_call_return_types([method], node, receiver)
          return [] of String if types.empty?
          results |= types
        end
        return results
      end
      if node.name == "new"
        targets = if (object = node.obj).is_a?(Crystal::Path | Crystal::Generic)
                    specialized_body_types(object.to_s) || [type_expression_name(object)].compact
                  elsif !object && class_method_context?
                    [@yield_receiver || @current_type_name].compact
                  end
        if targets
          constructors = targets.flat_map { |target| constructor_types(target, node) }.uniq
          return constructors unless constructors.empty?
        end
      end

      # The receiver's types are the base of every path below: compute
      # them once. Re-inferring per path made long block-carrying chains
      # (`a.map {...}.reject {...}.select {...}`) re-type the whole
      # sub-chain at every level — quadratic-to-exponential per request.
      receiver_node = Lightweight.call_receiver(node)
      object_types = receiver_node.try { |object| receiver_types(object) } || [] of String

      if metaclass_call?(node)
        return object_types.map { |type| @query.virtual_type_name(type, abstract_only: true) }
      end
      class_receiver = class_receiver?(receiver_node)
      object_types, class_method = TypeUtils.dispatch_receiver(object_types, class_receiver)

      if projected = tuple_call_types(node, object_types)
        return projected
      end

      if node.block || node.block_arg
        receivers = receiver_node ? object_types : self_types[0]
        receivers = ["::"] if !receiver_node && receivers.empty?
        return union_block_return_types(receivers, node, class_method) if receivers.size > 1
        block_types = receivers.flat_map do |receiver|
          methods = @query.applicable_block_methods(receiver, node, class_method: class_method) { |arg| infer_types(arg) }
          methods.flat_map { |method| method_return_types(method, node, receiver) }
        end
        return block_types.uniq unless block_types.empty?
      end

      if class_method && receiver_node
        return object_types.flat_map do |target|
          found = @query.methods_named(target, node.name, class_method: true)
          methods = @query.applicable_methods(found, target, node, require_signature: !class_receiver) { |arg| argument_value_types(arg) }
          types = resolved_call_return_types(methods, node, target)
          return [] of String if types.empty?
          types
        end.uniq
      end

      if object = node.obj
        special_types = infer_special_call_types(node, object_types)
        return special_types unless special_types.empty?
      end

      return_types = [] of String

      if object = receiver_node
        binary_arg_types = if Lightweight.binary_operator?(node.name) && node.args.size == 1 && node.named_args.nil?
                             infer_types(node.args.first)
                           end
        object_types.each do |type_name|
          methods = if binary_arg_types
                      @query.match_binary_operator(type_name, node.name, binary_arg_types)
                    else
                      found = @query.methods_named(type_name, node.name, class_method: false)
                      applicable_methods(found, type_name, node)
                    end
          type_returns = resolved_call_return_types(methods, node, type_name, allow_unannotated: !binary_arg_types)
          if type_returns.empty? && !binary_arg_types
            type_returns = dispatched_call_return_types(type_name, node)
          end
          return [] of String if object_types.size > 1 && type_returns.empty?
          return_types.concat(type_returns)
        end
      else
        local_method = nil.as(MethodInfo?)
        if !node.global? && (scope = @block_scope)
          receiver = scope.rchop(".class")
          scoped = @query.methods_named(receiver, node.name, class_method: scope.ends_with?(".class")).select(&.accepts?(node))
          return resolved_call_return_types(scoped, node, receiver) unless scoped.empty?
        end
        receivers = node.global? ? [] of String : self_types[0]
        receivers.each do |type_name|
          found = @query.methods_named(type_name, node.name, class_method: class_method_context?)
          applicable = applicable_methods(found, type_name, node)
          local_method = applicable.first if receivers.size == 1 && applicable.size == 1
          types = resolved_call_return_types(applicable, node, type_name)
          types = dispatched_call_return_types(type_name, node) if types.empty? && !class_method_context?
          return_types.concat(types)
        end

        if !local_method && return_types.empty?
          top = @query.top_level_methods.select { |method| method.name == node.name }
          unless top.empty?
            return_types.concat(resolved_call_return_types(applicable_methods(top, "::", node), node, "::"))
          end
        end

        if return_types.empty? && (definition = find_same_file_def(node, local_method))
          return_types.concat(same_file_def_last_expression_types(definition))
        end
      end

      # Compiler-semantic accessors (`ASTNode#type?`, base
      # `Type#parents`/`types?`/`remove_alias`) exist in the index without
      # a usable return (synthesized by the semantic pass, or base-class
      # dummies returning nil): apply the known compiler signature so
      # receivers of AST/type values keep their chains (`node_type.doc`,
      # `type.parents.try &.each`).
      if (return_types.empty? || return_types.all?(&.==("Nil"))) && node.obj
        if object_types.any? { |type_name| type_name.starts_with?("Crystal::") }
          if semantic_return = TypeUtils.semantic_accessor_return(node.name)
            return_types = [semantic_return]
          end
        end
      end

      return_types.uniq
    end

    def union_block_method(receiver : String, call : Crystal::Call, class_method : Bool) : MethodInfo?
      methods = @query.applicable_block_methods(receiver, call, class_method: class_method) { |arg| infer_types(arg) }
      return unless methods.size == 1
      method = methods.first
      method if @query.accepts_call_arguments?(method, receiver, call) { |arg| infer_types(arg) }
    end

    def union_block_return_types(receivers : Array(String), call : Crystal::Call, class_method : Bool) : Array(String)
      receivers.flat_map do |receiver|
        method = union_block_method(receiver, call, class_method) || return [] of String
        types = resolved_call_return_types([method], call, receiver, allow_unannotated: true)
        types = infer_special_call_types(call, [receiver]) if types.empty?
        return [] of String if types.empty?
        types
      end.uniq
    end

    private def resolved_call_return_types(methods : Array(MethodInfo), call : Crystal::Call, receiver : String, *, allow_unannotated : Bool = true) : Array(String)
      single_method = methods.size == 1
      if allow_unannotated && methods.size > 1 && methods.any? { |method| !method.return_type }
        if result = shared_union_result(methods, call, receiver)
          return result
        end
      end
      types = methods.flat_map do |method|
        result = method_return_types(method, call, receiver, single_method: single_method)
        return [] of String if !single_method && result.empty? && method.returns_argument?
        result
      end
      return types unless types.empty? && allow_unannotated && single_method
      unannotated_result(methods.first, call, receiver)
    end

    private def shared_union_result(methods, call, receiver) : Array(String)?
      return if call.block || call.block_arg || call.named_args || call.args.size != 1
      return unless local = call.args.first.single_expression.as?(Crystal::Var)
      return unless domain = @local_types[local.name]?
      return unless domain.size > 1
      return [] of String if domain.size > Query::MAX_ARGUMENT_COMBINATIONS || methods.any? { |method| method.owner != methods.first.owner }

      result = nil
      begin
        domain.each do |type|
          return [] of String if type.ends_with?('+') || type_parameter?(type)
          arm = [type]
          selected = @query.applicable_methods(methods, receiver, call, strict: true) { arm }
          return [] of String unless selected.size == 1
          @local_types[local.name] = arm
          types = resolved_call_return_types(selected, call, receiver)
          return [] of String if types.empty? || (result && result != types)
          result = types
        end
        result
      ensure
        @local_types[local.name] = domain
      end
    end

    private def dispatched_call_return_types(type_name : String, call : Crystal::Call) : Array(String)
      return [] of String unless @query.abstract_or_module?(type_name)
      dispatched = @query.dispatch_methods(type_name, call.name, class_method: false) do |candidates, owner|
        applicable_methods(candidates, owner, call)
      end
      dispatched.group_by(&.owner).flat_map do |owner, methods|
        resolved_call_return_types(methods, call, owner)
      end
    end

    private def constructor_types(target : String, call : Crystal::Call) : Array(String)
      return [] of String unless @query.find_type(target)
      found = @query.methods_named(target, "new", class_method: true)
      matches = applicable_methods(found, target, constructor_call(target, call))
      if matches.size == 1 && (tuple = tuple_constructor_type(target, call, matches.first))
        return [tuple]
      end
      types = matches.flat_map { |method| method_return_types(method, call, target) }
      types.empty? ? [target] : types
    end

    private def constructor_call(target, call)
      return call unless target == "Tuple" && call.name == "new"
      expand_positional_splats(call, allow_holes: true) || call
    end

    private def tuple_constructor_type(target, call, method)
      return unless target == "Tuple" && call.name == "new" && !call.named_args && method.class_method && method.accepts?(call)
      return unless Lightweight.stdlib_source?(method.location.try(&.original_filename), "tuple.cr")
      tuple_literal_types(call.args) { |element| argument_value_types(element) }.first
    end

    # The def body's last expression's types, after processing the preceding
    # statements so locals (a `spans` accumulator) are typed. The callee's
    # locals must not leak into the caller's scope: the whole walk runs on a
    # saved state that is restored before returning.
    private def same_file_def_last_expression_types(def_node : Crystal::Def) : Array(String)
      same_file_def_result(def_node) { |body| infer_expression_result_types(body) } || [] of String
    end

    private def find_same_file_def(call : Crystal::Call, selected : MethodInfo? = nil) : Crystal::Def?
      return if call.obj || call.block || call.block_arg || !(ast = @ast)
      unless selected
        owner = call.global? ? nil : (@yield_receiver || @current_type_name)
        candidates = if owner
                       methods = @query.methods_named(owner, call.name, class_method: class_method_context?)
                       applicable_methods(methods, owner, call)
                     else
                       [] of MethodInfo
                     end
        if candidates.empty?
          methods = @query.top_level_methods.select { |method| method.name == call.name }
          candidates = applicable_methods(methods, "::", call)
        end
        selected = candidates.first if candidates.size == 1
      end
      return unless selected && selected.infer_return_from_body? && selected.accepts?(call) && (site = MethodSite.for(selected))
      site.definition_in(ast) if site.filename == (@filename || "")
    end

    private def same_file_def_result(def_node : Crystal::Def, & : Crystal::ASTNode -> T) : T? forall T
      return unless @visiting_same_file_defs.add?(def_node.object_id)
      body = def_node.body
      # `begin ... rescue ... ensure` bodies (compile's channel dance):
      # the value is the body's last expression.
      body = body.body if body.is_a?(Crystal::ExceptionHandler)
      saved_body = @method_body
      @method_body = @query.method_body(def_node, @filename)
      saved_state = current_state
      begin
        without_pending_calls do
          if body.is_a?(Crystal::Expressions) && body.expressions.any?
            body.expressions[0...-1].each do |expression|
              process_node(expression, apply_cursor_bounds: false)
            end
            yield body.expressions.last
          else
            yield body
          end
        end
      ensure
        @method_body = saved_body
        restore_state(saved_state)
        @visiting_same_file_defs.delete(def_node.object_id)
      end
    end

    private def resolve_type_names(type_names : Array(String), namespace : String? = @current_type_name, free_vars : Array(String)? = nil) : Array(String)
      type_names.map do |type_name|
        @query.resolve_type_name_deep(type_name, namespace, free_vars, bindings: root_bindings(type_name))
      end
    end

    private def type_expression_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Path, Crystal::Generic
        @query.resolve_type_name(node.to_s, namespace: @current_type_name, free_vars: @current_def.try(&.free_vars))
      else
        nil
      end
    end

    private def enumerable_block_method?(method : MethodInfo) : Bool
      method.name.in?("compact_map", "flat_map", "group_by", "find_value", "find") &&
        Lightweight.stdlib_source?(method.location.try(&.original_filename), "enumerable.cr")
    end

    private def enumerable_block_result(method : MethodInfo, call : Crystal::Call, receiver : String) : Array(String)?
      return unless enumerable_block_method?(method)
      if method.name == "find"
        elements = contract_block_inputs(receiver, method, call).first?
        return unless elements && !elements.empty?
        fallback = call.args.first? || call.named_args.try(&.find { |a| a.name == "if_none" }).try(&.value)
        other = fallback ? infer_types(fallback) : ["Nil"]
        return elements | other unless other.empty?
        return
      end
      types = block_output_types(call, receiver, method)
      return if types.empty?
      case method.name
      when "compact_map"
        compact = types.reject(&.==("Nil"))
        ["Array(#{join_union_types(compact)})"] unless compact.empty?
      when "flat_map"
        flattened = types.flat_map { |type| TypeUtils.array_element_types(type) || [type] }
        ["Array(#{join_union_types(flattened)})"]
      when "group_by"
        if elements = TypeUtils.enumerable_element_types(receiver)
          ["Hash(#{join_union_types(types)}, Array(#{join_union_types(elements)}))"]
        end
      when "find_value"
        types | ["Nil"]
      end
    end

    private def infer_block_result_types(node : Crystal::Call, block, body : Crystal::ASTNode = block.body, object_types : Array(String)? = nil, method : MethodInfo? = nil) : Array(String)
      with_block_arguments(node, block, object_types, method) { infer_expression_result_types(body) }
    end

    private def infer_expression_result_types(node : Crystal::ASTNode) : Array(String)
      case node
      when Crystal::Expressions
        return [] of String if node.expressions.empty?

        node.expressions[0...-1].each do |expression|
          process_node(expression, apply_cursor_bounds: false)
        end
        argument_value_types(node.expressions.last)
      else
        argument_value_types(node)
      end
    end

    private def tuple_call_types(node, object_types)
      return if node.block || node.block_arg || node.named_args
      if node.name.in?("[]", "[]?", "dig")
        return unless node.args.size == 1 && !node.args.first.is_a?(Crystal::RangeLiteral)
        index = node.args.first.as?(Crystal::NumberLiteral).try(&.value.to_i?) unless node.name == "dig"
      elsif !node.args.empty?
        return
      end
      TypeUtils.tuple_projection(object_types, node.name, index)
    end

    private def infer_special_call_types(node : Crystal::Call, object_types : Array(String)) : Array(String)
      case node.name
      when "not_nil!"
        # The receiver type may itself be a union string (`Location | ::Nil`):
        # split it so the nil branch is actually removed.
        return object_types.flat_map { |t| TypeUtils.expand_type_names(t) }
          .reject { |t| t == "Nil" || t == "::Nil" }.uniq
      when "tap", "each_with_index"
        return object_types.uniq
      when "reverse_each"
        # `arr.reverse_each.find { ... }` chains on the enumerator; the
        # indexed overload is the block form (`: Nil`).
        return object_types.uniq if node.block.nil?
      when "[]"
        # `arr[1..]` slices (returns the array), `arr[1]` indexes (element).
        return object_types.uniq if node.args.first?.is_a?(Crystal::RangeLiteral) && object_types.all? { |type| TypeUtils.array_element_types(type) }
      when "each_with_object"
        return node.args.first?.try { |arg| infer_types(arg) } || [] of String
      when "select", "reject"
        return object_types.uniq
      when "flatten"
        # `Array(T)#flatten` is compiler-inferred (no indexed return):
        # the chain still flows through the array; a tuple flattens into
        # an array of its elements' union.
        return object_types.flat_map do |type_name|
          if TypeUtils.array_element_types(type_name)
            [type_name]
          elsif elements = TypeUtils.enumerable_element_types(type_name)
            elements.empty? ? [] of String : ["Array(#{join_union_types(elements)})"]
          else
            [] of String
          end
        end.uniq
      end

      return_types = [] of String
      object_types.each do |type_name|
        if node.name.in?("merge", "reverse_merge") && (type_name == "NamedTuple" || TypeUtils.named_tuple_type?(type_name))
          return_types << "NamedTuple"
          next
        end
        key = node.args.first?
        if node.name.in?("[]", "[]?") && node.args.size == 1 && key.is_a?(Crystal::SymbolLiteral | Crystal::StringLiteral) && TypeUtils.named_tuple_type?(type_name)
          if field = TypeUtils.named_tuple_value_types(type_name, key.value)
            return_types.concat(field)
          elsif node.name == "[]?"
            return_types << "Nil"
          end
        else
          return_types.concat(container_call_types(type_name, node.name))
        end
      end
      return_types.uniq
    end

    private def infer_named_collection_types(name : Crystal::ASTNode) : Array(String)
      return [] of String unless type_name = type_expression_name(name)
      return [] of String if name.is_a?(Crystal::Path) && type_name.includes?('(')

      infer_call_types(Crystal::Call.new(name, "new"))
    end

    private def infer_array_literal_types(node : Crystal::ArrayLiteral) : Array(String)
      if node.elements.empty?
        if of_type = node.of
          if specialized = specialized_body_types("Array(#{of_type})")
            return specialized
          end
          resolved_types = resolve_type_names(of_type.to_s, free_vars: @current_def.try(&.free_vars))
          return ["Array(#{join_union_types(resolved_types)})"] unless resolved_types.empty?
        end
        return ["Array"]
      end

      element_types = node.elements.flat_map { |element| argument_value_types(element) }.uniq
      return ["Array"] if element_types.empty?

      ["Array(#{join_union_types(element_types)})"]
    end

    private def infer_hash_literal_types(node : Crystal::HashLiteral) : Array(String)
      if of = node.of
        return body_type_names("::Hash(#{of.key}, #{of.value})")
      end
      key_types = node.entries.flat_map { |entry| argument_value_types(entry.key) }.uniq
      value_types = node.entries.flat_map { |entry| argument_value_types(entry.value) }.uniq
      return ["Hash"] if key_types.empty? || value_types.empty?

      ["Hash(#{join_union_types(key_types)}, #{join_union_types(value_types)})"]
    end

    private def infer_named_tuple_literal_types(node : Crystal::NamedTupleLiteral) : Array(String)
      parts = node.entries.map do |entry|
        value_types = infer_types(entry.value)
        next unless value_types.present?
        "#{entry.key}: #{join_union_types(value_types)}"
      end.compact
      return ["NamedTuple"] if parts.empty?

      ["NamedTuple(#{parts.join(", ")})"]
    end

    private def container_call_types(type_name : String, method_name : String) : Array(String)
      if element_types = TypeUtils.array_element_types(type_name)
        case method_name
        when "first", "last", "[]", "find!", "reduce"
          return element_types
        when "first?", "last?", "[]?", "find", "dig"
          return (element_types + ["Nil"]).uniq
        when "select", "reject", "each", "each_with_index"
          return [type_name]
        end
      end

      if value_types = TypeUtils.hash_value_types(type_name)
        case method_name
        when "[]", "fetch"
          return value_types
        when "[]?", "dig"
          return (value_types + ["Nil"]).uniq
        when "select", "reject", "each"
          return [type_name]
        end
      end

      if method_name == "dig"
        if value_types = TypeUtils.named_tuple_all_value_types(type_name)
          return (value_types + ["Nil"]).uniq
        end
      end

      if value_types = TypeUtils.named_tuple_value_types(type_name, method_name)
        return value_types
      end

      [] of String
    end

    private def join_union_types(type_names : Array(String)) : String
      normalized_types(type_names).join(" | ")
    end

    private def locate_context(node : Crystal::ASTNode, *, generic_records = false)
      walker = uninitialized Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil)
      walker = ->(current : Crystal::ASTNode, type_name : String?, type_body : Crystal::ASTNode?) do
        case current
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::LibDef
          name = current.is_a?(Crystal::LibDef) ? current.name.to_s : TypeUtils.generic_type_name(current)
          qualified_name = Inference.qualify_type_name(name, type_name)
          if contains_cursor?(current.body) || starts_before_or_at_cursor?(current.body)
            if contains_cursor?(current.body)
              @current_type_name = qualified_name
              @current_type_body = current.body
            end
            walker.call(current.body, qualified_name, current.body)
          end
        when Crystal::Call
          if (block = current.block) && contains_cursor?(block.body) && Lightweight.record_type_path(current, generic: generic_records)
            qualified_name = Inference.qualify_type_name(current.args.first.to_s, type_name)
            @current_type_name = qualified_name
            @current_type_body = block.body
            walker.call(block.body, qualified_name, block.body)
          end
        when Crystal::EnumDef
          qualified_name = Inference.qualify_type_name(current.name.to_s, type_name)
          current.members.each do |member|
            walker.call(member, qualified_name, type_body) if contains_cursor?(member) || starts_before_or_at_cursor?(member)
          end
        when Crystal::Expressions
          current.expressions.each do |expression|
            walker.call(expression, type_name, type_body) if contains_cursor?(expression) || starts_before_or_at_cursor?(expression)
          end
        when Crystal::Def
          if contains_cursor?(current)
            @current_def = current
            @current_type_name = type_name
            @class_method_context = !current.receiver.nil?
            @current_type_body = type_body
          end
        when Crystal::VisibilityModifier
          # `private def` / `protected def` wrap the def in a VisibilityModifier.
          walker.call(current.exp, type_name, type_body) if contains_cursor?(current.exp) || starts_before_or_at_cursor?(current.exp)
        when Crystal::If, Crystal::Unless
          walker.call(current.then, type_name, type_body) if contains_cursor?(current.then) || starts_before_or_at_cursor?(current.then)
          walker.call(current.else, type_name, type_body) if contains_cursor?(current.else) || starts_before_or_at_cursor?(current.else)
        when Crystal::MacroIf
          # `{% if %}` / `{% elsif %}` / `{% else %}` branches hold raw
          # macro text with real code (defs, class vars) that only exists
          # behind a compile-time flag: reparse each branch and descend so
          # the cursor still locates its enclosing def.
          walk_macro_if_branch(current.then, type_name, type_body, walker)
          walk_macro_if_branch(current.else, type_name, type_body, walker)
        end
      end

      walker.call(node, nil, nil)
    end

    private def walk_macro_if_branch(branch : Crystal::ASTNode?, type_name : String?, type_body : Crystal::ASTNode?, walker : Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil))
      return unless branch
      return walker.call(branch, type_name, type_body) if branch.is_a?(Crystal::MacroIf)
      return unless contains_cursor?(branch) || starts_before_or_at_cursor?(branch)
      with_parsed_macro_branch(branch) { |parsed| walker.call(parsed, type_name, type_body) }
    end

    private def with_parsed_macro_branch(branch : Crystal::ASTNode, &)
      text = macro_branch_text(branch)
      return unless text
      saved_line = @line
      saved_column = @column
      begin
        if location = branch.location
          @column = @column - location.column_number + 1 if @line == location.line_number
          @line = @line - location.line_number + 1
        end
        yield Crystal::Parser.new(text).parse
      rescue Crystal::SyntaxException
      ensure
        @line = saved_line
        @column = saved_column
      end
    end

    # The raw code text of a macro branch (its body parses as MacroLiteral
    # nodes, with MacroExpressions for `{{ ... }}` interpolations): the
    # concatenation mirrors the indexer's index_macro_branch so a def or
    # class var spanning several literals reparses as one unit.
    private def macro_branch_text(branch : Crystal::ASTNode) : String?
      text = String.build do |io|
        case branch
        when Crystal::Expressions
          branch.expressions.each do |expression|
            case expression
            when Crystal::MacroLiteral    then io << expression.value
            when Crystal::MacroExpression then io << expression.to_s
            end
          end
        when Crystal::MacroLiteral
          io << branch.value
        when Crystal::MacroExpression
          io << branch.to_s
        end
      end
      text.strip.empty? ? nil : text
    end

    # Processes a loop body. The body may not have run at all, so after the
    # loop the types are the union of the pre-loop state and the assignments
    # made inside the body (mirroring branch merging).
    private def process_loop(node : Crystal::While | Crystal::Until, *, apply_cursor_bounds : Bool)
      cond, body = node.cond, node.body
      if apply_cursor_bounds && contains_cursor?(cond)
        process_node(cond)
        return
      end

      process_node(cond, apply_cursor_bounds: false)
      base_state = current_state
      refine_result_condition(cond.single_expression, node.is_a?(Crystal::While))
      process_node(body, apply_cursor_bounds: apply_cursor_bounds)
      return if apply_cursor_bounds && contains_cursor?(body)

      adopt_state(merge_branch_states(base_state, base_state, current_state))
    end

    private def process_macro_if(node : Crystal::MacroIf, *, apply_cursor_bounds : Bool)
      process_macro_branch(node.then, apply_cursor_bounds: apply_cursor_bounds)
      process_macro_branch(node.else, apply_cursor_bounds: apply_cursor_bounds)
    end

    private def process_macro_branch(branch : Crystal::ASTNode?, *, apply_cursor_bounds : Bool)
      return unless branch
      return process_macro_if(branch, apply_cursor_bounds: apply_cursor_bounds) if branch.is_a?(Crystal::MacroIf)
      with_parsed_macro_branch(branch) { |parsed| process_node(parsed, apply_cursor_bounds: apply_cursor_bounds) }
    end

    private def process_exception_handler(node : Crystal::ExceptionHandler, *, apply_cursor_bounds : Bool)
      if !apply_cursor_bounds || contains_cursor?(node.body) || starts_before_or_at_cursor?(node.body)
        process_node(node.body, apply_cursor_bounds: apply_cursor_bounds)
        return if apply_cursor_bounds && contains_cursor?(node.body)
      end

      node.rescues.try &.each do |rescue_clause|
        if apply_cursor_bounds
          next unless contains_cursor?(rescue_clause)
          seed_rescue_types(rescue_clause)
          process_node(rescue_clause.body)
          return
        end

        saved_local_types = @local_types.dup
        saved_exact_locals = @exact_locals.dup
        begin
          seed_rescue_types(rescue_clause)
          process_node(rescue_clause.body, apply_cursor_bounds: apply_cursor_bounds)
        ensure
          @exact_locals = merge_branch_exact_types(saved_local_types, saved_local_types, @local_types, saved_exact_locals, saved_exact_locals, @exact_locals)
          @local_types = saved_local_types.merge(@local_types) { |_, old_value, new_value| (old_value + new_value).uniq }
        end
      end

      if rescue_else = node.else
        if !apply_cursor_bounds || contains_cursor?(rescue_else)
          process_node(rescue_else, apply_cursor_bounds: apply_cursor_bounds)
          return if apply_cursor_bounds
        end
      end

      if ensure_clause = node.ensure
        if !apply_cursor_bounds || contains_cursor?(ensure_clause)
          process_node(ensure_clause, apply_cursor_bounds: apply_cursor_bounds)
        end
      end
    end

    private def seed_rescue_types(rescue_clause : Crystal::Rescue)
      return unless name = rescue_clause.name

      type_names = if types = rescue_clause.types
                     @query.rescue_binding_types(types.flat_map { |type| resolve_type_names(type.to_s) })
                   else
                     ["Exception+"]
                   end
      set_local_types(name, type_names) unless type_names.empty?
    end

    private def body_type_names(name : String) : Array(String)
      specialized_body_types(name) || resolve_type_names(name, free_vars: @current_def.try(&.free_vars))
    end

    private def specialized_body_types(name : String) : Array(String)?
      return unless body = @method_body
      return if body.bindings.empty? || body.bindings.all?(&.empty?)
      return unless body.bindings.any? { |map| TypeUtils.substitute_generic_params(name, map) != name }
      free_vars = @current_def.try(&.free_vars)
      body.bindings.flat_map do |mapping|
        TypeUtils.expand_type_names(@query.resolve_type_name_deep(name, @current_type_name, free_vars, bindings: root_bindings(name, mapping.dup)))
      end.uniq
    end

    private def with_saved_state(&)
      saved = current_state
      begin
        yield saved
      ensure
        restore_state(saved)
      end
    end

    protected def current_state
      {@local_types.dup, @instance_var_types.dup, @class_var_types.dup, @exact_locals.dup}
    end

    private def restore_state(state)
      adopt_state({state[0].dup, state[1].dup, state[2].dup, state[3].dup})
    end

    private def adopt_state(state)
      @local_types, @instance_var_types, @class_var_types, @exact_locals = state
    end

    private def reference_types(node : Crystal::ASTNode) : Array(String)?
      case node
      when Crystal::Expressions
        # `(target = node.target).is_a?(Var)` — the parenthesized assign
        # wraps the subject; look through to the assigned local.
        node.expressions.first?.try { |expression| reference_types(expression) }
      when Crystal::Assign
        reference_types(node.target)
      when Crystal::Var
        node.name == "self" ? self_types[0] : @local_types[node.name]?
      when Crystal::InstanceVar
        @instance_var_types[node.name]?
      when Crystal::ClassVar
        @class_var_types[node.name]?
      when Crystal::Self
        self_types[0]
      end
    end

    private def set_reference_types(node : Crystal::ASTNode, type_names : Array(String), exact : Set(String)? = nil)
      normalized = type_names.uniq
      return if normalized.empty?

      case node
      when Crystal::Expressions
        if expression = node.expressions.first?
          set_reference_types(expression, normalized, exact)
        end
      when Crystal::Assign
        set_reference_types(node.target, normalized, exact)
      when Crystal::Var
        unless node.name == "self"
          preserved = if exact
                        exact
                      elsif current = @exact_locals[node.name]?
                        current & normalized.to_set
                      end
          set_local_types(node.name, normalized, preserved)
        end
      when Crystal::InstanceVar
        @instance_var_types[node.name] = normalized
      when Crystal::ClassVar
        @class_var_types[node.name] = normalized
      end
    end

    private def remove_reference_types(node : Crystal::ASTNode, excluded_type_names : Array(String))
      current_types = reference_types(node)
      return unless current_types

      remaining_types = current_types.reject { |type_name| excluded_type_names.includes?(local_type_name(type_name)) }
      return if remaining_types == current_types

      if remaining_types.empty?
        remaining_types = excluded_type_names.includes?("Nil") ? current_types.reject(&.==("Nil")) : current_types
      end

      set_reference_types(node, remaining_types)
    end

    private def merge_branch_types(base : Hash(String, Array(String)), left : Hash(String, Array(String)), right : Hash(String, Array(String)))
      merged = {} of String => Array(String)

      (base.keys | left.keys | right.keys).each do |name|
        candidates = [] of String
        candidates.concat(left[name]? || base[name]? || [] of String)
        candidates.concat(right[name]? || base[name]? || [] of String)
        merged[name] = candidates.uniq unless candidates.empty?
      end

      merged
    end

    private def resolve_type_names(type_name : String, namespace : String? = @current_type_name, free_vars : Array(String)? = nil) : Array(String)
      resolve_type_names(TypeUtils.expand_type_names(type_name), namespace, free_vars).uniq
    end

    private def seed_type_vars_from_summary
      return unless type_name = @current_type_name

      @instance_var_types = merge_branch_types(@instance_var_types, @instance_var_types, @query.instance_vars_for(type_name)) unless class_method_context?
      @class_var_types = merge_branch_types(@class_var_types, @class_var_types, @query.class_vars_for(type_name))
    end

    private def indexed_instance_var_evidence : Hash(String, Array(String))
      initializers = @current_type_name.try { |name| @query.find_type_info(name).try(&.ivar_initializers) }
      @instance_var_types.select do |name, types|
        initializers.try(&.has_key?(name)) || types.any?(&.includes?('+'))
      end
    end

    # Seeds ivar types from the enclosing type's indexed declarations
    # (`@x : T` class-body lines and `@x = value` assignments), which the
    # def-body walk never sees.
    private def seed_indexed_ivar_types
      type_name = @current_type_name
      return unless type_name
      return unless type = @query.find_type_info(type_name)

      unless class_method_context?
        type.ivar_initializers.try &.each_key do |name|
          @instance_var_types[name] ||= @query.backing_ivar_types(type_name, name)
        end
        type.ivars.each do |name, type_names|
          next if (existing = @instance_var_types[name]?) && !existing.empty?
          @instance_var_types[name] = type_names.flat_map { |raw| resolve_type_names(raw, namespace: type.name) }.uniq
        end
      end
      type.class_vars.each do |name, type_names|
        next if (existing = @class_var_types[name]?) && !existing.empty?
        @class_var_types[name] = type_names.flat_map { |raw| resolve_type_names(raw, namespace: type.name) }.uniq
      end
    end

    private def process_initialize_defs(ast : Crystal::ASTNode)
      return unless type_body = @current_type_body
      statements = type_body.is_a?(Crystal::Expressions) ? type_body.expressions : {type_body}
      statements.each do |definition|
        next unless definition.is_a?(Crystal::Def) && definition.name == "initialize" && !definition.receiver

        saved_local_types = @local_types.dup
        saved_exact_locals = @exact_locals.dup
        begin
          @local_types.clear
          @exact_locals.clear
          seed_arg_types(definition, ast)
          process_node(definition.body, apply_cursor_bounds: false)
        ensure
          @local_types = saved_local_types
          @exact_locals = saved_exact_locals
        end
      end
    end

    protected def self.qualify_type_name(name : String, parent_type_name : String?) : String
      Lightweight.qualify_type_name(name, parent_type_name)
    end

    private def contains_cursor?(node : Crystal::ASTNode)
      # A named argument's location covers its name only (`args: expr`):
      # the value's span decides containment.
      if node.is_a?(Crystal::Arg)
        if value = node.default_value
          return contains_cursor?(value)
        end
      elsif node.is_a?(Crystal::NamedArgument)
        return contains_cursor?(node.value)
      elsif node.is_a?(Crystal::ProcLiteral)
        return true if contains_cursor?(node.def.body)
      end

      start_loc = node.location
      end_loc = node.end_location
      if !end_loc && node.is_a?(Crystal::Call) && (nloc = node.name_location)
        end_loc = Crystal::Location.new(nloc.filename, nloc.line_number, nloc.column_number + node.name.size)
      end
      end_loc ||= start_loc
      return false unless start_loc && end_loc

      compare_position(start_loc.line_number, start_loc.column_number, @line, @column) <= 0 &&
        compare_position(end_loc.line_number, end_loc.column_number, @line, @column) >= 0
    end

    # `&.map { ... }` chains parse as a call whose block has no end
    # location (the nested call carries it): fall back to the block's
    # body so cursor containment still descends into the chain.
    private def block_contains_cursor?(block : Crystal::Block)
      contains_cursor?(block) || contains_cursor?(block.body)
    end

    private def before_cursor?(node : Crystal::ASTNode)
      end_loc = node.end_location || node.location
      return false unless end_loc

      compare_position(end_loc.line_number, end_loc.column_number, @line, @column) < 0
    end

    private def starts_before_or_at_cursor?(node : Crystal::ASTNode)
      start_loc = node.location
      return false unless start_loc

      compare_position(start_loc.line_number, start_loc.column_number, @line, @column) <= 0
    end

    private def compare_position(line_a : Int32, col_a : Int32, line_b : Int32, col_b : Int32)
      return line_a <=> line_b unless line_a == line_b
      col_a <=> col_b
    end
  end
end

require "./conditional_flow"
require "./case_flow"
require "./yield_inference"
require "./inference_block_arguments"

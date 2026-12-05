require "compiler/crystal/syntax"
require "./type_utils"
require "./query"

module Crystalline::Lightweight
  class Inference
    getter local_types = {} of String => Array(String)
    getter instance_var_types = {} of String => Array(String)
    getter class_var_types = {} of String => Array(String)
    @exact_locals = {} of String => Set(String)
    getter current_def : Crystal::Def?
    getter current_type_name : String?
    getter? class_method_context = false
    @current_type_body : Crystal::ASTNode? = nil
    getter ast : Crystal::ASTNode? = nil
    @assignment_at_cursor : {String, Array(String)}? = nil
    @exact_assignment_at_cursor : {String, Set(String)}? = nil
    @pending_call_sites : Hash(Crystal::Def, Array(Crystal::Call))? = nil
    @pending_caller : Crystal::Def? = nil
    @pending_definition : Crystal::Def? = nil
    @pending_untyped : Array(Crystal::Arg)? = nil
    @pending_types : Hash(String, Array(String))? = nil
    @pending_exact_types : Hash(String, Set(String))? = nil
    @pending_virtual_types : Hash(String, Set(String))? = nil
    @visiting_same_file_defs = Set(UInt64).new

    def self.for(source : String, line : Int32, column : Int32, query : Query) : self?
      new(source, line, column, query).run
    end

    def initialize(@source : String, @line : Int32, @column : Int32, @query : Query)
    end

    def run : self?
      parser = Crystal::Parser.new(@source)
      parser.wants_doc = false
      ast = parser.parse
      @ast = ast

      locate_context(ast)
      if current_def = @current_def
        seed_arg_types(current_def, ast)
        seed_type_vars_from_summary
        seed_indexed_ivar_types
        process_initialize_defs(ast) unless class_method_context? || current_def.name == "initialize"
        # Class-level statements before the cursor's def (constants like
        # `ACCESSOR_MACROS = %w[...]`, ivar assignments) also seed the
        # visible state: walk the type body without entering other defs.
        if type_body = @current_type_body
          process_node(type_body, apply_cursor_bounds: true)
        end
        process_node(current_def.body)
      elsif @current_type_name
        # The cursor sits directly in a type body, not inside a def: seed
        # ivar types from the index (and from initialize arguments) so
        # `@ivar.` receivers resolve before any method is entered.
        seed_type_vars_from_summary
        process_initialize_defs(ast) unless class_method_context?
        process_node(@current_type_body.not_nil!, apply_cursor_bounds: true)
      else
        # Top-level code with no enclosing def: infer from the expressions
        # that appear before the cursor.
        process_node(ast)
      end
      self
    rescue Crystal::SyntaxException
      nil
    end

    def types_for(name : String, *, at_cursor = false) : Array(String)
      types = if at_cursor && (assignment = @assignment_at_cursor) && assignment[0] == name
                assignment[1]
              else
                @local_types[name]? || [] of String
              end
      normalized_types(types)
    end

    def exact_types_for(name : String, *, at_cursor = false) : Set(String)
      exact = if at_cursor && (assignment = @exact_assignment_at_cursor) && assignment[0] == name
                assignment[1]
              else
                @exact_locals[name]?
              end
      exact ? exact.map(&.lchop("::")).to_set : Set(String).new
    end

    def exact_receiver_types(node : Crystal::ASTNode) : Set(String)
      exact_types(node).map(&.lchop("::")).to_set
    end

    def types_for_instance_var(name : String) : Array(String)
      # Recorded types may carry unions (`URI?`, `URI | ::Nil`): expand
      # them so receiver lookups see plain, known type names.
      normalized_types(@instance_var_types[name]? || [] of String)
    end

    # Ivar reads without a recorded assignment still resolve when the
    # enclosing type declares the ivar through an accessor-with-initializer
    # (`getter local_types = {} of String => Array(String)`): the index
    # records the getter method, so fall back to its return type.
    def instance_var_types_for(name : String) : Array(String)
      local_types = types_for_instance_var(name)
      return local_types unless local_types.empty?

      if type_name = @current_type_name
        inherited = @query.instance_var_types_for(type_name, name)
        return inherited unless inherited.empty?
        @query.methods_for(type_name, class_method: class_method_context?).each do |method|
          if method.name == name.lchop('@') && (return_type = method.return_type)
            return resolve_type_names(TypeUtils.expand_type_names(return_type))
          end
        end
      end
      [] of String
    end

    def class_var_types_for(name : String) : Array(String)
      local_types = types_for_class_var(name)
      return local_types unless local_types.empty?

      if type_name = @current_type_name
        @query.methods_for(type_name, class_method: true).each do |method|
          if method.name == name.lchop("@@") && (return_type = method.return_type)
            return resolve_type_names(TypeUtils.expand_type_names(return_type))
          end
        end
      end
      [] of String
    end

    def types_for_class_var(name : String) : Array(String)
      normalized_types(@class_var_types[name]? || [] of String)
    end

    def self_types : {Array(String), Bool}
      if type_name = @yield_receiver || @current_type_name
        {[type_name], class_method_context?}
      else
        {[] of String, false}
      end
    end

    def receiver_types(node : Crystal::ASTNode) : Array(String)
      normalized_types(infer_types(node))
    end

    private def normalized_types(types : Array(String)) : Array(String)
      types.flat_map { |type| TypeUtils.expand_type_names(type) }.map(&.lchop("::")).uniq
    end

    def class_receiver?(node : Crystal::ASTNode?) : Bool
      return class_method_context? if !node || (node.is_a?(Crystal::Var) && node.name == "self")
      return false unless name = type_expression_name(node)
      @query.find_type_info(name).try(&.kind) != TypeKind::Constant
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
        @instance_var_types[target.name] = types
      when Crystal::ClassVar
        @class_var_types[target.name] = types
      end
    end

    private def process_node(node : Crystal::ASTNode, *, apply_cursor_bounds = true)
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
          if node.is_a?(Crystal::Assign) && target.is_a?(Crystal::Var) && (location = target.location) &&
             location.line_number == @line && location.column_number == @column
            state = current_state
            @assignment_at_cursor = {target.name, infer_types(value)}
            @exact_assignment_at_cursor = {target.name, exact_types(value)}
            restore_state(state)
            return
          end
          if contains_cursor?(value)
            process_node(value, apply_cursor_bounds: true)
            return
          end
          return unless before_cursor?(node)
        end

        process_node(value, apply_cursor_bounds: apply_cursor_bounds) if node.is_a?(Crystal::OpAssign) || value.is_a?(Crystal::Assign)
        exact = target.is_a?(Crystal::Var | Crystal::Path) ? exact_types(value) : nil
        record_assignment_types(target, infer_types(value), exact)
      when Crystal::And, Crystal::Or
        # `cond && (x = expr)` assigns inside the condition: process both
        # operands so the assignment is recorded like any other statement.
        # (Parenthesized expressions are plain `Expressions` nodes.)
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_node(node.left, apply_cursor_bounds: apply_cursor_bounds)
        process_node(node.right, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::TypeDeclaration
        # `@pending : Array({String, Int32}) = ...` — an ivar/cvar declared
        # with a restriction (and often an initializer). Type it from the
        # initializer when present, falling back to the restriction. A
        # nil-only initializer (`@cache : Hash(...)? = nil`) still carries
        # the restriction's real type.
        if apply_cursor_bounds
          if value = node.value
            if contains_cursor?(value)
              # The cursor sits inside the initializer (e.g. a block value
              # like `Thread.new do ... end`): descend so locals assigned
              # in the block type, then record the declaration itself.
              process_node(value, apply_cursor_bounds: apply_cursor_bounds)
            end
          end
        end
        types = node.value.try { |value| infer_types(value) } || [] of String
        exact = node.var.is_a?(Crystal::Var) ? (node.value.try { |value| exact_types(value) } || Set(String).new) : Set(String).new
        if node.declared_type
          restriction_types = resolve_type_names(node.declared_type.to_s)
          if types.empty? || (types.all?(&.==("Nil")) && restriction_types.any?)
            types = restriction_types
            exact = Set(String).new
          end
        end
        return if types.empty?

        case var = node.var
        when Crystal::Var
          set_local_types(var.name, types, exact)
        when Crystal::InstanceVar
          @instance_var_types[var.name] = types
        when Crystal::ClassVar
          @class_var_types[var.name] = types
        end
      when Crystal::MultiAssign
        if apply_cursor_bounds && node.values.any? { |value| contains_cursor?(value) }
          node.values.each do |value|
            process_node(value, apply_cursor_bounds: true) if contains_cursor?(value)
          end
          return
        end

        return unless !apply_cursor_bounds || before_cursor?(node)

        assign_multi_types(node)
      when Crystal::TupleLiteral
        # A tuple literal as a statement (`{ query.top_level_methods.select
        # {...}.flat_map {...}, false }`): descend into the elements so a
        # cursor inside a chain nested in the tuple still seeds block args.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.elements.each do |element|
          break if apply_cursor_bounds && !starts_before_or_at_cursor?(element)
          process_node(element, apply_cursor_bounds: apply_cursor_bounds)
        end
      when Crystal::Call
        # The untyped-arg seed's pending call sites live inside this
        # caller: infer their values with the state at the call (one
        # bounded walk per caller instead of one per call site).
        if pending = @pending_call_sites
          if (current_caller = @pending_caller) && (pending_calls = pending[current_caller]?)
            if pending_calls.includes?(node) && (definition_p = @pending_definition) && (untyped_p = @pending_untyped) &&
               (types_p = @pending_types) && (exact_p = @pending_exact_types) && (virtual_p = @pending_virtual_types)
              collect_call_site_value_types(node, definition_p, untyped_p, types_p, exact_p, virtual_p)
            end
          end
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
      when Crystal::If
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_conditional(node.cond, node.then, node.else, then_truthy: true, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Unless
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_conditional(node.cond, node.then, node.else, then_truthy: false, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Case
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_case(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::ProcLiteral
        # `walker = ->(current : Crystal::ASTNode, ...) do ... end`:
        # seed the parameter restrictions and walk the body like a def.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        proc_def = node.def
        proc_def.args.each do |arg|
          next unless restriction = arg.restriction
          set_local_types(arg.name, resolve_type_names(restriction.to_s))
        end
        process_node(proc_def.body, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::UninitializedVar
        return unless !apply_cursor_bounds || before_cursor?(node)

        if var = node.var.as?(Crystal::Var)
          set_local_types(var.name, [node.declared_type.to_s])
        end
      when Crystal::While
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_loop(node.cond, node.body, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Until
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_loop(node.cond, node.body, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Select
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.whens.each do |when_node|
          when_node.conds.each { |cond| process_node(cond, apply_cursor_bounds: apply_cursor_bounds) }
          process_node(when_node.body, apply_cursor_bounds: apply_cursor_bounds)
        end
        node.else.try { |else_node| process_node(else_node, apply_cursor_bounds: apply_cursor_bounds) }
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
        return unless !apply_cursor_bounds || before_cursor?(node)
      end
    end

    def infer_types(node : Crystal::ASTNode) : Array(String)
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
        [node.declared_type.to_s]
      when Crystal::ProcLiteral
        # `x = ->(a : T, b : U) do ... end` — the literal's signature
        # names the proc type, so proc-typed locals resolve. The params
        # and body are proc-local: derive the body's value on a saved
        # state so nothing leaks into the enclosing scope.
        proc_def = node.def
        inputs = proc_def.args.compact_map do |arg|
          arg.restriction.try(&.to_s)
        end
        output = proc_literal_output_types(node).first? || "Nil"
        ["Proc(#{inputs.join(", ")}, #{output})"]
      when Crystal::ProcPointer
        # `x.try &->URI.parse(String)` — the `&->` form passes a proc
        # pointer (not a block): its value is the pointed-to method's
        # return type (`URI.parse` returns `URI`).
        if (object = node.obj) && (type_name = type_expression_name(object))
          if resolved = @query.resolve_type_name(type_name, namespace: @current_type_name)
            @query.methods_named(resolved, node.name, class_method: true).each do |method|
              if (return_type = method.return_type)
                return expanded_return_types(return_type, resolved, method.owner)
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
          if local_types.empty? && (type_name = @current_type_name)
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
      when Crystal::Path, Crystal::Generic
        if type_name = @query.resolve_type_name(node.to_s, namespace: @current_type_name)
          if (type = @query.find_type_info(type_name)) && type.kind == TypeKind::Constant
            type.parent_types.empty? ? [] of String : resolve_type_names([type.parent_types.first], type_name.rpartition("::").first?)
          else
            [type_name]
          end
        else
          [] of String
        end
      when Crystal::NilLiteral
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
      when Crystal::NamedTupleLiteral
        infer_named_tuple_literal_types(node)
      when Crystal::Call
        infer_call_types(node)
      when Crystal::Cast, Crystal::NilableCast
        # `x.as(T)` / `x.as?(T)` are compiler specials that parse as
        # dedicated nodes: the target type names the result.
        target_name = node.to.to_s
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
        # `x = if cond then a else b end` — the value is the branches' merge.
        branch_types = [] of String
        branch_types.concat(node.then.try { |branch| infer_expression_result_types(branch) } || [] of String)
        branch_types.concat(node.else.try { |branch| infer_expression_result_types(branch) } || [] of String)
        branch_types.uniq
      when Crystal::Case
        branch_types = [] of String
        node.whens.each do |when_node|
          branch_types.concat(when_node.body.try { |branch| infer_expression_result_types(branch) } || [] of String)
        end
        branch_types.concat(node.else.try { |branch| infer_expression_result_types(branch) } || [] of String)
        branch_types.uniq
      when Crystal::Or
        infer_or_types(node)
      when Crystal::And
        infer_and_types(node)
      when Crystal::TupleLiteral
        tuple_part_types = node.elements.map do |element|
          element_types = infer_types(element)
          next nil if element_types.empty?
          join_union_types(element_types)
        end
        resolved_parts = tuple_part_types.compact
        return ["Tuple"] if resolved_parts.empty?

        # An unresolvable element drops out of the tuple type rather than
        # collapsing the whole literal: `{a, b, c}` keeps typing `t[0]`
        # when only `b` is unknown.
        ["Tuple(#{resolved_parts.join(", ")})"]
      else
        [] of String
      end
    end

    # The value a proc literal produces when called — its body's last
    # expression on a saved state (the params and body are proc-local and
    # must not leak into the enclosing scope). Used by the `Proc(...)`
    # literal typing and by `x.try &->...` call sites, which yield the
    # proc's result rather than the proc itself.
    private def proc_literal_output_types(node : Crystal::ProcLiteral) : Array(String)
      saved_state = current_state
      begin
        node.def.args.each do |arg|
          next unless restriction = arg.restriction
          set_local_types(arg.name, resolve_type_names(restriction.to_s))
        end
        infer_expression_result_types(node.def.body)
      ensure
        restore_state(saved_state)
      end
    end

    private def assign_multi_types(node : Crystal::MultiAssign)
      value_types = if node.values.size == 1
                      destructured_value_types(node.values.first)
                    else
                      node.values.flat_map { |value| [infer_types(value)] }
                    end
      value_exact = if node.values.size == 1
                      if tuple = node.values.first.as?(Crystal::TupleLiteral)
                        tuple.elements.map { |element| exact_types(element) }
                      else
                        [] of Set(String)
                      end
                    else
                      node.values.map { |value| exact_types(value) }
                    end

      node.targets.each_with_index do |target, index|
        next unless types = value_types[index]?
        next if types.empty?

        case target
        when Crystal::Var
          resolved_types = types.map { |type_name|
            @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
          }.uniq
          resolved_exact = (value_exact[index]? || Set(String).new).map { |type_name|
            @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
          }.to_set
          set_local_types(target.name, resolved_types, resolved_exact)
        when Crystal::InstanceVar
          @instance_var_types[target.name] = types
        when Crystal::ClassVar
          @class_var_types[target.name] = types
        end
      end
    end

    private def process_call(node : Crystal::Call, *, apply_cursor_bounds : Bool)
      # Indexed ivar assignment (`@cache[key] = value`) parses as a `[]=`
      # call: the ivar itself is still typed by the assigned value.
      if node.name == "[]=" && (obj = node.obj).is_a?(Crystal::InstanceVar)
        if value = node.args.last?
          types = infer_types(value)
          @instance_var_types[obj.name] = types unless types.empty?
        end
      end

      if apply_cursor_bounds
        if object = node.obj
          if contains_cursor?(object)
            process_node(object, apply_cursor_bounds: true)
            return
          end
        end

        (node.args + (node.named_args || [] of Crystal::NamedArgument)).each do |arg|
          if contains_cursor?(arg)
            process_node(arg, apply_cursor_bounds: true)
            return
          end
        end
      end

      block = node.block
      return unless block
      # A block before the cursor still assigns locals/ivars the cursor can
      # see; only a block *after* the cursor is out of scope.
      return unless block_contains_cursor?(block) || before_cursor?(node)

      saved_local_types = @local_types.dup
      saved_exact_locals = @exact_locals.dup
      seeded_arg_names = seed_block_arg_types(node, block)
      process_node(block.body, apply_cursor_bounds: apply_cursor_bounds)
      unless block_contains_cursor?(block)
        seeded_arg_names.each do |name|
          @local_types.delete(name)
          @exact_locals.delete(name)
        end
        @exact_locals = merge_branch_exact_types(saved_local_types, saved_local_types, @local_types, saved_exact_locals, saved_exact_locals, @exact_locals)
        @local_types = saved_local_types.merge(@local_types) { |_, old_value, new_value| old_value | new_value }
      end
    end

    private def seed_block_arg_types(node : Crystal::Call, block : Crystal::Block, object_types : Array(String)? = nil) : Array(String)
      return [] of String if block.args.empty?

      arg_types = block_argument_types(node, object_types)
      self_exact = if (node.name == "tap" || node.name == "try") && (obj = node.obj)
                     exact_types(obj).reject(&.==("Nil")).to_set
                   else
                     Set(String).new
                   end

      if block.args.size > arg_types.size
        if first = arg_types.first?
          if first.size == 1
            if tuple_parts = TypeUtils.tuple_element_types(first.first)
              arg_types = tuple_parts
            end
          end
        end
      end

      names = [] of String
      block.args.each_with_index do |arg, index|
        types = arg_types[index]? || [] of String
        if arg.name.empty?
          if unpacked = block.unpacks.try(&.[index]?)
            sub_names = unpacked.expressions.compact_map { |exp| exp.as?(Crystal::Var).try(&.name) }
            element_types = types.flat_map { |type_name| TypeUtils.tuple_element_types(type_name) || [] of Array(String) }
            sub_names.each_with_index do |sub_name, sub_index|
              set_local_types(sub_name, element_types[sub_index]? || [] of String)
              names << sub_name
            end
          end
        else
          set_local_types(arg.name, types, index == 0 ? self_exact : nil)
          names << arg.name
        end
      end
      names
    end

    private def block_argument_types(node : Crystal::Call, object_types : Array(String)? = nil) : Array(Array(String))
      # A bare call (`each_direct_def(...) do |definition|`) resolves on
      # the enclosing type: fall back to the self types as the receiver.
      # The caller usually already typed the receiver (chains re-enter the
      # sub-chain here otherwise): reuse it when passed.
      object_types = object_types || (node.obj.try { |object| infer_types(object) } || self_types[0])
      # The receiver type may be a union string (`Array(T) | ::Nil`):
      # split it so each branch is matched structurally below.
      object_types = normalized_types(object_types)

      # The accumulator/object types depend on the call arguments, not
      # just the receiver: these two stay name-keyed (the declaration
      # `& : (U, T) -> U` cannot express the memo's type).
      if node.name == "reduce"
        return reduce_block_argument_types(node, object_types)
      end

      if node.name == "each_with_object"
        element_types = array_block_argument_types(object_types).first?
        memo_types = node.args.first?.try { |arg| infer_types(arg) } || [] of String
        return [] of Array(String) if element_types.nil? || memo_types.empty?
        return [element_types, memo_types]
      end

      if node.name == "tap"
        return [] of Array(String) if object_types.empty?
        non_nil_types = object_types.reject(&.==("Nil")).uniq
        return non_nil_types.empty? ? [] of Array(String) : [non_nil_types]
      end

      # `each_with_index(offset = 0, &)` / `each_char_with_index(offset = 0, &)`
      # are declared without a block restriction: their shape cannot be
      # derived, so they stay name-keyed.
      if node.name == "each_with_index" || node.name == "each_char_with_index"
        element_types = if node.name == "each_char_with_index"
                          char_types_for(object_types)
                        else
                          array_block_argument_types(object_types).first?
                        end
        return [] of Array(String) unless element_types
        return [element_types, ["Int32"]]
      end

      # `each_char(&)` on String yields Char.
      if node.name == "each_char"
        char_types = char_types_for(object_types)
        return [] of Array(String) unless char_types
        return [char_types]
      end

      # Structural: yield contracts derived from the method's own block
      # restriction (`map(& : T -> U)` on an element receiver yields the
      # element). Covers each/map/select/reject/find/compact_map/flat_map/
      # index_by/group_by/map_with_index/each_key/each_value and any
      # other stdlib method whose declaration carries the shape.
      class_method = class_receiver?(node.obj)
      inputs = [] of Array(String)
      object_types = ["::"] if !node.obj && object_types.empty?
      object_types.each do |receiver|
        selected = @query.applicable_block_methods(receiver, node, class_method: class_method) { |arg| infer_types(arg) }
        selected.each do |method|
          types_by_position = if body = method.yield_body
                                inferred_yield_inputs(body, receiver, method, node, class_method)
                              else
                                contract_block_inputs(receiver, method)
                              end
          types_by_position.each_with_index do |types, i|
            if previous = inputs[i]?
              inputs[i] = previous | types
            else
              inputs << types
            end
          end
        end
      end
      inputs
    end

    private def contract_block_inputs(receiver : String, method : MethodInfo) : Array(Array(String))
      effective_method = method
      input_namespace = method.owner
      if (restriction = method.block_restriction) && !restriction.includes?("->") &&
         TypeUtils.generic_type_arguments(restriction, "Proc", nil).nil?
        if expanded = @query.resolve_alias_target(restriction, namespace: method.owner)
          target_restriction, alias_ns = expanded
          effective_method = method.copy_with(block_restriction: target_restriction)
          input_namespace = alias_ns || method.owner
        end
      end

      Contracts.derive(receiver, effective_method).each do |contract|
        case contract.kind
        when .yield_self?
          return contract.types.map { |input| expanded_return_types(input, receiver, input_namespace) }
        when .yield_element?, .yield_element_with_index?
          if elements = TypeUtils.enumerable_element_types(receiver)
            return contract.kind.yield_element? ? [elements] : [elements, ["Int32"]]
          elsif (single = contract.types.first?) && @query.find_type_info(single)
            resolved = expanded_return_types(single, receiver, input_namespace)
            return contract.kind.yield_element? ? [resolved] : [resolved, ["Int32"]]
          end
        when .yield_key?, .yield_value?, .yield_key_value?
          keys = TypeUtils.hash_key_types(receiver)
          values = TypeUtils.hash_value_types(receiver)
          return [keys] if keys && contract.kind.yield_key?
          return [values] if values && contract.kind.yield_value?
          return [keys, values] if keys && values
        end
      end
      [] of Array(String)
    end

    private def array_block_argument_types(object_types : Array(String)) : Array(Array(String))
      return [] of Array(String) if object_types.empty?

      element_types = object_types.flat_map { |type_name| TypeUtils.array_element_types(type_name) || [] of String }.uniq
      element_types.empty? ? [] of Array(String) : [element_types]
    end

    # `each_char`-family methods on a String receiver yield Char (and
    # Int32 for the indexed forms): the declarations use a bare `&`, so
    # the yield shape is name-keyed.
    private def char_types_for(object_types : Array(String)) : Array(String)?
      return nil unless object_types.any?(&.==("String"))
      ["Char"]
    end

    private def reduce_block_argument_types(node : Crystal::Call, object_types : Array(String)) : Array(Array(String))
      element_types = object_types.flat_map { |type_name| TypeUtils.array_element_types(type_name) || [] of String }.uniq
      return [] of Array(String) if element_types.empty?

      accumulator_types = if memo = node.args.first?
                            memo_types = infer_types(memo)
                            memo_types.empty? ? element_types : memo_types
                          else
                            element_types
                          end
      return [] of Array(String) if accumulator_types.empty?

      [accumulator_types.uniq, element_types]
    end

    private def destructured_value_types(node : Crystal::ASTNode) : Array(Array(String))
      case node
      when Crystal::TupleLiteral
        node.elements.map { |element| infer_types(element) }
      else
        infer_types(node).flat_map do |type_name|
          if tuple_types = TypeUtils.tuple_element_types(type_name)
            tuple_types
          else
            [] of Array(String)
          end
        end
      end
    end

    private def infer_or_types(node : Crystal::Or) : Array(String)
      left_types = infer_types(node.left)
      right_types = infer_types(node.right)

      (left_types.reject(&.==("Nil")) + right_types).uniq
    end

    private def infer_and_types(node : Crystal::And) : Array(String)
      left_types = infer_types(node.left)
      right_types = infer_types(node.right)
      nil_types = left_types.select(&.==("Nil"))

      (nil_types + right_types).uniq
    end

    def applicable_methods(methods : Array(MethodInfo), receiver : String, call : Crystal::Call)
      @query.applicable_methods(methods, receiver, call) { |arg| infer_types(arg) }
    end

    def method_return_types(method : MethodInfo, call : Crystal::Call, receiver : String) : Array(String)
      if method.returns_block
        if block = call.block
          return infer_block_result_types(call, block, [receiver])
        elsif block_arg = call.block_arg
          return proc_literal_output_types(block_arg) if block_arg.is_a?(Crystal::ProcLiteral)
          return infer_types(block_arg) if block_arg.is_a?(Crystal::ProcPointer)
          return infer_types(block_arg).flat_map do |type|
            output = TypeUtils.generic_type_arguments(type, "Proc", nil).try(&.last?)
            output ? TypeUtils.expand_type_names(output) : [] of String
          end.uniq
        end
      end
      return_type = method.return_type
      return [] of String unless return_type
      type_vars = unbound_call_type_vars(method, call, receiver)
      unless type_vars.empty?
        bindings = infer_free_var_bindings(method, call, type_vars)
        return_type = TypeUtils.substitute_generic_params(return_type, bindings) unless bindings.empty?
      end
      return [] of String unless return_type = TypeUtils.substitute_free_vars(return_type, method.free_vars, receiver)
      expanded_return_types(return_type, receiver, method.owner)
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

    private def infer_free_var_bindings(method : MethodInfo, call : Crystal::Call, type_vars : Array(String)) : Hash(String, String)
      bindings = {} of String => Array(String)
      call.args.each_with_index do |actual, i|
        break if actual.is_a?(Crystal::Splat) || actual.is_a?(Crystal::DoubleSplat)
        bind_arg_type_vars(method.argument_for(i, nil), actual, type_vars, bindings)
      end
      call.named_args.try &.each do |named|
        bind_arg_type_vars(method.argument_for(0, named.name), named.value, type_vars, bindings)
      end
      bindings.transform_values { |types| types.uniq.join(" | ") }
    end

    private def bind_arg_type_vars(formal : ArgInfo?, actual : Crystal::ASTNode, type_vars : Array(String), bindings : Hash(String, Array(String))) : Nil
      return unless formal && (restriction = formal.restriction)
      actual_types = infer_types(actual)
      match_type_vars(restriction, actual_types, type_vars, bindings) unless actual_types.empty?
    end

    private def match_type_vars(pattern : String, actual_types : Array(String), type_vars : Array(String), bindings : Hash(String, Array(String))) : Nil
      normalized = pattern.strip.lchop("::")
      return ((bindings[normalized] ||= [] of String).concat(actual_types); nil) if type_vars.includes?(normalized)

      parts = TypeUtils.expand_type_names(normalized).map(&.lchop("::"))
      if parts.size > 1
        if parts.includes?("Nil")
          non_nil_p, non_nil_a = parts.reject(&.==("Nil")), actual_types.reject(&.==("Nil"))
          match_type_vars(non_nil_p.first, non_nil_a, type_vars, bindings) if non_nil_p.size == 1 && !non_nil_a.empty?
        end
        return
      end

      if normalized.starts_with?('{') && normalized.ends_with?('}')
        p_args = TypeUtils.split_top_level(normalized[1...-1], ',')
        actual_types.each do |actual|
          if t_parts = TypeUtils.tuple_element_types(actual)
            p_args.zip(t_parts) { |p, a| match_type_vars(p, a, type_vars, bindings) } if t_parts.size == p_args.size
          end
        end
      elsif (open = normalized.index('(')) && normalized.ends_with?(')')
        p_base, p_args = normalized[0, open], TypeUtils.split_top_level(normalized[open + 1...-1], ',')
        actual_types.each do |actual|
          a = actual.strip.lchop("::")
          next unless (a_open = a.index('(')) && a.ends_with?(')') && a[0, a_open] == p_base
          a_args = TypeUtils.split_top_level(a[a_open + 1...-1], ',')
          p_args.zip(a_args) { |p, arg| match_type_vars(p, TypeUtils.expand_type_names(arg), type_vars, bindings) } if a_args.size == p_args.size
        end
      end
    end

    def super_method(node : Crystal::Call) : MethodInfo?
      return unless node.super? && (definition = @current_def)
      return unless node.name_location.try(&.between?(definition.location, definition.end_location))
      owner = (receiver = definition.receiver).is_a?(Crystal::Path) ? type_expression_name(receiver) : @current_type_name
      return unless owner
      call = super_call_arguments(node, definition)
      method = @query.match_super(owner, definition.name, class_method_context?, call) { |arg| super_argument_types(arg) }
      return unless method
      types = if arg = method.returned_argument(call)
                super_argument_types(arg)
              else
                method_return_types(method, call, owner)
              end
      result = if types.empty?
                 @query.instantiated_super_return(owner, class_method_context?, method, call) { |arg| super_argument_types(arg) }
               else
                 types.join(" | ")
               end
      method.copy_with(return_type: result)
    end

    private def super_argument_types(arg : Crystal::ASTNode) : Array(String)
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
      if node.name == "new"
        target_type = if object = node.obj
                        type_expression_name(object)
                      elsif class_method_context?
                        @yield_receiver || @current_type_name
                      end
        if target_type && @query.find_type(target_type)
          found = @query.methods_named(target_type, "new", class_method: true)
          unless found.empty?
            types = applicable_methods(found, target_type, node).flat_map { |method| method_return_types(method, node, target_type) }.uniq
            return types unless types.empty?
          end
          return [target_type]
        end
      end

      # The receiver's types are the base of every path below: compute
      # them once. Re-inferring per path made long block-carrying chains
      # (`a.map {...}.reject {...}.select {...}`) re-type the whole
      # sub-chain at every level — quadratic-to-exponential per request.
      receiver_node = Lightweight.call_receiver(node)
      object_types = receiver_node.try { |object| receiver_types(object) } || [] of String

      # A class-method call on a type path (`Inference.for(...)`,
      # `Project.best_fit_for_file`): resolve the type against the
      # enclosing namespace and look up the class method's return type.
      if node.name != "new" && (object = node.obj) && (resolved = type_expression_name(object))
        found = @query.methods_named(resolved, node.name, class_method: true)
        types = applicable_methods(found, resolved, node).flat_map { |method| method_return_types(method, node, resolved) }
        return types.uniq unless types.empty?
      end

      if object = node.obj
        block_types = infer_block_call_types(node, object_types)
        return block_types unless block_types.empty?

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
                      found = @query.methods_named(type_name, node.name, class_method: false) +
                              @query.methods_named(type_name, node.name, class_method: true)
                      applicable_methods(found, type_name, node)
                    end
          type_returns = [] of String
          methods.each do |method|
            type_returns.concat(method_return_types(method, node, type_name))
          end
          if type_returns.empty? && !binary_arg_types && @query.abstract_or_module?(type_name)
            dispatched = @query.dispatch_methods(type_name, node.name, class_method: false) do |candidates, owner|
              applicable_methods(candidates, owner, node)
            end
            dispatched.each do |method|
              type_returns.concat(method_return_types(method, node, method.owner))
            end
          end
          return_types.concat(type_returns)
        end
      else
        if type_name = @yield_receiver || @current_type_name
          found = @query.methods_named(type_name, node.name, class_method: class_method_context?)
          applicable_methods(found, type_name, node).each do |method|
            return_types.concat(method_return_types(method, node, type_name))
          end
          if return_types.empty? && !class_method_context? && @query.abstract_or_module?(type_name)
            dispatched = @query.dispatch_methods(type_name, node.name, class_method: false) do |candidates, owner|
              applicable_methods(candidates, owner, node)
            end
            dispatched.each do |method|
              return_types.concat(method_return_types(method, node, method.owner))
            end
          end
        end

        @query.top_level_methods.each do |method|
          if method.name == node.name && (return_type = method.return_type)
            return_types.concat(resolve_type_names(TypeUtils.expand_type_names(return_type)))
          end
        end

        # A same-file self-call whose def declares no return type
        # (`operator = preceding_period(...)` ending in a `find`): infer
        # the def body's last expression.
        if return_types.empty?
          if def_node = find_same_file_def(node.name)
            return_types.concat(same_file_def_last_expression_types(def_node))
          end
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

      # Unknown block-taking method (`@mutex.synchronize { ... }`): Crystal
      # yields return the block's value, so when the index records no
      # return type at all, fall back to the block's inferred result.
      if return_types.empty? && (block = node.block)
        return_types.concat(infer_block_result_types(node, block))
      end

      return_types.uniq
    end

    # The def body's last expression's types, after processing the preceding
    # statements so locals (a `spans` accumulator) are typed. The callee's
    # locals must not leak into the caller's scope: the whole walk runs on a
    # saved state that is restored before returning.
    private def same_file_def_last_expression_types(def_node : Crystal::Def) : Array(String)
      return [] of String unless @visiting_same_file_defs.add?(def_node.object_id)
      body = def_node.body
      # `begin ... rescue ... ensure` bodies (compile's channel dance):
      # the value is the body's last expression.
      body = body.body if body.is_a?(Crystal::ExceptionHandler)
      saved_state = current_state
      begin
        if body.is_a?(Crystal::Expressions) && body.expressions.any?
          body.expressions[0...-1].each do |expression|
            process_node(expression, apply_cursor_bounds: false)
          end
          infer_expression_result_types(body.expressions.last)
        else
          infer_expression_result_types(body)
        end
      ensure
        restore_state(saved_state)
        @visiting_same_file_defs.delete(def_node.object_id)
      end
    end

    # Finds the first same-file def matching `name` (any enclosing type):
    # used to infer the return of self-calls whose defs omit the return
    # type restriction.
    private def find_same_file_def(name : String) : Crystal::Def?
      return nil unless ast = @ast

      found = nil.as(Crystal::Def?)
      finder = uninitialized Proc(Crystal::ASTNode, Nil)
      finder = ->(node : Crystal::ASTNode) do
        case node
        when Crystal::Def
          # The last overload wins: `compile`'s first overload just
          # delegates to the second, whose body carries the value.
          found = node if node.name == name && !node.receiver
        when Crystal::Expressions
          node.expressions.each { |expression| finder.call(expression) }
        when Crystal::ClassDef, Crystal::ModuleDef
          finder.call(node.body)
        when Crystal::VisibilityModifier
          finder.call(node.exp)
        end
      end
      finder.call(ast)
      found
    end

    private def resolve_type_names(type_names : Array(String), namespace : String? = @current_type_name) : Array(String)
      type_names.map do |type_name|
        @query.resolve_type_name_deep(type_name, namespace)
      end
    end

    private def type_expression_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Path, Crystal::Generic
        @query.resolve_type_name(node.to_s, namespace: @current_type_name)
      else
        nil
      end
    end

    private def infer_block_call_types(node : Crystal::Call, object_types : Array(String)) : Array(String)
      block = node.block
      return [] of String unless block

      contracts = object_types.flat_map { |type_name| @query.method_contracts_for(type_name, node.name) }.uniq
      return [] of String unless contracts.any?(&.result_shape)

      block_result_types = infer_block_result_types(node, block, object_types)
      return [] of String if block_result_types.empty?

      apply_block_result_contracts(contracts, block_result_types, object_types)
    end

    private def apply_block_result_contracts(contracts : Array(MethodContract), block_result_types : Array(String), object_types : Array(String)) : Array(String)
      receiver_element_types = enumerable_element_types_for(object_types)
      result_types = [] of String

      contracts.each do |contract|
        next unless result_shape = contract.result_shape

        case result_shape
        when .array_of_block_result?
          result_types << "Array(#{join_union_types(block_result_types)})"
        when .array_of_compact_block_result?
          compact_types = block_result_types.reject(&.==("Nil")).uniq
          result_types << "Array(#{join_union_types(compact_types)})" unless compact_types.empty?
        when .array_of_flattened_block_result?
          flattened_types = block_result_types.flat_map do |type_name|
            TypeUtils.array_element_types(type_name) || [type_name]
          end.uniq
          result_types << "Array(#{join_union_types(flattened_types)})" unless flattened_types.empty?
        when .hash_of_block_result_to_receiver_element?
          next if receiver_element_types.empty?
          result_types << "Hash(#{join_union_types(block_result_types)}, #{join_union_types(receiver_element_types)})"
        when .hash_of_block_result_to_receiver_element_array?
          next if receiver_element_types.empty?
          result_types << "Hash(#{join_union_types(block_result_types)}, Array(#{join_union_types(receiver_element_types)}))"
        when .block_result_or_nil?
          result_types.concat((block_result_types + ["Nil"]).uniq)
        end
      end

      result_types.uniq
    end

    private def enumerable_element_types_for(object_types : Array(String)) : Array(String)
      object_types.flat_map do |type_name|
        TypeUtils.enumerable_element_types(type_name) || [] of String
      end.uniq
    end

    private def infer_block_result_types(node : Crystal::Call, block : Crystal::Block, object_types : Array(String)? = nil) : Array(String)
      saved_state = current_state
      begin
        seed_block_arg_types(node, block, object_types)
        infer_expression_result_types(block.body)
      ensure
        restore_state(saved_state)
      end
    end

    private def infer_expression_result_types(node : Crystal::ASTNode) : Array(String)
      case node
      when Crystal::OpAssign
        # `x ||= expr` parses as an OpAssign: same value semantics.
        infer_types(node.value)
      when Crystal::Expressions
        return [] of String if node.expressions.empty?

        node.expressions[0...-1].each do |expression|
          process_node(expression, apply_cursor_bounds: false)
        end
        infer_types(node.expressions.last)
      else
        infer_types(node)
      end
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
          elsif tuple_types = TypeUtils.tuple_element_types(type_name)
            ["Array(#{tuple_types.join(" | ")})"]
          else
            [] of String
          end
        end.uniq
      end

      return_types = [] of String
      object_types.each do |type_name|
        return_types.concat(container_call_types(type_name, node.name))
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
          resolved_types = resolve_type_names(of_type.to_s)
          return ["Array(#{join_union_types(resolved_types)})"] unless resolved_types.empty?
        end
        return ["Array"]
      end

      element_types = node.elements.flat_map { |element| infer_types(element) }.uniq
      return ["Array"] if element_types.empty?

      ["Array(#{join_union_types(element_types)})"]
    end

    private def infer_hash_literal_types(node : Crystal::HashLiteral) : Array(String)
      key_types = node.entries.flat_map { |entry| infer_types(entry.key) }.uniq
      value_types = node.entries.flat_map { |entry| infer_types(entry.value) }.uniq
      if key_types.empty? || value_types.empty?
        # `{} of String => Array(String)` declares the shape on an empty
        # literal: use it so indexed lookups keep the element types.
        if of = node.of
          return ["Hash(#{of.key}, #{of.value})"]
        end
        return ["Hash"]
      end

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
        if tuple_types = TypeUtils.tuple_element_types(type_name)
          return (tuple_types.flatten + ["Nil"]).uniq
        end

        if value_types = TypeUtils.named_tuple_all_value_types(type_name)
          return (value_types + ["Nil"]).uniq
        end
      end

      if tuple_types = TypeUtils.tuple_element_types(type_name)
        case method_name
        when "first"
          return tuple_types.first? || [] of String
        when "last"
          return tuple_types.last? || [] of String
        when "[]"
          # `Tuple#[]`/`[]?` have no indexed return (compiler-inferred):
          # approximate with the union of all elements (+ Nil).
          return tuple_types.flatten.uniq
        when "[]?"
          return (tuple_types.flatten.uniq + ["Nil"]).uniq
        when "first?"
          return ((tuple_types.first? || [] of String) + ["Nil"]).uniq
        when "last?"
          return ((tuple_types.last? || [] of String) + ["Nil"]).uniq
        end
      end

      if value_types = TypeUtils.named_tuple_value_types(type_name, method_name)
        return value_types
      end

      [] of String
    end

    private def join_union_types(type_names : Array(String)) : String
      type_names.uniq.join(" | ")
    end

    private def locate_context(node : Crystal::ASTNode) : Bool
      found = false
      walker = uninitialized Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil)
      walker = ->(current : Crystal::ASTNode, type_name : String?, type_body : Crystal::ASTNode?) do
        case current
        when Crystal::ClassDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
          if contains_cursor?(current.body) || starts_before_or_at_cursor?(current.body)
            # The cursor may sit directly in the type body (not inside a
            # def): remember the enclosing type so ivars still resolve.
            # Only when the cursor is truly inside the body: top-level code
            # after the type must stay in the top-level context.
            if contains_cursor?(current.body)
              @current_type_name = qualified_name
              @current_type_body = current.body
            end
            walker.call(current.body, qualified_name, current.body)
          end
        when Crystal::ModuleDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
          if contains_cursor?(current.body) || starts_before_or_at_cursor?(current.body)
            if contains_cursor?(current.body)
              @current_type_name = qualified_name
              @current_type_body = current.body
            end
            walker.call(current.body, qualified_name, current.body)
          end
        when Crystal::EnumDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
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
            found = true
          end
        when Crystal::VisibilityModifier
          # `private def` / `protected def` wrap the def in a VisibilityModifier.
          walker.call(current.exp, type_name, type_body) if contains_cursor?(current.exp) || starts_before_or_at_cursor?(current.exp)
        when Crystal::If
          walker.call(current.then, type_name, type_body) if contains_cursor?(current.then) || starts_before_or_at_cursor?(current.then)
          walker.call(current.else, type_name, type_body) if contains_cursor?(current.else) || starts_before_or_at_cursor?(current.else)
        when Crystal::Unless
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
      found
    end

    # Walks one macro branch during locate_context. An `{% elsif %}` chain
    # nests as a MacroIf in the else slot: recurse directly on it. A plain
    # branch is raw macro text whose reparse restarts at 1:1, so the cursor
    # is translated into the branch text's coordinates first (the branch
    # node's own location still points at the original file).
    private def walk_macro_if_branch(branch : Crystal::ASTNode?, type_name : String?, type_body : Crystal::ASTNode?, walker : Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil))
      return unless branch
      if branch.is_a?(Crystal::MacroIf)
        walker.call(branch, type_name, type_body)
        return
      end
      return unless contains_cursor?(branch) || starts_before_or_at_cursor?(branch)
      text = macro_branch_text(branch)
      return unless text
      saved_line = @line
      saved_column = @column
      begin
        if location = branch.location
          if @line == location.line_number
            @column = @column - location.column_number + 1
          end
          @line = @line - location.line_number + 1
        end
        walker.call(Crystal::Parser.new(text).parse, type_name, type_body)
      rescue Crystal::SyntaxException
        # A branch may not parse on its own (spliced interpolation): skip.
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
    private def process_loop(cond : Crystal::ASTNode, body : Crystal::ASTNode, *, apply_cursor_bounds : Bool)
      if apply_cursor_bounds && contains_cursor?(cond)
        process_node(cond)
        return
      end

      base_state = current_state

      process_node(cond, apply_cursor_bounds: false)
      process_node(body, apply_cursor_bounds: apply_cursor_bounds)
      return if apply_cursor_bounds && contains_cursor?(body)

      body_state = current_state

      restore_state(base_state)
      @local_types = merge_branch_types(base_state[0], base_state[0], body_state[0])
      @instance_var_types = merge_branch_types(base_state[1], base_state[1], body_state[1])
      @class_var_types = merge_branch_types(base_state[2], base_state[2], body_state[2])
      @exact_locals = merge_branch_exact_types(base_state[0], base_state[0], body_state[0], base_state[3], base_state[3], body_state[3])
    end

    private def process_macro_if(node : Crystal::MacroIf, *, apply_cursor_bounds : Bool)
      process_macro_branch(node.then, apply_cursor_bounds: apply_cursor_bounds)
      process_macro_branch(node.else, apply_cursor_bounds: apply_cursor_bounds)
    end

    # Walks one macro branch's reparsed code. An `{% elsif %}` chain nests
    # as a MacroIf in the else slot: recurse directly on it. The reparse
    # restarts at 1:1 while the cursor is in file coordinates, so it is
    # translated into the branch text's coordinates per branch (the branch
    # node's own location still points at the original file).
    private def process_macro_branch(branch : Crystal::ASTNode?, *, apply_cursor_bounds : Bool)
      return unless branch
      if branch.is_a?(Crystal::MacroIf)
        process_macro_if(branch, apply_cursor_bounds: apply_cursor_bounds)
        return
      end
      text = macro_branch_text(branch)
      return unless text
      saved_line = @line
      saved_column = @column
      begin
        if location = branch.location
          if @line == location.line_number
            @column = @column - location.column_number + 1
          end
          @line = @line - location.line_number + 1
        end
        process_node(Crystal::Parser.new(text).parse, apply_cursor_bounds: apply_cursor_bounds)
      rescue Crystal::SyntaxException
        # A branch may not parse on its own (spliced interpolation): skip.
      ensure
        @line = saved_line
        @column = saved_column
      end
    end

    private def process_exception_handler(node : Crystal::ExceptionHandler, *, apply_cursor_bounds : Bool)
      if !apply_cursor_bounds || contains_cursor?(node.body) || starts_before_or_at_cursor?(node.body)
        process_node(node.body, apply_cursor_bounds: apply_cursor_bounds)
        return if apply_cursor_bounds && contains_cursor?(node.body)
      end

      node.rescues.try &.each do |rescue_clause|
        next unless !apply_cursor_bounds || contains_cursor?(rescue_clause.body)

        saved_local_types = @local_types.dup
        saved_exact_locals = @exact_locals.dup
        begin
          seed_rescue_types(rescue_clause)
          process_node(rescue_clause.body, apply_cursor_bounds: apply_cursor_bounds)
        ensure
          @exact_locals = merge_branch_exact_types(saved_local_types, saved_local_types, @local_types, saved_exact_locals, saved_exact_locals, @exact_locals)
          @local_types = saved_local_types.merge(@local_types) { |_, old_value, new_value| (old_value + new_value).uniq }
        end
        return if apply_cursor_bounds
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
                     types.flat_map { |type| resolve_type_names(type.to_s) }.uniq
                   else
                     [@query.resolve_type_name("Exception", namespace: @current_type_name) || "Exception"]
                   end
      set_local_types(name, type_names) unless type_names.empty?
    end

    # A subject-based `case expr when TypeA, TypeB` narrows the subject
    # to the when-types inside each branch (`case node when Crystal::Def`
    # types `node` as `Crystal::Def` in the branch body), mirroring the
    # if/unless branch merge for the remaining locals.
    private def process_case(node : Crystal::Case, *, apply_cursor_bounds : Bool)
      subject = node.cond
      if apply_cursor_bounds && subject && contains_cursor?(subject)
        process_node(subject)
        return
      end

      # `case target = node.target` executes the subject assignment once
      # before any branch: record it so the when-branch narrowing has
      # base types to intersect (and the merged state keeps the local).
      process_node(subject, apply_cursor_bounds: false) if subject.is_a?(Crystal::Assign)
      base_state = current_state

      # When the cursor sits inside one branch, keep that branch's
      # narrowed state (like process_if does for the taken branch):
      # the merge below is only for statements after the case.
      if apply_cursor_bounds
        node.whens.each do |when_node|
          if contains_cursor?(when_node.body)
            restore_state(base_state)
            if subject
              if narrowed = narrow_case_subject(subject, when_node)
                apply_case_subject_narrowing(subject, narrowed)
              end
            end
            process_node(when_node.body, apply_cursor_bounds: true)
            return
          end
        end
        if else_branch = node.else
          if contains_cursor?(else_branch)
            restore_state(base_state)
            process_node(else_branch, apply_cursor_bounds: true)
            return
          end
        end
      end

      branch_states = [] of typeof(current_state)
      node.whens.each do |when_node|
        restore_state(base_state)
        if subject
          if narrowed = narrow_case_subject(subject, when_node)
            apply_case_subject_narrowing(subject, narrowed)
          end
        end
        process_node(when_node.body, apply_cursor_bounds: apply_cursor_bounds)
        branch_states << current_state
      end

      if else_branch = node.else
        restore_state(base_state)
        # The else branch matches none of the when-types: the complement
        # is not expressible from the index, so the subject keeps its
        # pre-case types.
        process_node(else_branch, apply_cursor_bounds: apply_cursor_bounds)
        branch_states << current_state
      end

      restore_state(base_state)
      merged_local = base_state[0]
      merged_ivar = base_state[1]
      merged_cvar = base_state[2]
      merged_exact = base_state[3]
      branch_states.each do |branch_state|
        merged_exact = merge_branch_exact_types(base_state[0], merged_local, branch_state[0], base_state[3], merged_exact, branch_state[3])
        merged_local = merge_branch_types(base_state[0], merged_local, branch_state[0])
        merged_ivar = merge_branch_types(base_state[1], merged_ivar, branch_state[1])
        merged_cvar = merge_branch_types(base_state[2], merged_cvar, branch_state[2])
      end
      @local_types = merged_local
      @instance_var_types = merged_ivar
      @class_var_types = merged_cvar
      @exact_locals = merged_exact
    end

    private def narrow_case_subject(subject : Crystal::ASTNode, when_node : Crystal::When) : Array(String)?
      # `case target = node.target` assigns inside the subject: narrow the
      # assigned local the same way a plain `case node` subject narrows.
      subject = subject.target if subject.is_a?(Crystal::Assign)
      return nil unless subject.is_a?(Crystal::Var)

      current_types = @local_types[subject.name]?
      return nil if current_types.nil? || current_types.empty?

      when_types = [] of String
      when_node.conds.each do |cond|
        case cond
        when Crystal::Path, Crystal::Generic
          if resolved = @query.resolve_type_name(cond.to_s, namespace: @current_type_name)
            when_types << resolved
          end
        end
      end
      return nil if when_types.empty?

      # The subject's own types intersect first (`A | B` matched by
      # `when A` narrows to `A`); when the when-type is a subtype of the
      # subject (`ASTNode` matched by `when Def`), the branch simply
      # adopts the when-type.
      intersection = current_types & when_types
      intersection.empty? ? when_types : intersection
    end

    private def apply_case_subject_narrowing(subject : Crystal::ASTNode, narrowed : Array(String))
      var = subject.is_a?(Crystal::Assign) ? subject.target : subject
      return unless var.is_a?(Crystal::Var)
      preserved = @exact_locals[var.name]?.try { |set| set & narrowed.to_set }
      set_local_types(var.name, narrowed, preserved)
    end

    private def current_state
      {@local_types.dup, @instance_var_types.dup, @class_var_types.dup, @exact_locals.dup}
    end

    private def restore_state(state)
      @local_types = state[0].dup
      @instance_var_types = state[1].dup
      @class_var_types = state[2].dup
      @exact_locals = state[3].dup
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

      remaining_types = current_types.reject { |type_name| excluded_type_names.includes?(type_name) }
      return if remaining_types == current_types

      if remaining_types.empty?
        remaining_types = excluded_type_names.includes?("Nil") ? current_types.reject(&.==("Nil")) : current_types
      end

      set_reference_types(node, remaining_types)
    end

    private def exact_types(node : Crystal::ASTNode) : Set(String)
      case node
      when Crystal::Expressions
        node.expressions.last?.try { |last| exact_expression_result_types(last) } || Set(String).new
      when Crystal::ExceptionHandler
        exact_expression_result_types(node.body)
      when Crystal::Var
        node.name == "self" ? Set(String).new : exact_types_for(node.name)
      when Crystal::Assign, Crystal::OpAssign
        exact_types(node.value)
      when Crystal::NilLiteral
        Set{"Nil"}
      when Crystal::BoolLiteral
        Set{"Bool"}
      when Crystal::CharLiteral
        Set{"Char"}
      when Crystal::StringLiteral, Crystal::StringInterpolation
        Set{"String"}
      when Crystal::SymbolLiteral
        Set{"Symbol"}
      when Crystal::RegexLiteral
        Set{"Regex"}
      when Crystal::NumberLiteral
        Set{Lightweight.number_kind_name(node.kind)}
      when Crystal::ArrayLiteral, Crystal::HashLiteral
        if name = node.name
          type_name = type_expression_name(name)
          return Set(String).new unless type_name && !@query.abstract_or_module?(type_name)
          return Set(String).new if name.is_a?(Crystal::Path) && type_name.includes?('(')
          exact_constructor_types(Crystal::Call.new(name, "new"))
        else
          normalized_types(infer_types(node)).to_set
        end
      when Crystal::NamedTupleLiteral, Crystal::TupleLiteral, Crystal::ProcLiteral
        normalized_types(infer_types(node)).to_set
      when Crystal::Call
        exact_call_types(node)
      when Crystal::If, Crystal::Unless
        then_exact = node.then.try { |branch| exact_expression_result_types(branch) } || Set(String).new
        else_exact = node.else.try { |branch| exact_expression_result_types(branch) } || Set(String).new
        return Set(String).new if then_exact.empty? && else_exact.empty?
        then_types = node.then.try { |branch| infer_expression_result_types(branch) } || [] of String
        else_types = node.else.try { |branch| infer_expression_result_types(branch) } || [] of String
        merge_exact_types(then_types, then_exact, else_types, else_exact)
      when Crystal::Case
        branch_exacts = [] of {Array(String), Set(String)}
        any_exact = false
        node.whens.each do |when_node|
          exact = when_node.body.try { |branch| exact_expression_result_types(branch) } || Set(String).new
          any_exact ||= !exact.empty?
          types = when_node.body.try { |branch| infer_expression_result_types(branch) } || [] of String
          branch_exacts << {types, exact}
        end
        if else_branch = node.else
          exact = exact_expression_result_types(else_branch)
          any_exact ||= !exact.empty?
          branch_exacts << {infer_expression_result_types(else_branch), exact}
        end
        return Set(String).new unless any_exact
        merged_types = [] of String
        merged_exact = Set(String).new
        branch_exacts.each_with_index do |(types, exact), index|
          if index == 0
            merged_types = normalized_types(types)
            merged_exact = exact
          else
            merged_exact = merge_exact_types(merged_types, merged_exact, types, exact)
            merged_types = (merged_types + normalized_types(types)).uniq
          end
        end
        merged_exact
      when Crystal::Or
        left_exact = exact_types(node.left).reject(&.==("Nil")).to_set
        right_exact = exact_types(node.right)
        return Set(String).new if left_exact.empty? && right_exact.empty?
        left_types = infer_types(node.left).reject(&.==("Nil"))
        right_types = infer_types(node.right)
        merge_exact_types(left_types, left_exact, right_types, right_exact)
      when Crystal::And
        right_exact = exact_types(node.right)
        return Set(String).new if right_exact.empty?
        left_types = infer_types(node.left)
        left_types.includes?("Nil") ? (right_exact | Set{"Nil"}) : right_exact
      else
        Set(String).new
      end
    end

    private def exact_expression_result_types(node : Crystal::ASTNode) : Set(String)
      case node
      when Crystal::OpAssign
        exact_types(node.value)
      when Crystal::Expressions
        return Set(String).new if node.expressions.empty?
        if node.expressions.size == 1
          exact_types(node.expressions.first)
        else
          saved_state = current_state
          begin
            node.expressions[0...-1].each do |expression|
              process_node(expression, apply_cursor_bounds: false)
            end
            exact_types(node.expressions.last)
          ensure
            restore_state(saved_state)
          end
        end
      else
        exact_types(node)
      end
    end

    private def exact_call_types(node : Crystal::Call) : Set(String)
      return Set(String).new if node.super?
      return exact_constructor_types(node) if node.name == "new"
      if node.name == "allocate" && (object = node.obj) && (target_type = type_expression_name(object))
        return Set{target_type} if !@query.abstract_or_module?(target_type) && @query.find_type(target_type)
      end
      if object = node.obj
        return exact_types(object).reject(&.==("Nil")).to_set if node.name == "not_nil!"
        return exact_types(object) if node.name == "tap"
        object_exact = exact_types(object)
        return Set(String).new if object_exact.empty?
        preserved = Set(String).new
        object_exact.each do |type_name|
          found = @query.methods_named(type_name, node.name, class_method: false)
          applicable = applicable_methods(found, type_name, node)
          if !applicable.empty? && applicable.all? { |method| method.return_type == "self" }
            preserved << type_name
          end
        end
        return preserved
      end
      if (def_node = find_same_file_def(node.name)) && def_node.return_type.nil?
        return same_file_def_last_expression_exact_types(def_node)
      end
      Set(String).new
    end

    private def exact_constructor_types(node : Crystal::Call) : Set(String)
      target_type = if object = node.obj
                      type_expression_name(object)
                    elsif class_method_context?
                      @yield_receiver || @current_type_name
                    end
      return Set(String).new unless target_type && !@query.abstract_or_module?(target_type) && @query.find_type(target_type)
      found = @query.methods_named(target_type, "new", class_method: true)
      return Set{target_type} if found.empty?
      applicable = applicable_methods(found, target_type, node)
      return Set(String).new if applicable.empty? || !applicable.all?(&.generated_new)
      types = applicable.flat_map { |method| method_return_types(method, node, target_type) }.uniq
      (types.empty? ? [target_type] : normalized_types(types)).to_set
    end

    private def same_file_def_last_expression_exact_types(def_node : Crystal::Def) : Set(String)
      return Set(String).new unless @visiting_same_file_defs.add?(def_node.object_id)
      body = def_node.body
      body = body.body if body.is_a?(Crystal::ExceptionHandler)
      saved_state = current_state
      begin
        if body.is_a?(Crystal::Expressions) && body.expressions.any?
          body.expressions[0...-1].each do |expression|
            process_node(expression, apply_cursor_bounds: false)
          end
          exact_expression_result_types(body.expressions.last)
        else
          exact_expression_result_types(body)
        end
      ensure
        restore_state(saved_state)
        @visiting_same_file_defs.delete(def_node.object_id)
      end
    end

    private def merge_exact_types(types_a : Array(String), exact_a : Set(String), types_b : Array(String), exact_b : Set(String)) : Set(String)
      norm_a = normalized_types(types_a)
      norm_b = normalized_types(types_b)
      merged = (norm_a + norm_b).uniq
      exact = Set(String).new
      merged.each do |type_name|
        in_a = norm_a.includes?(type_name)
        in_b = norm_b.includes?(type_name)
        next if in_a && !exact_a.includes?(type_name)
        next if in_b && !exact_b.includes?(type_name)
        exact << type_name if in_a || in_b
      end
      devirtualize_conflicting_ancestors!(merged, exact)
      exact
    end

    private def devirtualize_conflicting_ancestors!(types : Array(String), exact : Set(String)) : Nil
      return if types.size < 2 || exact.empty?
      types.each do |ancestor|
        next unless exact.includes?(ancestor)
        if types.any? { |candidate| candidate != ancestor && @query.subtype_of?(candidate, ancestor) }
          exact.delete(ancestor)
        end
      end
    end

    private def merge_branch_exact_types(
      base_types : Hash(String, Array(String)),
      left_types : Hash(String, Array(String)),
      right_types : Hash(String, Array(String)),
      base_exact : Hash(String, Set(String)),
      left_exact : Hash(String, Set(String)),
      right_exact : Hash(String, Set(String)),
    ) : Hash(String, Set(String))
      merged = {} of String => Set(String)
      (base_types.keys | left_types.keys | right_types.keys).each do |name|
        l_types = left_types[name]? || base_types[name]? || [] of String
        r_types = right_types[name]? || base_types[name]? || [] of String
        l_exact = left_types.has_key?(name) ? (left_exact[name]? || Set(String).new) : (base_exact[name]? || Set(String).new)
        r_exact = right_types.has_key?(name) ? (right_exact[name]? || Set(String).new) : (base_exact[name]? || Set(String).new)
        next if l_exact.empty? && r_exact.empty?
        combined = merge_exact_types(l_types, l_exact, r_types, r_exact)
        merged[name] = combined unless combined.empty?
      end
      merged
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

    private def seed_arg_types(definition : Crystal::Def, ast : Crystal::ASTNode)
      definition.args.each do |arg|
        seed_arg_restriction(arg)
      end
      # The block param (`&block : -> T`) is not part of `args`: seed it
      # separately so `block.call`-style receivers resolve.
      definition.block_arg.try { |arg| seed_arg_restriction(arg) }

      definition.args.each do |arg|
        next unless arg.restriction.nil? && (default = arg.default_value)
        default_types = infer_types(default)
        set_local_types(arg.name, default_types, exact_types(default)) unless default_types.empty?
      end

      untyped = definition.args.select { |arg| arg.restriction.nil? && !arg.name.empty? }
      return if untyped.empty?

      if cache_key = definition.location.try { |loc| {@source, loc.line_number, loc.column_number} }
        if cached = @query.cached_untyped_arg_types(cache_key)
          cached_types, cached_exact = cached
          cached_types.each { |name, types| set_local_types(name, types, cached_exact[name]?) }
          return
        end
      end

      arg_types = {} of String => Array(String)
      arg_exact = {} of String => Set(String)
      arg_virtual = {} of String => Set(String)
      collect_call_site_arg_types(ast, definition, untyped, arg_types, arg_exact, arg_virtual)
      collect_pending_call_site_types(definition, untyped, arg_types, arg_exact, arg_virtual)
      collect_same_name_arg_types(ast, untyped, arg_types) if arg_types.empty?

      final_exact = {} of String => Set(String)
      arg_types.each do |name, types|
        exact_set = (arg_exact[name]? || Set(String).new) - (arg_virtual[name]? || Set(String).new)
        devirtualize_conflicting_ancestors!(normalized_types(types), exact_set)
        final_exact[name] = exact_set unless exact_set.empty?
      end
      @query.cache_untyped_arg_types(cache_key, {arg_types, final_exact}) if cache_key

      untyped.each do |arg|
        next unless types = arg_types[arg.name]?
        set_local_types(arg.name, types.uniq, final_exact[arg.name]?)
      end
    end

    private def seed_arg_restriction(arg : Crystal::Arg)
      return unless restriction = arg.restriction
      restriction_text = restriction.to_s
      if restriction.is_a?(Crystal::ProcNotation)
        parts = (restriction.inputs || [] of Crystal::ASTNode).map(&.to_s) + [restriction.output.to_s]
        restriction_text = "Proc(#{parts.join(", ")})"
      end
      resolved = resolve_type_names(restriction_text)
      if resolved.empty? && restriction.is_a?(Crystal::ProcNotation)
        resolved = resolve_type_names("Proc")
      end
      set_local_types(arg.name, resolved)
    end

    private def record_call_site_arg(name : String, inferred : Array(String), exact : Set(String), types : Hash(String, Array(String)), exact_map : Hash(String, Set(String)), virtual_map : Hash(String, Set(String)))
      types[name] = (types[name]? || [] of String) + inferred
      normalized_types(inferred).each do |type_name|
        if exact.includes?(type_name)
          (exact_map[name] ||= Set(String).new) << type_name
        else
          (virtual_map[name] ||= Set(String).new) << type_name
        end
      end
    end

    private def collect_call_site_arg_types(node : Crystal::ASTNode, definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)), exact_map : Hash(String, Set(String)), virtual_map : Hash(String, Set(String)), enclosing_def : Crystal::Def? = nil)
      case node
      when Crystal::Call
        if node.name == definition.name
          untyped.each do |arg|
            value = call_arg_value(node, definition, arg)
            next unless value
            if caller = enclosing_def
              if caller == definition
                inferred = infer_types(value)
                exact = exact_types(value)
              elsif literal_value?(value)
                inferred = infer_types(value)
                exact = exact_types(value)
              else
                pending_sites = (@pending_call_sites ||= {} of Crystal::Def => Array(Crystal::Call))
                (pending_sites[caller] ||= [] of Crystal::Call) << node
                next
              end
            else
              inferred = infer_types(value)
              exact = exact_types(value)
            end
            next if inferred.empty?
            record_call_site_arg(arg.name, inferred, exact, types, exact_map, virtual_map)
          end
        end
        if (obj = node.obj)
          collect_call_site_arg_types(obj, definition, untyped, types, exact_map, virtual_map, enclosing_def)
        end
        node.args.each { |arg| collect_call_site_arg_types(arg, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
        node.block.try { |block| collect_call_site_arg_types(block, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
      when Crystal::Expressions
        node.expressions.each { |exp| collect_call_site_arg_types(exp, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
      when Crystal::Def
        collect_call_site_arg_types(node.body, definition, untyped, types, exact_map, virtual_map, node)
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_call_site_arg_types(node.body, definition, untyped, types, exact_map, virtual_map, enclosing_def)
      when Crystal::VisibilityModifier
        collect_call_site_arg_types(node.exp, definition, untyped, types, exact_map, virtual_map, enclosing_def)
      when Crystal::If, Crystal::Unless
        collect_call_site_arg_types(node.cond, definition, untyped, types, exact_map, virtual_map, enclosing_def)
        collect_call_site_arg_types(node.then, definition, untyped, types, exact_map, virtual_map, enclosing_def)
        node.else.try { |e| collect_call_site_arg_types(e, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
      when Crystal::While, Crystal::Until
        collect_call_site_arg_types(node.cond, definition, untyped, types, exact_map, virtual_map, enclosing_def)
        collect_call_site_arg_types(node.body, definition, untyped, types, exact_map, virtual_map, enclosing_def)
      when Crystal::Case
        node.cond.try { |cond| collect_call_site_arg_types(cond, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
        node.whens.each { |w| collect_call_site_arg_types(w, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
        node.else.try { |e| collect_call_site_arg_types(e, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
      when Crystal::ExceptionHandler
        node.body.try { |body| collect_call_site_arg_types(body, definition, untyped, types, exact_map, virtual_map, enclosing_def) }
        node.rescues.try { |rescues| rescues.each { |r| collect_call_site_arg_types(r, definition, untyped, types, exact_map, virtual_map, enclosing_def) } }
      when Crystal::Block
        collect_call_site_arg_types(node.body, definition, untyped, types, exact_map, virtual_map, enclosing_def)
      when Crystal::Assign
        collect_call_site_arg_types(node.value, definition, untyped, types, exact_map, virtual_map, enclosing_def)
      end
    end

    private def collect_pending_call_site_types(definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)), exact_map : Hash(String, Set(String)), virtual_map : Hash(String, Set(String)))
      pending = @pending_call_sites
      return unless pending
      pending.each do |caller, calls|
        deepest = calls.max_by { |call| call.location.try(&.line_number) || 0 }
        location = deepest.location
        next unless location

        saved_line = @line
        saved_column = @column
        saved_state = current_state
        @line = location.line_number
        @column = location.column_number
        @pending_caller = caller
        @pending_definition = definition
        @pending_untyped = untyped
        @pending_types = types
        @pending_exact_types = exact_map
        @pending_virtual_types = virtual_map
        begin
          process_node(caller.body, apply_cursor_bounds: true)
        ensure
          @pending_caller = nil
          @pending_definition = nil
          @pending_untyped = nil
          @pending_types = nil
          @pending_exact_types = nil
          @pending_virtual_types = nil
          @line = saved_line
          @column = saved_column
          restore_state(saved_state)
        end
      end
      @pending_call_sites = nil
    end

    private def call_arg_value(call : Crystal::Call, definition : Crystal::Def, arg : Crystal::Arg) : Crystal::ASTNode?
      if named = call.named_args.try(&.find { |named_arg| named_arg.name == arg.name })
        named.value
      elsif arg_index = definition.args.index(arg)
        call.args[arg_index]?
      end
    end

    private def collect_call_site_value_types(call : Crystal::Call, definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)), exact_map : Hash(String, Set(String)), virtual_map : Hash(String, Set(String)))
      untyped.each do |arg|
        value = call_arg_value(call, definition, arg)
        next unless value
        inferred = infer_types(value)
        next if inferred.empty?
        record_call_site_arg(arg.name, inferred, exact_types(value), types, exact_map, virtual_map)
      end
    end

    # Whether the value's type is independent of the caller's locals:
    # literal nodes need no caller-context walk in the call-site scan.
    private def literal_value?(node : Crystal::ASTNode) : Bool
      node.is_a?(Crystal::BoolLiteral) || node.is_a?(Crystal::NumberLiteral) ||
        node.is_a?(Crystal::StringLiteral) || node.is_a?(Crystal::CharLiteral) ||
        node.is_a?(Crystal::SymbolLiteral) || node.is_a?(Crystal::NilLiteral)
    end

    private def collect_same_name_arg_types(node : Crystal::ASTNode, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)))
      case node
      when Crystal::Def
        node.args.each do |arg|
          next unless untyped.any? { |u| u.name == arg.name }
          next unless restriction = arg.restriction
          types[arg.name] = (types[arg.name]? || [] of String) + resolve_type_names(restriction.to_s)
        end
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::Expressions
        node.expressions.each { |exp| collect_same_name_arg_types(exp, untyped, types) }
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::If, Crystal::Unless
        collect_same_name_arg_types(node.cond, untyped, types)
        collect_same_name_arg_types(node.then, untyped, types)
        node.else.try { |e| collect_same_name_arg_types(e, untyped, types) }
      when Crystal::Assign
        # A same-name local in another def is a good hint too
        # (`project = Project.best_fit_for_file(...)`).
        if (target = node.target).is_a?(Crystal::Var) && untyped.any? { |u| u.name == target.name }
          inferred = infer_types(node.value)
          types[target.name] = (types[target.name]? || [] of String) + inferred unless inferred.empty?
        end
        collect_same_name_arg_types(node.value, untyped, types)
      end
    end

    private def resolve_type_names(type_name : String, namespace : String? = @current_type_name) : Array(String)
      TypeUtils.expand_type_names(type_name).map { |name|
        @query.resolve_type_name_deep(name, namespace)
      }.uniq
    end

    private def expanded_return_types(return_type : String, self_type : String, namespace : String? = nil) : Array(String)
      expanded = TypeUtils.expand_type_names(return_type).map { |type| type == "self" ? self_type : type }
      resolve_type_names(expanded, namespace).uniq
    end

    private def seed_type_vars_from_summary
      return unless type_name = @current_type_name

      if class_method_context?
        @class_var_types = merge_branch_types(@class_var_types, @class_var_types, query_class_var_types(type_name))
      else
        @instance_var_types = merge_branch_types(@instance_var_types, @instance_var_types, query_instance_var_types(type_name))
        @class_var_types = merge_branch_types(@class_var_types, @class_var_types, query_class_var_types(type_name))
      end
    end

    private def query_instance_var_types(type_name : String)
      @query.instance_vars_for(type_name)
    end

    private def query_class_var_types(type_name : String)
      @query.class_vars_for(type_name)
    end

    # Seeds ivar types from the enclosing type's indexed declarations
    # (`@x : T` class-body lines and `@x = value` assignments), which the
    # def-body walk never sees.
    private def seed_indexed_ivar_types
      type_name = @current_type_name
      return unless type_name
      return unless type = @query.find_type_info(type_name)

      type.ivars.each do |name, type_names|
        next if @instance_var_types.has_key?(name)
        # Raw declarations carry unions (`URI?`, `URI | ::Nil`): expand and
        # namespace-resolve them so receiver lookups see plain type names.
        @instance_var_types[name] = type_names.flat_map { |type_name| resolve_type_names(TypeUtils.expand_type_names(type_name)) }.uniq
      end
      type.class_vars.each do |name, type_names|
        next if @class_var_types.has_key?(name)
        @class_var_types[name] = type_names.flat_map { |type_name| resolve_type_names(TypeUtils.expand_type_names(type_name)) }.uniq
      end
    end

    private def process_initialize_defs(ast : Crystal::ASTNode)
      type_body = @current_type_body
      return unless type_body

      each_direct_def(type_body) do |definition|
        next unless definition.name == "initialize"
        next if definition.receiver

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

    private def each_direct_def(node : Crystal::ASTNode, & : Crystal::Def ->)
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          yield expression if expression.is_a?(Crystal::Def)
        end
      when Crystal::Def
        yield node
      end
    end

    private def qualify_type_name(name : String, parent_type_name : String?) : String
      return name if name.includes?("::") || parent_type_name.nil?
      "#{parent_type_name}::#{name}"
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
      end

      start_loc = node.location
      end_loc = node.end_location || start_loc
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
require "./yield_inference"

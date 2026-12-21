module Marmennill::Lightweight
  class Inference
    private def process_select(node : Crystal::Select, *, apply_cursor_bounds : Bool)
      selected = if apply_cursor_bounds
                   node.whens.find do |arm|
                     contains_cursor?(arm.body) || arm.conds.any? { |cond| contains_cursor?(cond) }
                   end
                 end
      if selected
        selected.conds.each { |cond| process_node(cond) }
        process_node(selected.body)
        return
      end
      if apply_cursor_bounds && (branch = node.else) && contains_cursor?(branch)
        process_node(branch)
        return
      end

      base = current_state
      merged = nil
      node.whens.each do |arm|
        restore_state(base)
        arm.conds.each { |cond| process_node(cond, apply_cursor_bounds: apply_cursor_bounds) }
        process_node(arm.body, apply_cursor_bounds: apply_cursor_bounds)
        return if pending_calls_resolved?
        merged = merge_select_branch(base, merged, arm.body)
      end
      if branch = node.else
        restore_state(base)
        process_node(branch, apply_cursor_bounds: apply_cursor_bounds)
        return if pending_calls_resolved?
        merged = merge_select_branch(base, merged, branch)
      end
      adopt_state(merged || base)
    end

    private def merge_select_branch(base, merged, body)
      return merged if branch_exits?(body)

      state = current_state
      merged ? merge_branch_states(base, merged, state) : state
    end

    private def merge_branch_states(base, left, right)
      {
        merge_branch_types(base[0], left[0], right[0]),
        merge_branch_types(base[1], left[1], right[1]),
        merge_branch_types(base[2], left[2], right[2]),
        merge_branch_exact_types(base[0], left[0], right[0], base[3], left[3], right[3]),
      }
    end

    private def process_conditional(cond : Crystal::ASTNode, then_branch : Crystal::ASTNode, else_branch : Crystal::ASTNode, *, then_truthy : Bool, apply_cursor_bounds : Bool)
      if @compiler_seed && !(known = result_predicate(cond.single_expression)).nil?
        active, inactive = known == then_truthy ? {then_branch, else_branch} : {else_branch, then_branch}
        return process_node(cond) if apply_cursor_bounds && contains_cursor?(cond)
        @unreachable = true if apply_cursor_bounds && (contains_cursor?(inactive) || (before_cursor?(active) && branch_exits?(active)))
        process_node(active, apply_cursor_bounds: apply_cursor_bounds) unless @unreachable
        return
      end
      if @call_replay && (test = cond.single_expression.as?(Crystal::IsA)) && disjoint_class_test?(test)
        process_node(then_truthy ? else_branch : then_branch, apply_cursor_bounds: false)
        return
      end
      if apply_cursor_bounds
        if contains_cursor?(cond)
          process_node(cond)
          return
        elsif contains_cursor?(then_branch)
          process_node(cond, apply_cursor_bounds: false)
          refine_result_condition(cond.single_expression, then_truthy)
          process_node(then_branch, apply_cursor_bounds: true)
          return
        elsif contains_cursor?(else_branch)
          process_node(cond, apply_cursor_bounds: false)
          refine_result_condition(cond.single_expression, !then_truthy)
          process_node(else_branch, apply_cursor_bounds: true)
          return
        end
      end

      base_state = current_state
      process_node(cond, apply_cursor_bounds: false)
      return if pending_calls_resolved?
      after_condition = current_state
      refine_result_condition(cond.single_expression, then_truthy)
      process_node(then_branch, apply_cursor_bounds: apply_cursor_bounds)
      return if pending_calls_resolved?
      then_state = current_state

      restore_state(after_condition)
      refine_result_condition(cond.single_expression, !then_truthy)
      process_node(else_branch, apply_cursor_bounds: apply_cursor_bounds)
      return if pending_calls_resolved?
      else_state = current_state

      restore_state(base_state)
      type_guard = cond.single_expression.is_a?(Crystal::IsA)
      then_exits = branch_exits?(then_branch) || (type_guard && terminating_call?(then_branch))
      else_exits = branch_exits?(else_branch) || (type_guard && terminating_call?(else_branch))
      if then_exits && !else_exits
        restore_state(else_state)
      elsif else_exits && !then_exits
        restore_state(then_state)
      else
        adopt_state(merge_branch_states(base_state, then_state, else_state))
      end
    end

    private def disjoint_class_test?(test : Crystal::IsA) : Bool
      return false unless (var = test.obj.as?(Crystal::Var)) && test.const.is_a?(Crystal::Path)
      types = types_for(var.name)
      return false unless types.size == 1
      source = TypeUtils.lookup_name(types.first)
      return false unless target = @query.resolve_type_name(test.const.to_s, namespace: @current_type_name)
      {source, target}.each do |name|
        return false if name.includes?('(') || name.ends_with?(".class") || type_parameter?(name)
        return false unless @query.find_type_info(name).try(&.kind.class?)
      end
      ancestors = @query.type_hierarchy_depths(source)
      return false if ancestors.has_key?(target)
      parents = @query.type_hierarchy_depths(target)
      return false if parents.has_key?(source)
      ancestors.each_key.any? { |name| parents.has_key?(name) && @query.find_type_info(name).try(&.kind.class?) }
    end

    private def terminating_call?(node : Crystal::ASTNode) : Bool
      return false unless (call = node.single_expression.as?(Crystal::Call)) && !call.obj && !call.global?
      return false if call.block || call.block_arg || class_method_context? || @yield_receiver
      return false unless receiver = @current_type_name
      methods = @query.dispatch_methods(receiver, call.name, class_method: false, enclosing_def_name: @current_def.try(&.name)) do |candidates, owner|
        @query.applicable_methods(candidates, owner, call, strict: true) { |arg| infer_types(arg) }
      end
      return false unless methods.size == 1 && !methods.first.abstract_def
      method = methods.first
      return false unless verified_restrictions?(method, call)
      if type = method.return_type
        return type == "NoReturn"
      end
      lookup = @guard_lookup ||= CallResultLookup.new(@filename, @ast, @read_source, budget: 25.milliseconds)
      with_result_lookup(lookup) { source_call_return_types(method, call, receiver, @read_source) == ["NoReturn"] }
    end

    private def branch_exits?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::Return, Crystal::Next, Crystal::Break
        true
      when Crystal::Expressions
        node.expressions.any? { |expr| branch_exits?(expr) }
      when Crystal::Call
        !node.obj && node.name == "raise"
      else
        false
      end
    end

    private def apply_condition_refinement(node : Crystal::ASTNode, *, truthy : Bool)
      case node
      when Crystal::Expressions
        if expression = node.expressions.first?
          apply_condition_refinement(expression, truthy: truthy)
        end
      when Crystal::Not
        apply_condition_refinement(node.exp, truthy: !truthy)
      when Crystal::And
        if truthy
          apply_condition_refinement(node.left, truthy: true)
          apply_condition_refinement(node.right, truthy: true)
        end
      when Crystal::Or
        if truthy
          if (left_is_a = node.left.as?(Crystal::IsA)) && (right_is_a = node.right.as?(Crystal::IsA))
            if left_is_a.obj.to_s == right_is_a.obj.to_s && left_is_a.obj.class == right_is_a.obj.class
              target_types = [left_is_a, right_is_a].compact_map do |is_a_node|
                TypeUtils.expand_type_names(is_a_node.const.to_s).map { |name|
                  @query.resolve_type_name(name, namespace: @current_type_name) || name
                }
              end.flatten.uniq
              set_reference_types(left_is_a.obj, target_types) unless target_types.empty?
            end
          end
        else
          apply_condition_refinement(node.left, truthy: false)
          apply_condition_refinement(node.right, truthy: false)
        end
      when Crystal::RespondsTo
        if types = reference_types(node.obj)
          narrowed = @query.receiver_arms(normalized_types(types)).select do |type|
            # Unknown or open receivers can still acquire the method in a subtype.
            next true if type_parameter?(type) || !@query.find_type_info(type.rchop(".class"))
            present = !@query.methods_named(type.rchop(".class"), node.name, class_method: type.ends_with?(".class")).empty?
            present == truthy || (!present && (type.ends_with?('+') || @query.abstract_or_module?(type)))
          end
          set_reference_types(node.obj, narrowed) unless narrowed.empty?
        end
      when Crystal::IsA
        refine_is_a(node, truthy: truthy)
      when Crystal::Call
        if node.name == "nil?" && node.args.empty?
          refine_nil_check(node.obj, truthy: truthy)
        end
      when Crystal::Assign
        refine_condition_assignment(node, truthy: truthy)
      when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar
        refine_truthiness(node, truthy: truthy)
      end
    end

    private def refine_condition_assignment(node : Crystal::Assign, *, truthy : Bool)
      type_names = infer_types(node.value)
      return if type_names.empty?
      exact = exact_types(node.value)

      refined_types = if truthy
                        type_names.reject(&.==("Nil"))
                      elsif type_names.includes?("Nil")
                        false_branch_types(type_names)
                      else
                        type_names
                      end
      return if refined_types.empty?

      resolved_types = refined_types.map { |type_name|
        @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
      }.uniq
      resolved_exact = exact.select { |type_name| refined_types.includes?(type_name) }.map { |type_name|
        @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
      }.to_set
      set_reference_types(node.target, resolved_types, resolved_exact)
    end

    private def refine_is_a(node : Crystal::IsA, *, truthy : Bool)
      target_type_names = TypeUtils.expand_type_names(node.const.to_s).map { |name|
        next name if truthy && local_type_name(name).starts_with?("::")
        @query.resolve_type_name(name, namespace: @current_type_name) || name
      }.uniq
      return if target_type_names.empty?

      if truthy
        set_reference_types(node.obj, target_type_names)
      else
        remove_reference_types(node.obj, target_type_names)
      end
    end

    private def refine_nil_check(node : Crystal::ASTNode?, *, truthy : Bool)
      return unless node

      if truthy
        set_reference_types(node, ["Nil"])
      else
        remove_reference_types(node, ["Nil"])
      end
    end

    private def refine_truthiness(node : Crystal::ASTNode, *, truthy : Bool)
      if truthy
        remove_reference_types(node, ["Nil"])
      elsif current_types = reference_types(node)
        set_reference_types(node, false_branch_types(current_types))
      end
    end

    private def false_branch_types(type_names : Array(String))
      falsey_types = type_names.select do |type_name|
        type_name == "Nil" || type_name == "Bool" || type_name == "Pointer" || type_name.starts_with?("Pointer(")
      end
      falsey_types.empty? ? type_names : falsey_types
    end
  end
end

module Marmennill::Lightweight
  class Inference
    @yield_receiver : String?
    @yield_scopes : Array(String)?
    getter block_scope : String?
    alias YieldSite = Tuple(Crystal::Location?, String)
    @active_yield_bodies : Set(YieldSite)?

    private def yield_result_types : Array(String)
      return @result_yield_types.not_nil! if @result_yield_types
      restriction = @current_def.try(&.block_arg.try(&.restriction))
      return [] of String unless restriction
      namespace = @current_type_name
      if restriction.is_a?(Crystal::ProcNotation)
        output = restriction.output.try(&.to_s)
      else
        template = restriction.to_s
        if expanded = @query.resolve_alias_target(template, namespace: namespace)
          template, namespace = expanded
        end
        output = if template.includes?(" ->") || template.starts_with?("->")
                   Contracts.split_proc_restriction(template).try(&.[1])
                 else
                   TypeUtils.generic_type_arguments(template, "Proc", nil).try(&.last?)
                 end
      end
      return [] of String unless output && !output.empty? && output != "_"
      return ["Nil"] if output.in?("Void", "::Void")
      specialized_body_types(output) || resolve_type_names(TypeUtils.expand_type_names(output), namespace)
    end

    private def inferred_yield_inputs(body : String, receiver : String, method : MethodInfo, call : Crystal::Call, class_method : Bool, scopes : Array(String)?) : Array(Array(String))
      active = @active_yield_bodies ||= Set(YieldSite).new
      return [] of Array(String) unless active.add?(site = {method.location, body})
      begin
        definition = @query.parsed_yield_def(body)
        return [] of Array(String) unless definition
        frame = Inference.new("", 0, 0, @query)
        frame.evaluate_yield(definition, receiver, method, active, class_method, call, scopes) { |arg| yield_value_types(arg) }
      ensure
        active.delete(site)
      end
    end

    protected def evaluate_yield(definition : Crystal::Def, receiver : String, method : MethodInfo, active : Set(YieldSite), class_method : Bool, call : Crystal::Call, @yield_scopes : Array(String)?, &infer : Crystal::ASTNode -> Array(String)) : Array(Array(String))
      @current_def = definition
      @current_type_name = method.owner
      @yield_receiver = receiver
      @class_method_context = class_method
      @active_yield_bodies = active
      definition.args.each_with_index do |formal, i|
        if definition.splat_index == i
          @local_types[formal.name] = [] of String
          next
        end
        positional = i < (definition.splat_index || definition.args.size) ? call.args[i]? : nil
        actual = positional || call.named_args.try(&.find { |a| a.name == formal.external_name }).try(&.value)
        @local_types[formal.name] = if actual
                                      infer.call(actual)
                                    elsif default = formal.default_value
                                      yield_value_types(default)
                                    else
                                      [] of String
                                    end
      end

      collected = [] of Array(String)
      collect_yield_inputs(definition.body, collected)
      collected
    end

    private def collect_yield_inputs(node : Crystal::ASTNode, collected : Array(Array(String))) : Nil
      case node
      when Crystal::Expressions
        node.expressions.each do |statement|
          if statement.is_a?(Crystal::OpAssign) && (var = statement.target.as?(Crystal::Var))
            types = types_for(var.name)
            if types.includes?("Nil") || types.includes?("Bool")
              other = yield_value_types(statement.value)
              @local_types[var.name] = other.empty? ? other : types.reject(&.==("Nil")) | other
            end
          else
            collect_yield_inputs(statement, collected)
          end
        end
      when Crystal::Assign
        if var = node.target.as?(Crystal::Var)
          collect_yield_inputs(node.value, collected) if node.value.is_a?(Crystal::Yield)
          @local_types[var.name] = yield_value_types(node.value)
        end
      when Crystal::If, Crystal::Unless
        then_truthy = node.is_a?(Crystal::If)
        base_state = current_state
        unless node.then.is_a?(Crystal::Nop)
          apply_yield_condition(node.cond, truthy: then_truthy)
          collect_yield_inputs(node.then, collected)
          restore_state(base_state)
        end
        unless node.else.is_a?(Crystal::Nop)
          apply_yield_condition(node.cond, truthy: !then_truthy)
          collect_yield_inputs(node.else, collected)
          restore_state(base_state)
        end
        if branch_exits?(node.then) && !branch_exits?(node.else)
          apply_yield_condition(node.cond, truthy: !then_truthy)
        elsif branch_exits?(node.else) && !branch_exits?(node.then)
          apply_yield_condition(node.cond, truthy: then_truthy)
        end
      when Crystal::ExceptionHandler
        incoming = current_state
        collect_yield_inputs(node.body, collected)
        merge_result_state(incoming)
        rescued = current_state
        node.rescues.try &.each do |branch|
          restore_state(rescued)
          branch.name.try { |name| set_local_types(name, [] of String) }
          collect_yield_inputs(branch.body, collected)
        end
        restore_state(incoming)
      when Crystal::Call
        if block = node.block
          saved_locals = @local_types.dup
          seed_block_arg_types(node, block)
          collect_yield_inputs(block.body, collected)
          @local_types = saved_locals
        end
      when Crystal::Return
        node.exp.try { |value| collect_yield_inputs(value.single_expression, collected) }
      when Crystal::Yield
        if scopes = @yield_scopes
          scope_types = node.scope.try { |scope| argument_value_types(scope) }
          # Mixed scoped/unscoped yields or unknown scopes are ambiguous.
          scopes.concat(scope_types && !scope_types.empty? ? scope_types : [""])
        end
        inputs = node.exps.map { |exp| yield_value_types(exp) }
        if collected.empty?
          collected.concat(inputs)
        elsif !TypeUtils.merge_positions!(collected, inputs)
          collected.replace([[] of String])
        end
      end
    end

    private def apply_yield_condition(cond : Crystal::ASTNode, *, truthy : Bool) : Nil
      cond = cond.single_expression
      if cond.is_a?(Crystal::Assign) && (var = cond.target.as?(Crystal::Var))
        @local_types[var.name] = yield_value_types(cond.value)
      elsif cond.is_a?(Crystal::And) && truthy
        apply_yield_condition(cond.left, truthy: true)
        apply_yield_condition(cond.right, truthy: true)
        return
      end
      apply_condition_refinement(cond, truthy: truthy)
    end

    private def yield_value_types(value : Crystal::ASTNode) : Array(String)
      return [] of String if class_receiver?(value)
      return types_for(value.name) if value.is_a?(Crystal::Var) && value.name != "self"
      if value.is_a?(Crystal::Call) && (splat = value.args.first?.as?(Crystal::Splat))
        return [] of String unless (definition = @current_def) && (index = definition.splat_index) &&
                                   splat.exp.as?(Crystal::Var).try(&.name) == definition.args[index].name && (receiver = @yield_receiver)
        methods = @query.methods_named(receiver, value.name, class_method: class_method_context?).select(&.accepts?(value))
        return [] of String unless methods.size == 1
        method = methods.first
        rest = method.args.first?
        return [] of String unless rest && rest.splat && !rest.name.empty? && !rest.restriction && method.return_type && method.free_vars.empty? &&
                                   method.accepts?(Crystal::Call.new(nil, value.name, named_args: value.named_args))
        return [] of String unless @query.accepts_call_arguments?(method, receiver, value) { |arg| yield_value_types(arg) }
        return method_return_types(method, value, receiver)
      end
      infer_types(value)
    end
  end
end

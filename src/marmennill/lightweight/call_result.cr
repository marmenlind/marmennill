require "./inference"

module Marmennill::Lightweight
  private class CallResultLookup
    MAX_STEPS            = 384
    MIN_GUARANTEED_STEPS =  16
    MAX_FILES            =   5

    @steps = 0
    @sources = {} of String => Crystal::ASTNode?
    @definitions = {} of MethodSite => Crystal::Def?
    getter active = Set({MethodSite, String}).new

    def initialize(filename : String?, ast : Crystal::ASTNode?, @read_source : Proc(String, String?)?, *, budget : Time::Span = 100.milliseconds)
      @sources[filename || ""] = ast
      @deadline = Time.instant + budget
    end

    def available? : Bool
      @steps < MAX_STEPS && (@steps <= MIN_GUARANTEED_STEPS || Time.instant < @deadline)
    end

    def step? : Bool
      @steps += 1
      available?
    end

    def definition(site : MethodSite, expanded_source : String?) : Crystal::Def?
      @definitions.fetch(site) do
        if expanded_source
          return @definitions[site] = parse(expanded_source).as?(Crystal::Def)
        end
        ast = @sources.fetch(site.filename) do
          return if @sources.size >= MAX_FILES || !available?
          @sources[site.filename] = parse_source(site.filename)
        end
        @definitions[site] = ast.try { |root| site.definition_in(root) }
      end
    end

    private def parse_source(filename)
      return unless source = @read_source.try(&.call(filename))
      return if source.bytesize > Inference::MAX_CALL_SOURCE_BYTES
      parse(source)
    rescue File::Error
      nil
    end

    private def parse(source)
      parser = Crystal::Parser.new(source)
      parser.wants_doc = false
      parser.parse
    rescue Crystal::SyntaxException
      nil
    end
  end

  class MethodInfo
    def result_key
      {name, class_method, yields, location, location ? 0 : args.size}
    end
  end

  class Query
    # Declared returns, instantiated returns and block contracts use the
    # same receiver substitution and namespace resolution.
    def expand_return(template, receiver, namespace, type_vars = nil, bindings = nil) : Array(String)
      types = TypeUtils.expand_type_names(template).flat_map do |part|
        type = part == "self" ? receiver : resolve_type_name_deep(part, namespace, type_vars, bindings: bindings)
        bindings ? TypeUtils.expand_type_names(type) : [type]
      end
      TypeUtils.join_results(types)
    end
  end

  class Inference
    MAX_CALL_SOURCE_BYTES = 256 * 1024
    private MAX_RESULT_BYTES      = 8192

    @call_result_lookup : CallResultLookup?
    @same_file_result_lookup : CallResultLookup?
    @guard_lookup : CallResultLookup?
    @result_self_type : String?
    @result_yield_types : Array(String)?

    def source_receiver_types(node : Crystal::Call, read_source : Proc(String, String?)?) : Array(String)
      lookup = @call_result_lookup ||= CallResultLookup.new(@filename, @ast, read_source)
      return [] of String unless lookup.available? && ResultEffects.safe?(node)
      types = result_expression(node, [] of String)
      types && lookup.available? && types != ["NoReturn"] ? types : [] of String
    end

    def source_call_return_types(method : MethodInfo, call : Crystal::Call, receiver : String, read_source : Proc(String, String?)?) : Array(String)
      return [] of String if method.return_type || !method.accepts?(call) || method.name != call.name
      lookup = call_result_lookup(read_source)
      return [] of String unless lookup.available?
      exit = returning_block(call)
      return [] of String unless ResultEffects.safe?(call, checking_writes: false, skipping: exit)
      types = instantiate_source_result(method, call, receiver, exiting_block: !!exit)
      types && lookup.available? ? TypeUtils.join_results(types) : [] of String
    end

    private def call_result_lookup(read_source)
      @call_result_lookup ||= CallResultLookup.new(@filename, @ast, read_source, budget: 40.milliseconds)
    end

    private def checked_expression_types(arg)
      lookup = call_result_lookup(@read_source)
      return unless lookup.available? && ResultEffects.safe?(arg)
      with_saved_state do
        types = result_expression(arg, [] of String)
        types if lookup.available? && types != ["NoReturn"]
      end
    end

    def call_site_return_types(method : MethodInfo, call : Crystal::Call, receiver : String, read_source : Proc(String, String?)?, *, single_method : Bool, include_declared : Bool = false) : Array(String)
      return [] of String if !single_method && method.returns_argument?
      if frames = @variant_frames
        return TypeUtils.join_results(frames.flat_map do |frame|
          frame.call_site_return_types(method, call, receiver, read_source, single_method: single_method, include_declared: include_declared)
        end)
      end
      if specialize_call_return?(method, call, receiver) || include_declared || (@compiler_seed && single_method)
        types = method_return_types(method, call, receiver)
        return types unless types.empty?
      end
      return [] of String unless single_method && !method.return_type
      source_call_return_types(method, call, receiver, read_source)
    end

    private def unannotated_result(method, call, receiver)
      return [] of String if method.return_type || method.abstract_def || method.macro
      return [] of String if (call.block || call.block_arg) && !method.yield_body && !method.block_restriction
      return source_call_return_types(method, call, receiver, @read_source) if @read_source
      return [] of String unless @filename && method.location.try(&.original_filename) == @filename
      lookup = @same_file_result_lookup ||= CallResultLookup.new(@filename, @ast, nil, budget: 25.milliseconds)
      with_result_lookup(lookup) { source_call_return_types(method, call, receiver, nil) }
    end

    private def with_result_lookup(lookup, &)
      saved = @call_result_lookup
      @call_result_lookup = lookup
      yield
    ensure
      @call_result_lookup = saved
    end

    private def instantiate_source_result(method : MethodInfo, call : Crystal::Call, receiver : String, returns : Array(String)? = nil, *, exiting_block = false) : Array(String)?
      if exiting_block
        return if method.abstract_def || method.block_restriction || method.return_type || !method.yields
        return ["NoReturn"] if method.block_result.forwarded?
      end
      if method.abstract_def
        return abstract_result(method, call, receiver, returns)
      end
      return unless method.infer_return_from_body?
      return if method.double_splat || method.args.any? { |arg| arg.splat && !arg.name.empty? }
      return if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      return unless (lookup = @call_result_lookup) && lookup.step? && (site = MethodSite.for(method))
      arguments = method.bound_arguments(call) { |arg| result_argument(arg, returns) }
      return ["NoReturn"] if arguments.values.any?(&.==(["NoReturn"]))
      receiver = "::" if method.owner == "::"
      key = {site, receiver}
      return unless lookup.active.add?(key)
      begin
        return unless definition = lookup.definition(site, @query.expanded_method_source(method))
        return if definition.return_type || definition.abstract?
        bindings = @query.generic_bindings_for(method.owner)
        unless method.free_vars.empty?
          free = infer_free_var_bindings(method, call, method.free_vars)
          bindings = bindings.reject { |name, _| method.free_vars.includes?(name) }.merge(free)
        end
        child = Inference.new("", Int32::MAX, Int32::MAX, @query)
        outputs = result_block_types(method, call, receiver) unless exiting_block
        if outputs && definition.uses_block_arg? && (restriction = method.block_restriction)
          output = Contracts.split_proc_restriction(restriction).try(&.[1])
          outputs = ["Nil"] if output.in?("", "Void", "::Void")
        end
        child.infer_instantiated_body(lookup, definition, method, receiver, bindings, arguments, outputs, exiting_block)
      ensure
        lookup.active.delete(key)
      end
    end

    private def abstract_result(method, call, receiver, returns) : Array(String)?
      return unless @call_result_lookup.try(&.step?)
      methods = @query.result_implementations(receiver, call, class_method: method.class_method) do |arg|
        result_expression(arg, [] of String) || [] of String
      end
      return if methods.empty?
      results = [] of String
      methods.each do |owner, target|
        return if target.abstract_def || !@call_result_lookup.try(&.step?)
        types = method_return_types(target, call, owner)
        if types.empty? && !target.return_type
          types = instantiate_source_result(target, call, owner, returns) || return
        end
        return if types.empty?
        results |= types
      end
      TypeUtils.join_results(results)
    end

    private def result_argument(arg, returns)
      case arg.single_expression
      when Crystal::Call, Crystal::If, Crystal::Unless, Crystal::Case, Crystal::And, Crystal::Or, Crystal::ExceptionHandler
        return result_expression(arg, returns || [] of String) || [] of String
      end
      types = normalized_types(argument_value_types(arg))
      return types unless returns && types.empty?
      result_expression(arg, returns) || types
    end

    private def result_block_types(method, call, receiver) : Array(String)?
      with_call_block(call) do |block, body|
        return with_block_arguments(call, block, [receiver], method) do
          result_expression(body, [] of String) if ResultEffects.safe?(body)
        end
      end
      if arg = call.block_arg.as?(Crystal::Var)
        return @result_yield_types if instantiated_block?(arg) && @result_yield_types
        outputs = block_output_types(call, receiver, method)
        return outputs unless outputs.empty? || outputs.includes?("_")
      end
    end

    private def instantiated_block?(arg : Crystal::Var) : Bool
      arg.name == @current_def.try(&.block_arg.try(&.name)) && !@local_types.has_key?(arg.name)
    end

    protected def infer_instantiated_body(lookup, definition : Crystal::Def, method : MethodInfo, receiver : String, bindings, arguments, @result_yield_types, exiting_block) : Array(String)?
      @call_result_lookup = lookup
      bind_method(definition, method.owner, receiver, bindings, class_method: method.class_method)
      seed_indexed_ivar_types
      if @method_body
        @instance_var_types.transform_values! { |types| types.flat_map { |type| specialized_body_types(type) || [type] }.uniq }
      end
      bind_call_arguments(definition) do |arg|
        arguments[arg.name]? || arg.default_value.try { |value| result_expression(value, [] of String) }
      end

      body = definition.body
      return forwarded_exit(body.single_expression) if exiting_block
      returns = [] of String
      tail = result_expression(body, returns) || return
      types = TypeUtils.join_results(returns + tail)
      types.empty? ? ["NoReturn"] : types
    end

    private def returning_block(call : Crystal::Call)
      block = call.block || return
      return if block.unpacks || block.splat_index
      exit = block.body.single_expression.as?(Crystal::Return) || return
      return if exit.exp.try { |value| !ResultEffects.safe?(value) }
      block
    end

    private def forwarded_exit(body : Crystal::ASTNode) : Array(String)?
      return ["Nil"] if conditional_yield_loop?(body)
      case body
      when Crystal::Return
        ["NoReturn"] if body.exp.try(&.single_expression).is_a?(Crystal::Yield)
      when Crystal::Call
        return unless body.block.try(&.body.single_expression).is_a?(Crystal::Yield)
        ["NoReturn"] if result_call(body, [] of String, forwarding_exit: true) == ["NoReturn"]
      when Crystal::Expressions
        tail = body.expressions.last?.as?(Crystal::Call) || return
        return unless tail.name == "raise" && !tail.obj && ResultEffects.only_yield_returns?(body)
        ["NoReturn"] if result_call(tail, [] of String) == ["NoReturn"]
      end
    end

    private def conditional_yield_loop?(body)
      if body.is_a?(Crystal::Expressions)
        body.expressions[0...-1].each do |statement|
          return false unless statement.is_a?(Crystal::Assign) && statement.target.is_a?(Crystal::Var) && statement.value.simple_literal?
        end
        body = body.expressions.last?
      end
      (body.is_a?(Crystal::While) || body.is_a?(Crystal::Until)) && body.cond.single_expression.is_a?(Crystal::Call) &&
        body.body.single_expression.is_a?(Crystal::Yield) && ResultEffects.safe?(body)
    end

    private def result_expression(node : Crystal::ASTNode, returns : Array(String), *, used = true) : Array(String)?
      return unless @call_result_lookup.try(&.step?)
      result = case node
               when Crystal::Expressions
                 types = ["Nil"]
                 last = node.expressions.size - 1
                 node.expressions.each_with_index do |expression, i|
                   types = result_expression(expression, returns, used: used && i == last) || return
                   break if types == ["NoReturn"]
                 end
                 types
               when Crystal::Return
                 types = node.exp ? (result_expression(node.exp.not_nil!, returns) || return) : ["Nil"]
                 returns.concat(types.reject(&.==("NoReturn")))
                 ["NoReturn"]
               when Crystal::If, Crystal::Unless
                 result_conditional(node, returns, used)
               when Crystal::And, Crystal::Or
                 result_short_circuit(node, returns, used)
               when Crystal::Assign
                 result_assignment(node, returns, used)
               when Crystal::TypeDeclaration
                 if (var = node.var.as?(Crystal::Var)) && (value = node.value)
                   types = result_assignment(Crystal::Assign.new(var, value), returns, true) || return
                   return types if types == ["NoReturn"]
                   declared = normalized_types(body_type_names(node.declared_type.to_s))
                   return unless types.all? { |type| declared.includes?(type) }
                   used ? types : [] of String
                 end
               when Crystal::OpAssign
                 if node.op == "||" && (field = node.target).is_a?(Crystal::ClassVar | Crystal::InstanceVar)
                   if result_field_types(field)
                     write = Crystal::Assign.new(field, node.value)
                     result_short_circuit(Crystal::Or.new(field, write), returns, used)
                   elsif node.value.as?(Crystal::HashLiteral).try(&.of) || node.value.as?(Crystal::ArrayLiteral).try(&.of)
                     result_assignment(Crystal::Assign.new(field, node.value), returns, used)
                   end
                 elsif node.target.is_a?(Crystal::Var)
                   if node.op.in?("&&", "||")
                     write = Crystal::Assign.new(node.target, node.value)
                     condition = node.op == "||" ? Crystal::Or.new(node.target, write) : Crystal::And.new(node.target, write)
                     result_short_circuit(condition, returns, used)
                   else
                     value = Crystal::Call.new(node.target, node.op, [node.value])
                     result_assignment(Crystal::Assign.new(node.target, value), returns, used)
                   end
                 end
               when Crystal::MultiAssign
                 result_multi_assignment(node, returns, used)
               when Crystal::Yield
                 used ? @result_yield_types : [] of String
               when Crystal::Case
                 result_case(node, returns, used)
               when Crystal::ExceptionHandler
                 result_exception_handler(node, returns, used)
               when Crystal::While, Crystal::Until
                 if !used && (assign = node.cond.single_expression.as?(Crystal::Assign)) &&
                    assign.target.is_a?(Crystal::Var) && ResultEffects.safe?(assign.value)
                   types = result_assignment(assign, returns, true) || return
                   return types if types == ["NoReturn"]
                   effects = BlockEffects.new(@local_types, nil)
                   node.body.accept(effects)
                   [] of String if effects.safe? && effects.writes.empty?
                 end
               when Crystal::Select, Crystal::MacroIf, Crystal::MacroFor
                 nil
               when Crystal::Call
                 if used || node.name == "raise"
                   result_call(node, returns)
                 else
                   result_discarded_call(node, returns)
                 end
               else
                 if used
                   result_leaf(node, returns)
                 elsif ResultEffects.safe?(node)
                   [] of String
                 end
               end
      result if result && result.sum(&.bytesize) <= MAX_RESULT_BYTES
    end

    private def result_discarded_call(call, returns) : Array(String)?
      return [] of String if ResultEffects.safe?(call)
      block = call.block || return
      return unless ResultEffects.safe?(call, skipping: block)
      effects = ResultEffects.block_effects(block, @local_types) || return
      writes = effects.writes

      receiver = call.obj ? result_expression(call.obj.not_nil!, returns) : self_types[0]
      return receiver if receiver == ["NoReturn"]
      return unless receiver && receiver.size == 1
      arm = receiver.first
      class_method = call.obj ? arm.ends_with?(".class") : class_method_context?
      matches = result_methods(arm.rchop(".class"), class_method, call, returns)
      return unless matches.size == 1
      method = matches.first
      return ["NoReturn"] if method.return_type == "NoReturn"
      if effects.returns?
        return unless writes.empty? && method.yields && !method.block_restriction
        return unless (lookup = @call_result_lookup) && lookup.step? && (site = MethodSite.for(method))
        definition = lookup.definition(site, @query.expanded_method_source(method)) || return
        return unless conditional_yield_loop?(definition.body)
      else
        return [] of String if writes.empty? && method.return_type
        return unless method.block_restriction
        input_types = contract_block_inputs(arm.rchop(".class"), method, call)
      end

      with_block_arguments(call, block, [arm.rchop(".class")], method, inputs: input_types) do |locals|
        block_result = result_expression(block.body, returns, used: false) || return
        return if !effects.returns? && block_result == ["NoReturn"]
        return unless writes.all? { |name| @local_types[name]? == locals[name]? && !@local_types[name].empty? }
        [] of String
      end
    end

    private def enum_case_member?(cond : Crystal::ASTNode, subject_types : Array(String)) : Bool
      return false unless cond.is_a?(Crystal::Path)
      return false unless subject_types.all? { |t| @query.find_type_info(t).try(&.kind.enum?) }
      return false unless resolved = @query.resolve_type_name(cond.to_s, namespace: @current_type_name)
      return false unless @query.find_type_info(resolved).try(&.kind.constant?)
      parents = @query.parent_types_for(resolved)
      !parents.empty? && parents.all? { |p| subject_types.includes?(@query.resolve_type_name(p, namespace: @current_type_name) || p) }
    end

    private def result_case(node : Crystal::Case, returns : Array(String), used : Bool) : Array(String)?
      subject = node.cond.try(&.single_expression) || return
      return unless ResultEffects.safe?(subject, skipping: case_assignment(subject))
      incoming = result_expression(subject, returns)
      return if incoming.try(&.empty?)
      return incoming if incoming == ["NoReturn"]
      base = current_state
      target = case_target(subject)
      exact = base[3][target.name]? if target.is_a?(Crystal::Var)
      remaining = incoming

      out_types = [] of String
      live_states = [] of typeof(base)
      each_case_branch(node) do |conds, body|
        break if remaining.try(&.empty?)
        if conds
          patterns = conds.map do |cond|
            pattern = case_pattern(cond)
            return unless pattern || cond.simple_literal? || (incoming && enum_case_member?(cond, incoming))
            pattern
          end
          narrowed, remaining = split_case_types(remaining, patterns, exact)
          next if narrowed.try(&.empty?)
        else
          narrowed = remaining
        end
        restore_state(base)
        set_reference_types(target, narrowed) if target && narrowed
        types = body ? result_expression(body, returns, used: used) : ["Nil"]
        return unless types
        next if types == ["NoReturn"]
        out_types |= types
        live_states << current_state
      end

      if first_live = live_states.first?
        restore_state(first_live)
        live_states[1..].each { |st| merge_result_state(st) }
        used ? out_types : [] of String
      else
        restore_state(base)
        ["NoReturn"]
      end
    end

    private def result_exception_handler(node : Crystal::ExceptionHandler, returns : Array(String), used : Bool) : Array(String)?
      pre_state = current_state
      body_used = used && node.else.nil?
      body_types = result_expression(node.body, returns, used: body_used) || return
      if (else_node = node.else) && body_types != ["NoReturn"]
        body_types = result_expression(else_node, returns, used: used) || return
      end
      live_states = [] of typeof(pre_state)
      out_types = [] of String
      if body_types != ["NoReturn"]
        out_types |= body_types
        live_states << current_state
      end
      post_body = current_state
      if rescues = node.rescues
        rescues.each do |resc|
          restore_state(pre_state)
          merge_result_state(post_body) if body_types != ["NoReturn"]
          if rname = resc.name
            rtypes = if types = resc.types
                       types.flat_map { |t| body_type_names(t.to_s) }.uniq
                     else
                       ["Exception+"]
                     end
            set_local_types(rname, rtypes) unless rtypes.empty?
          end
          r_res = result_expression(resc.body, returns, used: used) || return
          if r_res != ["NoReturn"]
            out_types |= r_res
            live_states << current_state
          end
        end
      end
      if first_live = live_states.first?
        restore_state(first_live)
        live_states[1..].each { |st| merge_result_state(st) }
      else
        restore_state(pre_state)
      end
      if ens = node.ensure
        ens_types = result_expression(ens, returns, used: false) || return
        return ["NoReturn"] if ens_types == ["NoReturn"]
      end
      return ["NoReturn"] if live_states.empty?
      used ? out_types : [] of String
    end

    private def result_conditional(node, returns, used) : Array(String)?
      cond = node.cond.single_expression
      then_truthy = node.is_a?(Crystal::If)
      unless (known = result_predicate(cond)).nil?
        return result_expression(known == then_truthy ? node.then : node.else, returns, used: used)
      end
      condition = result_expression(cond, returns, used: false) || return
      return condition if condition == ["NoReturn"]

      base = current_state
      refine_result_condition(cond, then_truthy)
      left = result_expression(node.then, returns, used: used) || return
      left_state = current_state
      restore_state(base)
      refine_result_condition(cond, !then_truthy)
      right = result_expression(node.else, returns, used: used) || return
      return right if left == ["NoReturn"]
      if right == ["NoReturn"]
        restore_state(left_state)
        return left
      end

      merge_result_state(left_state)
      left | right
    end

    private def result_predicate(node : Crystal::ASTNode) : Bool?
      case node
      when Crystal::Or, Crystal::And
        left = result_predicate(node.left)
        return if left.nil?
        return left if left == node.is_a?(Crystal::Or)
        result_predicate(node.right)
      when Crystal::IsA
        if @compiler_seed && (var = node.obj.as?(Crystal::Var)) && (pattern = case_pattern(node.const))
          types = types_for(var.name)
          unless types.empty?
            yes, no = split_case_types(types, [pattern], @exact_locals[var.name]?)
            return false if yes.try(&.empty?)
            return true if no.try(&.empty?)
          end
        end
        if node.nil_check?
          return unless var = node.obj.as?(Crystal::Var)
          types = types_for(var.name)
          return true if types == ["Nil"]
          false if TypeUtils.tuple_element_types(types)
        elsif disjoint_class_test?(node)
          false
        end
      when Crystal::Call
        return unless node.name == "empty?" && (var = node.obj.as?(Crystal::Var)) && !node.has_any_args? && !node.block
        types = types_for(var.name)
        return unless tuple = TypeUtils.tuple_element_types(types)
        methods = @query.methods_named(types.first, node.name, class_method: false).select(&.accepts?(node))
        tuple.empty? if methods.size == 1 && Lightweight.stdlib_source?(methods.first.location.try(&.original_filename), "indexable.cr")
      end
    end

    private def result_short_circuit(node, returns, used)
      if !used && ResultEffects.safe?(node)
        return [] of String
      end
      value = result_expression(node.left, returns) || return
      return value if value == ["NoReturn"]
      falsey = value.select { |type| type.in?("Nil", "Bool", "Pointer") || type.starts_with?("Pointer(") }
      truthy = value.reject(&.==("Nil"))
      short_on_truthy = node.is_a?(Crystal::Or)
      first, remaining = short_on_truthy ? {truthy, falsey} : {falsey, truthy}
      return used ? first : [] of String if remaining.empty?
      state = current_state
      refine_result_condition(node.left.single_expression, !short_on_truthy)
      second = result_expression(node.right, returns, used: used) || return
      return second if first.empty?
      other_state = current_state
      restore_state(state)
      refine_result_condition(node.left.single_expression, short_on_truthy)
      merge_result_state(other_state) unless second == ["NoReturn"]
      used ? (first | second.reject(&.==("NoReturn"))) : [] of String
    end

    private def merge_result_state(other)
      @local_types = merge_result_locals(other[0], @local_types)
      @instance_var_types = merge_result_locals(other[1], @instance_var_types)
      @class_var_types = merge_result_locals(other[2], @class_var_types)
      @exact_locals.clear
    end

    private def refine_result_condition(cond, truthy)
      if cond.is_a?(Crystal::Assign)
        refine_truthiness(cond.target, truthy: truthy)
      else
        apply_condition_refinement(cond, truthy: truthy)
      end
    end

    private def merge_result_locals(left, right)
      (left.keys | right.keys).to_h do |name|
        a = left[name]? || ["Nil"]
        b = right[name]? || ["Nil"]
        {name, a.empty? || b.empty? ? [] of String : a | b}
      end
    end

    private def result_assignment(node, returns, used) : Array(String)?
      return unless ResultEffects.safe?(node.value, checking_writes: false) ||
                    (@result_yield_types == ["NoReturn"] && ResultEffects.only_yield_returns?(node.value))
      types = result_expression(node.value, returns)
      return types if types == ["NoReturn"]
      case target = node.target
      when Crystal::Var
        set_local_types(target.name, types || [] of String)
      when Crystal::InstanceVar
        @instance_var_types[target.name] = types || [] of String
      when Crystal::ClassVar
        @class_var_types[target.name] = types || [] of String
      else
        return unless ResultEffects.safe?(node.target)
      end
      used ? types : [] of String
    end

    private def result_multi_assignment(node, returns, used) : Array(String)?
      return if used || !node.values.all? { |value| ResultEffects.safe?(value, checking_writes: false) }
      if node.values.size == 1 && node.targets.size > 1
        whole = result_expression(node.values.first, returns)
        return whole if whole == ["NoReturn"]
        values = TypeUtils.tuple_element_types(whole) if whole
      elsif node.values.size == node.targets.size
        values = node.values.map { |value| result_expression(value, returns) || [] of String }
        return ["NoReturn"] if values.includes?(["NoReturn"])
      end
      return if values && values.size < node.targets.size
      node.targets.each_with_index do |target, i|
        next if target.is_a?(Crystal::Underscore)
        return unless target.is_a?(Crystal::Var)
        set_local_types(target.name, values.try(&.[i]?) || [] of String)
      end
      [] of String
    end

    private def result_leaf(node, returns) : Array(String)?
      case node
      when Crystal::HashLiteral
        return if node.name
        keys = [] of String
        values = [] of String
        node.entries.each do |entry|
          key = result_expression(entry.key, returns) || return
          return key if key == ["NoReturn"]
          value = result_expression(entry.value, returns) || return
          return value if value == ["NoReturn"]
          keys |= key
          values |= value
        end
        if of = node.of
          body_type_names("::Hash(#{of.key}, #{of.value})")
        elsif !keys.empty? && !values.empty?
          ["Hash(#{join_union_types(keys)}, #{join_union_types(values)})"]
        end
      when Crystal::ArrayLiteral
        return if node.name
        elements = [] of String
        node.elements.each do |element|
          types = result_expression(element, returns) || return
          return types if types == ["NoReturn"]
          elements |= types
        end
        if type = node.of
          body_type_names("::Array(#{type})")
        elsif !elements.empty?
          ["Array(#{join_union_types(elements)})"]
        end
      when Crystal::NamedTupleLiteral
        parts = [] of String
        node.entries.each do |entry|
          types = result_expression(entry.value, returns) || return
          return types if types == ["NoReturn"]
          parts << "#{entry.key}: #{TypeUtils.join_results(types).join(" | ")}"
        end
        ["NamedTuple(#{parts.join(", ")})"]
      when Crystal::TupleLiteral
        tuple_literal_types(node.elements) do |element|
          types = result_expression(element, returns)
          return unless types || ResultEffects.safe?(element)
          types || [] of String
        end
      when Crystal::Var, Crystal::Self
        types = node.is_a?(Crystal::Self) || node.name == "self" ? result_self_types : types_for(node.name)
        types unless types.empty?
      when Crystal::InstanceVar, Crystal::ClassVar
        result_field_types(node)
      when Crystal::Not, Crystal::IsA, Crystal::RespondsTo,
           Crystal::SizeOf, Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf, Crystal::OffsetOf,
           Crystal::Path, Crystal::Generic, Crystal::NilLiteral, Crystal::Nop, Crystal::BoolLiteral, Crystal::NumberLiteral,
           Crystal::CharLiteral, Crystal::StringLiteral, Crystal::StringInterpolation,
           Crystal::SymbolLiteral, Crystal::RegexLiteral, Crystal::RangeLiteral, Crystal::Cast, Crystal::NilableCast
        types = normalized_types(argument_value_types(node))
        types unless types.empty?
      end
    end

    private def result_field_types(node : Crystal::InstanceVar | Crystal::ClassVar) : Array(String)?
      types = node.is_a?(Crystal::InstanceVar) ? @instance_var_types[node.name]? : @class_var_types[node.name]?
      return if masked_field?(node.name) && (types.nil? || types.empty?)
      if (types.nil? || types.empty?) && node.is_a?(Crystal::InstanceVar) && (receiver = @result_self_type) && receiver != @current_type_name
        types = @query.instance_var_types_for(receiver, node.name, verified_only: true)
      end
      if (types.nil? || types.empty?) && (name = @current_type_name)
        types = node.is_a?(Crystal::InstanceVar) ? @query.instance_var_types_for(name, node.name) : @query.class_var_types_for(name, node.name)
      end
      return unless types && !types.empty?
      normalized_types(types).map do |type|
        next type unless type.includes?("::") && (member = @query.resolve_type_name(type, namespace: @current_type_name))
        next type unless (parents = @query.constant_types(member)) && parents.size == 1
        parent = parents.first
        @query.find_type_info(parent).try(&.kind.enum?) ? parent : type
      end.uniq
    end

    private def result_self_types
      types, metaclass = self_types
      metaclass ? types.map { |type| "#{type}.class" } : types
    end

    private def result_call(call, returns, *, forwarding_exit = false) : Array(String)?
      exit = returning_block(call)
      return unless ResultEffects.safe?(call, checking_writes: false, skipping: exit)
      if call.name == "spawn" && !exit && stdlib_spawn_call?(call)
        return ["Fiber"]
      end
      if call.name == "call" && (block = call.obj.as?(Crystal::Var)) && instantiated_block?(block)
        return @result_yield_types
      end
      if call.name == "nil?" && call.obj && call.args.empty? && !call.block && !call.block_arg
        return ["Bool"]
      end
      obj = Lightweight.call_receiver(call)
      receivers = if obj
                    result_expression(obj, returns)
                  elsif call.global? || self_types[0].empty?
                    ["::"]
                  else
                    result_self_types
                  end
      return unless receivers
      return receivers if receivers == ["NoReturn"]
      receivers = @query.receiver_arms(receivers)
      if projected = tuple_call_types(call, receivers)
        return projected.empty? ? nil : projected
      end
      result = [] of String
      receivers.each do |arm|
        receiver = arm.rchop(".class")
        matches = result_methods(receiver, arm != receiver, call, returns, union: receivers.size > 1)
        if matches.empty? && !obj && receiver != "::"
          matches = result_methods("::", false, call, returns)
          receiver = "::"
        end
        if matches.size > 1
          return unless shared_result_site?(matches, call)
          results = matches.map { |method| method_return_types(method, call, receiver) }.uniq!
          return unless results.size == 1 && !results.first.empty?
          result |= results.first
          next
        end
        method = matches.first? || return
        types = if tuple = tuple_constructor_type(receiver, call, method)
                  [tuple]
                elsif exit || forwarding_exit
                  return unless instantiate_source_result(method, call, receiver, exiting_block: true) == ["NoReturn"]
                  if exit
                    with_block_arguments(call, exit, [receiver], method) { result_expression(exit.body, returns) } || return
                  end
                  ["NoReturn"]
                elsif !method.block_result.unknown?
                  result_block_types(method, call, receiver).try { |outputs| method.block_result.apply(outputs) }
                elsif method.returns_argument? || method.return_type || primitive_return_type(method, receiver)
                  method_return_types(method, call, receiver, returns: returns)
                elsif call.name.in?("[]", "[]?") && call.args.size == 1 && Lightweight.stdlib_source?(method.location.try(&.original_filename), "hash.cr")
                  container_call_types(receiver, call.name)
                elsif reflected = result_reflected_identity(method, call, returns)
                  reflected
                else
                  instantiate_source_result(method, call, receiver, returns)
                end
        return if !types || types.empty?
        result |= types
      end
      TypeUtils.join_results(result)
    end

    private def stdlib_spawn_call?(call : Crystal::Call) : Bool
      return false if call.obj || call.block_arg
      return false unless call.args.size == 1 && !call.block || call.args.empty? && call.block
      return false if call.args.first?.is_a?(Crystal::Splat | Crystal::DoubleSplat)
      return false if call.named_args.try(&.any? { |arg| !arg.name.in?("name", "same_thread") })
      return false unless @query.stdlib_macro?("spawn", "concurrent.cr")
      if !call.global? && (owner = @result_self_type || @current_type_name)
        return false unless @query.methods_named(owner, "spawn", class_method: class_method_context?).empty?
      end
      @query.top_level_methods.none? do |method|
        method.name == "spawn" && !Lightweight.stdlib_source?(method.location.try(&.original_filename), "concurrent.cr")
      end
    end

    private def result_methods(receiver, class_method, call, returns, *, union = false)
      if receiver == "::"
        candidates = @query.top_level_methods.select { |method| method.name == call.name }
        return match_result_methods(candidates, receiver, call, returns)
      end
      candidates = if union && !class_method
                     @query.union_member_methods(receiver, call.name)
                   else
                     @query.methods_named(receiver, call.name, class_method: class_method, include_macros: false)
                   end
      matches = match_result_methods(candidates, receiver, call, returns)
      if matches.empty? && !class_method
        return @query.result_implementations(receiver, call, class_method: false) do |arg|
          result_expression(arg, returns) || [] of String
        end.map(&.[1])
      end
      matches
    end

    private def match_result_methods(candidates, receiver, call, returns)
      call = constructor_call(receiver, call)
      matches = candidates.select(&.accepts?(call))
      return matches if matches.size <= 1 || shared_result_site?(matches, call)
      matches = @query.applicable_methods(matches, receiver, call, strict: true) do |arg|
        result_expression(arg, returns) || [] of String
      end
      if matches.size == 2 && !call.has_any_args? && !call.block && !call.block_arg
        wrapper, original = matches.sort_by(&.args.size)
        if wrapper.args.empty? && !wrapper.double_splat && !original.double_splat &&
           wrapper.return_type && !wrapper.name_location && original.name_location &&
           original.location && wrapper.location == original.location && wrapper.owner == original.owner &&
           (!original.return_type || original.return_type == wrapper.return_type) &&
           !original.args.empty? && original.args.all?(&.optional)
          return [wrapper]
        end
      end
      matches
    end

    private def shared_result_site?(matches, call)
      return false if call.block || call.block_arg
      target = matches.first
      return false unless target.return_type && (site = MethodSite.for(target))
      matches.all? do |method|
        MethodSite.for(method) == site && method.owner == target.owner && method.origin == target.origin &&
          method.return_type == target.return_type && !method.abstract_def && !method.returns_argument? && method.free_vars.empty?
      end
    end

    private def result_reflected_identity(method, call, returns)
      return unless method.name == "additive_identity" && method.owner.partition('(').first == "Enumerable"
      return unless Lightweight.stdlib_source?(method.location.try(&.original_filename), "enumerable.cr")
      return unless (argument = call.args.first?.as?(Crystal::Generic)) && argument.name.to_s == "Reflect"
      return unless (type_of = argument.type_vars.first?.as?(Crystal::TypeOf)) && type_of.expressions.size == 1
      return unless (yield_node = type_of.expressions.first.as?(Crystal::Yield)) && yield_node.exps.size == 1
      return unless (element = yield_node.exps.first.as?(Crystal::Call)) && element.name == "element_type" && element.obj.to_s == "Enumerable"
      return unless (types = @result_yield_types) && types.size == 1 && types.first != "NoReturn"

      type = types.first
      identity = Crystal::Call.new(nil, "additive_identity")
      matches = result_methods(type, true, identity, returns)
      if matches.empty?
        identity = Crystal::Call.new(nil, "zero")
        matches = result_methods(type, true, identity, returns)
      end
      return unless matches.size == 1
      target = matches.first
      if target.return_type
        method_return_types(target, identity, type)
      else
        instantiate_source_result(target, identity, type)
      end
    end

    private class ResultEffects < Crystal::Visitor
      getter? safe = true
      getter writes = Set(String).new
      @shadowed = [] of Array(String)

      def self.safe?(node, *, checking_writes = true, skipping : Crystal::Block | Crystal::Assign | Nil = nil)
        visitor = new(checking_writes, skipping: skipping)
        node.accept(visitor)
        visitor.safe?
      end

      def self.block_effects(block, locals)
        visitor = new(true, locals: locals, allow_returns: true)
        block.accept(visitor)
        visitor if visitor.safe?
      end

      getter? returns = false
      getter? returns_yield = false

      def self.only_yield_returns?(body)
        visitor = new(false, allow_return_yield: true)
        body.accept(visitor)
        visitor.safe? && visitor.returns_yield?
      end

      def initialize(@checking_writes : Bool, @skipping : Crystal::Block | Crystal::Assign | Nil = nil, @locals : Hash(String, Array(String))? = nil, @allow_return_yield = false, @allow_returns = false)
        @remaining = 384
      end

      def visit_any(node)
        @remaining -= 1
        @safe = false if @remaining < 0
        @safe
      end

      def visit(node : Crystal::Def | Crystal::ProcLiteral)
        false
      end

      def visit(node : Crystal::Block)
        return false if node.same?(@skipping)
        if @locals
          names = node.args.map(&.name)
          node.unpacks.try &.each_value do |unpack|
            names.concat(unpack.expressions.compact_map { |exp| exp.as?(Crystal::Var).try(&.name) })
          end
          @shadowed << names
        end
        @safe
      end

      def end_visit(node : Crystal::Block)
        @shadowed.pop if @locals && !node.same?(@skipping)
      end

      def visit(node : Crystal::Return)
        if @allow_returns
          @returns = true
          return true
        end
        if @allow_return_yield && node.exp.try(&.single_expression).is_a?(Crystal::Yield)
          @returns_yield = true
        else
          @safe = false
        end
      end

      def visit(node : Crystal::Break | Crystal::MacroExpression | Crystal::MacroIf | Crystal::MacroFor)
        @safe = false
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign)
        check_write(node.target) unless node.same?(@skipping)
        @safe
      end

      def visit(node : Crystal::MultiAssign)
        node.targets.each { |target| check_write(target) }
        @safe
      end

      private def check_write(target)
        return unless @checking_writes
        if (locals = @locals) && target.is_a?(Crystal::Var)
          name = target.name
          @writes << name if locals.has_key?(name) && @shadowed.none?(&.includes?(name))
        else
          @safe = false
        end
      end

      def visit(node : Crystal::TypeDeclaration | Crystal::Next)
        @safe = false if @checking_writes
        @safe
      end

      def visit(node : Crystal::ASTNode)
        @safe
      end
    end

    private class BlockEffects < ResultEffects
      def initialize(locals, @pending_calls : Set(UInt64)?)
        super(true, locals: locals)
      end

      def visit(node : Crystal::Call)
        @safe = false if @pending_calls.try(&.includes?(node.object_id))
        @safe
      end

      def visit(node : Crystal::ProcLiteral)
        @safe = false
      end

      def visit(node : Crystal::Break | Crystal::Next)
        true
      end
    end
  end
end

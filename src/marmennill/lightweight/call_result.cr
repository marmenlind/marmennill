require "./inference"

module Marmennill::Lightweight
  private class CallResultLookup
    MAX_STEPS = 384
    MAX_FILES =   5

    @steps = 0
    @sources = {} of String => Crystal::ASTNode?
    @definitions = {} of MethodSite => Crystal::Def?
    getter active = Set({MethodSite, String}).new

    def initialize(filename : String?, ast : Crystal::ASTNode?, @read_source : Proc(String, String?)?, *, budget : Time::Span = 100.milliseconds)
      @sources[filename || ""] = ast
      @deadline = Time.instant + budget
    end

    def available? : Bool
      @steps < MAX_STEPS && Time.instant < @deadline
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

  class Inference
    MAX_CALL_SOURCE_BYTES = 256 * 1024
    private MAX_RESULT_BYTES      = 8192

    @call_result_lookup : CallResultLookup?
    @same_file_result_lookup : CallResultLookup?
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
      lookup = @call_result_lookup ||= CallResultLookup.new(@filename, @ast, read_source, budget: 40.milliseconds)
      return [] of String unless lookup.available? && ResultEffects.safe?(call, checking_writes: false)
      types = instantiate_source_result(method, call, receiver)
      types && lookup.available? ? nil_last(types) : [] of String
    end

    private def same_file_call_return_types(method : MethodInfo, call : Crystal::Call, receiver : String) : Array(String)
      lookup = @same_file_result_lookup ||= CallResultLookup.new(@filename, @ast, nil, budget: 25.milliseconds)
      saved = @call_result_lookup
      @call_result_lookup = lookup
      source_call_return_types(method, call, receiver, nil)
    ensure
      @call_result_lookup = saved
    end

    private def instantiate_source_result(method : MethodInfo, call : Crystal::Call, receiver : String, arguments = result_arguments(method, call)) : Array(String)?
      return if method.macro || method.abstract_def || method.backing_ivar || method.double_splat || method.args.any? { |arg| arg.splat && !arg.name.empty? }
      return if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      return unless (lookup = @call_result_lookup) && lookup.step? && (site = MethodSite.for(method))
      receiver = "::" if method.owner == "::"
      key = {site, receiver}
      return unless lookup.active.add?(key)
      begin
        expanded_source = method.expanded_source unless @query.overlay?
        return unless definition = lookup.definition(site, expanded_source)
        return if definition.return_type || definition.abstract? || definition.body.is_a?(Crystal::Nop)
        bindings = @query.generic_bindings_for(method.owner)
        unless method.free_vars.empty?
          free = infer_free_var_bindings(method, call, method.free_vars)
          bindings = bindings.reject { |name, _| method.free_vars.includes?(name) }.merge(free)
        end
        child = Inference.new("", Int32::MAX, Int32::MAX, @query)
        child.infer_instantiated_body(lookup, definition, method, receiver, bindings,
          arguments, result_block_types(method, call, receiver))
      ensure
        lookup.active.delete(key)
      end
    end

    private def result_arguments(method, call, returns : Array(String)? = nil)
      arguments = {} of String => Array(String)
      call.args.each_with_index do |arg, i|
        if formal = method.argument_for(i, nil)
          arguments[formal.name] = result_argument(arg, returns)
        end
      end
      call.named_args.try &.each do |actual|
        if formal = method.argument_for(0, actual.name)
          arguments[formal.name] = result_argument(actual.value, returns)
        end
      end
      arguments
    end

    private def result_argument(arg, returns)
      types = normalized_types(infer_types(arg))
      types = types.map { |type| "#{type}.class" } if class_receiver?(arg.single_expression)
      return types unless returns && types.empty?
      result_expression(arg, returns) || types
    end

    private def result_block_types(method, call, receiver) : Array(String)?
      return unless call.block || call.block_arg
      if block = call.block
        state = current_state
        begin
          seed_block_arg_types(call, block, [receiver], method)
          return unless ResultEffects.safe?(block.body)
          return result_expression(block.body, [] of String)
        ensure
          restore_state(state)
        end
      elsif proc_lit = call.block_arg.as?(Crystal::ProcLiteral)
        state = current_state
        begin
          seed_proc_block_arg_types(call, proc_lit, [receiver], method)
          return unless ResultEffects.safe?(proc_lit.def.body)
          return result_expression(proc_lit.def.body, [] of String)
        ensure
          restore_state(state)
        end
      elsif arg = call.block_arg.as?(Crystal::Var)
        if instantiated_block?(arg) && @result_yield_types
          return @result_yield_types
        end
        outputs = block_output_types(call, receiver, method)
        return outputs unless outputs.empty? || outputs.includes?("_")
      end
      nil
    end

    private def instantiated_block?(arg : Crystal::Var) : Bool
      arg.name == @current_def.try(&.block_arg.try(&.name)) && !@local_types.has_key?(arg.name)
    end

    protected def infer_instantiated_body(lookup, @current_def : Crystal::Def, method : MethodInfo, receiver : String, bindings, arguments, @result_yield_types) : Array(String)?
      @call_result_lookup = lookup
      @current_type_name = method.owner unless method.owner == "::"
      @result_self_type = receiver unless receiver == "::"
      @class_method_context = method.class_method
      unless bindings.empty?
        @method_body = Summary::MethodBody.new.tap { |body| body.bindings << bindings }
      end
      seed_indexed_ivar_types
      if @method_body
        @instance_var_types.transform_values! { |types| types.flat_map { |type| specialized_body_types(type) || [type] }.uniq }
      end
      @current_def.not_nil!.args.each do |arg|
        next if arg.name.empty?
        types = arguments[arg.name]? || arg.default_value.try { |value| result_expression(value, [] of String) }
        set_local_types(arg.name, types || [] of String)
      end

      returns = [] of String
      tail = result_expression(@current_def.not_nil!.body, returns) || return
      types = (returns | tail).reject(&.==("NoReturn"))
      types.empty? ? ["NoReturn"] : types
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
               when Crystal::OpAssign
                 if node.target.is_a?(Crystal::Var) && !node.op.in?("&&", "||")
                   value = Crystal::Call.new(node.target, node.op, [node.value])
                   result_assignment(Crystal::Assign.new(node.target, value), returns, used)
                 end
               when Crystal::MultiAssign
                 result_multi_assignment(node, returns, used)
               when Crystal::Yield
                 used ? @result_yield_types : [] of String
               when Crystal::Case
                 result_case(node, returns, used)
               when Crystal::ExceptionHandler
                 result_exception_handler(node, returns, used)
               when Crystal::While, Crystal::Until, Crystal::Select, Crystal::MacroIf, Crystal::MacroFor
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
      writes = ResultEffects.captured_writes(block, @local_types) || return

      receiver = call.obj ? result_expression(call.obj.not_nil!, returns) : self_types[0]
      return receiver if receiver == ["NoReturn"]
      return unless receiver && receiver.size == 1
      arm = receiver.first
      class_method = call.obj ? arm.ends_with?(".class") : class_method_context?
      matches = result_methods(arm.rchop(".class"), class_method, call, returns)
      return unless matches.size == 1
      method = matches.first
      return ["NoReturn"] if method.return_type == "NoReturn"
      return [] of String if writes.empty? && method.return_type
      return unless method.block_restriction

      state = current_state
      begin
        input_types = contract_block_inputs(arm.rchop(".class"), method, call)
        seed_block_arg_types(call, block, inputs: input_types)
        block_result = result_expression(block.body, returns, used: false)
        return if !block_result || block_result == ["NoReturn"]
        return unless writes.all? { |name| @local_types[name]? == state[0][name]? && !@local_types[name].empty? }
        [] of String
      ensure
        restore_state(state)
      end
    end

    private def enum_case_member?(cond : Crystal::ASTNode, subject_types : Array(String)?) : Bool
      return false unless cond.is_a?(Crystal::Path) && subject_types && !subject_types.empty?
      return false unless subject_types.all? { |t| @query.find_type_info(t).try(&.kind.enum?) }
      return false unless resolved = @query.resolve_type_name(cond.to_s, namespace: @current_type_name)
      return false unless @query.find_type_info(resolved).try(&.kind.constant?)
      parents = @query.parent_types_for(resolved)
      !parents.empty? && parents.all? { |p| subject_types.includes?(@query.resolve_type_name(p, namespace: @current_type_name) || p) }
    end

    private def result_case(node : Crystal::Case, returns : Array(String), used : Bool) : Array(String)?
      subject = node.cond || return
      cond_types = result_expression(subject.single_expression, returns, used: false) || return
      return cond_types if cond_types == ["NoReturn"]
      base = current_state
      raw_target = subject.single_expression
      target = (raw_target.is_a?(Crystal::Assign) ? raw_target.target : raw_target).as?(Crystal::Var | Crystal::InstanceVar | Crystal::ClassVar)
      incoming = if target
                   case target
                   when Crystal::Var
                     types_for(target.name)
                   when Crystal::InstanceVar
                     (@instance_var_types[target.name]? || @current_type_name.try { |n| @query.instance_var_types_for(n, target.name) }).try { |t| normalized_types(t) }
                   when Crystal::ClassVar
                     (@class_var_types[target.name]? || @current_type_name.try { |n| @query.class_var_types_for(n, target.name) }).try { |t| normalized_types(t) }
                   end
                 else
                   cond_types
                 end
      remaining = incoming unless incoming.try(&.empty?)

      out_types = [] of String
      live_states = [] of typeof(base)
      node.whens.each do |arm|
        return unless arm.conds.all? { |c| case_pattern(c) || enum_case_member?(c, incoming) }
        previous = remaining
        narrowed = nil
        if target
          patterns = arm.conds.map { |c| case_pattern(c) }
          remaining = previous.try(&.reject { |type| patterns.any? { |p| p && matches_case_type?(type, p) } })
          exact_set = target.is_a?(Crystal::Var) ? base[3][target.name]? : nil
          narrowed = case_arm_types(previous, patterns, exact_set)
          next if narrowed && narrowed.empty?
        end
        restore_state(base)
        set_reference_types(target, narrowed) if target && narrowed
        arm_types = result_expression(arm.body, returns, used: used) || return
        if arm_types != ["NoReturn"]
          out_types |= arm_types
          live_states << current_state
        end
      end

      if else_branch = node.else
        if !target || !remaining || !remaining.empty?
          restore_state(base)
          set_reference_types(target, remaining) if target && remaining
          else_types = result_expression(else_branch, returns, used: used) || return
          if else_types != ["NoReturn"]
            out_types |= else_types
            live_states << current_state
          end
        end
      elsif !node.exhaustive?
        if !target || !remaining || !remaining.empty?
          restore_state(base)
          set_reference_types(target, remaining) if target && remaining
          out_types |= ["Nil"]
          live_states << current_state
        end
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
      condition = result_expression(cond, returns, used: false) || return
      return condition if condition == ["NoReturn"]
      then_truthy = node.is_a?(Crystal::If)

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
      return unless ResultEffects.safe?(node.value, checking_writes: false)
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
        values = TypeUtils.tuple_element_types(whole.first) if whole && whole.size == 1
      elsif node.values.size == node.targets.size
        values = node.values.map { |value| result_expression(value, returns) || [] of String }
        return ["NoReturn"] if values.includes?(["NoReturn"])
      end
      node.targets.each_with_index do |target, i|
        return unless target.is_a?(Crystal::Var)
        set_local_types(target.name, values.try(&.[i]?) || [] of String)
      end
      [] of String
    end

    private def result_leaf(node, returns) : Array(String)?
      case node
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
          parts << "#{entry.key}: #{nil_last(types).join(" | ")}"
        end
        ["NamedTuple(#{parts.join(", ")})"]
      when Crystal::TupleLiteral
        parts = [] of String
        node.elements.each do |element|
          types = result_expression(element, returns) || return
          return types if types == ["NoReturn"]
          parts << join_union_types(types)
        end
        ["Tuple(#{parts.join(", ")})"]
      when Crystal::Var
        types = node.name == "self" ? result_self_types : types_for(node.name)
        types unless types.empty?
      when Crystal::InstanceVar
        types = @instance_var_types[node.name]? || @current_type_name.try { |name| @query.instance_var_types_for(name, node.name) }
        normalized_types(types) if types && !types.empty?
      when Crystal::ClassVar
        types = @class_var_types[node.name]? || @current_type_name.try { |name| @query.class_var_types_for(name, node.name) }
        normalized_types(types) if types && !types.empty?
      when Crystal::Not, Crystal::IsA, Crystal::RespondsTo
        ["Bool"]
      when Crystal::SizeOf, Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf, Crystal::OffsetOf
        ["Int32"]
      when Crystal::Self
        types = result_self_types
        types unless types.empty?
      when Crystal::Path, Crystal::Generic
        types = normalized_types(infer_types(node))
        types = types.map { |type| "#{type}.class" } if class_receiver?(node)
        types unless types.empty?
      when Crystal::NilLiteral, Crystal::Nop, Crystal::BoolLiteral, Crystal::NumberLiteral,
           Crystal::CharLiteral, Crystal::StringLiteral, Crystal::StringInterpolation,
           Crystal::SymbolLiteral, Crystal::RegexLiteral, Crystal::Cast, Crystal::NilableCast
        types = normalized_types(infer_types(node))
        types unless types.empty?
      end
    end

    private def result_self_types
      types, metaclass = self_types
      metaclass ? types.map { |type| "#{type}.class" } : types
    end

    private def result_call(call, returns) : Array(String)?
      return unless ResultEffects.safe?(call, checking_writes: false)
      if call.name == "spawn" && stdlib_spawn_call?(call)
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
      result = [] of String
      receivers.each do |arm|
        receiver = arm.rchop(".class")
        matches = result_methods(receiver, arm != receiver, call, returns)
        if matches.empty? && !obj && receiver != "::"
          matches = result_methods("::", false, call, returns)
          receiver = "::"
        end
        return unless matches.size == 1
        method = matches.first
        types = if method.returns_block
                  result_block_types(method, call, receiver)
                elsif method.return_type
                  method_return_types(method, call, receiver)
                elsif arg = method.returned_argument(call)
                  result_expression(arg, returns)
                elsif reflected = result_reflected_identity(method, call, returns)
                  reflected
                else
                  arguments = result_arguments(method, call, returns)
                  return ["NoReturn"] if arguments.values.any?(&.==(["NoReturn"]))
                  instantiate_source_result(method, call, receiver, arguments)
                end
        return if !types || types.empty?
        result |= types
      end
      result.reject!(&.==("NoReturn")) if result.size > 1
      result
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

    private def result_methods(receiver, class_method, call, returns)
      if receiver == "::"
        candidates = @query.top_level_methods.select { |method| method.name == call.name }
        return match_result_methods(candidates, receiver, call, returns)
      end
      candidates = @query.methods_named(receiver, call.name, class_method: class_method, include_macros: false)
      matches = match_result_methods(candidates, receiver, call, returns)
      if matches.empty? && !class_method && @query.abstract_or_module?(receiver)
        return @query.dispatch_methods(receiver, call.name, class_method: false) do |candidates, owner|
          match_result_methods(candidates, owner, call, returns)
        end
      end
      matches
    end

    private def match_result_methods(candidates, receiver, call, returns)
      matches = candidates.select(&.accepts?(call))
      return matches if matches.size <= 1
      @query.applicable_methods(matches, receiver, call, strict: true) do |arg|
        result_expression(arg, returns) || [] of String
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

    private def nil_last(types)
      types.includes?("Nil") && types.size > 1 ? types.reject(&.==("Nil")) + ["Nil"] : types
    end

    private class ResultEffects < Crystal::Visitor
      getter? safe = true
      getter writes = Set(String).new
      @shadowed = [] of Array(String)

      def self.safe?(node, *, checking_writes = true, skipping : Crystal::Block? = nil)
        visitor = new(checking_writes, skipping: skipping)
        node.accept(visitor)
        visitor.safe?
      end

      def self.captured_writes(block, locals)
        visitor = new(true, locals: locals)
        block.accept(visitor)
        visitor.writes if visitor.safe?
      end

      def initialize(@checking_writes : Bool, @skipping : Crystal::Block? = nil, @locals : Hash(String, Array(String))? = nil)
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

      def visit(node : Crystal::Return | Crystal::Break | Crystal::MacroExpression | Crystal::MacroIf | Crystal::MacroFor)
        @safe = false
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign)
        check_write(node.target)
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
  end
end

module Marmennill::Lightweight
  class Inference
    private def with_call_block(node : Crystal::Call, &)
      if block = node.block
        yield block, block.body
      elsif proc_lit = node.block_arg.as?(Crystal::ProcLiteral)
        yield proc_lit, proc_lit.def.body
      end
    end

    def with_block_arguments(node : Crystal::Call, block, receivers = nil, method = nil, *, inputs = nil, &)
      with_saved_state do |saved|
        seed_block_arg_types(node, block, receivers, method, inputs: inputs)
        yield saved[0]
      end
    end

    private def seed_block_arg_types(node : Crystal::Call, block, object_types : Array(String)? = nil, method : MethodInfo? = nil, *, inputs : Array(Array(String))? = nil, scopes : Array(String)? = nil) : Array(String)
      case block
      when Crystal::ProcLiteral
        seed_declared_arg_types(block.def)
        params = block.def.args.map { |arg| {arg.name, !arg.restriction.nil?} }
        splat_index = block.def.splat_index
        unpacks = nil
      when Crystal::Block
        params = block.args.map { |arg| {arg.name, false} }
        splat_index = block.splat_index
        unpacks = block.unpacks
      else
        return [] of String
      end
      return [] of String if params.empty? && !scopes

      arg_types = inputs || block_argument_types(node, object_types, method, scopes)
      if params.size > 1 && arg_types.size == 1 && !splat_index
        arg_types = TypeUtils.tuple_element_types(arg_types.first) || [] of Array(String)
        arg_types.clear if arg_types.size < params.size
      end
      self_exact = if (node.name == "tap" || node.name == "try") && (obj = node.obj)
                     exact_types(obj).reject(&.==("Nil")).to_set
                   end

      names = [] of String
      params.each_with_index do |(param_name, restricted), index|
        types = arg_types[index]? || [] of String
        if param_name.empty?
          if unpacked = unpacks.try(&.[index]?)
            element_types = TypeUtils.tuple_element_types(types) || [] of Array(String)
            element_types.clear if element_types.size < unpacked.expressions.size || unpacked.expressions.any?(Crystal::Splat)
            unpacked.expressions.each_with_index do |exp, sub_index|
              next unless sub_name = exp.as?(Crystal::Var).try(&.name)
              set_local_types(sub_name, element_types[sub_index]? || [] of String)
              names << sub_name
            end
          end
        else
          names << param_name
          next if restricted
          types = types.map { |type| @query.virtual_type_name(type, abstract_only: true) }
          set_local_types(param_name, types, index == 0 ? self_exact : nil)
        end
      end
      names
    end

    private def block_argument_types(node : Crystal::Call, object_types : Array(String)? = nil, selected_method : MethodInfo? = nil, scopes : Array(String)? = nil) : Array(Array(String))
      object_types = object_types || (node.obj.try { |object| infer_types(object) } || self_types[0])
      object_types = @query.receiver_arms(normalized_types(object_types))

      inputs = selected_block_inputs(node, object_types, selected_method, scopes)
      inputs.empty? ? fallback_block_inputs(node, object_types) : inputs
    end

    private def fallback_block_inputs(node : Crystal::Call, object_types : Array(String)) : Array(Array(String))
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

      if node.name == "each_with_index" || node.name == "each_char_with_index"
        element_types = if node.name == "each_char_with_index"
                          char_types_for(object_types)
                        else
                          array_block_argument_types(object_types).first?
                        end
        return [] of Array(String) unless element_types
        return [element_types, ["Int32"]]
      end

      if node.name == "each_char"
        char_types = char_types_for(object_types)
        return [] of Array(String) unless char_types
        return [char_types]
      end

      [] of Array(String)
    end

    private def selected_block_inputs(node : Crystal::Call, object_types : Array(String), selected_method : MethodInfo?, scopes : Array(String)?) : Array(Array(String))
      object_types, class_method = TypeUtils.dispatch_receiver(object_types, class_receiver?(node.obj))
      inputs = [] of Array(String)
      object_types = ["::"] if !node.obj && object_types.empty?
      implementations = contract_implementations(node) unless selected_method
      object_types = implementations.map(&.[0]) if implementations
      object_types.each_with_index do |receiver, i|
        selected = if selected_method
                     [selected_method]
                   elsif implementations
                     [implementations[i][1]]
                   elsif object_types.size > 1
                     [union_block_method(receiver, node, class_method) || return [[] of String]]
                   else
                     @query.applicable_block_methods(receiver, node, class_method: class_method) { |arg| infer_types(arg) }
                   end
        selected.each do |method|
          types_by_position = if body = method.yield_body
                                inferred_yield_inputs(body, receiver, method, node, class_method, scopes)
                              else
                                contract_block_inputs(receiver, method, node)
                              end
          next if receiver == "Nil" && node.name == "try" && types_by_position.empty?
          return [[] of String] if (object_types.size > 1 || selected.size > 1) && types_by_position.empty?
          next if types_by_position.empty?
          if inputs.empty?
            inputs.concat(types_by_position)
          elsif !TypeUtils.merge_positions!(inputs, types_by_position)
            return [[] of String]
          end
        end
      end
      inputs
    end

    private def contract_block_inputs(receiver : String, method : MethodInfo, call : Crystal::Call) : Array(Array(String))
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

      if (restriction = effective_method.block_restriction) && (signature = Contracts.split_proc_restriction(restriction))
        inputs = signature[0]
        unless method.free_vars.empty?
          bindings = infer_free_var_bindings(method, call, method.free_vars)
          return inputs.map { |input| @query.expand_return(input, receiver, input_namespace, method.free_vars, bindings) }
        end
        unless inputs.empty? || inputs.any? { |input| input.empty? || input == "_" }
          return inputs.map { |input| @query.expand_return(input, receiver, input_namespace) }
        end
      end
      Contracts.derive(receiver, effective_method).each do |contract|
        case contract.kind
        when .yield_self?
          return contract.types.map { |input| @query.expand_return(input, receiver, input_namespace) }
        when .yield_element?, .yield_element_with_index?
          if elements = TypeUtils.enumerable_element_types(receiver)
            return contract.kind.yield_element? ? [elements] : [elements, ["Int32"]]
          elsif (single = contract.types.first?) && @query.find_type_info(single)
            resolved = @query.expand_return(single, receiver, input_namespace)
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
  end
end

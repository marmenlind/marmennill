module Marmennill::Lightweight
  class Inference
    private def seed_block_arg_types(node : Crystal::Call, block : Crystal::Block, object_types : Array(String)? = nil, method : MethodInfo? = nil, *, inputs : Array(Array(String))? = nil) : Array(String)
      return [] of String if block.args.empty?

      arg_types = inputs || block_argument_types(node, object_types, method)
      self_exact = if (node.name == "tap" || node.name == "try") && (obj = node.obj)
                     exact_types(obj).reject(&.==("Nil")).to_set
                   else
                     Set(String).new
                   end

      if block.args.size > 1 && arg_types.size == 1 && !block.splat_index
        arg_types = tuple_block_inputs(arg_types.first) || arg_types
      end

      names = [] of String
      block.args.each_with_index do |arg, index|
        types = arg_types[index]? || [] of String
        if arg.name.empty?
          if unpacked = block.unpacks.try(&.[index]?)
            sub_names = unpacked.expressions.compact_map { |exp| exp.as?(Crystal::Var).try(&.name) }
            element_types = tuple_block_inputs(types) || [] of Array(String)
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

    private def seed_proc_block_arg_types(node : Crystal::Call, proc_node : Crystal::ProcLiteral, object_types : Array(String)? = nil, method : MethodInfo? = nil) : Array(String)
      proc_def = proc_node.def
      seed_declared_arg_types(proc_def)
      return [] of String if proc_def.args.empty?

      arg_types = block_argument_types(node, object_types, method)
      self_exact = if (node.name == "tap" || node.name == "try") && (obj = node.obj)
                     exact_types(obj).reject(&.==("Nil")).to_set
                   else
                     Set(String).new
                   end

      names = [] of String
      proc_def.args.each_with_index do |arg, index|
        next if arg.name.empty?
        names << arg.name
        next if arg.restriction
        types = arg_types[index]? || [] of String
        set_local_types(arg.name, types, index == 0 ? self_exact : nil)
      end
      names
    end

    private def tuple_block_inputs(types : Array(String)) : Array(Array(String))?
      tuples = types.map { |type| TypeUtils.tuple_element_types(type) || return }
      size = tuples.min_of?(&.size) || return
      Array(Array(String)).new(size) { |i| tuples.flat_map(&.[i]).uniq }
    end

    private def block_argument_types(node : Crystal::Call, object_types : Array(String)? = nil, selected_method : MethodInfo? = nil) : Array(Array(String))
      object_types = object_types || (node.obj.try { |object| infer_types(object) } || self_types[0])
      object_types = normalized_types(object_types)

      inputs = selected_block_inputs(node, object_types, selected_method)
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

    private def selected_block_inputs(node : Crystal::Call, object_types : Array(String), selected_method : MethodInfo?) : Array(Array(String))
      class_method = class_receiver?(node.obj)
      inputs = [] of Array(String)
      object_types = ["::"] if !node.obj && object_types.empty?
      object_types.each do |receiver|
        selected = if selected_method
                     [selected_method]
                   else
                     @query.applicable_block_methods(receiver, node, class_method: class_method) { |arg| infer_types(arg) }
                   end
        selected.each do |method|
          types_by_position = if body = method.yield_body
                                inferred_yield_inputs(body, receiver, method, node, class_method)
                              else
                                contract_block_inputs(receiver, method, node)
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
          return inputs.map { |input| instantiate_type(input, receiver, input_namespace, method.free_vars, bindings) }
        end
        if inputs.size == 1 && TypeUtils.tuple_element_types(inputs.first)
          return [expanded_return_types(inputs.first, receiver, input_namespace)]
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

module Marmennill::Lightweight
  class Inference
    # Keep lexical owner and dispatch receiver distinct for inherited bodies.
    private def bind_method(definition, owner, receiver = nil, bindings = nil, *, class_method = !!definition.receiver)
      @current_def = definition
      @current_type_name = owner unless owner == "::"
      @class_method_context = class_method
      @result_self_type = receiver unless receiver == "::"
      if bindings && !bindings.empty?
        @method_body = Summary::MethodBody.new.tap { |body| body.bindings << bindings }
      end
    end

    private def bind_arguments(entry : Query::UntypedArgEntry)
      entry.types.each do |name, types|
        @caller_witness_vars << name if entry.from_calls
        set_local_types(name, types, entry.exact[name]?)
      end
    end

    private def bind_body_fields(body)
      body.try(&.instance_vars).try { |fields| @instance_var_types.merge!(fields) }
    end

    private def bind_body_argument(body, name, &)
      return unless types = body.arguments[name]?
      virtual = body.virtual_arguments[name]?
      exact = types.reject { |type| type.ends_with?('+') || type.ends_with?("+.class") || virtual.try(&.includes?(TypeUtils.lookup_name(type))) }.to_set
      remove_exact_ancestors!(types, exact)
      yield types, exact
    end

    private def seed_declared_arg_types(definition : Crystal::Def, body : Summary::MethodBody? = nil)
      definition.args.each_with_index do |arg, i|
        seed_arg_restriction(arg) unless i == definition.splat_index
      end
      definition.block_arg.try { |arg| seed_arg_restriction(arg) }
      definition.args.each do |arg|
        next if arg.restriction || !(default = arg.default_value)
        types = infer_types(default)
        set_local_types(arg.name, types, exact_types(default)) unless types.empty?
      end
      return unless body
      definition.args.each do |arg|
        bind_body_argument(body, arg.name) { |types, exact| set_local_types(arg.name, types, exact) }
      end
    end

    private def seed_arg_restriction(arg : Crystal::Arg)
      return unless restriction = arg.restriction
      restriction_text = restriction.to_s
      if restriction.is_a?(Crystal::ProcNotation)
        parts = (restriction.inputs || [] of Crystal::ASTNode).map(&.to_s) + [restriction.output.try(&.to_s) || "Nil"]
        restriction_text = "Proc(#{parts.join(", ")})"
      end
      resolved = body_type_names(restriction_text)
      if resolved.empty? && restriction.is_a?(Crystal::ProcNotation)
        resolved = resolve_type_names("Proc")
      end
      set_local_types(arg.name, resolved)
    end

    private def bind_call_arguments(definition, &)
      definition.args.each_with_index do |arg, i|
        types = i == definition.splat_index ? nil : yield arg
        set_local_types(arg.name, types || [] of String)
      end
    end
  end
end

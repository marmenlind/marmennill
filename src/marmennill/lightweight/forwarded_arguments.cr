module Marmennill::Lightweight
  module ArgumentSeeding
    private class ForwardedArguments < Crystal::Visitor
      alias Use = {Crystal::Call, Int32, String?}
      getter uses = {} of String => Array(Use)
      @arguments = Set(UInt64).new

      def initialize(names)
        names.each { |name| @uses[name] = [] of Use }
      end

      def visit(node : Crystal::Call)
        node.args.each_with_index { |arg, i| record(node, arg, i, nil) }
        node.named_args.try(&.each { |arg| record(node, arg.value, 0, arg.name) })
        !@uses.empty?
      end

      private def record(call, arg, index, name)
        return unless arg.is_a?(Crystal::Var) && (sites = @uses[arg.name]?)
        if sites.size >= MAX_WITNESS_SITES
          @uses.delete(arg.name)
          return
        end
        sites << {call, index, name}
        @arguments << arg.object_id
      end

      def visit(node : Crystal::Var)
        @uses.delete(node.name) unless @arguments.includes?(node.object_id)
        false
      end

      def visit(node : Crystal::MacroIf | Crystal::MacroFor | Crystal::MacroExpression)
        @uses.clear
        false
      end

      def visit(node : Crystal::ASTNode)
        !@uses.empty?
      end
    end

    private def seed_forwarded_arguments(seed : CallSiteSeed)
      return unless owner = @current_type_name
      definition = seed.definition
      return if definition.abstract? || definition.splat_index || definition.double_splat
      body = definition.body.single_expression
      constructor = body.is_a?(Crystal::Call) && body.name == "new" && body.obj.is_a?(Crystal::Path)
      return unless seed.matched? || constructor
      names = seed.parameters.compact_map do |arg|
        arg.name unless arg.restriction || arg.default_value || seed.types.has_key?(arg.name)
      end
      return if names.empty?

      forwarded = ForwardedArguments.new(names)
      body.accept(forwarded)
      forwarded.uses.each do |name, sites|
        next if sites.empty?
        restrictions = sites.map do |call, position, keyword|
          forwarded_restriction(owner, call, position, keyword, constructor && call.same?(body))
        end.uniq
        if restrictions.size == 1 && (type = restrictions.first)
          seed.types[name] = [type]
        end
      end
    end

    private def forwarded_restriction(owner, call, position, keyword, constructor)
      return if call.global? || call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      if constructor
        receiver = type_expression_name(call.obj.not_nil!) || return
      else
        return if call.obj
        receiver = owner
      end
      methods = @query.dispatch_methods(receiver, call.name, class_method: constructor || class_method_context?) do |candidates, _|
        candidates.select(&.accepts?(call))
      end
      return unless methods.size == 1
      method = methods.first
      return if method.abstract_def || method.macro || !method.free_vars.empty?
      return if constructor ? !method.generated_new : method.owner != owner
      return unless formal = method.argument_for(position, keyword)
      return if formal.splat
      return unless restriction = formal.restriction
      return unless resolved = @query.resolve_type_name(restriction, method.owner)
      return if @query.abstract_or_module?(resolved)
      return unless info = @query.find_type(resolved)
      return unless info.kind.class? || info.kind.struct?
      return unless @query.bound_type?(resolved, method.owner)
      resolved
    end
  end
end

module Crystalline::Lightweight
  module ArgumentSeeding
    private class CallSiteSeed
      getter definition : Crystal::Def
      getter untyped : Array(Crystal::Arg)
      getter types = {} of String => Array(String)
      getter exact_map = {} of String => Set(String)
      getter virtual_map = {} of String => Set(String)
      getter owner : String?
      property? matched = false

      def initialize(@definition : Crystal::Def, @untyped : Array(Crystal::Arg), @owner : String?)
      end
    end

    private record CallScope, node : Crystal::ASTNode, namespace : String?, calls = Set(UInt64).new
    private record CallReplay, calls : Set(UInt64), seed : CallSiteSeed

    private class CallSiteCollector < Crystal::Visitor
      getter scopes = {} of UInt64 => CallScope
      getter? saw_call = false
      @namespace : String?

      def initialize(@seed : CallSiteSeed, @scope : Crystal::ASTNode)
      end

      def visit(node : Crystal::Call)
        return true unless node.name == @seed.definition.name && node.has_any_args?
        @saw_call = true
        return true if @seed.owner ? node.global? : node.obj
        scope = @scopes[@scope.object_id] ||= CallScope.new(@scope, @namespace)
        scope.calls << node.object_id
        true
      end

      def visit(node : Crystal::Def)
        within_scope(node, @namespace) { node.body.accept(self) }
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef)
        within_scope(node, Inference.qualify_type_name(node.name.to_s, @namespace)) { node.accept_children(self) }
      end

      private def within_scope(scope, namespace, &)
        outer_scope, outer_namespace = @scope, @namespace
        @scope, @namespace = scope, namespace
        yield
        @scope, @namespace = outer_scope, outer_namespace
        false
      end

      def visit(node : Crystal::ProcLiteral)
        node.def.body.accept(self)
        false
      end

      def visit(node : Crystal::Macro | Crystal::MacroIf | Crystal::MacroFor | Crystal::Annotation)
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    private class ChildVisitor < Crystal::Visitor
      def initialize(&@callback : Crystal::ASTNode ->)
      end

      def visit(node : Crystal::ASTNode)
        @callback.call(node)
        false
      end
    end

    @call_replay : CallReplay?
    @pending_child_visitor : ChildVisitor? = nil

    private def pending_calls_resolved? : Bool
      !!@call_replay.try(&.calls.empty?)
    end

    private def without_pending_calls(&)
      saved = @call_replay
      @call_replay = nil
      yield
    ensure
      @call_replay = saved
    end

    private def visit_pending_children(node : Crystal::ASTNode)
      case node
      when Crystal::Def, Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef,
           Crystal::Macro, Crystal::MacroIf, Crystal::MacroFor, Crystal::Annotation
        return
      end
      visitor = (@pending_child_visitor ||= ChildVisitor.new { |child| process_node(child, apply_cursor_bounds: false) })
      node.accept_children(visitor)
    end

    private def process_pending_call(call : Crystal::Call)
      call.obj.try { |obj| process_node(obj, apply_cursor_bounds: false) }
      call.args.each { |arg| process_node(arg, apply_cursor_bounds: false) }
      call.named_args.try &.each { |arg| process_node(arg.value, apply_cursor_bounds: false) }
      call.block_arg.try { |arg| process_node(arg, apply_cursor_bounds: false) }
      if (replay = @call_replay) && replay.calls.delete(call.object_id)
        without_pending_calls { record_call_site_arguments(call, replay.seed) }
      end
      process_call(call, apply_cursor_bounds: false) unless pending_calls_resolved?
    end

    private def seed_arg_types(definition : Crystal::Def, ast : Crystal::ASTNode)
      seed_declared_arg_types(definition)

      untyped = definition.args.select { |arg| arg.restriction.nil? && !arg.name.empty? }
      return if untyped.empty?

      if cache_key = definition.location.try { |loc| {@source, loc.line_number, loc.column_number} }
        if cached = @query.cached_untyped_arg_types(cache_key)
          cached[0].each { |name, types| set_local_types(name, types, cached[1][name]?) }
          return
        end
      end

      owner = definition_owner(definition, @current_type_name)
      seed = CallSiteSeed.new(definition, untyped, owner.try(&.partition('(').first))
      collector = CallSiteCollector.new(seed, ast)
      ast.accept(collector)
      collector.scopes.each_value do |scope|
        caller = Inference.new(@source, @line, @column, @query, @filename)
        caller.replay_calls(ast, scope, seed)
      end
      if seed.types.empty? && (!collector.saw_call? || seed.matched?)
        collect_same_name_arg_types(ast, untyped, seed.types)
      end

      seed.exact_map.each do |name, exact|
        seed.virtual_map[name]?.try { |virtual| exact.subtract(virtual) }
        remove_exact_ancestors!(normalized_types(seed.types[name]), exact)
      end
      @query.cache_untyped_arg_types(cache_key, {seed.types, seed.exact_map}) if cache_key
      seed.types.each { |name, types| set_local_types(name, types, seed.exact_map[name]?) }
    end

    private def seed_declared_arg_types(definition : Crystal::Def)
      definition.args.each do |arg|
        if arg.restriction
          seed_arg_restriction(arg)
        elsif default = arg.default_value
          default_types = infer_types(default)
          set_local_types(arg.name, default_types, exact_types(default)) unless default_types.empty?
        end
      end
      definition.block_arg.try { |arg| seed_arg_restriction(arg) }
    end

    private def seed_arg_restriction(arg : Crystal::Arg)
      return unless restriction = arg.restriction
      restriction_text = restriction.to_s
      if restriction.is_a?(Crystal::ProcNotation)
        parts = (restriction.inputs || [] of Crystal::ASTNode).map(&.to_s) + [restriction.output.try(&.to_s) || "Nil"]
        restriction_text = "Proc(#{parts.join(", ")})"
      end
      set_local_types(arg.name, resolve_type_names(restriction_text))
    end

    private def append_arg_types(types : Hash(String, Array(String)), name : String, added : Array(String))
      return if added.empty?
      list = types[name] ||= [] of String
      added.each { |type_name| list << type_name unless list.includes?(type_name) }
    end

    private def definition_owner(definition, namespace)
      return namespace unless receiver = definition.receiver.as?(Crystal::Path)
      @query.resolve_type_name(receiver.to_s, namespace) || receiver.to_s.lchop("::")
    end

    private def calls_definition?(call, seed) : Bool
      unless owner = seed.owner
        caller = @current_type_name
        return call.global? || !caller || matching_receiver_methods(caller, call, class_method_context?).empty?
      end

      receiver = call.obj.try(&.single_expression)
      on_class = class_receiver?(receiver)
      target_class_method = !seed.definition.receiver.nil?
      types = receiver ? receiver_types(receiver) : self_types[0]
      types.any? do |type|
        class_method = on_class || type.ends_with?(".class")
        type = type.rchop(".class")
        if class_method == target_class_method
          next true if type.partition('(').first == owner
          next false unless @query.type_hierarchy_depths(type).any? { |ancestor, _| ancestor.partition('(').first == owner }
        elsif !class_method || !@query.find_type_info(owner).try(&.kind.module?)
          next false
        end
        matching_receiver_methods(type, call, class_method).any? do |method|
          method.class_method == target_class_method && method.owner.partition('(').first == owner
        end
      end
    end

    private def matching_receiver_methods(type, call, class_method)
      @query.match_receiver_methods(type, call, class_method: class_method) { |arg| argument_value_types(arg) }
    end

    private def record_call_site_arguments(call : Crystal::Call, seed : CallSiteSeed)
      return unless calls_definition?(call, seed)
      seed.matched = true
      seed.untyped.each do |arg|
        next unless value = call_arg_value(call, seed.definition, arg)
        inferred = infer_types(value)
        next if inferred.empty?
        append_arg_types(seed.types, arg.name, inferred)
        exact = exact_types(value)
        normalized_types(inferred).each do |type_name|
          target = exact.includes?(type_name) ? seed.exact_map : seed.virtual_map
          (target[arg.name] ||= Set(String).new) << type_name
        end
      end
    end

    protected def replay_calls(@ast : Crystal::ASTNode, scope : CallScope, seed : CallSiteSeed)
      node, namespace = scope.node, scope.namespace
      @current_type_name = namespace
      if definition = node.as?(Crystal::Def)
        @current_def = definition
        @current_type_name = definition_owner(definition, namespace)
        @class_method_context = !!definition.receiver
        seed_declared_arg_types(definition)
      else
        @class_method_context = !!namespace
      end
      @call_replay = CallReplay.new(scope.calls, seed)
      case node
      when Crystal::Def, Crystal::ClassDef, Crystal::ModuleDef
        process_node(node.body, apply_cursor_bounds: false)
      when Crystal::EnumDef
        node.members.each { |member| process_node(member, apply_cursor_bounds: false) }
      else
        process_node(node, apply_cursor_bounds: false)
      end
    end

    private def call_arg_value(call : Crystal::Call, definition : Crystal::Def, arg : Crystal::Arg) : Crystal::ASTNode?
      if named = call.named_args.try(&.find { |named_arg| named_arg.name == arg.external_name })
        named.value
      elsif (arg_index = definition.args.index(&.same?(arg))) && ((splat = definition.splat_index).nil? || arg_index < splat)
        call.args[arg_index]?
      end
    end

    private def collect_same_name_arg_types(node : Crystal::ASTNode, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)))
      case node
      when Crystal::Def
        node.args.each do |arg|
          next unless untyped.any? { |u| u.name == arg.name }
          next unless restriction = arg.restriction
          append_arg_types(types, arg.name, resolve_type_names(restriction.to_s))
        end
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::Expressions
        node.expressions.each { |exp| collect_same_name_arg_types(exp, untyped, types) }
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::If, Crystal::Unless
        collect_same_name_arg_types(node.cond, untyped, types)
        collect_same_name_arg_types(node.then, untyped, types)
        node.else.try { |other| collect_same_name_arg_types(other, untyped, types) }
      when Crystal::Assign
        if (target = node.target).is_a?(Crystal::Var) && untyped.any? { |u| u.name == target.name }
          append_arg_types(types, target.name, infer_types(node.value))
        end
        collect_same_name_arg_types(node.value, untyped, types)
      end
    end
  end
end

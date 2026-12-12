module Marmennill::Lightweight
  module ArgumentSeeding
    MAX_WITNESS_DEPTH = 4
    MAX_WITNESS_FILES = 12
    MAX_WITNESS_SITES = 24

    private class CallSiteSeed
      getter definition : Crystal::Def
      getter untyped : Array(Crystal::Arg)
      getter types = {} of String => Array(String)
      getter exact_map = {} of String => Set(String)
      getter virtual_map = {} of String => Set(String)
      getter owner : String?
      getter method : MethodInfo
      property? matched = false

      def initialize(@definition : Crystal::Def, @untyped : Array(Crystal::Arg), @owner : String?, @method : MethodInfo)
      end

      def merge(other : CallSiteSeed)
        @matched ||= other.matched?
        other.types.each do |name, added|
          list = @types[name] ||= [] of String
          added.each { |type_name| list << type_name unless list.includes?(type_name) }
        end
        other.exact_map.each { |name, set| (@exact_map[name] ||= Set(String).new).concat(set) }
        other.virtual_map.each { |name, set| (@virtual_map[name] ||= Set(String).new).concat(set) }
      end
    end

    private record CallScope, node : Crystal::ASTNode, namespace : String?, calls = Set(UInt64).new
    private record CallReplay, calls : Set(UInt64), seed : CallSiteSeed, site : MethodSite?

    private class WitnessSearch
      getter path = Set(UInt64).new
      property files_left = MAX_WITNESS_FILES
      property sites_left = MAX_WITNESS_SITES
    end

    private class CallSiteCollector < Crystal::Visitor
      getter scopes = {} of UInt64 => CallScope
      getter? saw_call = false
      @namespace : String?

      def initialize(@seed : CallSiteSeed, @scope : Crystal::ASTNode, @external = false)
      end

      def visit(node : Crystal::Call)
        target_name = @seed.definition.name
        is_ctor = target_name == "initialize" && @seed.owner && !@seed.definition.receiver && node.name == "new"
        return true unless (node.name == target_name || is_ctor) && node.has_any_args? && @seed.method.accepts?(node)
        @saw_call = true
        if is_ctor
          return true if node.global?
          return true if @external && !node.obj
        else
          return true if @seed.owner ? node.global? : node.obj
          return true if @external && !node.obj && @namespace != @seed.owner
        end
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
    @witness_search : WitnessSearch?
    @unseeded_caller_args : Set(String)?
    @needs_caller_args = false

    private def pending_calls_resolved? : Bool
      @needs_caller_args || !!@call_replay.try(&.calls.empty?)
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
      if (block_arg = call.block_arg) && !block_arg.is_a?(Crystal::ProcLiteral)
        process_node(block_arg, apply_cursor_bounds: false)
      end
      if (replay = @call_replay) && replay.calls.delete(call.object_id)
        without_pending_calls { record_call_site_arguments(call, replay.seed, replay.site) }
      end
      process_call(call, apply_cursor_bounds: false) unless pending_calls_resolved?
    end

    private class UntypedArgUseFinder < Crystal::Visitor
      getter? found = false
      @inside_cursor_expr = 0

      def initialize(@names : Set(String), @line : Int32)
      end

      def visit_any(node)
        return false if @found
        if @inside_cursor_expr == 0 && (start = node.location) && start.line_number > @line
          return false
        end
        true
      end

      def visit(node : Crystal::Call | Crystal::OpAssign | Crystal::Assign | Crystal::ArrayLiteral | Crystal::HashLiteral | Crystal::TupleLiteral | Crystal::NamedTupleLiteral | Crystal::BinaryOp)
        if (loc = node.location) && (end_loc = node.end_location) && loc.line_number <= @line && end_loc.line_number >= @line
          @inside_cursor_expr += 1
          node.accept_children(self)
          @inside_cursor_expr -= 1
          return false
        end
        true
      end

      def visit(node : Crystal::Var)
        if @names.includes?(node.name)
          @found = true
          return false
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        !@found
      end
    end

    private def untyped_args_used_at_cursor?(definition : Crystal::Def, untyped : Array(Crystal::Arg)) : Bool
      body = definition.body
      return true if body.is_a?(Crystal::Nop)
      body_loc = body.location
      return true unless body_loc
      return true if @line < body_loc.line_number || (@line == body_loc.line_number && @column < body_loc.column_number)

      names = untyped.map(&.name).to_set
      finder = UntypedArgUseFinder.new(names, @line)
      body.accept(finder)
      finder.found?
    end

    private def seed_arg_types(definition : Crystal::Def, ast : Crystal::ASTNode, body : Summary::MethodBody? = nil, *, respect_cursor : Bool = false)
      seed_declared_arg_types(definition, body)

      untyped = definition.args.select { |arg| arg.restriction.nil? && !arg.name.empty? && !body.try(&.arguments.has_key?(arg.name)) }
      return if untyped.empty?

      top_level = @witness_search.nil?
      if top_level && (cache_key = definition.location.try { |loc| {@source, @filename, loc.line_number, loc.column_number} })
        if cached = @query.cached_untyped_arg_types(cache_key)
          bind_untyped_arguments(cached)
          return
        end
      end

      return if respect_cursor && !untyped_args_used_at_cursor?(definition, untyped)

      owner = definition_owner(definition, @current_type_name).try(&.partition('(').first)
      method = MethodInfo.new(
        definition.name,
        owner || "::",
        Index.arguments_for(definition),
        nil,
        class_method: !!definition.receiver,
        yields: !!definition.block_arity,
        double_splat: definition.double_splat.try { |arg| ArgInfo.new(arg.name, arg.restriction.try(&.to_s)) },
      )
      seed = CallSiteSeed.new(definition, untyped, owner, method)
      search = @witness_search || WitnessSearch.new
      path = search.path
      added = path.add?(definition.object_id)
      begin
        site = @filename.try { |filename| MethodSite.for(definition, filename) } if owner
        collector = replay_argument_calls(ast, seed, search, @source, @filename, top_level ? nil : site)
        if added && seed.types.empty? && site && definition.visibility != Crystal::Visibility::Private && search.files_left > 0 && search.sites_left > 0
          if sources = @query.source_callers
            sources.call(site.filename, definition.name).each do |file, source|
              break if search.files_left <= 0 || search.sites_left <= 0
              search.files_left -= 1
              parser = Crystal::Parser.new(source)
              replay_argument_calls(parser.parse, seed, search, source, file, site, external: true)
            rescue Crystal::SyntaxException
            end
          end
        end
      ensure
        path.delete(definition.object_id) if added
      end
      from_calls = !seed.types.empty?
      if !from_calls && (!collector.saw_call? || seed.matched?)
        missing = untyped.reject { |arg| @local_types.has_key?(arg.name) }
        unless missing.empty?
          collect_same_name_arg_types(ast, missing, seed.types, owner: seed.owner) if top_level
          seed_inherited_arguments(seed, missing) if seed.types.empty? && !collector.saw_call?
        end
      end
      if summary_body = @query.summary_method_arguments(definition, @filename)
        untyped.each do |arg|
          next if @local_types.has_key?(arg.name) || seed.types.has_key?(arg.name)
          next unless types = summary_body.arguments[arg.name]?
          append_arg_types(seed.types, arg.name, types)
          virtual = summary_body.virtual_arguments[arg.name]?
          exact = types.reject { |type| virtual.try(&.includes?(TypeUtils.lookup_name(type))) }.to_set
          seed.exact_map[arg.name] = exact unless exact.empty?
        end
      end

      seed.exact_map.each do |name, exact|
        seed.virtual_map[name]?.try { |virtual| exact.subtract(virtual) }
        remove_exact_ancestors!(normalized_types(seed.types[name]), exact)
      end
      entry = Query::UntypedArgEntry.new(seed.types, seed.exact_map, from_calls)
      @query.cache_untyped_arg_types(cache_key, entry) if top_level && cache_key
      bind_untyped_arguments(entry)
    end

    private def bind_untyped_arguments(entry)
      entry.types.each do |name, types|
        mark_caller_witness_var(name) if entry.from_calls
        set_local_types(name, types, entry.exact[name]?)
      end
    end

    private def replay_argument_calls(ast, seed, search, source, filename, site : MethodSite?, *, external = false)
      collector = CallSiteCollector.new(seed, ast, external)
      ast.accept(collector)
      collector.scopes.each_value do |scope|
        break if search.sites_left <= 0
        caller = Inference.new(source, @line, @column, @query, filename, @read_source)
        caller.replay_calls(ast, scope, seed, search, site)
      end
      collector
    end

    private def seed_inherited_arguments(seed : CallSiteSeed, missing : Array(Crystal::Arg))
      return unless owner = seed.owner
      definition = seed.definition
      return if definition.receiver || definition.abstract? || definition.block_arg || definition.block_arity ||
                definition.splat_index || definition.double_splat || definition.args.any? { |arg| arg.default_value || arg.restriction }

      call = Crystal::Call.new(nil, definition.name, definition.args.map(&.as(Crystal::ASTNode)))
      candidates = @query.methods_named(owner, definition.name, class_method: false).select(&.accepts?(call))
      implementations, inherited = candidates.partition { |method| method.owner == owner && !method.abstract_def }
      return unless inherited.size == 1 && implementations.size == 1 && implementations.first.same_source_signature?(seed.method)

      contract = inherited.first
      return if contract.double_splat || contract.args.size != definition.args.size
      matching_parameters = contract.args.each_with_index.all? do |parameter, i|
        !parameter.splat && !parameter.optional && parameter.keyword == definition.args[i].external_name
      end
      return unless matching_parameters && (contract.abstract_def || inherits_abstract_signature?(contract))

      contract.args.each_with_index do |parameter, i|
        arg = definition.args[i]
        next unless missing.includes?(arg)
        if restriction = parameter.restriction
          append_arg_types(seed.types, arg.name, resolve_type_names(restriction, contract.owner))
        end
      end
    end

    private def inherits_abstract_signature?(method : MethodInfo) : Bool
      signature = method.signature_key
      @query.type_hierarchy_depths(method.owner).each_key.any? do |ancestor|
        next false if ancestor == method.owner
        @query.methods_named(ancestor, method.name, class_method: false).any? do |candidate|
          candidate.abstract_def && candidate.signature_key == signature
        end
      end
    end

    private def seed_declared_arg_types(definition : Crystal::Def, body : Summary::MethodBody? = nil)
      definition.args.each do |arg|
        seed_arg_restriction(arg)
      end
      definition.block_arg.try { |arg| seed_arg_restriction(arg) }
      definition.args.each do |arg|
        next if arg.restriction
        next unless default = arg.default_value
        default_types = infer_types(default)
        set_local_types(arg.name, default_types, exact_types(default)) unless default_types.empty?
      end
      if body
        definition.args.each do |arg|
          next unless types = body.arguments[arg.name]?
          virtual = body.virtual_arguments[arg.name]?
          exact = types.reject { |type| virtual.try(&.includes?(TypeUtils.lookup_name(type))) }.to_set
          remove_exact_ancestors!(types, exact)
          set_local_types(arg.name, types, exact)
        end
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

    private def append_arg_types(types : Hash(String, Array(String)), name : String, added : Array(String))
      return if added.empty?
      list = types[name] ||= [] of String
      added.each { |type_name| list << type_name unless list.includes?(type_name) }
    end

    private def definition_owner(definition, namespace)
      return namespace unless receiver = definition.receiver.as?(Crystal::Path)
      @query.resolve_type_name(receiver.to_s, namespace) || receiver.to_s.lchop("::")
    end

    private def calls_definition?(call, seed, site : MethodSite?) : Bool
      unless owner = seed.owner
        caller = @current_type_name
        return call.global? || !caller || matching_receiver_methods(caller, call, class_method_context?).empty?
      end

      receiver = call.obj.try(&.single_expression)
      on_class = class_receiver?(receiver)
      is_ctor = seed.definition.name == "initialize" && !seed.definition.receiver && call.name == "new"
      target_class_method = is_ctor || !seed.definition.receiver.nil?
      types = receiver ? receiver_types(receiver) : self_types[0]
      if site
        return false if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
        expected_site = is_ctor ? site.copy_with(name: "new") : site
        return !types.empty? && types.all? do |type|
          class_method = on_class || type.ends_with?(".class")
          type = type.rchop(".class")
          virtual = !class_method && (!receiver || !exact_types(receiver).includes?(type))
          methods = @query.dispatch_methods(type, call.name, class_method: class_method, virtual: virtual) do |candidates, dispatch_type|
            @query.applicable_methods(candidates, dispatch_type, call, strict: true) { |arg| argument_value_types(arg) }
          end
          next false unless methods.size == 1
          method = methods.first
          next false unless method.class_method == target_class_method && MethodSite.for(method) == expected_site
          restricted_args_single_type?(method, call)
        end
      end
      types.any? do |type|
        class_method = on_class || type.ends_with?(".class")
        type = type.rchop(".class")
        if is_ctor
          next false unless class_method && type.partition('(').first == owner
          next matching_constructor_methods?(type, call, seed)
        end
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

    private def matching_constructor_methods?(type : String, call : Crystal::Call, seed : CallSiteSeed) : Bool
      ctors = @query.methods_named(type, "new", class_method: true)
      matched = @query.applicable_methods(ctors, type, call, strict: true) { |arg| argument_value_types(arg) }
      return false unless matched.size == 1
      ctor = matched.first
      return false unless ctor.generated_new
      if (def_loc = seed.definition.name_location) && (ctor_loc = ctor.name_location)
        return def_loc.line_number == ctor_loc.line_number && def_loc.column_number == ctor_loc.column_number
      end
      ctor.args.size == seed.method.args.size
    end

    private def restricted_args_single_type?(method : MethodInfo, call : Crystal::Call) : Bool
      return true if method.args.none?(&.restriction)
      pos_limit = method.args.index(&.splat) || method.args.size
      call.args.each_with_index do |arg, idx|
        if idx < pos_limit && method.args[idx]?.try(&.restriction)
          return false if argument_value_types(arg).size != 1
        end
      end
      if named = call.named_args
        named.each do |narg|
          matched = method.args.find { |a| (a.external_name || a.name) == narg.name }
          if matched.try(&.restriction) && argument_value_types(narg.value).size != 1
            return false
          end
        end
      end
      true
    end

    private def matching_receiver_methods(type, call, class_method)
      @query.match_receiver_methods(type, call, class_method: class_method) { |arg| argument_value_types(arg) }
    end

    private def record_call_site_arguments(call : Crystal::Call, seed : CallSiteSeed, site : MethodSite?)
      search = @witness_search.not_nil!
      return if search.sites_left <= 0
      if (unseeded = @unseeded_caller_args) && (obj = call.obj) && uses_unseeded_var?(obj, unseeded)
        @needs_caller_args = true
        return
      end
      return unless calls_definition?(call, seed, site)
      search.sites_left -= 1
      seed.matched = true
      seed.untyped.each do |arg|
        next unless value = call_arg_value(call, seed.definition, arg)
        inferred = infer_types(value)
        if inferred.empty?
          if (unseeded = @unseeded_caller_args) && uses_unseeded_var?(value, unseeded)
            @needs_caller_args = true
          end
          next
        end
        append_arg_types(seed.types, arg.name, inferred)
        exact = exact_types(value)
        normalized_types(inferred).each do |type_name|
          target = exact.includes?(type_name) ? seed.exact_map : seed.virtual_map
          (target[arg.name] ||= Set(String).new) << type_name
        end
      end
    end

    private def uses_unseeded_var?(node : Crystal::ASTNode, names : Set(String)) : Bool
      case node
      when Crystal::Var
        names.includes?(node.name) && types_for(node.name).empty?
      when Crystal::Call
        if (obj = node.obj) && uses_unseeded_var?(obj, names)
          return true
        end
        return true if node.args.any? { |arg| uses_unseeded_var?(arg, names) }
        node.named_args.try(&.any? { |arg| uses_unseeded_var?(arg.value, names) }) || false
      when Crystal::Expressions
        node.expressions.any? { |exp| uses_unseeded_var?(exp, names) }
      when Crystal::Assign
        uses_unseeded_var?(node.value, names)
      when Crystal::If, Crystal::Unless
        uses_unseeded_var?(node.cond, names) || uses_unseeded_var?(node.then, names) || (node.else ? uses_unseeded_var?(node.else.not_nil!, names) : false)
      when Crystal::And, Crystal::Or
        uses_unseeded_var?(node.left, names) || uses_unseeded_var?(node.right, names)
      when Crystal::Cast, Crystal::NilableCast
        uses_unseeded_var?(node.obj, names)
      when Crystal::Not
        uses_unseeded_var?(node.exp, names)
      else
        false
      end
    end

    protected def replay_calls(@ast : Crystal::ASTNode, scope : CallScope, seed : CallSiteSeed, search : WitnessSearch, site : MethodSite?)
      node, namespace = scope.node, scope.namespace
      @current_type_name = namespace
      @witness_search = search
      path = search.path
      body = nil.as(Summary::MethodBody?)
      unseeded_args = nil.as(Set(String)?)
      initial = nil
      if definition = node.as?(Crystal::Def)
        @current_def = definition
        @current_type_name = definition_owner(definition, namespace)
        @class_method_context = !!definition.receiver
        seed_indexed_ivar_types
        @method_body = body = @query.method_body(definition, @filename)
        seed_declared_arg_types(definition, body)
        if fields = body.try(&.instance_vars)
          @instance_var_types.merge!(fields)
        end
        unless path.includes?(definition.object_id)
          names = definition.args.compact_map do |arg|
            arg.name if !arg.restriction && !arg.name.empty? && !@local_types.has_key?(arg.name)
          end
          unless names.empty?
            unseeded_args = names.to_set
            initial = current_state
          end
        end
      else
        @class_method_context = !!namespace
        seed_indexed_ivar_types
      end

      scope_seed = CallSiteSeed.new(seed.definition, seed.untyped, seed.owner, seed.method)
      @unseeded_caller_args = unseeded_args
      @needs_caller_args = false
      @call_replay = CallReplay.new(scope.calls.dup, scope_seed, site)
      replay_scope_body(node)

      if @needs_caller_args && path.size < MAX_WITNESS_DEPTH && initial && (definition = node.as?(Crystal::Def))
        restore_state(initial)
        @unseeded_caller_args = nil
        @needs_caller_args = false
        without_pending_calls { seed_arg_types(definition, @ast.not_nil!, body) }
        site ||= @filename.try { |filename| MethodSite.for(seed.definition, filename) } if seed.owner
        scope_seed = CallSiteSeed.new(seed.definition, seed.untyped, seed.owner, seed.method)
        @call_replay = CallReplay.new(scope.calls.dup, scope_seed, site)
        replay_scope_body(node)
      end

      seed.merge(scope_seed)
    end

    private def replay_scope_body(node : Crystal::ASTNode)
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
        return nil if call.args[0..arg_index]?.try(&.any? { |value| value.is_a?(Crystal::Splat | Crystal::DoubleSplat) })
        call.args[arg_index]?
      end
    end

    private def collect_same_name_arg_types(node : Crystal::ASTNode, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)), *, owner : String? = nil, namespace : String? = nil)
      case node
      when Crystal::Def
        if owner.nil? || namespace == owner
          node.args.each do |arg|
            next unless untyped.any? { |u| u.name == arg.name }
            next unless restriction = arg.restriction
            append_arg_types(types, arg.name, resolve_type_names(restriction.to_s))
          end
          collect_same_name_arg_types(node.body, untyped, types, owner: owner, namespace: namespace)
        end
      when Crystal::Expressions
        node.expressions.each { |exp| collect_same_name_arg_types(exp, untyped, types, owner: owner, namespace: namespace) }
      when Crystal::ClassDef, Crystal::ModuleDef
        qualified = if node.name.global?
                      node.name.to_s.lchop("::")
                    elsif namespace
                      "#{namespace}::#{node.name}"
                    else
                      node.name.to_s
                    end
        if owner.nil? || qualified == owner || owner.starts_with?("#{qualified}::")
          collect_same_name_arg_types(node.body, untyped, types, owner: owner, namespace: qualified)
        end
      when Crystal::If, Crystal::Unless
        if owner.nil? || namespace == owner
          collect_same_name_arg_types(node.cond, untyped, types, owner: owner, namespace: namespace)
          collect_same_name_arg_types(node.then, untyped, types, owner: owner, namespace: namespace)
          node.else.try { |other| collect_same_name_arg_types(other, untyped, types, owner: owner, namespace: namespace) }
        end
      when Crystal::Assign
        if owner.nil? || namespace == owner
          if (target = node.target).is_a?(Crystal::Var) && untyped.any? { |u| u.name == target.name }
            append_arg_types(types, target.name, infer_types(node.value))
          end
          collect_same_name_arg_types(node.value, untyped, types, owner: owner, namespace: namespace)
        end
      end
    end
  end
end

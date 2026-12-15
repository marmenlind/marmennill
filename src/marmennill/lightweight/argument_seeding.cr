require "./forwarded_arguments"

module Marmennill::Lightweight
  module ArgumentSeeding
    MAX_WITNESS_DEPTH =  4
    MAX_WITNESS_FILES = 12
    MAX_WITNESS_SITES = 24

    def self.positional_rest(definition : Crystal::Def) : Crystal::Arg?
      return unless index = definition.splat_index
      arg = definition.args[index]
      arg unless arg.name.empty?
    end

    private class CallSiteSeed
      alias Specializations = Hash({String, String}, CallSiteSeed)

      getter definition : Crystal::Def
      getter parameters : Array(Crystal::Arg)
      getter types = {} of String => Array(String)
      getter exact_map = {} of String => Set(String)
      getter virtual_map = {} of String => Set(String)
      getter receivers = Set({String, String}).new
      getter incomplete = Set(String).new
      getter owner : String?
      getter method : MethodInfo
      property visibility : Crystal::Visibility
      property specializations : Specializations?
      property? matched = false
      property? dispatched = false
      property? inherited = false

      def initialize(@definition : Crystal::Def, @parameters : Array(Crystal::Arg), @owner : String?, @method : MethodInfo)
        @visibility = @definition.visibility
      end

      def fresh
        seed = CallSiteSeed.new(definition, parameters, owner, method)
        seed.visibility = visibility
        seed.specializations = Specializations.new if specializations
        seed
      end

      def rest
        ArgumentSeeding.positional_rest(definition)
      end

      def accepts_contract_argument?
        owner && !method.class_method && !method.yields && !method.double_splat &&
          method.args.size == 1 && !method.args.first.splat && !method.args.first.optional &&
          !definition.abstract? && !definition.free_vars
      end

      def matches?(method : MethodInfo, site : MethodSite?) : Bool
        return MethodSite.for(method) == site if site
        return false unless method.owner.partition('(').first == (owner || "::")
        return false unless (location = definition.name_location) && (selected = method.name_location)
        location.line_number == selected.line_number && location.column_number == selected.column_number
      end

      def discard(name)
        types.delete(name)
        exact_map.delete(name)
      end

      def merge(other : CallSiteSeed) : self
        if (groups = @specializations) && (incoming = other.specializations)
          groups.merge!(incoming) { |_, previous, added| previous.merge(added) }
        end
        @matched ||= other.matched?
        @dispatched ||= other.dispatched?
        @inherited ||= other.inherited?
        @receivers.concat(other.receivers)
        @incomplete.concat(other.incomplete)
        other.types.each do |name, added|
          list = @types[name] ||= [] of String
          added.each { |type_name| list << type_name unless list.includes?(type_name) }
        end
        other.exact_map.each { |name, set| (@exact_map[name] ||= Set(String).new).concat(set) }
        other.virtual_map.each { |name, set| (@virtual_map[name] ||= Set(String).new).concat(set) }
        self
      end
    end

    private record CallScope, node : Crystal::ASTNode, namespace : String?, calls = Set(UInt64).new
    private record CallReplay, calls : Set(UInt64), seed : CallSiteSeed, site : MethodSite?

    private class WitnessSearch
      getter path = Set(UInt64).new
      getter files = {} of String => Crystal::ASTNode
      property files_left = MAX_WITNESS_FILES
      property sites_left = MAX_WITNESS_SITES

      def available?
        files_left > 0 && sites_left > 0
      end
    end

    private class CallSiteCollector < Crystal::Visitor
      getter scopes = {} of UInt64 => CallScope
      getter? saw_call = false
      @namespace : String?

      def initialize(@seed : CallSiteSeed, @scope : Crystal::ASTNode, @query : Query, @external = false)
      end

      def visit(node : Crystal::Call)
        target_name = @seed.definition.name
        is_ctor = target_name == "initialize" && @seed.owner && !@seed.definition.receiver && node.name == "new"
        return true unless (node.name == target_name || is_ctor) && @seed.method.accepts?(node)
        return true unless node.has_any_args? || @seed.rest || @seed.parameters.empty?
        @saw_call = true
        if is_ctor
          return true if node.global?
          return true if @external && !node.obj
        else
          return true if @seed.owner ? node.global? : node.obj
          if @external && !node.obj && @namespace.try(&.partition('(').first) != @seed.owner
            return true unless (namespace = @namespace) && (caller = @scope.as?(Crystal::Def)) && !caller.receiver && !@seed.definition.receiver
            return true unless @query.type_hierarchy_depths(namespace).each_key.any? { |ancestor| ancestor.partition('(').first == @seed.owner }
          end
        end
        scope = @scopes[@scope.object_id] ||= CallScope.new(@scope, @namespace)
        scope.calls << node.object_id
        true
      end

      def visit(node : Crystal::Def)
        within_scope(node, @namespace) { node.body.accept(self) }
      end

      def visit(node : Crystal::VisibilityModifier)
        @seed.visibility = node.modifier if node.exp.same?(@seed.definition)
        return true unless node.exp.is_a?(Crystal::Def) && @seed.accepts_contract_argument? && @seed.method.args.first.restriction
        node.modifier.public?
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef)
        within_scope(node, Inference.qualify_type_name(TypeUtils.generic_type_name(node), @namespace)) { node.accept_children(self) }
      end

      def visit(node : Crystal::EnumDef)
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

    private def needs_argument_evidence?(definition, arg, body) : Bool
      return false if arg.name.empty? || body.try(&.arguments.has_key?(arg.name))
      return true unless arg.restriction
      return true if definition.splat_index.try { |index| definition.args[index].same?(arg) }
      if definition.splat_index && arg.default_value.is_a?(Crystal::NilLiteral)
        return types_for(arg.name).includes?("Nil")
      end
      return false unless @current_type_name && arg.restriction.is_a?(Crystal::Path) && !arg.default_value
      types = types_for(arg.name)
      return false unless types.size == 1 && !type_parameter?(types.first)
      info = @query.find_type_info(types.first) || return false
      return true if info.kind.module? && types.first.includes?('(')
      return false unless info.abstract_type
      return true if definition.receiver
      return false if @witness_search || definition.args.size != 1 || definition.abstract? || definition.block_arg
      return false unless (owner = @current_type_name) && (file = @filename) && (site = MethodSite.for(definition, file))
      @query.methods_named(owner, definition.name, class_method: false).any? do |method|
        MethodSite.for(method) == site && @query.abstract_signature(method)
      end
    end

    private def collect_argument_calls(definition, parameters, ast, search, *, generic_caller = false, specializations : CallSiteSeed::Specializations? = nil)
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
      seed = CallSiteSeed.new(definition, parameters, owner, method)
      seed.specializations = specializations
      @filename.try { |filename| search.files[filename] = ast }
      path = search.path
      added = path.add?(definition.object_id)
      begin
        site = @filename.try { |filename| MethodSite.for(definition, filename) } if owner
        verify_all = seed.rest || parameters.any?(&.restriction) || generic_caller || specializations
        collector = replay_argument_calls(ast, seed, search, @source, @filename, (@witness_search || verify_all) ? site : nil)
        if added && (seed.types.empty? || verify_all || seed.dispatched?) && site && search.available?
          if sources = @query.source_callers
            callers = sources.call(site.filename, definition.name)
            if callers.size >= MAX_WITNESS_FILES && seed.accepts_contract_argument? && (members = @query.source_members.try(&.call))
              if related = members.contract_callers(site.filename, seed.method)
                callers = related.merge(callers)
              end
            end
            callers.each do |file, source|
              unless search.available?
                seed.incomplete << definition.args.first.name if seed.dispatched? && (!related || related.has_key?(file))
                break
              end
              search.files_left -= 1
              root = search.files[file] ||= Crystal::Parser.parse(source)
              replay_argument_calls(root, seed, search, source, file, site, external: true)
            rescue Crystal::SyntaxException
              seed.incomplete << definition.args.first.name if seed.accepts_contract_argument?
            end
          end
        end
      ensure
        path.delete(definition.object_id) if added
      end
      {seed, collector}
    end

    private def seed_arg_types(definition : Crystal::Def, ast : Crystal::ASTNode, body : Summary::MethodBody? = nil, *, respect_cursor : Bool = false)
      seed_declared_arg_types(definition, body)

      top_level = @witness_search.nil?
      generic_caller = !top_level && !body && @current_type_name.try(&.includes?('('))
      parameters = definition.args.select { |arg| needs_argument_evidence?(definition, arg, body) }
      return if parameters.empty? && !generic_caller

      if top_level && (cache_key = definition.location.try { |loc| {@source, @filename, loc.line_number, loc.column_number} })
        if cached = @query.cached_untyped_arg_types(cache_key)
          bind_untyped_arguments(cached)
          return
        end
      end

      return if respect_cursor && !untyped_args_used_at_cursor?(definition, parameters)

      search = @witness_search || WitnessSearch.new
      seed, collector = collect_argument_calls(definition, parameters, ast, search, generic_caller: generic_caller)
      verify_refinements(seed, search)
      specialize_caller(seed) if generic_caller && search.available?
      from_calls = !seed.types.empty?
      seed_forwarded_arguments(seed) if top_level && !seed.dispatched? && !seed.inherited?
      if seed.types.empty? && !seed.dispatched? && !seed.inherited?
        missing = parameters.reject { |arg| @local_types.has_key?(arg.name) || seed.rest.same?(arg) }
        unless missing.empty?
          collect_same_name_arg_types(ast, missing, seed.types, owner: seed.owner) if top_level && (!collector.saw_call? || seed.matched?)
          seed_inherited_arguments(seed, missing) if seed.types.empty? && !seed.matched? && seed.incomplete.empty?
        end
      end
      if top_level && (summary_body = @query.completion_argument_hints(definition, @filename))
        parameters.each do |arg|
          next if @local_types.has_key?(arg.name) || seed.types.has_key?(arg.name)
          next unless types = summary_body.arguments[arg.name]?
          append_arg_types(seed.types, arg.name, types)
          virtual = summary_body.virtual_arguments[arg.name]?
          exact = types.reject { |type| virtual.try(&.includes?(TypeUtils.lookup_name(type))) }.to_set
          seed.exact_map[arg.name] = exact unless exact.empty?
        end
      end

      entry = argument_entry(seed, from_calls)
      @query.cache_untyped_arg_types(cache_key, entry) if top_level && cache_key
      bind_untyped_arguments(entry)
    end

    private def argument_entry(seed, from_calls)
      seed.exact_map.each do |name, exact|
        seed.virtual_map[name]?.try { |virtual| exact.subtract(virtual) }
        remove_exact_ancestors!(normalized_types(seed.types[name]), exact)
      end
      Query::UntypedArgEntry.new(seed.types, seed.exact_map, from_calls)
    end

    private def verify_refinements(seed, search)
      seed.parameters.each do |arg|
        if seed.dispatched? || seed.inherited?
          types = seed.types[arg.name]?
          if search.sites_left <= 0 || (seed.inherited? && search.files_left <= 0) ||
             seed.incomplete.includes?(arg.name) || !types || types.size != 1
            seed.discard(arg.name)
          elsif seed.inherited? && !@query.bound_type?(types.first, @current_type_name)
            seed.discard(arg.name)
          elsif arg.restriction && types != types_for(arg.name)
            seed.discard(arg.name)
          elsif arg.restriction
            seed.types[arg.name] = [@query.virtual_type_name(types.first, abstract_only: true)]
          end
          next
        end
        if seed.rest.same?(arg)
          seed.discard(arg.name) unless search.available? && !seed.incomplete.includes?(arg.name)
          next
        end
        next unless arg.restriction
        types = seed.types[arg.name]?
        next unless types
        if search.available? && !seed.incomplete.includes?(arg.name) && types.size == 1
          if arg.default_value
            next if types == ["Nil"] && seed.rest.try { |rest| seed.types.has_key?(rest.name) }
          elsif TypeUtils.tuple_element_types(types.first)
            base = types_for(arg.name).first.partition('(').first
            next if @query.bound_type?(types.first, @current_type_name) &&
                    @query.type_hierarchy_depths(types.first).each_key.any? { |owner| owner.partition('(').first == base }
          elsif seed.definition.receiver && @query.subtype_of?(types.first, types_for(arg.name).first) && !@query.abstract_or_module?(types.first)
            next
          end
        end
        seed.discard(arg.name)
      end
    end

    private def specialize_caller(seed, body : Summary::MethodBody? = nil)
      return unless seed.receivers.size == 1
      receiver, specialized = seed.receivers.first
      bindings = @query.generic_bindings_for(specialized)
      seed.definition.free_vars.try(&.each { |name| bindings.delete(name) })
      return if bindings.empty? || bindings.values.any? { |type| !@query.bound_type?(type, @current_type_name) }
      return if body && !body.bindings.includes?(bindings)
      @method_body = Summary::MethodBody.new.tap { |instance| instance.bindings << bindings }
      @current_type_name = specialized
      @result_self_type = receiver
      seed_declared_arg_types(seed.definition)
      specialized
    end

    private def bind_untyped_arguments(entry)
      entry.types.each do |name, types|
        mark_caller_witness_var(name) if entry.from_calls
        set_local_types(name, types, entry.exact[name]?)
      end
    end

    private def replay_argument_calls(ast, seed, search, source, filename, site : MethodSite?, *, external = false)
      collector = CallSiteCollector.new(seed, ast, @query, external)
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
      return unless matching_parameters && (contract.abstract_def || @query.abstract_signature(contract))

      contract.args.each_with_index do |parameter, i|
        arg = definition.args[i]
        next unless missing.includes?(arg)
        if restriction = parameter.restriction
          append_arg_types(seed.types, arg.name, resolve_type_names(restriction, contract.owner))
        end
      end
    end

    private def seed_declared_arg_types(definition : Crystal::Def, body : Summary::MethodBody? = nil)
      definition.args.each_with_index do |arg, i|
        seed_arg_restriction(arg) unless i == definition.splat_index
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

    private def calls_definition?(call, seed, site : MethodSite?, receivers) : Bool
      unless owner = seed.owner
        caller = @current_type_name
        return false if !call.global? && caller && !matching_receiver_methods(caller, call, class_method_context?).empty?
        return true unless seed.rest
        candidates = @query.top_level_methods.select { |method| method.name == call.name }
        methods = @query.applicable_methods(candidates, "::", call, strict: true) { |arg| argument_value_types(arg) }
        return methods.size == 1 && seed.matches?(methods.first, nil) && verified_restrictions?(methods.first, call)
      end

      receiver = call.obj.try(&.single_expression)
      on_class = class_receiver?(receiver)
      is_ctor = seed.definition.name == "initialize" && !seed.definition.receiver && call.name == "new"
      return false if seed.visibility.private? && !is_ctor && receiver && receiver.as?(Crystal::Var).try(&.name) != "self"
      target_class_method = is_ctor || !seed.definition.receiver.nil?
      types = receiver ? receiver_types(receiver) : self_types[0]
      if !site && seed.accepts_contract_argument? && types.size == 1 && @query.abstract_or_module?(types.first)
        site = MethodSite.for(seed.definition, @filename)
      end
      if site || seed.rest || seed.parameters.any?(&.restriction)
        expected_site = is_ctor ? site.try(&.copy_with(name: "new")) : site
        return !types.empty? && types.all? do |type|
          class_method = on_class || type.ends_with?(".class")
          type = type.rchop(".class")
          virtual = !class_method && (!receiver || !exact_types(receiver).includes?(type))
          methods = @query.dispatch_methods(type, call.name, class_method: class_method, virtual: virtual) do |candidates, dispatch_type|
            if seed.rest && site && !is_ctor && (declaration = candidates.find { |candidate| MethodSite.for(candidate) == site })
              candidates = candidates.reject do |candidate|
                !candidate.name_location && candidate.location && candidate.location == declaration.location && candidate.owner == declaration.owner
              end
            end
            @query.applicable_methods(candidates, dispatch_type, call, strict: true) { |arg| argument_value_types(arg) }
          end
          if methods.size > 1 && virtual && site && types.size == 1 && seed.accepts_contract_argument?
            next false unless methods.any? { |method| seed.matches?(method, site) }
            next contract_call?(type, call, seed, methods)
          end
          next false unless methods.size == 1
          method = methods.first
          next false unless method.class_method == target_class_method && seed.matches?(method, expected_site)
          receivers << {type, method.owner} if method.owner.includes?('(')
          unless verified_restrictions?(method, call)
            seed.parameters.each { |arg| seed.incomplete << arg.name if arg.restriction }
            next false
          end
          true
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

    private def contract_call?(type, call, seed, methods)
      return false unless @query.abstract_or_module?(type)
      declarations = @query.methods_named(type, call.name, class_method: false).select(&.accepts?(call))
      signature = seed.method.signature_key
      return false unless declarations.size == 1 && declarations.first.abstract_def && declarations.first.signature_key == signature
      arg = seed.definition.args.first
      value = call_arg_value(call, seed.definition, arg) || return false
      if arg.restriction
        return false unless value.as?(Crystal::Var).try(&.name) == "self" && !class_method_context? && @current_def.try(&.visibility.public?)
      end
      types = argument_value_types(value)
      unless types.size == 1 && @query.bound_type?(types.first, @current_type_name, @current_def.try(&.free_vars))
        forwarded = types.empty? && (caller = @current_def) && value.is_a?(Crystal::Var) && caller.args.first?.try(&.name) == value.name &&
                    (origin = MethodSite.for(caller, @filename)) && methods.any? { |target| MethodSite.for(target) == origin }
        seed.incomplete << arg.name unless forwarded
        return false
      end
      targets = @query.result_implementations(type, call, class_method: false) { |actual| argument_value_types(actual) }
      if targets.empty? || targets.any? { |receiver, target| !@query.subtype_of?(receiver, type) || !@query.declared_signature?(target, signature) }
        seed.incomplete << arg.name
        return false
      end
      seed.dispatched = true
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

    private def verified_restrictions?(method : MethodInfo, call : Crystal::Call) : Bool
      return true if method.args.none?(&.restriction)
      call.args.each_with_index do |arg, idx|
        if restriction = method.argument_for(idx, nil).try(&.restriction)
          return false unless verified_argument?(arg, restriction, method)
        end
      end
      call.named_args.try &.each do |arg|
        if restriction = method.argument_for(0, arg.name).try(&.restriction)
          return false unless verified_argument?(arg.value, restriction, method)
        end
      end
      true
    end

    private def verified_argument?(value, restriction, method)
      types = argument_value_types(value)
      types.size == 1 || (!types.empty? && types == resolve_type_names(restriction, method.owner, method.free_vars))
    end

    private def matching_receiver_methods(type, call, class_method)
      @query.match_receiver_methods(type, call, class_method: class_method) { |arg| argument_value_types(arg) }
    end

    private def record_call_site_arguments(call : Crystal::Call, seed : CallSiteSeed, site : MethodSite?)
      search = @witness_search.not_nil!
      return if search.sites_left <= 0
      if unseeded = @unseeded_caller_args
        if ((obj = call.obj) && uses_unseeded_var?(obj, unseeded)) ||
           call.args.any? { |arg| arg.is_a?(Crystal::Splat) && uses_unseeded_var?(arg.exp, unseeded) } ||
           (@current_type_name.try(&.includes?('(')) && call.obj.is_a?(Crystal::InstanceVar) && !@method_body)
          @needs_caller_args = true
          return
        end
      end
      unless expanded = expand_positional_splats(call)
        if (rest = seed.rest) && !unwitnessed_rest_splat?(call) && calls_definition?(call, seed, site, [] of {String, String})
          seed.incomplete << rest.name
        end
        return
      end
      call = expanded
      return unless seed.method.accepts?(call)
      receivers = [] of {String, String}
      return unless calls_definition?(call, seed, site, receivers)
      search.sites_left -= 1
      if groups = seed.specializations
        unless receivers.size == 1
          seed.parameters.each { |arg| seed.incomplete << arg.name }
          return
        end
        seed = groups[receivers.first] ||= CallSiteSeed.new(seed.definition, seed.parameters, seed.owner, seed.method)
      end
      seed.matched = true
      if site && !call.obj && !seed.definition.receiver && @filename != site.filename && @current_type_name.try(&.partition('(').first) != seed.owner
        seed.inherited = true
      end
      seed.receivers.concat(receivers) if seed.parameters.empty?
      seed.parameters.each do |arg|
        if (splat = seed.definition.splat_index) && seed.rest.same?(arg)
          rest = call.args.skip(splat)
          unless tuple = positional_tuple(rest)
            @needs_caller_args = true if unseeded && rest.any? { |value| uses_unseeded_var?(value, unseeded) }
            seed.incomplete << arg.name
            next
          end
          seed.receivers.concat(receivers)
          append_arg_types(seed.types, arg.name, [tuple])
          (seed.exact_map[arg.name] ||= Set(String).new) << tuple
          next
        end
        value = call_arg_value(call, seed.definition, arg)
        value ||= arg.default_value if arg.restriction && arg.default_value.is_a?(Crystal::NilLiteral)
        next unless value
        inferred = argument_value_types(value)
        if unseeded && (inferred.empty? || value.is_a?(Crystal::Var)) && uses_unseeded_var?(value, unseeded)
          @needs_caller_args = true
          return
        end
        if inferred.empty?
          seed.incomplete << arg.name
          next
        end
        seed.receivers.concat(receivers)
        append_arg_types(seed.types, arg.name, inferred)
        exact = exact_types(value)
        normalized_types(inferred).each do |type_name|
          target = exact.includes?(type_name) ? seed.exact_map : seed.virtual_map
          (target[arg.name] ||= Set(String).new) << type_name
        end
      end
    end

    private def positional_tuple(values) : String?
      parts = values.map do |value|
        part = join_union_types(argument_value_types(value))
        return if part.empty?
        part
      end
      "Tuple(#{parts.join(", ")})"
    end

    private def unwitnessed_rest_splat?(call : Crystal::Call) : Bool
      return false unless (definition = @current_def) && (index = definition.splat_index)
      name = definition.args[index].name
      return false if @local_types.has_key?(name)
      call.args.any? { |arg| arg.is_a?(Crystal::Splat) && arg.exp.as?(Crystal::Var).try(&.name) == name }
    end

    private def expand_positional_splats(call : Crystal::Call, *, allow_holes = false) : Crystal::Call?
      return if call.args.any? { |arg| arg.is_a?(Crystal::DoubleSplat) }
      return call unless call.args.any? { |arg| arg.is_a?(Crystal::Splat) }
      args = [] of Crystal::ASTNode
      call.args.each do |arg|
        if arg.is_a?(Crystal::Splat)
          if tuple = arg.exp.as?(Crystal::TupleLiteral)
            return if tuple.elements.any? { |element| element.is_a?(Crystal::Splat) }
            args.concat(tuple.elements)
          else
            types = infer_types(arg.exp)
            return unless elements = TypeUtils.tuple_element_types(types)
            return if !allow_holes && elements.any?(&.empty?)
            elements.each_index do |i|
              args << Crystal::Call.new(arg.exp, "[]", Crystal::NumberLiteral.new(i)).at(arg)
            end
          end
        else
          args << arg
        end
      end
      call.dup.tap { |expanded| expanded.args = args }
    end

    private def uses_unseeded_var?(node : Crystal::ASTNode, names : Set(String)) : Bool
      case node
      when Crystal::Var
        return false unless names.includes?(node.name)
        types_for(node.name).empty? || !!@current_def.try(&.args.any? { |arg| arg.name == node.name && arg.restriction })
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

    private def forwarded_field_call(definition, scope, body)
      return unless body.arguments.empty? && body.bindings.size > 1
      return if definition.receiver || definition.splat_index || definition.double_splat || definition.free_vars
      return unless definition.args.size == 1
      arg = definition.args.first
      return if arg.restriction || arg.default_value
      return unless (call = definition.body.single_expression.as?(Crystal::Call)) && scope.calls.includes?(call.object_id)
      return unless (field = call.obj.as?(Crystal::InstanceVar)) && types_for_instance_var(field.name).size > 1
      return if call.block || call.block_arg || call.named_args || call.args.size != 1
      call if call.args.first.as?(Crystal::Var).try(&.name) == arg.name
    end

    private def replay_specialized_call(definition, body, call, seed, site, search)
      groups = CallSiteSeed::Specializations.new
      callers, _ = collect_argument_calls(definition, definition.args, @ast.not_nil!, search, specializations: groups)
      return unless search.available? && callers.incomplete.empty?
      field = call.obj.as(Crystal::InstanceVar).name
      groups.each_value do |group|
        next unless group.incomplete.empty? && (argument = group.types[definition.args.first.name]?)
        next unless argument.size == 1 && @query.bound_type?(argument.first, @current_type_name)
        next unless owner = specialize_caller(group, body)
        types = @query.backing_ivar_types(owner, field)
        next if types.empty?
        @instance_var_types[field] = types
        bind_untyped_arguments(argument_entry(group, true))
        record_call_site_arguments(call, seed, site)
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
        @method_body = body = @query.method_body(definition, @filename, @current_type_name)
        seed_declared_arg_types(definition, body)
        if fields = body.try(&.instance_vars)
          @instance_var_types.merge!(fields)
        end
        unless path.includes?(definition.object_id)
          if body && (call = forwarded_field_call(definition, scope, body))
            if path.size < MAX_WITNESS_DEPTH
              site ||= @filename.try { |filename| MethodSite.for(seed.definition, filename) } if seed.owner
              replay_specialized_call(definition, body, call, seed, site, search)
            end
            return
          end
          names = definition.args.compact_map do |arg|
            arg.name if needs_argument_evidence?(definition, arg, body) && (!arg.default_value || arg.restriction)
          end
          if !names.empty? || (!body && @current_type_name.try(&.includes?('(')))
            unseeded_args = names.to_set
            initial = current_state
          end
        end
      else
        @class_method_context = !!namespace
        seed_indexed_ivar_types
      end

      scope_seed = seed.fresh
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
        scope_seed = seed.fresh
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

module Marmennill::Lightweight
  class Query
    def methods_for(type_name : String, *, class_method = false, include_macros = false) : Array(MethodInfo)
      type_name = TypeUtils.lookup_name(type_name)
      cache_key = "#{type_name}:#{class_method}:#{include_macros}"
      if cached = (@methods_cache ||= {} of String => Array(MethodInfo))[cache_key]?
        return cached
      end

      methods = raw_methods_for(type_name, class_method: class_method, include_macros: include_macros, visiting: Set(String).new)[0]
      if class_method
        if constructors = effective_constructors(type_name)
          methods = methods.reject { |method| method.name == "new" && !method.macro } + constructors
        end
      end
      methods = fill_summary_returns(methods, type_name)
      methods = fill_backing_ivar_returns(methods)
      @methods_cache.not_nil![cache_key] = methods
      methods
    end

    def methods_named(type_name : String, method_name : String, *, class_method : Bool, include_macros : Bool = false) : Array(MethodInfo)
      found = methods_for(type_name, class_method: class_method, include_macros: include_macros).select { |method| method.name == method_name }
      return found unless found.empty?
      type_name = TypeUtils.lookup_name(type_name)
      if template = generic_template_name(type_name)
        return methods_for(template, class_method: class_method, include_macros: include_macros).select { |method| method.name == method_name }
      end
      return found unless Query.subtype_fallback_type?(type_name)

      subtype_methods_for(type_name, class_method: class_method, include_macros: include_macros).select { |method| method.name == method_name }
    end

    # Crystal looks up macros on the metaclass even in instance methods.
    # An explicit receiver must never fall back to a global macro.
    def callable_macros(owner : String?, call : Crystal::Call) : Array(MethodInfo)?
      return unless {@overlay, @index, @secondary}.any? { |layer| layer.try(&.macro_sources.try(&.has_key?(call.name))) }
      if owner && owner != "::" && !call.global?
        found = methods_named(owner, call.name, class_method: true, include_macros: true).select { |m| m.macro && m.accepts?(call) }
        return found unless found.empty?
      end
      return if call.obj
      top = top_level_methods(include_macros: true).select { |m| m.macro && m.name == call.name && m.accepts?(call) }
      top unless top.empty?
    end

    def abstract_or_module?(type_name : String) : Bool
      canonical = canonical_dispatch_type(type_name)
      return false if NON_VIRTUAL_ROOT_TYPES.includes?(canonical.partition('(').first)
      info = find_type_info(canonical)
      return false unless info
      info.kind.module? || ((info.kind.class? || info.kind.struct?) && info.abstract_type)
    end

    private MAX_RESULT_RECEIVERS = 32

    def receiver_arms(types : Array(String)) : Array(String)
      arms = types
      index = 0
      expansions = 0
      while name = arms[index]?
        index += 1
        next unless (info = find_type(name)) && info.kind.alias?
        if target = resolve_alias_target(name)
          name = resolve_type_name_deep(target[0], target[1])
          next unless (info = find_type(name)) && info.kind.alias?
        end
        parents = info.parent_types
        next if parents.empty?
        return [] of String unless parents.size == 1
        parts = TypeUtils.expand_type_names(parents.first)
        next unless parts.size > 1
        expansions += 1
        return [] of String if expansions > MAX_RESULT_RECEIVERS || arms.size - 1 + parts.size > MAX_RESULT_RECEIVERS
        namespace = info.name.partition('(').first.rpartition("::").first
        bindings = generic_bindings_for(name)
        resolved = parts.map { |part| resolve_type_name_deep(part, namespace, bindings: bindings) }
        arms = types.dup if arms.same?(types)
        index -= 1
        arms[index, 1] = resolved
      end
      expansions > 0 ? arms.uniq! : arms
    end

    def accessors_at(owner : String, location : Crystal::Location) : Array(MethodInfo)
      direct_type_methods(owner).select { |m| m.origin.accessor? && m.name_location == location }
    end

    def declaration_for(id : DetachedSymbolId) : MethodInfo?
      direct_type_methods(id.owner).find do |candidate|
        candidate.name == id.name && candidate.class_method == id.class_method &&
          reference_id(candidate).try(&.name_span) == id.name_span
      end
    end

    def contract_family(method : MethodInfo) : Array(MethodInfo)?
      return if method.class_method || method.macro || method.name.in?("initialize", "new")
      contract = method if method.abstract_def
      unless contract
        type_hierarchy_depths(method.owner).each_key do |parent|
          next if parent == method.owner || NON_VIRTUAL_ROOT_TYPES.includes?(parent)
          contract = direct_type_methods(parent).find do |base|
            base.abstract_def && base.name == method.name && !base.class_method && base.yields == method.yields && implements_contract?(method, base)
          end
          break if contract
        end
      end
      return unless base = contract
      members = [base]
      type_family([base.owner]).each do |owner|
        direct_type_methods(owner).each do |candidate|
          next if candidate.class_method || candidate.macro || candidate.name != base.name
          members << candidate if candidate.yields == base.yields && implements_contract?(candidate, base)
        end
      end
      members
    end

    def abstract_signature(method : MethodInfo) : MethodInfo?
      signature = method.signature_key
      type_hierarchy_depths(method.owner).each_key do |ancestor|
        next if ancestor == method.owner
        methods_named(ancestor, method.name, class_method: false).each do |candidate|
          return candidate if candidate.abstract_def && candidate.signature_key == signature
        end
      end
      nil
    end

    def declared_signature?(method : MethodInfo, signature : MethodInfo::Signature) : Bool
      site = MethodSite.for(method) || return false
      direct_type_methods(method.owner, replace_overlaid: true).any? do |declaration|
        !declaration.abstract_def && declaration.signature_key == signature && MethodSite.for(declaration) == site
      end
    end

    def module_instances(template : String, enclosing : String, required : Set(String)? = nil, &specialize : TypeInfo -> Array(String)?) : Array({String, String})?
      info = find_type(template)
      return unless info && info.kind.module? && template.includes?('(')
      base = template.partition('(').first
      return unless generic_template_name(base) == template
      receivers, _ = collect_dispatch_hierarchy(base, info, enclosing_def_name: enclosing, limit: MAX_RESULT_RECEIVERS, open_module: true)
      instances = [] of {String, String}
      receivers.each do |name|
        next unless reference_type_name(name)
        type = find_type(name) || return
        next if required && type.declaration_locations.none? { |location| required.includes?(location.location.original_filename) }
        types = name.includes?('(') ? specialize.call(type) : [name]
        return unless types && !types.empty?
        types.each do |receiver|
          parents = type_hierarchy_depths(receiver).keys.select { |parent| parent.partition('(').first == base }
          next if parents.empty?
          return unless parents.size == 1 && bound_type?(parents.first, template)
          return if instances.size >= MAX_RESULT_RECEIVERS
          instances << {receiver, parents.first}
        end
      end
      instances unless instances.empty?
    end

    def contract_implementations(owner : String, enclosing : String, call : Crystal::Call, &infer : Crystal::ASTNode -> Array(String))
      return unless find_type(owner).try(&.kind.module?)
      declarations = methods_named(owner, call.name, class_method: false).select(&.accepts?(call))
      return unless declarations.size == 1 && declarations.first.abstract_def
      instances = if lookup = @source_members
                    lookup.call.try(&.module_instances(owner, enclosing))
                  else
                    module_instances(owner, enclosing) { nil }
                  end
      return unless instances
      arguments = {} of UInt64 => Array(String)
      instances.map do |receiver, parent|
        matches = match_receiver_methods(receiver, call, class_method: false) do |arg|
          arguments[arg.object_id] ||= infer.call(arg)
        end
        return unless matches.size == 1
        method = matches.first
        contract = specialize_method(declarations.first, owner_name: parent, mapping: generic_bindings_for(parent))
        return unless implements_contract?(method, contract)
        {receiver, method}
      end
    end

    private def implements_contract?(method, contract)
      return false if method.abstract_def || !method.free_vars.empty?
      return false unless method.args.size == contract.args.size
      method.args.zip(contract.args) do |arg, param|
        return false unless arg.splat == param.splat && arg.keyword == param.keyword
        next unless restriction = arg.restriction
        return false unless expected = param.restriction
        return false unless resolve_type_name_deep(restriction, method.owner) == resolve_type_name_deep(expected, contract.owner)
      end
      if (restriction = method.block_restriction) && (expected = contract.block_restriction)
        actual_inputs = Contracts.split_proc_restriction(restriction).try(&.first) || return false
        promised_inputs = Contracts.split_proc_restriction(expected).try(&.first) || return false
        return false unless actual_inputs.size == promised_inputs.size
        actual_inputs.zip(promised_inputs) do |actual, promised|
          return false unless resolve_type_name_deep(actual, method.owner) == resolve_type_name_deep(promised, contract.owner)
        end
      end
      return true unless (result = method.return_type) && (expected = contract.return_type)
      actual = TypeUtils.lookup_name(resolve_type_name_deep(result, method.owner))
      promised = TypeUtils.lookup_name(resolve_type_name_deep(expected, contract.owner))
      actual == promised || subtype_of?(actual, promised)
    end

    def result_implementations(type_name : String, call : Crystal::Call, *, class_method : Bool, &infer : Crystal::ASTNode -> Array(String))
      results = [] of {String, MethodInfo}
      return results unless abstract_or_module?(type_name)
      canonical = canonical_dispatch_type(type_name)
      info = find_type_info(canonical) || return results
      concrete, _ = collect_dispatch_hierarchy(canonical, info, limit: MAX_RESULT_RECEIVERS)
      arguments = {} of UInt64 => Array(String)
      concrete.each do |receiver|
        candidates = concrete_methods_named(receiver, call.name, class_method: class_method, include_macros: false)
        matches = applicable_methods(candidates, receiver, call, strict: true) do |arg|
          arguments[arg.object_id] ||= infer.call(arg)
        end
        return results.clear unless matches.size == 1
        results << {receiver, matches.first}
      end
      results
    end

    def dispatch_methods(
      type_name : String,
      method_name : String,
      *,
      class_method : Bool,
      virtual : Bool = true,
      include_macros : Bool = false,
      enclosing_def_name : String? = nil,
      &filter : (Array(MethodInfo), String) -> Array(MethodInfo)
    ) : Array(MethodInfo)
      canonical = canonical_dispatch_type(type_name)
      if class_method
        base = methods_named(canonical, method_name, class_method: true, include_macros: include_macros)
        concrete = base.reject(&.abstract_def)
        return filter.call(concrete, canonical) unless concrete.empty?
        if base.any?(&.abstract_def) && (info = find_type_info(canonical))
          concrete_types, _ = collect_dispatch_hierarchy(canonical, info)
          expanded = filter_concrete_dispatch(concrete_types, method_name, class_method: true, include_macros: include_macros, &filter)
          return expanded unless expanded.empty?
        end
        return filter.call(base, canonical)
      end

      base_key = canonical.partition('(').first
      info = NON_VIRTUAL_ROOT_TYPES.includes?(base_key) ? nil : find_type_info(canonical)
      if info && (info.kind.class? || info.kind.module? || (info.kind.struct? && info.abstract_type)) &&
         (virtual || !info.kind.class? || info.abstract_type) &&
         (direct_children = direct_subtypes_for(canonical)) && !direct_children.empty?
        if info.kind.module?
          concrete_types, _ = collect_dispatch_hierarchy(canonical, info, enclosing_def_name: enclosing_def_name)
          expanded = filter_concrete_dispatch(concrete_types, method_name, class_method: false, include_macros: include_macros, &filter)
          return expanded unless expanded.empty?
        else
          base_concrete = concrete_methods_named(canonical, method_name, class_method: false, include_macros: include_macros)
          if info.abstract_type || !base_concrete.empty?
            concrete_types, descendants = collect_dispatch_hierarchy(canonical, info, enclosing_def_name: enclosing_def_name)
            unless concrete_types.empty?
              if !base_concrete.empty? && descendants.none? { |sub| defines_concrete_method_with_modules?(sub, method_name, class_method: false, include_macros: include_macros) }
                return filter.call(base_concrete, canonical)
              end
              results = filter_concrete_dispatch(concrete_types, method_name, class_method: false, include_macros: include_macros, &filter)
              return results unless results.empty?
            end
          end
        end
      end

      filter.call(methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical)
    end

    private def filter_concrete_dispatch(
      concrete_types : Array(String),
      method_name : String,
      *,
      class_method : Bool,
      include_macros : Bool,
      &filter : (Array(MethodInfo), String) -> Array(MethodInfo)
    ) : Array(MethodInfo)
      results = [] of MethodInfo
      concrete_types.each do |concrete_type|
        candidates = concrete_methods_named(concrete_type, method_name, class_method: class_method, include_macros: include_macros)
        next if candidates.empty?
        append_unique_dispatch_methods(results, filter.call(candidates, concrete_type))
      end
      results
    end

    private def canonical_dispatch_type(type_name : String) : String
      type_name = TypeUtils.lookup_name(type_name)
      if alias_target = resolve_alias_target(type_name)
        TypeUtils.lookup_name(resolve_type_name(alias_target[0], namespace: alias_target[1]) || alias_target[0])
      else
        type_name
      end
    end

    private def collect_dispatch_hierarchy(type_name : String, info : TypeInfo, *, enclosing_def_name : String? = nil, limit : Int32? = nil, open_module = false) : {Array(String), Array(String)}
      concrete = [] of String
      descendants = [] of String
      visited = Set{type_name}
      concrete << type_name if info.kind.class? && !info.abstract_type

      prune_override = enclosing_def_name && enclosing_def_name != "initialize" ? enclosing_def_name : nil
      queue = (direct_subtypes_for(type_name) || [] of String).dup
      while sub_name = queue.shift?
        return {[] of String, [] of String} if limit && visited.size > limit
        next unless visited.add?(sub_name)
        sub_info = find_type_info(sub_name)
        next unless sub_info
        if prune_override && defines_concrete_method_directly?(sub_name, prune_override, class_method: false, include_macros: false)
          next
        end
        descendants << sub_name
        children = direct_subtypes_for(open_module ? sub_name.partition('(').first : sub_name)
        if ((sub_info.kind.class? || sub_info.kind.struct?) && (!sub_info.abstract_type || (open_module && !children))) || sub_info.kind.enum?
          concrete << sub_name
        end
        queue.concat(children) if children
      end

      {concrete, descendants}
    end

    private def defines_concrete_method_with_modules?(type_name : String, method_name : String, *, class_method : Bool, include_macros : Bool, visited : Set(String) = Set(String).new) : Bool
      return false unless visited.add?(type_name)
      return true if defines_concrete_method_directly?(type_name, method_name, class_method: class_method, include_macros: include_macros)

      owner_name = generic_template_for(type_name).try(&.[0]) || type_name
      mixins = type_parents(owner_name, class_method)[0]
      mixins.any? do |mixin|
        resolved = mixin == "self" ? type_name : resolve_parent_name(mixin, type_name)
        defines_concrete_method_with_modules?(resolved, method_name, class_method: false, include_macros: include_macros, visited: visited)
      end
    end

    private def defines_concrete_method_directly?(type_name : String, method_name : String, *, class_method : Bool, include_macros : Bool) : Bool
      owner_name = generic_template_for(type_name).try(&.[0]) || type_name
      if overlay = @overlay.try(&.types[owner_name]?)
        if match = select_methods(overlay, class_method, include_macros, method_name).first?
          return !match.abstract_def
        end
      end
      {@index.types[owner_name]?, @secondary.try(&.types[owner_name]?)}.each do |layer|
        next unless layer
        return true if select_methods(layer, class_method, include_macros, method_name).any? { |m| !m.abstract_def }
        return true if layer.delegates.has_key?(method_name) || layer.forward_missing_to
      end
      false
    end

    private def append_unique_dispatch_methods(target : Array(MethodInfo), additions : Array(MethodInfo)) : Nil
      additions.each do |method|
        already = target.any? do |existing|
          if existing.location && method.location
            existing.location == method.location && existing.name_location == method.name_location && existing.name == method.name
          else
            Index.same_method?(existing, method)
          end
        end
        target << method unless already
      end
    end

    def applicable_block_methods(receiver : String, call : Crystal::Call, *, class_method : Bool, &infer : Crystal::ASTNode -> Array(String))
      methods = if receiver == "::"
                  top_level_methods.select { |method| method.name == call.name }
                else
                  methods_named(receiver, call.name, class_method: class_method)
                end
      if class_method && methods.any?(&.class_method)
        class_matches = applicable_methods(methods.select(&.class_method), receiver, call, require_signature: true, &infer)
        return class_matches unless class_matches.empty?
      end
      matches = applicable_methods(methods, receiver, call, require_signature: true, &infer)
      if matches.empty? && !class_method && abstract_or_module?(receiver)
        matches = dispatch_methods(receiver, call.name, class_method: false) do |candidates, owner|
          applicable_methods(candidates, owner, call, require_signature: true, &infer)
        end
      end
      if matches.empty? && !call.obj && receiver != "::"
        methods = top_level_methods.select { |method| method.name == call.name }
        return applicable_methods(methods, "::", call, require_signature: true, &infer)
      end
      matches
    end

    def subtype_methods_for(type_name : String, *, class_method : Bool, include_macros : Bool) : Array(MethodInfo)
      cache_key = "#{type_name}:#{class_method}:#{include_macros}"
      cache = (@subtype_methods_cache ||= {} of String => Array(MethodInfo))
      if cached = cache[cache_key]?
        cached
      else
        collected = [] of MethodInfo
        visited = Set(String).new
        collect_subtype_methods(type_name, class_method: class_method, include_macros: include_macros, visited: visited, collected: collected)
        cache[cache_key] = collected
        collected
      end
    end

    private def collect_subtype_methods(type_name : String, *, class_method : Bool, include_macros : Bool, visited : Set(String), collected : Array(MethodInfo))
      return if visited.includes?(type_name)
      visited << type_name

      keys = [type_name, type_name.split("::").last?].compact
      subtype_names = keys.flat_map { |key| subtypes_index[key]? || [] of String }.uniq
      subtype_names.each do |subtype_name|
        next if visited.includes?(subtype_name)
        if subtype = @index.types[subtype_name]? || @secondary.try(&.types[subtype_name]?) || @overlay.try(&.types[subtype_name]?)
          collected.concat(select_methods(subtype, class_method, include_macros))
        end
        collect_subtype_methods(subtype_name, class_method: class_method, include_macros: include_macros, visited: visited, collected: collected)
      end
    end
  end
end

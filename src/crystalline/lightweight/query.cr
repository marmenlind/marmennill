require "./index"
require "./overload_resolution"
require "./contracts"
require "./type_utils"
require "./summary"

module Crystalline::Lightweight
  # Answers lookup queries over a project index, optionally overlaid with a
  # per-file source index (a dirty buffer diverging from the compiled
  # sources). The overlay is consulted first so redefinitions in the buffer
  # win, without copying or merging the whole project index per keystroke.
  class Query
    # Compiler hierarchy roots whose own indexed methods lack the
    # accessors defined on their subclasses: `Crystal::ASTNode` carries
    # no `name`/`body`/`args` while `Var`/`Def`/`Block` do. Only these
    # bases get the subtype-method fallback (see methods_named).
    def self.subtype_fallback_type?(type_name : String) : Bool
      case type_name
      when "Crystal::ASTNode", "Crystal::Type", "Crystal::NamedType"
        true
      else
        false
      end
    end

    # Memoized lookups; queries are immutable after construction.
    @methods_cache : Hash(String, Array(MethodInfo))? = nil
    @raw_methods_cache : Hash(String, Array(MethodInfo))? = nil
    @contracts_cache : Hash(String, Array(MethodContract))? = nil
    @all_type_names_cache : Array(String)? = nil
    @generic_candidates_cache : Hash(String, Array(String))? = nil
    @generic_candidates_by_size_cache : Hash(String, Array(String))? = nil
    @generic_template_cache : Hash(String, String?)? = nil
    @resolve_type_cache : Hash({String, String?}, String?)? = nil
    @hierarchy_depths_cache : Hash(String, Hash(String, Int32))? = nil
    @subtype_methods_cache : Hash(String, Array(MethodInfo))? = nil
    @subtypes_index : Hash(String, Array(String))? = nil
    @direct_subtypes_cache : Hash(String, Array(String))? = nil
    @known_type_bases_cache : Set(String)? = nil
    @parsed_yield_defs : Hash(String, Crystal::Def?)? = nil
    alias UntypedArgKey = {String, Int32, Int32}
    alias UntypedArgEntry = {Hash(String, Array(String)), Hash(String, Set(String))}
    @untyped_arg_types : Hash(UntypedArgKey, UntypedArgEntry)? = nil

    def initialize(@index : Index, @summary : Summary? = nil, @overlay : Index? = nil, @secondary : Index? = nil)
    end

    def parsed_yield_def(body : String) : Crystal::Def?
      cache = (@parsed_yield_defs ||= {} of String => Crystal::Def?)
      return cache[body] if cache.has_key?(body)

      begin
        cache[body] = Crystal::Parser.parse(body).as?(Crystal::Def)
      rescue Crystal::SyntaxException
        cache[body] = nil
      end
    end

    def cached_untyped_arg_types(key : UntypedArgKey) : UntypedArgEntry?
      @untyped_arg_types.try(&.[key]?)
    end

    def cache_untyped_arg_types(key : UntypedArgKey, entry : UntypedArgEntry)
      (@untyped_arg_types ||= {} of UntypedArgKey => UntypedArgEntry)[key] = entry
    end

    def find_type(name : String) : TypeInfo?
      overlay_type(name) || preferred_type(name) || generic_specialization_for(name).try(&.[0])
    end

    def type_declarations(name : String) : Array(TypeLocation)?
      indexed = @index.types[name]?
      overlay = @overlay.try(&.types[name]?)
      base = indexed || overlay || @secondary.try(&.types[name]?)
      return unless base
      declarations = [] of TypeLocation
      if indexed
        if overlay
          replaced_files = overlay.declaration_locations.map { |entry| entry.location.filename }.to_set
          declarations.concat(overlay.declaration_locations)
          declarations.concat(indexed.declaration_locations.reject { |entry| replaced_files.includes?(entry.location.filename) })
        else
          declarations.concat(indexed.declaration_locations)
        end
      elsif overlay
        declarations.concat(overlay.declaration_locations)
      else
        declarations.concat(base.declaration_locations)
      end
      declarations.empty? ? nil : declarations
    end

    # The compiled-program index keys generic classes twice: the bare name
    # carries only a few synthesized methods (`==`, `new`, `to_json`, ...)
    # while the template (`Hash(K, V)`) carries the real defs. When both
    # exist, prefer the template so `Hash#empty?`-style lookups resolve.
    private def preferred_type(name : String) : TypeInfo?
      exact = @index.types[name]? || @secondary.try(&.types[name]?)
      return exact unless exact && !name.includes?('(')

      candidate_name = generic_template_name(name)
      return exact unless candidate_name

      candidate = @overlay.try(&.types[candidate_name]?) || @index.types[candidate_name]? || @secondary.try(&.types[candidate_name]?)
      candidate && candidate.methods.size > exact.methods.size ? candidate : exact
    end

    # Finds a type by its bare name, falling back to the first generic
    # specialization (`Dispatcher` → `Dispatcher(T)`), which is how the
    # source index keys generic classes.
    def find_type_info(name : String) : TypeInfo?
      if type = find_type(name)
        return type
      end
      generic_candidates_by_size(name.partition('(').first).each do |candidate|
        if type = find_type(candidate)
          return type
        end
      end
      nil
    end

    def resolve_type_name(name : String, namespace : String? = nil) : String?
      cache = (@resolve_type_cache ||= {} of {String, String?} => String?)
      key = {name, namespace}
      return cache[key] if cache.has_key?(key)

      cache[key] = resolve_type_name_uncached(name, namespace)
    end

    private def resolve_type_name_uncached(name : String, namespace : String?) : String?
      normalized = name.strip
      global = normalized.starts_with?("::")
      normalized = normalized.lchop("::")
      if (open = normalized.byte_index('(')) && TypeUtils.simple_generic_suffix?(normalized, open)
        base_raw = normalized.byte_slice(0, open)
        if resolved_base_raw = resolve_type_name(global ? "::#{base_raw}" : base_raw, namespace: namespace)
          resolved_base = resolved_base_raw.partition('(').first
          args_raw = TypeUtils.split_top_level(normalized.byte_slice(open + 1, normalized.bytesize - open - 2), ',')
          resolved_args = args_raw.map { |arg| resolve_generic_arg(arg, namespace) }
          candidate = "#{resolved_base}(#{resolved_args.join(", ")})"
          return candidate if find_type(candidate)
        end
      end

      if namespace && !global
        namespace_candidates(namespace).each do |prefix|
          if found = declared_type_name("#{prefix}::#{normalized}")
            return found
          end
        end
      end

      if found = declared_type_name(normalized)
        return found
      end

      if normalized.includes?("::") && !normalized.includes?('(')
        head, _, rest = normalized.partition("::")
        if (scope = global ? declared_type_name(head) : resolve_type_name(head, namespace)) && !scope.includes?('(')
          resolved = rest.split("::").reduce(scope.as(String?)) do |current, segment|
            current.try { |name| lookup_member(name, segment, Set(String).new) }
          end
          return resolved if resolved
        end
      end

      return nil if global

      suffix = "::#{normalized}"
      short = TypeUtils.last_top_level_segment(normalized)
      check_full = normalized.includes?("::")
      suffix_matches = [] of String
      each_type_layer do |layer|
        if matches = layer.types_for_short_name(short)
          matches.each do |candidate|
            next if check_full && candidate != normalized && !candidate.ends_with?(suffix)
            suffix_matches << candidate
          end
        end
      end
      suffix_matches.uniq! if suffix_matches.size > 1
      if suffix_matches.size == 1
        suffix_matches.first
      elsif suffix_matches.size > 1 && namespace
        # Ambiguous bare name (`Location` is both `Crystal::Location` and
        # `Time::Location`): prefer the candidate sharing the longest
        # namespace prefix with the enclosing type, the way the compiler's
        # lexical resolution would pick the closest definition.
        best = suffix_matches.first
        best_score = common_prefix_length(best, namespace.not_nil!)
        suffix_matches.each do |candidate|
          score = common_prefix_length(candidate, namespace.not_nil!)
          if score > best_score
            best = candidate
            best_score = score
          end
        end
        common_prefix_length(best, namespace) > 0 ? best : nil
      elsif suffix_matches.empty? && !normalized.includes?('(')
        generic_template_name(normalized)
      end
    end

    def resolve_type_name_deep(type_name : String, namespace : String? = nil, free_vars : Array(String)? = nil, preserve_root : Bool = false) : String
      normalized = type_name.strip
      return normalized if preserve_root && normalized.starts_with?("::")
      resolve_generic_arg(normalized, namespace, free_vars)
    end

    private def resolve_generic_arg(arg : String, namespace : String?, free_vars : Array(String)? = nil) : String
      trimmed = arg.strip
      return trimmed if trimmed.empty?
      return trimmed if free_vars && free_vars.includes?(trimmed)
      return trimmed if namespace && enclosing_generic_params(namespace).includes?(trimmed)

      union_parts = TypeUtils.split_top_level(trimmed, '|')
      if union_parts.size > 1
        return union_parts.map { |part| resolve_generic_arg(part, namespace, free_vars) }.join(" | ")
      end

      if trimmed.ends_with?('?') && trimmed.size > 1 && !trimmed.ends_with?("??")
        inner = trimmed[0...-1].rstrip
        return "#{resolve_generic_arg(inner, namespace, free_vars)} | ::Nil"
      end

      if trimmed.starts_with?('{') && trimmed.ends_with?('}')
        elements = TypeUtils.split_top_level(trimmed[1...-1], ',')
        return "{#{elements.map { |el| resolve_generic_arg(el, namespace, free_vars) }.join(", ")}}"
      end

      if colon = top_level_single_colon(trimmed)
        key = trimmed[0, colon].strip
        val = trimmed[colon + 1..].strip
        return "#{key}: #{resolve_generic_arg(val, namespace, free_vars)}"
      end

      return trimmed if trimmed.size == 1 && trimmed[0].ascii_uppercase? && declared_type_name(trimmed).nil?

      if resolved = resolve_type_name(trimmed, namespace: namespace)
        return resolved if find_type_info(resolved).try(&.kind) != TypeKind::Constant
      end
      if namespace && !trimmed.starts_with?("::")
        if root = resolve_type_name("::#{trimmed}")
          return root if find_type_info(root).try(&.kind) != TypeKind::Constant
        end
      end
      trimmed.lchop("::")
    end

    private def enclosing_generic_params(namespace : String) : Array(String)
      return [] of String unless (open = namespace.byte_index('(')) && TypeUtils.simple_generic_suffix?(namespace, open)
      args = namespace.byte_slice(open + 1, namespace.bytesize - open - 2)
      TypeUtils.split_top_level(args, ',').map(&.lchop('*'))
    end

    private def top_level_single_colon(value : String) : Int32?
      paren = 0
      brace = 0
      bracket = 0
      index = 0
      while index < value.size
        case value[index]
        when '(' then paren += 1
        when ')' then paren -= 1 if paren > 0
        when '{' then brace += 1
        when '}' then brace -= 1 if brace > 0
        when '[' then bracket += 1
        when ']' then bracket -= 1 if bracket > 0
        when ':'
          if paren == 0 && brace == 0 && bracket == 0
            if value[index + 1]? == ':'
              index += 2
              next
            end
            return index
          end
        end
        index += 1
      end
      nil
    end

    private def declared_type_name(candidate : String) : String?
      if candidate.includes?('(')
        return candidate if find_type(candidate)
        return nil
      end
      if type = find_type(candidate)
        return type.name
      end
      generic_template_name(candidate)
    end

    private def generic_template_name(base_name : String) : String?
      cache = (@generic_template_cache ||= {} of String => String?)
      return cache[base_name] if cache.has_key?(base_name)

      best : String? = nil
      {@index, @overlay, @secondary}.each do |layer|
        next unless layer
        if candidate = layer.generic_template_for(base_name)
          best = candidate if best.nil? || candidate.size < best.size
        end
      end
      cache[base_name] = best
    end

    def resolve_alias_target(type_name : String, namespace : String? = nil) : {String, String?}?
      current = type_name.strip
      current_ns = namespace
      visited = Set(String).new
      resolved_any = false

      loop do
        resolved = resolve_type_name(current, namespace: current_ns)
        break unless resolved
        entry = resolve_type_entry(resolved)
        break unless entry
        info, owner, mapping = entry
        break unless info.kind == TypeKind::Alias
        break unless visited.add?(resolved)

        parents = specialize_parents(parent_types_for(owner), mapping)
        target = parents.first?
        break unless target && !target.includes?(" | ")

        owner_ns = owner.partition('(').first.rpartition("::").first
        current = target
        current_ns = owner_ns.empty? ? nil : owner_ns
        resolved_any = true
      end

      resolved_any ? {current, current_ns} : nil
    end

    def unique_concrete_subclass(type_name : String) : String?
      type = find_type_info(type_name)
      return nil unless type && type.kind.class? && type.abstract_type
      concrete = nil.as(String?)
      visited = Set{type.name}
      queue = [type.name]
      while current = queue.shift?
        [current, current.split("::").last?].compact.uniq.each do |key|
          subtypes_index[key]?.try &.each do |sub_name|
            next unless visited.add?(sub_name)
            next unless (sub = find_type_info(sub_name)) && sub.kind.class?
            next unless parent_types_for(sub.name).any? { |p| resolve_parent_name(p, sub.name) == current }
            if sub.abstract_type
              queue << sub.name
            else
              return nil if concrete && concrete != sub.name
              concrete = sub.name
            end
          end
        end
      end
      concrete
    end

    def parent_types_for(name : String) : Array(String)
      parent_types_with_explicit_count(name)[0]
    end

    private def lookup_member(scope : String, segment : String, visited : Set(String)) : String?
      return unless visited.add?(scope)
      if found = declared_type_name("#{scope}::#{segment}")
        return found
      end
      parent_types_for(scope).each do |parent|
        if found = lookup_member(resolve_parent_name(parent, scope), segment, visited)
          return found
        end
      end
      nil
    end

    private def common_prefix_length(name_a : String, name_b : String) : Int32
      index = 0
      while index < name_a.size && index < name_b.size && name_a[index] == name_b[index]
        index += 1
      end
      index
    end

    def methods_for(type_name : String, *, class_method = false, include_macros = false) : Array(MethodInfo)
      # Queries are immutable after construction: memoize the hierarchy walk
      # so repeated lookups for the same type in one request are free.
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
      methods = fill_backing_ivar_returns(methods, type_name)
      @methods_cache.not_nil![cache_key] = methods
      methods
    end

    NO_DEFAULT_NEW_TYPES   = Set{"Object", "Value", "Number", "Int", "Float", "Struct", "Enum", "Tuple", "Proc"}
    NON_VIRTUAL_ROOT_TYPES = Set{"Object", "Reference", "Value", "Struct"}

    private def effective_constructors(type_name : String, visited = Set(String).new) : Array(MethodInfo)?
      return nil unless visited.add?(type_name)

      entry = resolve_type_entry(type_name)
      return nil unless entry
      target_type, target_owner, target_mapping = entry

      if target_type.kind == TypeKind::Alias
        parents = specialize_parents(parent_types_for(target_owner), target_mapping)
        return nil if parents.empty?
        aliased = resolve_parent_name(parents.first, type_name)
        return nil if aliased.includes?(" | ")
        return effective_constructors(aliased, visited)
      end

      return nil unless target_type.kind.class? || target_type.kind.struct?

      receiver_type = !type_name.includes?('(') && target_owner.includes?('(') ? target_owner : type_name
      constructors = [] of MethodInfo
      found_init = false
      unresolved_parent = false
      mro_visited = Set(String).new

      walk = uninitialized Proc(String, String, Hash(String, String)?, Bool)
      walk = ->(current_name : String, owner_name : String, mapping : Hash(String, String)?) : Bool do
        return false unless mro_visited.add?(current_name)

        direct = direct_type_methods(owner_name)
        direct.each do |method|
          next unless method.class_method && !method.macro && method.name == "new" && !method.generated_new
          adapted = adapt_explicit_constructor(method, owner_name, receiver_type, mapping)
          if (loc = adapted.location) && (existing_index = constructors.index { |c| c.location == loc && !c.generated_new })
            constructors[existing_index] = adapted
          elsif constructors.none? { |existing| Index.same_method?(existing, adapted) }
            constructors << adapted
          end
        end

        initializers = direct.select { |method| !method.class_method && !method.macro && method.name == "initialize" }
        if !initializers.empty?
          found_init = true
          initializers.each do |init|
            synthesized = synthesize_constructor(init, owner_name, receiver_type, mapping)
            next if constructors.any? { |existing| Index.same_method?(existing, synthesized) }
            constructors << synthesized
          end
          return true
        end

        all_parents, explicit_count = parent_types_with_explicit_count(owner_name)
        specialize_parents(all_parents, mapping).each_with_index do |parent_raw, idx|
          is_explicit = idx < explicit_count
          resolved_parent = resolve_parent_name(parent_raw, current_name)
          if parent_entry = resolve_type_entry(resolved_parent)
            parent_type, parent_owner, parent_mapping = parent_entry
            if parent_type.kind == TypeKind::Alias
              alias_parents = specialize_parents(parent_types_for(parent_owner), parent_mapping)
              if (alias_target = alias_parents.first?) && !alias_target.includes?(" | ")
                resolved_alias = resolve_parent_name(alias_target, resolved_parent)
                if alias_entry = resolve_type_entry(resolved_alias)
                  parent_type, parent_owner, parent_mapping = alias_entry
                  resolved_parent = resolved_alias
                end
              end
            end
            return true if walk.call(resolved_parent, parent_owner, parent_mapping)
          elsif is_explicit
            unresolved_parent = true
          end
        end

        false
      end

      walk.call(receiver_type, target_owner, target_mapping)

      if !found_init && constructors.empty? && !unresolved_parent && !NO_DEFAULT_NEW_TYPES.includes?(target_owner)
        constructors << MethodInfo.new(
          name: "new",
          owner: receiver_type,
          args: [] of ArgInfo,
          return_type: receiver_type,
          class_method: true,
          generated_new: true,
        )
      end

      constructors
    end

    private def resolve_type_entry(type_name : String) : {TypeInfo, String, Hash(String, String)?}?
      if type = @overlay.try(&.types[type_name]?) || preferred_type(type_name)
        return {type, type.name, nil}
      end
      if specialization = generic_specialization_for(type_name)
        generic_type, mapping = specialization
        return {generic_type, generic_type.name, mapping}
      end
      if type = find_type_info(type_name)
        return {type, type.name, nil}
      end
      nil
    end

    private def direct_type_methods(owner_name : String, *, replace_overlaid = false) : Array(MethodInfo)
      methods = [] of MethodInfo
      if type = @index.types[owner_name]?
        methods.concat(type.methods)
      end
      if secondary = @secondary.try(&.types[owner_name]?)
        methods = merge_methods(methods, secondary.methods)
      end
      if replace_overlaid && (overlay = @overlay)
        methods.reject! { |method| overlay.source_files.includes?(method.location.try(&.original_filename)) }
      end
      if overlay = @overlay.try(&.types[owner_name]?)
        overlay.methods.each do |method|
          if existing_index = methods.index { |existing| Index.same_method?(existing, method) }
            existing = methods[existing_index]
            methods[existing_index] = method if existing.location != method.location
          else
            methods << method
          end
        end
      end
      methods
    end

    private def type_parents(name : String, class_method : Bool)
      layers = [@overlay.try(&.types[name]?), @index.types[name]?, @secondary.try(&.types[name]?)].compact
      parents = layers.reverse_each.reduce([] of String) do |acc, layer|
        mixins = class_method ? layer.extended_modules : layer.parent_types
        (mixins - acc) + acc
      end
      superclass = layers.compact_map(&.superclass).first?
      {parents, superclass || layers.first?.try(&.default_superclass), !superclass.nil?}
    end

    private def parent_types_with_explicit_count(name : String) : {Array(String), Int32}
      parents, superclass, explicit = type_parents(name, false)
      explicit_count = parents.size + (explicit ? 1 : 0)
      parents << superclass if superclass
      {parents, explicit_count}
    end

    private def adapt_constructor_arg(arg : ArgInfo, owner_name : String, receiver_type : String, mapping : Hash(String, String)?, free_vars : Array(String)) : ArgInfo
      restriction = arg.restriction
      return arg unless restriction
      restriction = substitute_type_vars(restriction, mapping) if mapping
      return arg unless restriction
      if restriction == "self"
        restriction = receiver_type
      elsif owner_name != receiver_type
        restriction = resolve_generic_arg(restriction, owner_name, free_vars)
      end
      arg.copy_with(restriction: restriction)
    end

    private def synthesize_constructor(init : MethodInfo, owner_name : String, receiver_type : String, mapping : Hash(String, String)?) : MethodInfo
      args = init.args.map { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, init.free_vars) }
      double_splat = init.double_splat.try { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, init.free_vars) }
      block_arg = init.block_arg.try { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, init.free_vars) }
      block_restriction = mapping ? substitute_type_vars(init.block_restriction, mapping) : init.block_restriction

      MethodInfo.new(
        name: "new",
        owner: receiver_type,
        args: args,
        return_type: receiver_type,
        class_method: true,
        doc: init.doc,
        location: init.location,
        name_location: init.name_location,
        name_size: init.name_size,
        free_vars: init.free_vars,
        block_restriction: block_restriction,
        double_splat: double_splat,
        block_arg: block_arg,
        yields: init.yields,
        generated_new: true,
      )
    end

    private def adapt_explicit_constructor(method : MethodInfo, owner_name : String, receiver_type : String, mapping : Hash(String, String)?) : MethodInfo
      args = method.args.map { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, method.free_vars) }
      double_splat = method.double_splat.try { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, method.free_vars) }
      block_arg = method.block_arg.try { |arg| adapt_constructor_arg(arg, owner_name, receiver_type, mapping, method.free_vars) }
      block_restriction = mapping ? substitute_type_vars(method.block_restriction, mapping) : method.block_restriction

      return_type = method.return_type
      if return_type
        return_type = substitute_type_vars(return_type, mapping) if mapping
        if return_type == "self"
          return_type = receiver_type
        elsif return_type && return_type.includes?("self")
          parts = TypeUtils.expand_type_names(return_type)
          return_type = parts.map { |part| part == "self" ? receiver_type : part }.join(" | ") if parts.includes?("self")
        elsif return_type && owner_name != receiver_type
          return_type = resolve_generic_arg(return_type, owner_name, method.free_vars)
        end
      end

      method.copy_with(
        owner: receiver_type,
        args: args,
        return_type: return_type,
        block_restriction: block_restriction,
        double_splat: double_splat,
        block_arg: block_arg,
        generated_new: false,
      )
    end

    private def fill_summary_returns(methods : Array(MethodInfo), type_name : String) : Array(MethodInfo)
      return methods unless @summary
      summary_methods = summary_types_for(type_name).flat_map(&.methods)
      if summary_methods.empty? && type_name.includes?("(::")
        # Compiled returns render generic args `::`-prefixed
        # (`Priority::Item(::Tuple(...))`) while the summary keys them
        # plain: retry with the normalized name.
        summary_methods = summary_types_for(type_name.gsub("(::", "(")).flat_map(&.methods)
      end
      return methods if summary_methods.empty?
      summary_returns = {} of {String, Bool, Bool, Crystal::Location?, Int32} => String
      summary_methods.each do |sm|
        next unless return_type = sm.return_type
        key = {sm.name, sm.class_method, sm.yields, sm.location, sm.location ? 0 : sm.args.size}
        summary_returns[key] = return_type unless summary_returns.has_key?(key)
      end
      methods.map do |method|
        next method unless method.return_type.nil?
        key = {method.name, method.class_method, method.yields, method.location, method.location ? 0 : method.args.size}
        if return_type = summary_returns[key]?
          method.copy_with(return_type: return_type)
        else
          method
        end
      end
    end

    private def fill_backing_ivar_returns(methods : Array(MethodInfo), type_name : String) : Array(MethodInfo)
      return methods unless methods.any? { |m| m.return_type.nil? && m.backing_ivar }

      methods.map do |method|
        next method unless method.return_type.nil? && (var_name = method.backing_ivar)
        types = sound_backing_ivar_types(method.owner, var_name)
        types = types.reject { |t| t == "Nil" || t == "::Nil" } if method.backing_non_nil
        next method if types.empty?
        method.copy_with(return_type: types.uniq.join(" | "))
      end
    end

    private def sound_backing_ivar_types(owner : String, var_name : String) : Array(String)
      class_var = var_name.starts_with?("@@")
      overlaid = type_overlaid?(owner)
      unless overlaid
        summary_types_for(owner).each do |summary_type|
          vars = class_var ? summary_type.class_vars : summary_type.instance_vars
          if raw = vars[var_name]? || vars[var_name.lchop('@').lchop('@')]?
            return raw unless raw.empty?
          end
        end
      end

      entry = resolve_type_entry(owner)
      return [] of String unless entry
      _, template_owner, mapping = entry
      layers = if overlaid
                 [@overlay.try(&.types[template_owner]?)].compact
               else
                 [@overlay.try(&.types[template_owner]?), @index.types[template_owner]?, @secondary.try(&.types[template_owner]?)].compact
               end
      return [] of String if layers.empty?

      declared = layers.flat_map { |layer| layer.declared_ivars.try(&.[var_name]?) || [] of String }
      raw_types = if !declared.empty?
                    declared
                  elsif layers.any? { |layer| layer.unverified_ivars.try(&.includes?(var_name)) }
                    [] of String
                  else
                    layers.flat_map { |layer| layer.shorthand_ivars.try(&.[var_name]?) || [] of String }
                  end
      return [] of String if raw_types.empty?

      raw_types.uniq.flat_map do |raw|
        substituted = mapping ? (substitute_type_vars(raw, mapping) || raw) : raw
        TypeUtils.expand_type_names(substituted).map { |part| resolve_type_name_deep(part, template_owner) }
      end.uniq
    end

    private def type_overlaid?(type_name : String) : Bool
      return false unless overlay = @overlay
      base = type_name.partition('(').first
      return true if overlay.types.has_key?(type_name) || overlay.types.has_key?(base)
      if type = @index.types[type_name]? || @index.types[base]?
        return true if type.declaration_locations.any? { |loc| overlay.source_files.includes?(loc.location.original_filename) }
      end
      false
    end

    def subtypes_for(type_name : String) : Array(String)
      subtypes = [] of String
      if type = overlay_type(type_name)
        subtypes.concat(type.subtypes)
      end
      if type = @index.types[type_name]?
        subtypes.concat(type.subtypes)
      elsif secondary = @secondary.try(&.types[type_name]?)
        subtypes.concat(secondary.subtypes)
      end
      subtypes.uniq
    end

    # The BFS distance from *from* to every reachable type in the
    # recorded parent graph (0 = the type itself, 1 = a direct parent or
    # included module, ...). Completion ranks methods by their owner's
    # distance — computed once per receiver type per request instead of
    # once per method (per-method BFSes with a find_type_info miss scan
    # made completion O(methods × type-key scan)).
    def type_hierarchy_depths(from : String) : Hash(String, Int32)
      cache = (@hierarchy_depths_cache ||= {} of String => Hash(String, Int32))
      return cache[from] if cache.has_key?(from)

      depths = {from => 0}
      queue = [from]
      until queue.empty?
        current = queue.shift
        depth = depths[current]
        parents = if (specialization = generic_template_for(current))
                    owner_name, mapping = specialization
                    specialize_parents(parent_types_for(owner_name), mapping)
                  elsif type = find_type_info(current)
                    parent_types_for(type.name)
                  end
        next unless parents
        parents.each do |parent|
          resolved = resolve_parent_name(parent, current)
          unless depths.has_key?(resolved)
            depths[resolved] = depth + 1
            queue << resolved
          end
        end
      end
      cache[from] = depths
    end

    def match_binary_operator(receiver_type : String, operator : String, arg_types : Array(String), *, class_method : Bool = false) : Array(MethodInfo)
      all_methods = methods_named(receiver_type, operator, class_method: class_method)
      return all_methods if all_methods.size <= 1

      candidates = all_methods.select { |method| method.args.size == 1 }
      candidates = all_methods.select { |method| method.args.any?(&.splat) } if candidates.empty?
      candidates = all_methods if candidates.empty?
      return candidates if candidates.size <= 1

      depths = type_hierarchy_depths(receiver_type)
      return filter_unshadowed_operators(candidates, depths) if arg_types.empty?

      matched = [] of MethodInfo
      arg_types.uniq.each do |arg_type|
        best_binary_overloads(candidates, receiver_type, arg_type, depths).each do |method|
          matched << method unless matched.any? { |existing| Index.same_method?(existing, method) && existing.location == method.location }
        end
      end

      matched.empty? ? filter_unshadowed_operators(candidates, depths) : matched
    end

    private def filter_unshadowed_operators(candidates : Array(MethodInfo), depths : Hash(String, Int32)) : Array(MethodInfo)
      unrestricted_depth = candidates.compact_map do |method|
        restriction = method.args.first?.try(&.restriction)
        depths[method.owner]? || Int32::MAX if restriction.nil? || restriction.empty? || restriction == "_"
      end.min?
      return candidates unless unrestricted_depth
      candidates.select { |method| (depths[method.owner]? || Int32::MAX) <= unrestricted_depth }
    end

    private def best_binary_overloads(candidates : Array(MethodInfo), receiver_type : String, arg_type : String, depths : Hash(String, Int32)) : Array(MethodInfo)
      arg_depths = type_hierarchy_depths(arg_type)
      best_depth = Int32::MAX
      best_spec = -1
      selected = [] of MethodInfo

      candidates.each do |method|
        next unless spec = arg_specificity(arg_type, arg_depths, method, receiver_type, method.args.first?.try(&.restriction))
        depth = depths[method.owner]? || Int32::MAX
        if depth < best_depth || (depth == best_depth && spec > best_spec)
          best_depth = depth
          best_spec = spec
          selected = [method]
        elsif depth == best_depth && spec == best_spec
          selected << method
        end
      end

      selected
    end

    private def arg_specificity(arg_type : String, arg_depths : Hash(String, Int32), method : MethodInfo, receiver_type : String, restriction : String?, *, strict = false) : Int32?
      return 1 if restriction.nil? || restriction.empty? || restriction == "_"

      parts = TypeUtils.expand_type_names(restriction)
      parts.compact_map { |part| restriction_part_specificity(arg_type, arg_depths, part, method, receiver_type, parts.size == 1, Set(String).new, strict) }.max?
    end

    private def restriction_part_specificity(arg_type : String, arg_depths : Hash(String, Int32), part : String, method : MethodInfo, receiver_type : String, single_part : Bool, visited : Set(String), strict : Bool) : Int32?
      normalized = part.lchop("::")
      return 1 if normalized == "_"

      target = normalized == "self" ? receiver_type : (resolve_type_name(normalized, namespace: method.owner) || normalized)
      return unless visited.add?(target)

      return single_part ? 100 : 80 if arg_type.lchop("::") == target.lchop("::")
      if distance = arg_depths[target]?
        return Math.max(10, 70 - distance)
      end
      if arg_type.includes?('(') && arg_type.partition('(').first == target.partition('(').first
        return 50 unless strict && normalized.includes?('(')
        expected = TypeUtils.split_top_level(target.partition('(').last.rchop(')'), ',')
        actual = TypeUtils.split_top_level(arg_type.partition('(').last.rchop(')'), ',')
        if expected.size == actual.size
          bindings = {} of String => String
          compatible = expected.zip(actual).all? do |param, argument|
            if method.free_vars.includes?(param)
              (bindings[param] ||= argument) == argument
            else
              param == argument || param == "_"
            end
          end
          return 50 if compatible
        end
      end

      if (info = find_type_info(target)) && info.kind == TypeKind::Alias
        best = parent_types_for(info.name).flat_map { |alias_parent| TypeUtils.expand_type_names(alias_parent) }.compact_map do |sub_part|
          restriction_part_specificity(arg_type, arg_depths, sub_part, method, receiver_type, false, visited, strict)
        end.max?
        return best if best
      end

      return 2 if method.free_vars.includes?(normalized) || (normalized.size == 1 && normalized[0].ascii_uppercase? && find_type_info(target).nil?)
      nil
    end

    def stdlib_raise_restriction(type_name : String, seen = Set(String).new) : String?
      return unless seen.add?(type_name)
      return type_name if type_name.in?("Exception", "String")
      return unless type = find_type_info(type_name)
      namespace = type.name.rpartition("::").first
      parent_types_for(type.name).each do |parent|
        next unless resolved = resolve_type_name(parent, namespace: namespace) || resolve_generic_parent_namespace(parent, namespace)
        if restriction = stdlib_raise_restriction(resolved, seen)
          return restriction
        end
      end
      nil
    end

    private def resolve_generic_parent_namespace(parent : String, namespace : String) : String?
      head, _, member = parent.lchop("::").partition("::")
      return if member.empty?
      owner = parent.starts_with?("::") ? find_type_info(head).try(&.name) : resolve_type_name(head, namespace: namespace)
      resolve_type_name("::#{owner}::#{member}") if owner && owner.includes?('(')
    end

    def top_level_methods : Array(MethodInfo)
      methods = @index.top_level_methods.reject { |method| overlaid_block_method?(method) }
      [@secondary, @overlay].each do |layer|
        next unless layer
        layer.top_level_methods.each do |method|
          next if layer != @overlay && overlaid_block_method?(method)
          methods << method unless methods.any? { |existing| Index.same_method?(existing, method) }
        end
      end
      methods
    end

    def all_types : Array(TypeInfo)
      types = @index.types.values.to_a
      [@overlay, @secondary].each do |extra|
        next unless extra
        extra.types.each do |name, type|
          next if types.any? { |existing| existing.name == name }
          types << type
        end
      end
      types
    end

    def method_contracts_for(type_name : String, method_name : String, *, class_method = false) : Array(MethodContract)
      # A union receiver (`first?` → `Greeter | Nil`) has no entry of its
      # own: the contracts are the union of each member's. Only top-level
      # separators split (`Array(A | B)` keeps its nested union intact),
      # and the recursion only fires when the split actually happened.
      if type_name.includes?(" | ")
        top_parts = TypeUtils.split_top_level(type_name, '|')
        if top_parts.size > 1
          return top_parts.flat_map { |part| method_contracts_for(part, method_name, class_method: class_method) }.uniq
        end
      end

      cache_key = "#{type_name}:#{method_name}:#{class_method}"
      if cached = (@contracts_cache ||= {} of String => Array(MethodContract))[cache_key]?
        return cached
      end

      contracts = [] of MethodContract
      summary_types_for(type_name).each do |summary_type|
        summary_type.method_contracts[method_name]?.try(&.each do |contract|
          next unless contract.class_method == class_method
          contracts << contract unless contracts.includes?(contract)
        end)
      end

      methods_for(type_name, class_method: class_method).select(&.name.==(method_name)).each do |method|
        Contracts.derive(type_name, method).each do |contract|
          contracts << contract unless contracts.includes?(contract)
        end

        # A compiled concrete def may have lost its block restriction
        # (the compiler drops it after typing): derive from the generic
        # declaration (`Hash(K, V)` for `Hash(String, Greeter)`).
        if method.block_restriction.nil?
          if specialization = generic_specialization_for(type_name)
            generic_type, mapping = specialization
            generic_method = generic_type.methods.find do |candidate|
              candidate.name == method.name && candidate.class_method == method.class_method
            end
            if generic_method
              Contracts.derive(type_name, specialize_method(generic_method, owner_name: type_name, mapping: mapping)).each do |contract|
                contracts << contract unless contracts.includes?(contract)
              end
            end
          end
        end
      end

      @contracts_cache.not_nil![cache_key] = contracts
      contracts
    end

    def instance_var_types_for(type_name : String, var_name : String) : Array(String)
      type_hierarchy_depths(type_name).each_key do |owner|
        if types = vars_for(owner, class_var: false)[var_name]?
          return types
        end
      end
      [] of String
    end

    def class_var_types_for(type_name : String, var_name : String) : Array(String)
      summary_types_for(type_name).each do |summary_type|
        if types = summary_type.class_vars[var_name]?
          return types
        end
      end
      [] of String
    end

    def instance_vars_for(type_name : String) : Hash(String, Array(String))
      vars_for(type_name, class_var: false)
    end

    def class_vars_for(type_name : String) : Hash(String, Array(String))
      vars_for(type_name, class_var: true)
    end

    private def vars_for(type_name : String, *, class_var : Bool) : Hash(String, Array(String))
      summary_types_for(type_name).each do |summary_type|
        vars = class_var ? summary_type.class_vars : summary_type.instance_vars
        return normalize_ivar_keys(vars, class_var: class_var) if vars.any?
      end

      type = overlay_type(type_name) || @index.types[type_name]? || @secondary.try(&.types[type_name]?)
      vars = type.try { |entry| class_var ? entry.class_vars : entry.ivars }
      return {} of String => Array(String) unless vars

      vars.transform_values { |types| types.map { |t| resolve_type_name(t, namespace: type_name) || t }.uniq }
    end

    # The compiled program keys ivars without the `@` prefix; the inference
    # looks them up with it. Normalize so both sources line up.
    private def normalize_ivar_keys(vars : Hash(String, Array(String)), *, class_var : Bool) : Hash(String, Array(String))
      vars.transform_keys { |key| key.starts_with?("@") ? key : (class_var ? "@@#{key}" : "@#{key}") }.transform_values(&.dup)
    end

    private def all_type_names : Array(String)
      @all_type_names_cache ||= begin
        names = [] of String
        each_type_source do |types|
          types.each_key { |name| names << name }
        end
        names.uniq!
      end
    end

    private def namespace_candidates(namespace : String) : Array(String)
      parts = namespace.split("::")
      candidates = [] of String
      while parts.any?
        candidates << parts.join("::")
        parts.pop
      end
      candidates
    end

    private def summary_types_for(type_name : String) : Array(SummaryType)
      types = [] of SummaryType
      if summary_type = @summary.try(&.type(type_name))
        types << summary_type
      end

      if specialization = generic_summary_specialization_for(type_name)
        summary_type, _ = specialization
        types << summary_type unless types.includes?(summary_type)
      end

      types
    end

    private def raw_methods_for(type_name : String, *, class_method : Bool, include_macros : Bool, visiting : Set(String)) : {Array(MethodInfo), Bool}
      visit_key = "#{type_name}:#{class_method}:#{include_macros}"
      if cached = (@raw_methods_cache ||= {} of String => Array(MethodInfo))[visit_key]?
        return {cached, false}
      end
      return {[] of MethodInfo, true} unless visiting.add?(visit_key)

      begin
        methods, hit_cycle = build_raw_methods_for(type_name, class_method: class_method, include_macros: include_macros, visiting: visiting)
        @raw_methods_cache.not_nil![visit_key] = methods unless hit_cycle
        {methods, hit_cycle}
      ensure
        visiting.delete(visit_key)
      end
    end

    private def build_raw_methods_for(type_name : String, *, class_method : Bool, include_macros : Bool, visiting : Set(String)) : {Array(MethodInfo), Bool}
      hit_cycle = false
      methods = [] of MethodInfo
      owner_name = nil
      mapping = nil

      if type = @index.types[type_name]?
        methods.concat(select_methods(type.methods, type, class_method, include_macros))
        hit_cycle ||= merge_delegated_methods(type, methods, class_method, include_macros, visiting, nil, type_name)
      elsif specialization = generic_template_for(type_name)
        owner_name, mapping = specialization
        if generic_type = @index.types[owner_name]?
          methods.concat(specialize_methods(select_methods(generic_type.methods, generic_type, class_method, include_macros), type_name, mapping))
        end
        if delegating_type = @overlay.try(&.types[owner_name]?) || generic_type || @secondary.try(&.types[owner_name]?)
          hit_cycle ||= merge_delegated_methods(delegating_type, methods, class_method, include_macros, visiting, mapping, type_name)
        end
      elsif type = find_type(type_name)
        methods.concat(select_methods(type.methods, type, class_method, include_macros))
        hit_cycle ||= merge_delegated_methods(type, methods, class_method, include_macros, visiting, nil, type_name)
      end

      # A project type may shadow a stdlib type of the same name (e.g. the
      # `class URI` extension in ext/uri.cr, which has no superclass):
      # merge the secondary's methods and parents so the full stdlib
      # surface stays available on the extended type.
      if secondary_type = @secondary.try(&.types[owner_name || type_name]?)
        methods = merge_methods(methods, specialize_methods(select_methods(secondary_type.methods, secondary_type, class_method, include_macros), type_name, mapping))
      end

      methods.reject! { |method| overlaid_block_method?(method) } if @overlay
      if overlay_type = @overlay.try(&.types[owner_name || type_name]?)
        overlay_methods = specialize_methods(select_methods(overlay_type.methods, overlay_type, class_method, include_macros), type_name, mapping)
        overlay_methods.each do |method|
          if existing_index = methods.index { |existing| Index.same_method?(existing, method) }
            existing = methods[existing_index]
            if existing.location != method.location || existing.block_restriction != method.block_restriction ||
               existing.yield_body != method.yield_body || existing.return_type != method.return_type ||
               existing.backing_ivar != method.backing_ivar || existing.abstract_def != method.abstract_def
              methods[existing_index] = method
            end
          else
            methods << method
          end
        end
      end

      if class_method
        extensions = type_parents(owner_name || type_name, true)[0]
        specialize_parents(extensions, mapping).each do |extension|
          parent = extension == "self" ? type_name : resolve_parent_name(extension, type_name)
          ext_methods, cycle = raw_methods_for(parent, class_method: false, include_macros: include_macros, visiting: visiting)
          hit_cycle ||= cycle
          methods = merge_methods(methods, ext_methods) unless ext_methods.empty?
        end
      end
      specialize_parents(parent_types_for(owner_name || type_name), mapping).each do |parent_type|
        resolved_parent = resolve_parent_name(parent_type, type_name)
        # An alias to a union (`alias Value = Int8 | Int16 | ...`): split
        # it so each member's inherited methods (`Number#to_i32`) resolve
        # on the alias's receivers.
        if resolved_parent.includes?(" | ")
          union_parts = TypeUtils.split_top_level(resolved_parent, '|')
          if union_parts.size > 1
            union_parts.each do |part|
              part_methods, cycle = raw_methods_for(part.strip, class_method: class_method, include_macros: include_macros, visiting: visiting)
              hit_cycle ||= cycle
              methods = merge_methods(methods, part_methods) unless part_methods.empty?
            end
            next
          end
        end
        parent_methods, cycle = raw_methods_for(resolved_parent, class_method: class_method, include_macros: include_macros, visiting: visiting)
        hit_cycle ||= cycle
        methods = merge_methods(methods, parent_methods) unless parent_methods.empty?
      end

      summary_types_for(type_name).each do |summary_type|
        methods = merge_methods(methods, summary_type.methods.select { |method| method.class_method == class_method && !overlaid_block_method?(method) })
      end
      if methods.empty?
        if !type_name.includes?('(')
          # The source index keys generic classes as `Dispatcher(T)`: a
          # bare `Dispatcher` lookup falls back to the first
          # specialization so self-calls, getters and hovers resolve on
          # generic types too.
          generic_candidates_by_size(type_name).each do |candidate|
            cand_methods, cycle = raw_methods_for(candidate, class_method: class_method, include_macros: include_macros, visiting: visiting)
            hit_cycle ||= cycle
            methods = cand_methods
            break unless methods.empty?
          end
        elsif !(base_name = type_name.partition('(').first).empty?
          # A specialization like `Proc(String, URI, String)` (e.g. the
          # target of an alias) resolves through the generic template
          # `Proc(*T, R)`.
          base_methods, cycle = raw_methods_for(base_name, class_method: class_method, include_macros: include_macros, visiting: visiting)
          hit_cycle ||= cycle
          methods = base_methods
        end
      end

      {methods, hit_cycle}
    end

    # `delegate foo, to: @array` / `forward_missing_to @array` synthesize
    # no defs in the source parse: resolve the delegated names against the
    # target ivar's indexed type (`Array(Item(V))` → `first?`, `shift`, ...).
    private def merge_delegated_methods(type : TypeInfo, methods : Array(MethodInfo), class_method : Bool, include_macros : Bool, visiting : Set(String), mapping : Hash(String, String)? = nil, receiver_name : String? = nil) : Bool
      return false if class_method && type.kind != TypeKind::Module
      return false if type.delegates.empty? && type.forward_missing_to.nil?

      hit_cycle = false
      target_cache = {} of String => Array(MethodInfo)
      type.delegates.each do |delegate_name, target|
        target_methods = target_cache[target] ||= begin
          list, cycle = delegate_target_methods(type, target, include_macros, visiting, mapping, receiver_name)
          hit_cycle ||= cycle
          list
        end
        target_methods.each do |method|
          next unless method.name == delegate_name
          methods << method unless methods.any? { |existing| Index.same_method?(existing, method) }
        end
      end

      if target = type.forward_missing_to
        target_methods = target_cache[target] ||= begin
          list, cycle = delegate_target_methods(type, target, include_macros, visiting, mapping, receiver_name)
          hit_cycle ||= cycle
          list
        end
        target_methods.each do |method|
          methods << method unless methods.any? { |existing| Index.same_method?(existing, method) }
        end
      end
      hit_cycle
    end

    private def delegate_target_methods(type : TypeInfo, target : String, include_macros : Bool, visiting : Set(String), mapping : Hash(String, String)? = nil, receiver_name : String? = nil) : {Array(MethodInfo), Bool}
      return {[] of MethodInfo, false} unless target.starts_with?('@')
      target_types = type.ivars[target]? || type.class_vars[target]? || [] of String
      if target_types.empty?
        # The compiled index carries no ivars; the semantic summary does
        # (concrete per instantiation when the receiver is a
        # specialization).
        if receiver_name && receiver_name != type.name
          target_types = instance_vars_for(receiver_name)[target]? || [] of String
        end
        if target_types.empty?
          target_types = instance_vars_for(type.name)[target]? || type.class_vars[target]? || [] of String
        end
      end
      namespace = type.name.rpartition("::").first?
      hit_cycle = false
      collected = [] of MethodInfo
      target_types.each do |target_type|
        # A generic receiver (`Priority::Queue(Change)`) specializes the
        # target's ivar type (`@array : Array(Priority::Item(V))` →
        # `Array(Priority::Item(Change))`) so the delegated methods return
        # the concrete element instead of the raw type var (`first?` →
        # `Priority::Item(Change) | ::Nil`).
        resolved_target = resolve_type_name_deep(target_type, namespace)
        substituted = mapping ? (substitute_type_vars(resolved_target, mapping) || resolved_target) : resolved_target
        list, cycle = raw_methods_for(substituted, class_method: false, include_macros: include_macros, visiting: visiting)
        hit_cycle ||= cycle
        collected.concat(list)
      end
      {collected, hit_cycle}
    end

    # A base type's own methods may lack accessors that only exist on
    # its subclasses (`Crystal::ASTNode` carries no `name`/`body`/`args`
    # while `Var`/`Def`/`Block` do): when the direct lookup has no match
    # for *method_name*, fall back to the indexed subtypes' methods so
    # `node.name`-style receivers on compiler hierarchy roots still
    # resolve. Best effort: the dynamic type is unknown, but every
    # returned method is valid for some subtype.
    def methods_named(type_name : String, method_name : String, *, class_method : Bool, include_macros : Bool = false) : Array(MethodInfo)
      found = methods_for(type_name, class_method: class_method, include_macros: include_macros).select { |method| method.name == method_name }
      return found unless found.empty?
      return found unless Query.subtype_fallback_type?(type_name)

      subtype_methods_for(type_name, class_method: class_method, include_macros: include_macros).select { |method| method.name == method_name }
    end

    def subtype_of?(candidate : String, ancestor : String) : Bool
      return false if candidate == ancestor
      return false if NON_VIRTUAL_ROOT_TYPES.includes?(ancestor.partition('(').first)
      type_hierarchy_depths(candidate).has_key?(ancestor)
    end

    def abstract_or_module?(type_name : String) : Bool
      canonical = canonical_dispatch_type(type_name)
      return false if NON_VIRTUAL_ROOT_TYPES.includes?(canonical.partition('(').first)
      info = find_type_info(canonical)
      return false unless info
      info.kind.module? || ((info.kind.class? || info.kind.struct?) && info.abstract_type)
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
        return yield concrete, canonical unless concrete.empty?
        if base.any?(&.abstract_def)
          expanded = dispatch_across_concrete_types(canonical, method_name, class_method: true, include_macros: include_macros, enclosing_def_name: nil) do |candidates, owner|
            yield candidates, owner
          end
          return expanded unless expanded.empty?
        end
        return yield base, canonical
      end

      base_key = canonical.partition('(').first
      if NON_VIRTUAL_ROOT_TYPES.includes?(base_key)
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      info = find_type_info(canonical)
      unless info && (info.kind.class? || info.kind.module? || (info.kind.struct? && info.abstract_type))
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      if !virtual && info.kind.class? && !info.abstract_type
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      direct_children = direct_subtypes_for(canonical)
      if direct_children.nil? || direct_children.empty?
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      if info.kind.module?
        expanded = dispatch_across_concrete_types(canonical, method_name, class_method: false, include_macros: include_macros, enclosing_def_name: enclosing_def_name) do |candidates, owner|
          yield candidates, owner
        end
        return expanded unless expanded.empty?
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      base_concrete = concrete_methods_named(canonical, method_name, class_method: false, include_macros: include_macros)
      if !info.abstract_type && base_concrete.empty?
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      concrete_types, descendants = collect_dispatch_hierarchy(canonical, info, enclosing_def_name: enclosing_def_name)
      if concrete_types.empty?
        return yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
      end

      if !base_concrete.empty? && descendants.none? { |sub| defines_concrete_method_with_modules?(sub, method_name, class_method: false, include_macros: include_macros) }
        return yield base_concrete, canonical
      end

      results = [] of MethodInfo
      concrete_types.each do |concrete_type|
        candidates = concrete_methods_named(concrete_type, method_name, class_method: false, include_macros: include_macros)
        next if candidates.empty?
        append_unique_dispatch_methods(results, yield(candidates, concrete_type))
      end

      return results unless results.empty?
      yield methods_named(canonical, method_name, class_method: false, include_macros: include_macros), canonical
    end

    private def dispatch_across_concrete_types(
      type_name : String,
      method_name : String,
      *,
      class_method : Bool,
      include_macros : Bool,
      enclosing_def_name : String?,
      &filter : (Array(MethodInfo), String) -> Array(MethodInfo)
    ) : Array(MethodInfo)
      info = find_type_info(type_name)
      return [] of MethodInfo unless info
      concrete_types, _ = collect_dispatch_hierarchy(type_name, info, enclosing_def_name: enclosing_def_name)
      results = [] of MethodInfo
      concrete_types.each do |concrete_type|
        candidates = concrete_methods_named(concrete_type, method_name, class_method: class_method, include_macros: include_macros)
        next if candidates.empty?
        append_unique_dispatch_methods(results, yield(candidates, concrete_type))
      end
      results
    end

    private def canonical_dispatch_type(type_name : String) : String
      if alias_target = resolve_alias_target(type_name)
        resolve_type_name(alias_target[0], namespace: alias_target[1]) || alias_target[0]
      else
        type_name
      end
    end

    private def collect_dispatch_hierarchy(type_name : String, info : TypeInfo, *, enclosing_def_name : String? = nil) : {Array(String), Array(String)}
      concrete = [] of String
      descendants = [] of String
      visited = Set{type_name}
      concrete << type_name if info.kind.class? && !info.abstract_type

      prune_override = enclosing_def_name && enclosing_def_name != "initialize" ? enclosing_def_name : nil
      queue = (direct_subtypes_for(type_name) || [] of String).dup
      while sub_name = queue.shift?
        next unless visited.add?(sub_name)
        sub_info = find_type_info(sub_name)
        next unless sub_info
        if prune_override && defines_concrete_method_directly?(sub_name, prune_override, class_method: false, include_macros: false)
          next
        end
        descendants << sub_name
        if ((sub_info.kind.class? || sub_info.kind.struct?) && !sub_info.abstract_type) || sub_info.kind.enum?
          concrete << sub_name
        end
        if children = direct_subtypes_for(sub_name)
          queue.concat(children)
        end
      end

      {concrete, descendants}
    end

    private def direct_subtypes_for(type_name : String) : Array(String)?
      base = type_name.partition('(').first
      candidates = direct_subtypes_index[base]?
      return candidates unless candidates && type_name.includes?('(')

      candidates.select { |sub| compatible_generic_subtype?(sub, type_name, base) }
    end

    private def compatible_generic_subtype?(sub_name : String, target_type : String, base : String) : Bool
      sub_params = enclosing_generic_params(sub_name)
      parents, explicit_count = parent_types_with_explicit_count(sub_name)
      known_bases = known_type_bases
      explicit_count.times do |i|
        resolved = resolve_indexed_parent_name(parents[i], sub_name, known_bases)
        next unless resolved.partition('(').first == base
        return true unless resolved.includes?('(')
        return true if resolved == target_type
        parent_args = TypeUtils.split_top_level(resolved.partition('(').last.rchop(')'), ',')
        return true if parent_args.any? { |arg| sub_params.includes?(arg) }
      end
      false
    end

    private def known_type_bases : Set(String)
      @known_type_bases_cache ||= begin
        bases = Set(String).new
        @overlay.try(&.types.each_key { |name| bases << name.partition('(').first })
        @index.types.each_key { |name| bases << name.partition('(').first }
        if !@index.types.has_key?("Object") && (secondary = @secondary)
          secondary.types.each_key { |name| bases << name.partition('(').first }
        end
        bases
      end
    end

    private def resolve_indexed_parent_name(parent_type : String, type_name : String, known_bases : Set(String)) : String
      normalized = parent_type.strip
      global = normalized.starts_with?("::")
      normalized = normalized.lchop("::")
      base = normalized.partition('(').first
      suffix = normalized[base.size..]
      if !global && !(namespace = type_name.partition('(').first.rpartition("::").first).empty?
        namespace_candidates(namespace).each do |prefix|
          candidate = "#{prefix}::#{base}"
          return "#{candidate}#{suffix}" if known_bases.includes?(candidate)
        end
      end
      return "#{base}#{suffix}" if known_bases.includes?(base)
      normalized
    end

    private def direct_subtypes_index : Hash(String, Array(String))
      @direct_subtypes_cache ||= begin
        index = {} of String => Array(String)
        compiled_program = @index.types.has_key?("Object")
        known_bases = known_type_bases
        seen = Set(String).new

        record_type = ->(name : String, type_info : TypeInfo, from_secondary : Bool) do
          return unless seen.add?(name)
          return unless type_info.kind.class? || type_info.kind.struct? || type_info.kind.module? || type_info.kind.enum?

          parents, explicit_count = parent_types_with_explicit_count(name)
          explicit_count.times do |i|
            resolved = resolve_indexed_parent_name(parents[i], name, known_bases)
            base = resolved.partition('(').first
            if (alias_info = @overlay.try(&.types[base]?) || @index.types[base]? || (!compiled_program ? @secondary.try(&.types[base]?) : nil)) && alias_info.kind == TypeKind::Alias
              if alias_target = resolve_alias_target(resolved)
                resolved = resolve_indexed_parent_name(alias_target[0], alias_target[1] || "", known_bases)
                base = resolved.partition('(').first
              end
            end
            next if NON_VIRTUAL_ROOT_TYPES.includes?(base)
            next if from_secondary && name.starts_with?("Crystal::") && !base.starts_with?("Crystal::")
            list = (index[base] ||= [] of String)
            list << name unless list.includes?(name)
          end
        end

        @overlay.try(&.types.each { |name, type_info| record_type.call(name, type_info, false) })
        @index.types.each { |name, type_info| record_type.call(name, type_info, false) }
        if !compiled_program && (secondary = @secondary)
          secondary.types.each { |name, type_info| record_type.call(name, type_info, true) }
        end

        index
      end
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
        if match = overlay.methods.find { |m| m.name == method_name && (m.class_method == class_method || (class_method && overlay.kind == TypeKind::Module)) && (include_macros || !m.macro) }
          return !match.abstract_def
        end
      end
      {@index.types[owner_name]?, @secondary.try(&.types[owner_name]?)}.each do |layer|
        next unless layer
        return true if layer.methods.any? { |m| m.name == method_name && !m.abstract_def && (m.class_method == class_method || (class_method && layer.kind == TypeKind::Module)) && (include_macros || !m.macro) }
        return true if layer.delegates.has_key?(method_name) || layer.forward_missing_to
      end
      false
    end

    private def concrete_methods_named(type_name : String, method_name : String, *, class_method : Bool, include_macros : Bool, visited : Set(String) = Set(String).new) : Array(MethodInfo)
      visit_key = "#{type_name}:#{class_method}:#{include_macros}"
      return [] of MethodInfo unless visited.add?(visit_key)

      methods = [] of MethodInfo
      owner_name = nil.as(String?)
      mapping = nil.as(Hash(String, String)?)

      if type = @index.types[type_name]?
        methods.concat(select_named_methods(type.methods, type, method_name, class_method, include_macros))
        append_delegated_named_methods(type, methods, method_name, class_method, include_macros, visited, nil, type_name)
      elsif specialization = generic_template_for(type_name)
        owner_name, mapping = specialization
        if generic_type = @index.types[owner_name]?
          methods.concat(specialize_methods(select_named_methods(generic_type.methods, generic_type, method_name, class_method, include_macros), type_name, mapping))
        end
        if delegating_type = @overlay.try(&.types[owner_name]?) || generic_type || @secondary.try(&.types[owner_name]?)
          append_delegated_named_methods(delegating_type, methods, method_name, class_method, include_macros, visited, mapping, type_name)
        end
      elsif type = find_type(type_name)
        methods.concat(select_named_methods(type.methods, type, method_name, class_method, include_macros))
        append_delegated_named_methods(type, methods, method_name, class_method, include_macros, visited, nil, type_name)
      end

      if secondary_type = @secondary.try(&.types[owner_name || type_name]?)
        methods = merge_methods(methods, specialize_methods(select_named_methods(secondary_type.methods, secondary_type, method_name, class_method, include_macros), type_name, mapping))
      end

      methods.reject! { |method| overlaid_block_method?(method) } if @overlay
      if overlay_type = @overlay.try(&.types[owner_name || type_name]?)
        overlay_methods = specialize_methods(select_named_methods(overlay_type.methods, overlay_type, method_name, class_method, include_macros), type_name, mapping)
        overlay_methods.each do |method|
          if existing_index = methods.index { |existing| Index.same_method?(existing, method) }
            existing = methods[existing_index]
            if existing.location != method.location || existing.block_restriction != method.block_restriction ||
               existing.yield_body != method.yield_body || existing.return_type != method.return_type ||
               existing.backing_ivar != method.backing_ivar || existing.abstract_def != method.abstract_def
              methods[existing_index] = method
            end
          else
            methods << method
          end
        end
      end

      methods.reject!(&.abstract_def)

      if class_method
        extensions = type_parents(owner_name || type_name, true)[0]
        specialize_parents(extensions, mapping).each do |extension|
          parent = extension == "self" ? type_name : resolve_parent_name(extension, type_name)
          methods = merge_methods(methods, concrete_methods_named(parent, method_name, class_method: false, include_macros: include_macros, visited: visited))
        end
      end

      specialize_parents(parent_types_for(owner_name || type_name), mapping).each do |parent_type|
        resolved_parent = resolve_parent_name(parent_type, type_name)
        if resolved_parent.includes?(" | ")
          union_parts = TypeUtils.split_top_level(resolved_parent, '|')
          if union_parts.size > 1
            union_parts.each do |part|
              methods = merge_methods(methods, concrete_methods_named(part.strip, method_name, class_method: class_method, include_macros: include_macros, visited: visited))
            end
            next
          end
        end
        methods = merge_methods(methods, concrete_methods_named(resolved_parent, method_name, class_method: class_method, include_macros: include_macros, visited: visited))
      end

      summary_types_for(type_name).each do |summary_type|
        summary_matches = summary_type.methods.select do |method|
          method.name == method_name && method.class_method == class_method && !method.abstract_def && !overlaid_block_method?(method)
        end
        methods = merge_methods(methods, summary_matches)
      end

      if methods.empty?
        if !type_name.includes?('(')
          generic_candidates_by_size(type_name).each do |candidate|
            methods = concrete_methods_named(candidate, method_name, class_method: class_method, include_macros: include_macros, visited: visited)
            break unless methods.empty?
          end
        elsif !(base_name = type_name.partition('(').first).empty?
          methods = concrete_methods_named(base_name, method_name, class_method: class_method, include_macros: include_macros, visited: visited)
        end
      end

      methods = fill_summary_returns(methods, type_name)
      fill_backing_ivar_returns(methods, type_name)
    end

    private def select_named_methods(methods : Array(MethodInfo), type : TypeInfo, method_name : String, class_method : Bool, include_macros : Bool) : Array(MethodInfo)
      methods.select do |method|
        next false unless method.name == method_name
        matches = method.class_method == class_method || (class_method && type.kind == TypeKind::Module)
        matches && (include_macros || !method.macro)
      end
    end

    private def append_delegated_named_methods(type : TypeInfo, methods : Array(MethodInfo), method_name : String, class_method : Bool, include_macros : Bool, visited : Set(String), mapping : Hash(String, String)? = nil, receiver_name : String? = nil)
      return if class_method && type.kind != TypeKind::Module
      target = type.delegates[method_name]? || type.forward_missing_to
      return unless target
      delegate_target_methods(type, target, include_macros, visited, mapping, receiver_name)[0].each do |method|
        next unless method.name == method_name && !method.abstract_def
        methods << method unless methods.any? { |existing| Index.same_method?(existing, method) }
      end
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

    private def overlaid_block_method?(method : MethodInfo)
      method.yields && (overlay = @overlay) && overlay.source_files.includes?(method.location.try(&.original_filename))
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
      applicable_methods(methods, receiver, call, require_signature: true, &infer)
    end

    # A reverse-parent map built once: parent name (as recorded, plus its
    # bare last segment) -> direct subtype names. Bare keys let
    # `Crystal::ASTNode` find subtypes that record their parent as
    # `ASTNode`.
    private def subtypes_index : Hash(String, Array(String))
      @subtypes_index ||= begin
        index = {} of String => Array(String)
        all_type_names.each do |name|
          parent_types_for(name).each do |parent|
            bare = parent.split("::").last?
            (index[parent] ||= [] of String) << name
            if bare && bare != parent
              (index[bare] ||= [] of String) << name
            end
          end
        end
        index
      end
    end

    # The methods of a type's indexed subtypes (see methods_named). Exposed
    # for completion, which lists the full surface of hierarchy roots.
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
          collected.concat(select_methods(subtype.methods, subtype, class_method, include_macros))
        end
        collect_subtype_methods(subtype_name, class_method: class_method, include_macros: include_macros, visited: visited, collected: collected)
      end
    end

    private def overlay_type(name : String) : TypeInfo?
      @overlay.try(&.types[name]?)
    end

    # A module's instance methods are callable on the module itself
    # (`extend self`): offer them in the class-method view too, so
    # `Resolver.` and `TypeUtils.` completions work.
    private def select_methods(methods : Array(MethodInfo), type : TypeInfo, class_method : Bool, include_macros : Bool) : Array(MethodInfo)
      methods.select do |method|
        matches = method.class_method == class_method || (class_method && type.kind == TypeKind::Module)
        matches && (include_macros || !method.macro)
      end
    end

    private def generic_template_for(type_name : String) : {String, Hash(String, String)}?
      generic_specialization(type_name) do |candidate_name|
        candidate_name if @overlay.try(&.types.has_key?(candidate_name)) || @index.types.has_key?(candidate_name) || @secondary.try(&.types.has_key?(candidate_name))
      end
    end

    private def specialize_methods(methods : Array(MethodInfo), type_name : String, mapping : Hash(String, String)?) : Array(MethodInfo)
      return methods unless mapping
      methods.map { |method| specialize_method(method, owner_name: type_name, mapping: mapping) }
    end

    private def specialize_parents(parents : Array(String), mapping : Hash(String, String)?) : Array(String)
      return parents unless mapping
      parents.map { |parent| substitute_type_vars(parent, mapping).not_nil! }
    end

    private def generic_specialization_for(type_name : String) : {TypeInfo, Hash(String, String)}?
      generic_specialization(type_name) do |candidate_name|
        @overlay.try(&.types[candidate_name]?) || @index.types[candidate_name]? || @secondary.try(&.types[candidate_name]?)
      end
    end

    private def generic_summary_specialization_for(type_name : String) : {SummaryType, Hash(String, String)}?
      generic_specialization(type_name) do |candidate_name|
        @summary.try(&.type(candidate_name))
      end
    end

    private def generic_specialization(type_name : String, &resolver : String -> T?) forall T
      normalized = type_name.strip
      return unless open_index = normalized.index('(')
      return unless normalized.ends_with?(')')

      # The args between the first `(` and the last `)` must be balanced:
      # a nested-path name (`Priority::Queue(::Tuple(...))::Item(...)`)
      # has an extra `)` that would otherwise build a garbage 1:1 mapping
      # against the `Priority::Queue(V)` template.
      depth = 0
      normalized[open_index + 1...-1].each_char do |char|
        depth += 1 if char == '('
        depth -= 1 if char == ')'
        return if depth < 0
      end
      return unless depth == 0

      base_name = normalized[0, open_index]
      actual_args = TypeUtils.split_top_level(normalized[open_index + 1...-1], ',')

      generic_candidate_names(base_name).each do |candidate_name|
        candidate_params = TypeUtils.split_top_level(candidate_name[base_name.size + 1...-1], ',')
        mapping = build_generic_mapping(candidate_params, actual_args)
        next unless mapping

        if candidate = yield candidate_name
          return {candidate, mapping}
        end
      end

      nil
    end

    private def build_generic_mapping(candidate_params : Array(String), actual_args : Array(String)) : Hash(String, String)?
      if candidate_params.size == actual_args.size
        mapping = {} of String => String
        candidate_params.each_with_index do |param, index|
          mapping[param] = actual_args[index]
        end
        return mapping
      end

      # A leading splat with trailing params (`Proc(*T, R)`): the splat
      # takes the leading args, the trailing params the last ones.
      if (splat_param = candidate_params.first?) && splat_param.starts_with?('*')
        trailing = candidate_params.size - 1
        return unless actual_args.size >= trailing

        mapping = {} of String => String
        mapping[splat_param] = actual_args[0, actual_args.size - trailing].join(" | ")
        candidate_params[1..].each_with_index do |param, index|
          mapping[param] = actual_args[actual_args.size - trailing + index]
        end
        return mapping
      end

      nil
    end

    private def generic_candidate_names(base_name : String) : Array(String)
      cache = (@generic_candidates_cache ||= {} of String => Array(String))
      if cached = cache[base_name]?
        return cached
      end

      candidates = [] of String
      each_type_layer do |layer|
        if matches = layer.generic_candidates_for(base_name)
          candidates.concat(matches)
        end
      end
      cache[base_name] = candidates.uniq!
    end

    private def generic_candidates_by_size(base_name : String) : Array(String)
      candidates = generic_candidate_names(base_name)
      return candidates if candidates.size <= 1

      cache = (@generic_candidates_by_size_cache ||= {} of String => Array(String))
      cache[base_name] ||= candidates.sort_by(&.size)
    end

    private def each_type_layer(&)
      yield @index
      if overlay = @overlay
        yield overlay
      end
      if secondary = @secondary
        yield secondary
      end
      if summary = @summary
        yield summary
      end
    end

    private def each_type_source(&)
      each_type_layer { |layer| yield layer.types }
    end

    private def specialize_method(method : MethodInfo, owner_name : String, mapping : Hash(String, String)) : MethodInfo
      method.copy_with(
        owner: owner_name,
        args: method.args.map { |arg| arg.copy_with(restriction: substitute_type_vars(arg.restriction, mapping)) },
        return_type: substitute_type_vars(method.return_type, mapping),
        block_restriction: substitute_type_vars(method.block_restriction, mapping),
      )
    end

    private def substitute_type_vars(type_name : String?, mapping : Hash(String, String)) : String?
      return unless type_name

      TypeUtils.substitute_generic_params(type_name, mapping)
    end

    # The prelude records parent types by their bare name (`ASTNode`),
    # while types are keyed fully qualified (`Crystal::ASTNode`): resolve
    # the parent against the enclosing type's namespace so the hierarchy
    # walk reaches the indexed entry instead of silently returning empty.
    private def resolve_parent_name(parent_type : String, type_name : String) : String
      namespace = type_name.partition('(').first.rpartition("::").first
      resolve_type_name(parent_type, namespace: namespace) || parent_type
    end

    private def merge_methods(base_methods : Array(MethodInfo), summary_methods : Array(MethodInfo)) : Array(MethodInfo)
      merged = base_methods.dup
      return merged if summary_methods.empty?

      # Index the base by identity so the merge is O(n + m) instead of a
      # linear scan per method (the subtype fallback merges thousands).
      existing_index = {} of MethodInfo::Signature => Int32
      merged.each_with_index do |method, index|
        existing_index[method.signature_key] = index
      end

      summary_methods.each do |summary_method|
        key = summary_method.signature_key
        if index = existing_index[key]?
          existing = merged[index]
          next if existing.owner != summary_method.owner
          merged[index] = existing.copy_with(
            return_type: existing.return_type || summary_method.return_type,
            doc: existing.doc || summary_method.doc,
            location: existing.location || summary_method.location,
            name_location: existing.name_location || summary_method.name_location,
            name_size: existing.name_size.zero? ? summary_method.name_size : existing.name_size,
            free_vars: existing.free_vars.empty? ? summary_method.free_vars : existing.free_vars,
            block_restriction: existing.block_restriction || summary_method.block_restriction,
            double_splat: existing.double_splat || summary_method.double_splat,
            block_arg: existing.block_arg || summary_method.block_arg,
            returns_block: existing.returns_block || summary_method.returns_block,
            yield_body: existing.yield_body || summary_method.yield_body,
          )
        else
          existing_index[key] = merged.size
          merged << summary_method
        end
      end

      merged
    end
  end
end

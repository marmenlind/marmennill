module Marmennill::Lightweight
  class Query
    def subtypes_for(type_name : String) : Array(String)
      type_name = TypeUtils.index_name(type_name)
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

    def type_hierarchy_depths(from : String) : Hash(String, Int32)
      from = TypeUtils.index_name(from)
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

    def subtype_of?(candidate : String, ancestor : String) : Bool
      candidate = TypeUtils.index_name(candidate)
      ancestor = TypeUtils.index_name(ancestor)
      return false if candidate == ancestor
      return false if NON_VIRTUAL_ROOT_TYPES.includes?(ancestor.partition('(').first)
      type_hierarchy_depths(candidate).has_key?(ancestor)
    end

    def virtual_type_name(type_name : String, *, abstract_only : Bool = false, require_subclass : Bool = false) : String
      instance = type_name.rchop(".class")
      return type_name if instance.ends_with?('+')
      name = instance.lchop("::")
      info = find_type_info(name)
      return type_name unless info && (!abstract_only || info.abstract_type)
      return type_name unless info.kind.class? || (info.kind.struct? && info.abstract_type)

      if require_subclass || !info.abstract_type || info.kind.struct?
        return type_name unless direct_subtypes_for(name).try(&.any? { |subclass| !@overlay || reference_type_name(subclass) })
      end
      instance == type_name ? "#{instance}+" : "#{instance}+.class"
    end

    def rescue_binding_types(types : Array(String)) : Array(String)
      merged = [] of String
      types.each do |type|
        if target = resolve_alias_target(type)
          type = resolve_type_name_deep(target[0], target[1])
        end
        type = TypeUtils.lookup_name(type)
        next if merged.includes?(type)
        if find_type_info(type).try(&.kind.class?) && !merged.empty?
          ancestors = type_hierarchy_depths(type)
          index = merged.index do |other|
            next false unless find_type_info(other).try(&.kind.class?)
            common = type_hierarchy_depths(other).each_key.find do |candidate|
              ancestors.has_key?(candidate) && !NON_VIRTUAL_ROOT_TYPES.includes?(candidate) && find_type_info(candidate).try(&.kind.class?)
            end
            type = common if common
            !common.nil?
          end
          merged.delete_at(index) if index
        end
        merged << type
      end
      merged.map { |type| virtual_type_name(type) }
    end

    private def direct_subtypes_for(type_name : String) : Array(String)?
      base = type_name.partition('(').first
      candidates = hierarchy.subtypes[base]?
      return candidates unless candidates && type_name.includes?('(')

      candidates.select { |sub| compatible_generic_subtype?(sub, type_name, base) }
    end

    private def compatible_generic_subtype?(sub_name : String, target_type : String, base : String) : Bool
      sub_params = enclosing_generic_params(sub_name)
      parents, explicit_count = parent_types_with_explicit_count(sub_name)
      known_bases = hierarchy.bases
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

    def type_family(owners : Array(String), *, include_aliases : Bool = false, follow_ancestor : Proc(TypeInfo, Bool)? = nil) : Set(String)
      family = Set(String).new
      queue = owners.compact_map do |owner|
        bare = owner.partition('(').first
        bare if !bare.empty? && family.add?(bare)
      end
      return family if queue.empty?

      if follow_ancestor
        queue.dup.each do |owner|
          add_family_ancestors(owner, family, queue, follow_ancestor)
        end
      end

      parents = hierarchy
      while current = queue.shift?
        alias_children = include_aliases ? parents.aliases[current]? : nil
        {parents.subtypes[current]?, alias_children}.each do |children|
          next unless children
          children.each do |child|
            bare = child.partition('(').first
            next if bare.empty? || !family.add?(bare)
            queue << bare
            add_family_ancestors(bare, family, queue, follow_ancestor) if follow_ancestor
          end
        end
      end
      family
    end

    private def add_family_ancestors(type_name : String, family : Set(String), queue : Array(String), follow_ancestor : Proc(TypeInfo, Bool)) : Nil
      type_hierarchy_depths(type_name).each_key do |ancestor|
        bare = ancestor.partition('(').first
        next if bare.empty? || family.includes?(bare) || NON_VIRTUAL_ROOT_TYPES.includes?(bare) || bare == "Class"
        next unless info = find_type(bare)
        declares = follow_ancestor.call(info)
        next unless info.kind.module? || declares
        queue << bare if declares
        family << bare
      end
    end

    def var_owner_family(owner : String, var_name : String, *, class_var : Bool) : Set(String)
      type_family([owner], follow_ancestor: ->(info : TypeInfo) {
        # The semantic index keeps fields in the detached summary, while
        # source overlays record them on TypeInfo.
        info.defines_var?(var_name, class_var: class_var) || summary_types_for(info.name).any? do |type|
          (class_var ? type.class_vars : type.instance_vars).has_key?(var_name)
        end
      })
    end

    def class_method_receiver_short_names(owners : Array(String)) : Set(String)
      type_family(owners, include_aliases: true).to_set { |name| name.rpartition("::").last }
    end
  end
end

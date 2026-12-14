module Marmennill::Lightweight
  class Query
    private record Hierarchy,
      bases : Set(String),
      subtypes : Hash(String, Array(String)),
      aliases : Hash(String, Array(String))

    class BaseHierarchyCache
      private record Entry, index : Index, secondary : Index?, hierarchy : Hierarchy

      @lock = Mutex.new
      @entry : Entry?

      def fetch(index : Index, secondary : Index?, & : -> Hierarchy) : Hierarchy
        entry = @lock.synchronize { @entry }
        if entry && entry.index.same?(index) && entry.secondary.same?(secondary)
          return entry.hierarchy
        end

        hierarchy = yield
        @lock.synchronize { @entry = Entry.new(index, secondary, hierarchy) }
        hierarchy
      end
    end

    private getter hierarchy : Hierarchy { load_hierarchy }

    private def load_hierarchy : Hierarchy
      cache = @base_hierarchy || return build_hierarchy
      cached = cache.fetch(@index, @secondary) do
        query = @overlay ? Query.new(@index, @summary, secondary: @secondary) : self
        query.build_hierarchy
      end
      overlay = @overlay || return cached
      return cached if overlay_preserves_hierarchy?(overlay, cached)

      if overlay.types.each_key.all? { |name| cached.bases.includes?(name.partition('(').first) }
        build_hierarchy(cached.bases)
      else
        build_hierarchy
      end
    end

    private def secondary_for_inheritance : Index?
      @secondary unless @index.types.has_key?("Object")
    end

    private def hierarchy_bases : Set(String)
      bases = Set(String).new
      {@overlay, @index, secondary_for_inheritance}.each do |layer|
        layer.try(&.types.each_key { |name| bases << name.partition('(').first })
      end
      bases
    end

    private def base_hierarchy_type(name : String) : TypeInfo?
      @index.types[name]? || secondary_for_inheritance.try(&.types[name]?)
    end

    private def hierarchy_parent_base(parent : String, name : String, bases : Set(String), *, alias_overlay : Index? = nil) : String
      resolved = resolve_indexed_parent_name(parent, name, bases)
      base = resolved.partition('(').first
      info = alias_overlay.try(&.types[base]?) || base_hierarchy_type(base)
      if info.try(&.kind.alias?) && (target = resolve_alias_target(resolved))
        base = resolve_indexed_parent_name(target[0], target[1] || "", bases).partition('(').first
      end
      base
    end

    private def overlay_preserves_hierarchy?(overlay : Index, cached : Hierarchy) : Bool
      overlay.types.each do |name, info|
        original = base_hierarchy_type(name)
        return false unless original && info.kind == original.kind
        case info.kind
        when .alias?
          return false unless info.parent_types == original.parent_types
        when .class?, .struct?, .module?, .enum?
          if superclass = info.superclass
            parent = hierarchy_parent_base(superclass, name, cached.bases)
            if previous = original.superclass || @secondary.try(&.types[name]?.try(&.superclass))
              return false unless parent == hierarchy_parent_base(previous, name, cached.bases)
            elsif !NON_VIRTUAL_ROOT_TYPES.includes?(parent)
              return false unless cached.subtypes[parent]?.try(&.includes?(name))
            end
          end
          info.parent_types.each do |parent|
            resolved = hierarchy_parent_base(parent, name, cached.bases)
            next if NON_VIRTUAL_ROOT_TYPES.includes?(resolved)
            return false unless cached.subtypes[resolved]?.try(&.includes?(name))
          end
        end
      end
      true
    end

    private def resolve_indexed_parent_name(parent : String, name : String, bases : Set(String)) : String
      normalized = parent.strip
      return normalized.lchop("::") if normalized.starts_with?("::")

      namespace = name.partition('(').first.rpartition("::").first
      return normalized if namespace.empty?
      base = normalized.partition('(').first
      namespace_candidates(namespace).each do |prefix|
        return "#{prefix}::#{normalized}" if bases.includes?("#{prefix}::#{base}")
      end
      normalized
    end

    protected def build_hierarchy(bases : Set(String) = hierarchy_bases) : Hierarchy
      subtypes = {} of String => Array(String)
      aliases = {} of String => Array(String)
      secondary = secondary_for_inheritance
      seen = Set(String).new

      { {@overlay, false}, {@index, false}, {@secondary, true} }.each do |layer, from_secondary|
        next unless layer
        layer.types.each do |name, info|
          next unless seen.add?(name)
          case info.kind
          when .alias?
            parent_types_for(name).each do |target|
              TypeUtils.expand_type_names(target).each do |part|
                base = resolve_indexed_parent_name(part, name, bases).partition('(').first
                next if base.empty?
                list = (aliases[base] ||= [] of String)
                list << name unless list.includes?(name)
              end
            end
          when .class?, .struct?, .module?, .enum?
            next if from_secondary && !secondary
            parents, explicit_count = parent_types_with_explicit_count(name)
            explicit_count.times do |i|
              base = hierarchy_parent_base(parents[i], name, bases, alias_overlay: @overlay)
              next if NON_VIRTUAL_ROOT_TYPES.includes?(base)
              next if from_secondary && name.starts_with?("Crystal::") && !base.starts_with?("Crystal::")
              list = (subtypes[base] ||= [] of String)
              list << name unless list.includes?(name)
            end
          end
        end
      end

      Hierarchy.new(bases, subtypes, aliases)
    end
  end
end

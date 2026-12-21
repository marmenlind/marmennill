require "./macro_source"
require "./type_utils"

module Marmennill::Lightweight
  # Scratch for one immutable compiler result. Only the strings and projected
  # locations escape into snapshot tables. Never store this on an Index or
  # Summary, which would retain the entire compiler through the identity keys.
  class SnapshotExtraction
    @display = Hash(Crystal::Type, String).new.compare_by_identity
    @semantic = Hash(Crystal::Type, String).new.compare_by_identity
    @fields = Hash(Crystal::Type, String).new.compare_by_identity
    @loops = Hash(Crystal::MacroFor, Hash(String, Crystal::Location?)).new.compare_by_identity
    @property_macros = {} of String => Bool

    def display(type : Crystal::Type) : String
      @display[type] ||= type.to_s
    end

    # A virtual generic leaf can lose its + in field position only.
    def semantic(type : Crystal::Type, *, field : Bool = false) : String
      names = field ? @fields : @semantic
      names[type] ||= TypeUtils.semantic_type_name(type, field: field)
    end

    def property_macro?(filename : String?) : Bool
      return false unless filename
      @property_macros.put_if_absent(filename) { Lightweight.stdlib_source?(filename, "object/properties.cr") }
    end

    # All generated methods in a literal loop share the projection pass.
    # Preserve the first match, even when it has no usable name location.
    def macro_origin(loop : Crystal::MacroFor, name : String) : Crystal::Location?
      origins = @loops[loop] ||= begin
        locations = {} of String => Crystal::Location?
        MacroSource.each_method_origin(loop) do |definition|
          locations.put_if_absent(definition.name, definition.name_location)
        end
        locations
      end
      origins[name]?
    end
  end

  class Index
    protected def index_macro_sources(type : Crystal::Type, extraction : SnapshotExtraction, *, top_level = false)
      type.macros.try &.each_value do |definitions|
        definitions.each do |definition|
          add_macro_source(definition.name, definition.location.try(&.original_filename))
          if top_level && definition.visibility.public?
            @top_level_methods << method_info_for(definition, extraction: extraction, owner: "::", is_macro: true)
          end
        end
      end
    end

    def self.from_program(program : Crystal::Program, *, prepare_lookups : Bool = true, extraction : SnapshotExtraction = SnapshotExtraction.new) : self
      new.tap do |index|
        index.compiled_files = program.requires.dup
        program.file_overrides.try &.each { |file, source| index.declaration_lines(file, source) }
        index.index_macro_sources(program.metaclass, extraction, top_level: true)
        program.file_modules.each_value { |file| index.index_macro_sources(file.metaclass, extraction) }
        program.types.each_value do |type|
          index.index_type(type, extraction)
        end

        if defs = program.defs
          defs.each_value do |items|
            items.each do |item|
              index.top_level_methods << index.method_info_for(item.def, extraction: extraction, owner: "::")
            end
          end
        end
        # These lines are extraction scratch space, never published source scopes.
        index.clear_declaration_lines
        if prepare_lookups
          index.prepare_lookup_tables
          index.prepare_method_lookup
        end
      end
    end

    protected def index_type(type : Crystal::NamedType, extraction : SnapshotExtraction)
      type_name = extraction.display(type)
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, kind_for(type), type.doc))
      type_info.private_type ||= type.private?
      type.locations.try &.each do |location|
        source = Lightweight.source_location(location)
        type_info.add_declaration(source, declared_name_location(source, type_name))
      end

      if defs = type.defs
        defs.each_value do |items|
          items.each do |item|
            info = method_info_for(item.def, extraction: extraction, owner: type_name)
            if type.is_a?(Crystal::EnumType) && info.return_type.nil? && info.args.empty? &&
               (predicate = item.def.body.as?(Crystal::Call)) && predicate.name.in?("==", "includes?") &&
               predicate.obj.as?(Crystal::Var).try(&.name) == "self" &&
               (member = predicate.args.first?.as?(Crystal::Path)) && member.location == item.def.location &&
               info.name == "#{member.to_s.underscore}?"
              info = info.copy_with(return_type: "Bool")
            end
            type_info.methods << info
            # `delegate` macro-expanded defs are passthroughs
            # (`def shift(*args, **kwargs); @array.shift(*args, **kwargs); end`)
            # carrying no return type: record them as delegates so the
            # query resolves the target's typed methods instead.
            if type_info.delegates[item.def.name.to_s]?.nil?
              if target = delegate_passthrough_target(item.def)
                type_info.delegates[item.def.name.to_s] = target
              end
            end
          end
        end
      end

      if type.is_a?(Crystal::ModuleType)
        if macros = type.macros
          macros.each_value do |items|
            items.each do |macro_def|
              type_info.methods << method_info_for(macro_def, extraction: extraction, owner: type_name, is_macro: true)
            end
          end
        end
      end

      if metaclass = type.metaclass
        index_macro_sources(metaclass, extraction)
        metaclass.macros.try &.each_value do |definitions|
          definitions.each do |definition|
            type_info.methods << method_info_for(definition, extraction: extraction, owner: type_name, class_method: true, is_macro: true)
          end
        end
        metaclass.parents.try &.each do |parent|
          type_info.extended_modules << extraction.display(parent) if parent.module?
        end
        if defs = metaclass.defs
          defs.each_value do |items|
            items.each do |item|
              type_info.methods << method_info_for(item.def, extraction: extraction, owner: type_name, class_method: true)
            end
          end
        end
      end

      type_info.superclass = type.superclass.try { |parent| extraction.display(parent) }
      type_info.abstract_type = true if type.is_a?(Crystal::ClassType) && type.abstract?
      type.parents.try &.each do |parent_type|
        parent_name = extraction.display(parent_type)
        # Crystal prints the tuple's Indexable(Union(*T)) as Indexable(*T).
        # Preserve its single element type when specializing a mixed tuple.
        if type.is_a?(Crystal::TupleType) && parent_name == "Indexable(*T)"
          parent_name = "Indexable(Union(*T))"
        end
        next if parent_name == type_info.superclass
        type_info.parent_types << parent_name unless type_info.parent_types.includes?(parent_name)
      end
      if (parent = type_info.superclass) && !parent.includes?('(')
        type.each_namespace do |scope|
          if scope.types?.try(&.has_key?(parent.partition("::").first))
            type_info.superclass = "::#{parent}"
            break
          end
        end
      end

      # An alias (`alias Mutex = Sync::Mutex`) carries no defs of its own:
      # method lookups resolve through the aliased type, so record it as the
      # single parent for the hierarchy walk.
      if type.is_a?(Crystal::AliasType)
        if aliased = type.remove_alias
          aliased_name = extraction.semantic(aliased)
          type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
        end
      end

      if nested_types = type.types?
        nested_types.each_value do |nested_type|
          nested_name = extraction.display(nested_type)
          type_info.subtypes << nested_name unless type_info.subtypes.includes?(nested_name)
          index_type(nested_type, extraction)
        end
      end

      # A constant (`LSP::Log = ::Log.for(self)`) holds an instance of its
      # value's type: record that type as the single parent so the resolver
      # resolves `LSP::Log.info` through the value type's instance methods
      # instead of the class-method view on the empty shell.
      if type.is_a?(Crystal::Const)
        index_constant_factory(type_info, type.value)
        if value_type_name = type.value.try(&.type?).try { |value| extraction.display(value) } ||
                             type.value.try { |value| compiled_constant_value_type_name(type.namespace, value, extraction) }
          type_info.parent_types << value_type_name unless type_info.parent_types.includes?(value_type_name)
        end
      end
    end

    private def compiled_constant_value_type_name(scope : Crystal::Type, node : Crystal::ASTNode, extraction : SnapshotExtraction) : String?
      if node.is_a?(Crystal::Call) && node.name == "new" && (obj = node.obj)
        return resolve_compiled_type_node(scope, obj, extraction) if obj.is_a?(Crystal::Path) || obj.is_a?(Crystal::Generic)
        return nil
      end
      constant_value_type_name(node)
    end

    private def resolve_compiled_type_node(scope : Crystal::Type, node : Crystal::ASTNode, extraction : SnapshotExtraction) : String
      case node
      when Crystal::Path
        resolved = scope.lookup_path(node)
        if resolved.is_a?(Crystal::Type) && !resolved.is_a?(Crystal::Const)
          extraction.display(resolved)
        else
          node.to_s
        end
      when Crystal::Generic
        base_node = node.name
        base_resolved = base_node.is_a?(Crystal::Path) ? scope.lookup_path(base_node) : nil
        base = if base_resolved.is_a?(Crystal::Type) && !base_resolved.is_a?(Crystal::Const)
                 extraction.display(base_resolved).partition('(').first
               else
                 base_node.to_s
               end
        parts = node.type_vars.map { |arg| resolve_compiled_type_node(scope, arg, extraction) }
        if named = node.named_args
          named.each { |arg| parts << "#{arg.name}: #{resolve_compiled_type_node(scope, arg.value, extraction)}" }
        end
        "#{base}(#{parts.join(", ")})"
      when Crystal::Union
        node.types.map { |part| resolve_compiled_type_node(scope, part, extraction) }.join(" | ")
      when Crystal::Metaclass
        "#{resolve_compiled_type_node(scope, node.name, extraction)}.class"
      else
        node.to_s
      end
    end
  end
end

require "./contracts"
require "./index"
require "./type_utils"

module Marmennill::Lightweight
  # Typed instances are inference evidence. Present the authored overload
  # when available, or just one representative per declaration otherwise.
  def self.declarations(methods : Array(MethodInfo)) : Array(MethodInfo)
    return methods unless methods.any?(&.instantiated)
    declarations, instances = methods.partition { |method| !method.instantiated }
    sites = declarations.compact_map { |method| MethodSite.for(method) }.to_set
    instances.each do |method|
      site = MethodSite.for(method)
      declarations << method if !site || sites.add?(site)
    end
    declarations
  end

  record MethodSite, filename : String, line : Int32, column : Int32, name : String do
    def self.for(method : Crystal::Def | MethodInfo, filename : String? = nil) : self?
      if (loc = method.name_location) && (file = filename || loc.filename.as?(String))
        new(file, loc.line_number, loc.column_number, method.name)
      end
    end

    def definition_in(ast : Crystal::ASTNode) : Crystal::Def?
      finder = FindDef.new(self)
      ast.accept(finder)
      finder.definition
    end

    private class FindDef < Crystal::Visitor
      getter definition : Crystal::Def?

      def initialize(@site : MethodSite)
      end

      def visit_any(node)
        !@definition && (node.location.try(&.line_number) || 0) <= @site.line &&
          (node.end_location.try(&.line_number) || Int32::MAX) >= @site.line
      end

      def visit(node : Crystal::Def)
        @definition = node if MethodSite.for(node, @site.filename) == @site
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end
  end

  class SummaryType
    include NamedMethods

    getter name : String
    getter method_contracts = {} of String => Array(MethodContract)
    getter instance_vars = {} of String => Array(String)
    getter class_vars = {} of String => Array(String)

    def initialize(@name : String)
    end
  end

  class Summary
    include TypeLookup
    alias FieldTypes = Hash(String, Array(String))
    alias CachedTypes = Hash(String, SnapshotCodec::Deferred(SummaryType))
    alias CachedBodies = Hash(MethodSite, SnapshotCodec::Deferred(MethodBody))

    # Disk snapshots index the keys eagerly. Individual queries use type and
    # method_body, while full enumeration and serialization still see all rows.
    @cached_types : CachedTypes?
    @cached_bodies : CachedBodies?
    @types = {} of String => SummaryType

    def type_count
      lookup_types.size
    end

    def types
      @cached_types.try(&.transform_values(&.get)) || @types
    end

    private def lookup_types
      @cached_types || @types
    end

    class MethodBody
      getter arguments = FieldTypes.new
      getter virtual_arguments = {} of String => Set(String)
      getter fields = [] of FieldTypes
      getter bindings = [] of Hash(String, String)

      def add_argument(name : String, type : Crystal::Type, extraction : SnapshotExtraction = SnapshotExtraction.new)
        types = arguments[name] ||= [] of String
        TypeUtils.expand_type_names(extraction.semantic(type)).each do |raw|
          value = raw.lchop("::")
          types << value unless types.includes?(value)
        end
        if type.is_a?(Crystal::UnionType)
          type.union_types.each { |member| record_virtual_argument(name, member, extraction) }
        else
          record_virtual_argument(name, type, extraction)
        end
      end

      private def record_virtual_argument(name, type, extraction)
        if type.virtual? || type.virtual_metaclass? || type.module?
          (virtual_arguments[name] ||= Set(String).new) << extraction.display(type.devirtualize).lchop("::")
        end
      end

      def instance_vars
        fields.reduce? { |left, right| left.merge(right) { |_, previous, added| previous | added } }
      end
    end

    @method_bodies = {} of MethodSite => MethodBody

    def method_bodies
      @cached_bodies.try(&.transform_values(&.get)) || @method_bodies
    end

    def method_body(site)
      @cached_bodies.try(&.[site]?).try(&.get) || @method_bodies[site]?
    end

    def self.from_result(result : Crystal::Compiler::Result, *, prepare_lookups : Bool = true, extraction : SnapshotExtraction = SnapshotExtraction.new) : self
      new.tap do |summary|
        visited = Set(Crystal::Type).new.compare_by_identity
        method_index = {} of {String, String} => Array(Int32)
        summary.process_type(result.program, visited, method_index, extraction)
        summary.read_method_bodies(result.program, extraction)
        if prepare_lookups
          summary.prepare_lookup_tables
          summary.types.each_value(&.prepare_method_lookup)
        end
      end
    end

    def type(name : String) : SummaryType?
      @cached_types.try(&.[name]?).try(&.get) || @types[name]?
    end

    protected def process_type(type : Crystal::Type, visited, method_index, extraction)
      # The type graph can contain cycles (metaclasses, generic
      # instantiations): never process the same type twice.
      return unless visited.add?(type)
      if type.is_a?(Crystal::NamedType) || type.is_a?(Crystal::Program) || type.is_a?(Crystal::FileModule)
        type.types?.try &.each_value do |inner_type|
          process_type(inner_type, visited, method_index, extraction)
        end
      end

      if type.is_a?(Crystal::GenericType)
        type.each_instantiated_type do |instance|
          process_type(instance, visited, method_index, extraction)
        end
      end

      summarize_type(type, extraction)
      process_type(type.metaclass, visited, method_index, extraction) if type.metaclass != type

      if type.is_a?(Crystal::DefInstanceContainer)
        type.def_instances.each_value { |typed_def| summarize_typed_def(type, typed_def, method_index, extraction) }
      end
    end

    protected def read_method_bodies(program : Crystal::Program, extraction)
      fields_by_type = {} of Crystal::Type => FieldTypes
      budget = CompilerBodySeed::MAX_BYTES
      budget = 0 if ENV["MARMENNILL_BODY_SEED_WRITER"]? == "off"
      program.method_body_instances.each do |definition, instances|
        next unless site = MethodSite.for(definition)
        # Preserve the aggregate argument table for clean and library
        # consumers. Pure zero-argument instances only need a seed row.
        if !definition.args.empty? || !instances.bindings.empty?
          body = @method_bodies[site] ||= MethodBody.new
          aggregate_body(body, instances, definition, fields_by_type, extraction)
        end
        if budget > 0 && (variants = instances.variants)
          budget -= capture_family(site, definition, variants, extraction, fields_by_type, budget)
        end
      end
    end

    private def aggregate_body(body, instances, definition, fields_by_type, extraction)
      instances.arguments.each do |name, types|
        next if types.includes?(nil)
        types.each { |type| body.add_argument(name, type.not_nil!, extraction) }
      end
      instances.receivers.each do |receiver|
        fields = fields_by_type[receiver] ||= concrete_fields(receiver, extraction)
        body.fields << fields unless fields.empty? || body.fields.any?(&.same?(fields))
      end
      instances.bindings.each do |scope, free_vars|
        mapping = specialization_bindings(definition, scope, free_vars, extraction)
        body.bindings << mapping unless body.bindings.includes?(mapping)
      end
    end

    private def specialization_bindings(definition, scope, free_vars, extraction)
      mapping = {} of String => String
      if scope && !scope.unbound?
        scope.type_vars.each do |name, value|
          mapping[name] = extraction.semantic(value.type) if value.is_a?(Crystal::Var) && value.type?
        end
      end
      definition.free_vars.try &.each { |name| mapping.delete(name) }
      free_vars.try &.each do |name, value|
        mapping[name] = extraction.semantic(value) if value.is_a?(Crystal::Type) && !value.unbound?
      end
      mapping
    end

    private def concrete_fields(type : Crystal::Type, extraction) : FieldTypes
      if type.is_a?(Crystal::GenericClassInstanceType) && !type.unbound?
        FieldTypes.new.tap { |fields| read_instance_vars(type, fields, extraction) }
      elsif type.is_a?(Crystal::NonGenericClassType) && (summary = @types[extraction.display(type)]?)
        summary.instance_vars
      else
        FieldTypes.new
      end
    end

    private def read_instance_vars(type : Crystal::Type, fields : FieldTypes, extraction)
      # Non-containers (notably constants) inherit Type#instance_vars,
      # which raises even when allows_instance_vars? returns true.
      return unless type.is_a?(Crystal::InstanceVarContainer) && type.allows_instance_vars?
      type.all_instance_vars.each do |name, ivar|
        if ivar_type = ivar.type?
          key = name.starts_with?('@') ? name : "@#{name}"
          fields[key] = TypeUtils.expand_type_names(extraction.semantic(ivar_type, field: true))
        end
      end
    rescue
    end

    private def summarize_type(type : Crystal::Type, extraction)
      return unless type.is_a?(Crystal::NamedType)

      summary_type = ensure_type(extraction.display(type))

      read_instance_vars(type, summary_type.instance_vars, extraction)

      if type.is_a?(Crystal::ClassVarContainer) && type.class_var_owner.same?(type)
        begin
          type.all_class_vars.each do |name, cvar|
            if cvar_type = cvar.type?
              summary_type.class_vars[name] = TypeUtils.expand_type_names(extraction.semantic(cvar_type, field: true))
            end
          end
        rescue
        end
      end
    end

    private def summarize_typed_def(type : Crystal::Type, typed_def : Crystal::Def, method_index, extraction)
      owner_name, class_method = owner_info(type, extraction)
      return unless return_type = typed_def.type? || typed_def.body.type?

      summary_type = ensure_type(owner_name)
      name_location, name_size, origin = Lightweight.method_name_origin(typed_def, extraction)
      original = Lightweight.authored_def(typed_def) unless typed_def.name_location
      declaration = DetachedSymbolId.for_def(original, owner_name, class_method, extraction) if original
      method = MethodInfo.new(
        name: original.try(&.name) || typed_def.name.to_s,
        declaration_id: declaration,
        instantiated: true,
        visibility: (original || typed_def).visibility,
        macro_origin: DetachedSymbolId.macro_span(typed_def),
        owner: owner_name,
        original_owner: typed_def.original_owner?.try { |original| owner_info(original, extraction)[0] },
        args: typed_def.args.map { |arg|
          restriction = arg.type?.try { |arg_type| extraction.display(arg_type) } || arg.restriction.try(&.to_s)
          ArgInfo.new(name: arg.name.to_s, restriction: restriction)
        },
        return_type: extraction.semantic(return_type),
        class_method: class_method,
        doc: typed_def.doc,
        location: Lightweight.source_location(typed_def.location),
        name_location: name_location,
        name_size: name_size,
        origin: origin,
        yields: !!typed_def.block_arity,
      )

      indices = (method_index[{owner_name, method.name}] ||= [] of Int32)
      existing_index = indices.find { |idx| Index.same_method?(summary_type.methods[idx], method) }

      if existing_index
        summary_type.methods[existing_index] = method
      else
        indices << summary_type.methods.size
        summary_type.methods << method
      end

      contracts = summary_type.method_contracts[method.name] ||= [] of MethodContract
      Contracts.derive(owner_name, method).each do |contract|
        contracts << contract unless contracts.includes?(contract)
      end
    end

    private def owner_info(type : Crystal::Type, extraction) : {String, Bool}
      if type.is_a?(Crystal::MetaclassType)
        {extraction.display(type.instance_type), true}
      else
        {extraction.display(type), false}
      end
    end

    private def ensure_type(name : String) : SummaryType
      @types[name] ||= SummaryType.new(name)
    end
  end
end

require "./compiler_body_seed"

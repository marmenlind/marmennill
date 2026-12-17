module Marmennill::Lightweight
  # The family key (MethodSite) stores file, line, column and name once.
  # SnapshotCodec::Value encodes all strings, including binding pairs, as
  # UInt32 references into the generation's existing string pool.
  record CompilerBodySeed, class_method : Bool, self_type : String,
    param_bindings : Array(Tuple(String, String)), free_var_bindings : Array(Tuple(String, String)),
    return_type : String, field_index : UInt32? do
    MAX_VARIANTS = 12
    MAX_BYTES    = 2 * 1024 * 1024

    # Charge even repeated strings at full pool cost. No large, unique
    # generic spelling can circumvent the row limit.
    def max_bytes
      30_i64 + self_type.bytesize + return_type.bytesize +
        param_bindings.sum(0_i64) { |name, type| 16_i64 + name.bytesize + type.bytesize } +
        free_var_bindings.sum(0_i64) { |name, type| 16_i64 + name.bytesize + type.bytesize }
    end
  end

  class Summary
    alias SeedFamily = Array(CompilerBodySeed)
    alias SeedTable = Hash(MethodSite, SeedFamily)
    alias CachedSeeds = Hash(MethodSite, SnapshotCodec::Deferred(SeedFamily))
    @body_seeds = SeedTable.new
    @cached_seeds : CachedSeeds?

    def body_seeds(site : MethodSite) : SeedFamily?
      family = @cached_seeds.try(&.[site]?).try(&.get) || @body_seeds[site]?
      family if family && family.size.in?(1..CompilerBodySeed::MAX_VARIANTS)
    end

    def write_body_seeds(writer)
      families = if writer.room_for_seeds?
                   @cached_seeds.try(&.transform_values(&.get)) || @body_seeds
                 else
                   SeedTable.new
                 end
      writer.table("body_seeds", families.size) { writer.write(families, SeedTable) }
    end

    def read_body_seeds(reader)
      if reader.deferred?
        @cached_seeds = reader.read(CachedSeeds)
      else
        @body_seeds = reader.read(SeedTable)
      end
    end

    private def capture_family(site, definition, variants, extraction, fields_by_type, budget)
      # Distinct untyped definitions claiming the same token are ambiguous.
      if @body_seeds.has_key?(site)
        @body_seeds[site].clear
        return 0
      end
      return 0 if variants.empty? || definition.splat_index || definition.double_splat
      cost = 28_i64 + site.filename.bytesize + site.name.bytesize
      family = SeedFamily.new
      variants.each do |variant|
        instance, receiver = variant.instance, variant.receiver
        result = instance.type? || instance.body.type? || return 0
        # Default wrappers can have fewer parameters, or a different order
        # for named arguments. Only a full formal vector is usable.
        return 0 unless instance.args.size == definition.args.size
        params = definition.args.map_with_index do |formal, i|
          actual = instance.args[i]
          actual = instance.args.find(&.name.==(formal.name)) || return 0 unless actual.name == formal.name
          type = actual.type? || return 0
          {formal.name, extraction.semantic(type)}
        end
        mapping = specialization_bindings(definition, variant.scope, variant.free_vars, extraction)
        owner = receiver.instance_type
        name = owner.is_a?(Crystal::Program | Crystal::FileModule) ? "::" : extraction.semantic(owner)
        # Generic fields already live in the aggregate body. Point to the
        # single matching field map instead of publishing their union.
        index = if fields = fields_by_type[receiver]?
                  @method_bodies[site]?.try(&.fields.index { |entry| entry.same?(fields) })
                end
        seed = CompilerBodySeed.new(receiver.metaclass?, name, params, mapping.to_a, extraction.semantic(result), index.try(&.to_u32))
        next if family.includes?(seed)
        cost += seed.max_bytes
        return 0 if cost > budget
        family << seed
      end
      @body_seeds[site] = family
      cost.to_i
    end
  end

  struct CompilerBodySeed
    # Created only after comparing the ordered surface of both complete
    # source trees. The map has a hole for the edited body. Its name must
    # still translate to the paired declaration (including UTF-16 columns).
    class Alignment
      getter map : LineDeltaRemapper
      getter edited : MethodSite
      getter old_writes = Set(String).new
      getter writes = Set(String).new

      def initialize(@map, @edited, old, current)
        old.body.accept(FieldWrites.new(@old_writes))
        @writes.concat(@old_writes)
        current.body.accept(FieldWrites.new(@writes))
      end

      def saved_site(site : MethodSite) : MethodSite?
        return site unless site.filename == @edited.filename
        row = site.line - 1
        line = @map.current.lines[row]? || return
        col = PositionUtils.char_to_utf16_index(line, site.column - 1)
        saved_row, saved_col = @map.current_to_saved(row, col) || return
        text = @map.saved.lines[saved_row]? || return
        offset = PositionUtils.utf16_to_char_index(text, saved_col)
        MethodSite.new(site.filename, saved_row + 1, offset + 1, site.name)
      end

      private class FieldWrites < Crystal::Visitor
        def initialize(@fields : Set(String))
        end

        def visit(node : Crystal::ASTNode)
          case node
          when Crystal::Assign, Crystal::OpAssign
            record_field(node.target)
          when Crystal::MultiAssign
            node.targets.each { |target| record_field(target) }
          when Crystal::TypeDeclaration, Crystal::UninitializedVar
            record_field(node.var)
          when Crystal::Out
            record_field(node.exp)
          end
          true
        end

        private def record_field(node)
          @fields << node.name if node.is_a?(Crystal::InstanceVar | Crystal::ClassVar)
        end
      end
    end
  end

  class Query
    property seed_alignment : CompilerBodySeed::Alignment?
    property provenance : ReadProvenance?

    # Declaration-only summary joins cannot select a specialization. For
    # a call in the new prefix require the complete input tuple, and never
    # project the edited method's own pre-edit return or a block invocation.
    def compiler_return(method, call, receiver, &)
      return unless (alignment = @seed_alignment) && alignment.writes.empty?
      return if method.macro || method.abstract_def || method.yields || call.block || call.block_arg
      return if method.name != call.name || !method.accepts?(call) || receiver.ends_with?('+')
      return if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      site = MethodSite.for(method) || return
      return if site == alignment.edited
      saved = alignment.saved_site(site) || return
      family = @summary.try(&.body_seeds(saved)) || return
      actuals = method.bound_arguments(call) { |actual| yield actual }
      return unless actuals.size == call.args.size + (call.named_args.try(&.size) || 0)
      results = family.compact_map do |seed|
        next unless seed.self_type == receiver && seed.class_method == method.class_method
        next unless seed.param_bindings.size == actuals.size
        matches = seed.param_bindings.all? do |name, type|
          actuals[name]? == TypeUtils.expand_type_names(type).map!(&.lchop("::"))
        end
        seed.return_type if matches
      end.uniq!
      TypeUtils.join_results(TypeUtils.expand_type_names(results.first)) if results.size == 1
    end

    def compiler_variants(definition, file, source)
      return unless file && (alignment = @seed_alignment) && source == alignment.map.current.source
      site = MethodSite.for(definition, file) || return
      return unless site == alignment.edited && (saved = alignment.saved_site(site))
      family = @summary.try(&.body_seeds(saved)) || return
      names = definition.args.map(&.name)
      return unless family.all? { |seed| seed.class_method == !!definition.receiver && seed.param_bindings.map(&.first) == names }
      family
    end

    def compiler_fields(seed, *, class_var)
      if !class_var && (index = seed.field_index) && (alignment = @seed_alignment) && (site = alignment.saved_site(alignment.edited))
        if fields = @summary.try(&.method_body(site)).try(&.fields[index]?)
          return fields.dup
        end
      end
      each_summary_vars(TypeUtils.lookup_name(seed.self_type), class_var) do |vars, mapping|
        return normalize_ivar_keys(vars, class_var, mapping)
      end
      Summary::FieldTypes.new
    end
  end

  class Inference
    @compiler_seed : CompilerBodySeed?
    @variant_frames : Array(Inference)?
    getter? unreachable = false

    # In particular, do not evaluate an assignment against the Cartesian
    # product of the arguments. Keep the frames for later expression queries
    # (including the shared method scope used by hint anchors).
    private def infer_variants(ast, definition, variants) : Bool
      if variants.size == 1
        prev_type, prev_class, prev_self, prev_block = @current_type_name, @class_method_context, @result_self_type, @block_scope
        saved = current_state
        infer_variant(ast, definition, variants.first)
        return true unless @unreachable
        @compiler_seed = nil
        @method_body = nil
        @unreachable = false
        @assignment_at_cursor = nil
        @current_type_name, @class_method_context, @result_self_type, @block_scope = prev_type, prev_class, prev_self, prev_block
        restore_state(saved)
        return false
      end
      frames = variants.map do |variant|
        frame = Inference.new(@source, @line, @column, @query, @filename, @read_source)
        frame.infer_variant(ast, definition, variant)
        frame
      end.reject!(&.unreachable?)
      return false if frames.empty?
      @variant_frames = frames
      if first = frames.first?
        bind_method(definition, first.@current_type_name, first.@result_self_type)
      end
      base = current_state
      frames.each do |frame|
        adopt_state(merge_branch_states(base, current_state, frame.current_state))
        if assignment = frame.@assignment_at_cursor
          name, types = assignment
          previous = @assignment_at_cursor.try(&.[1]) || [] of String
          @assignment_at_cursor = {name, TypeUtils.join_results(previous + types)}
        end
      end
      @block_scope = frames.first.block_scope if frames.all? { |frame| frame.block_scope == frames.first.block_scope }
      true
    end

    protected def infer_variant(ast : Crystal::ASTNode, definition, seed : CompilerBodySeed)
      @ast = ast
      @compiler_seed = seed
      owner = seed.self_type
      bind_method(definition, owner, owner, seed.free_var_bindings.to_h)
      @method_body = body = @method_body || Summary::MethodBody.new
      seed.param_bindings.each do |name, type|
        body.arguments[name] = normalized_types([type])
      end
      seed_declared_arg_types(definition, body)
      compiled_ivars = class_method_context? ? Summary::FieldTypes.new : @query.compiler_fields(seed, class_var: false)
      compiled_cvars = @query.compiler_fields(seed, class_var: true)
      if (old_writes = @query.seed_alignment.try(&.old_writes)) && !old_writes.empty?
        old_writes.each do |name|
          compiled_ivars.delete(name)
          compiled_cvars.delete(name)
        end
        seed_indexed_ivar_types
        preserved = indexed_instance_var_evidence
        process_initialize_defs(ast) unless class_method_context? || definition.name == "initialize"
        @current_type_body.try { |type_body| process_node(type_body, apply_cursor_bounds: true) }
        @instance_var_types.merge!(preserved)
      else
        seed_indexed_ivar_types
      end
      @instance_var_types.merge!(compiled_ivars)
      @class_var_types.merge!(compiled_cvars)
      process_node(definition.body)
    end

    private def masked_field?(name)
      (@compiler_seed || @variant_frames) && !!@query.seed_alignment.try(&.old_writes.includes?(name))
    end
  end
end

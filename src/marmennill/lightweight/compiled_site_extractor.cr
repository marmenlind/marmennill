require "./compiled_site_index"
require "./reference_index"

module Marmennill::Lightweight
  # Match syntax tokens in a directly spliced block before normalization.
  # A bare call in the argument can become a local in the expansion. Require
  # all identifiers in order, and check the physical text again at extraction.
  class SpliceTokens < Crystal::Visitor
    getter tokens = [] of {String, Crystal::Location}

    def self.map(mapping, body, parsed)
      before = new
      body.accept(before)
      original = before.tokens
      return if original.empty? || original.any? { |_, loc| !loc.filename.is_a?(String) }
      after = new
      parsed.accept(after)
      generated = after.tokens
      # Keep only an unambiguous, complete sequence. In particular a
      # same-named call in the macro template must never get an edit.
      start = nil
      (0..generated.size - original.size).each do |i|
        next unless original.each_with_index.all? { |token, j| generated[i + j][0] == token[0] }
        return if start
        start = i
      end
      return unless start
      original.each_with_index { |token, j| mapping[generated[start + j][1]] = token[1] }
    end

    def visit(node : Crystal::ASTNode)
      case node
      when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar
        token(node.name, node.location)
      when Crystal::Call
        token(node.name, node.name_location)
      when Crystal::Path
        token(node.to_s, node.location)
      when Crystal::Macro
        return false
      end
      true
    end

    private def token(name, location)
      return unless location
      @tokens << {name, location}
    end
  end

  class CompiledSiteIndex
    def self.from_result(result : Crystal::Compiler::Result, root : String, index : Index)
      Extractor.new(result.program, root, index, collect_edges: false).extract(result.node)[0]
    end

    def self.from_result_with_edges(result : Crystal::Compiler::Result, root : String, index : Index,
                                    extraction : SnapshotExtraction = SnapshotExtraction.new) : {self, ReferenceIndex::CompiledEdges}
      Extractor.new(result.program, root, index, extraction, collect_edges: true).extract(result.node)
    end

    # Fast scanner for non-block foreign (stdlib/lib) defs: skips scopes, bindings,
    # hover/type extraction, and AST node stack tracking, only enqueuing transitive
    # call targets (which can include workspace virtual overrides).
    private class ForeignDefScanner < Crystal::Visitor
      def initialize(@extractor : Extractor, @visited_ast_nodes : Set(UInt64))
      end

      def visit(node : Crystal::Call)
        node.target_defs.try(&.each { |target| @extractor.enqueue(target) })
        if fun_lit = node.block.try(&.fun_literal)
          fun_lit.accept(self) if @visited_ast_nodes.add?(fun_lit.object_id)
        end
        if expanded = node.expanded
          expanded.accept(self) if @visited_ast_nodes.add?(expanded.object_id)
        end
        true
      end

      def visit(node : Crystal::MacroIf | Crystal::MacroFor | Crystal::MacroExpression)
        if expanded = node.expanded
          expanded.accept(self) if @visited_ast_nodes.add?(expanded.object_id)
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    # Private to a single compilation. Follow typed instances (including
    # yield specializations reachable only through calls) separately from
    # the top-level tree. A queued def starts with a fresh lexical stack.
    private class Extractor < Crystal::Visitor
      @strings = {} of UInt32 => String
      @offsets = {} of String => UInt32
      @next_offset = 1_u32
      @files = {} of String => UInt32
      @lines = {} of String => Array(String)
      private record CallTargetMeta, owner : UInt32, class_method : Bool, signature : UInt32,
        parameters : UInt32, substitution : UInt32, origin : Span?, doc : UInt32, definitions : Array(Span)?

      @types = [] of TypeFact
      @type_ids = Hash(Crystal::Type, UInt32).new.compare_by_identity
      @decl_cache = Hash(Crystal::Type | Crystal::Const, Array(Span)).new.compare_by_identity
      @type_decl_cache = Hash(Crystal::Type, Array(Span)).new.compare_by_identity
      @call_target_meta = Hash(Crystal::Def, CallTargetMeta).new.compare_by_identity
      @owner_ws_cache = Hash(Crystal::Type, Bool).new.compare_by_identity
      @visited_ast_nodes = Set(UInt64).new
      @edges = [] of ResolvedEdge
      @edge_sources = Set(String).new
      @seen_edges = Set({DetachedSpan, DetachedSymbolId}).new
      @edge_target_ids = Hash(Crystal::Def, DetachedSymbolId?).new.compare_by_identity
      @owner_name_ids = Hash(Crystal::Type, UInt32).new.compare_by_identity
      @scanner : ForeignDefScanner? = nil
      @groups = {} of Span => Array(Variant)
      @typed_paths = Set(Span).new
      @scopes = {} of UInt32 => Array(Scope)
      @visited = Set(Crystal::Type).new.compare_by_identity
      @queued = Set(Crystal::Def).new.compare_by_identity
      @queue = [] of Crystal::Def
      @nodes = [] of Crystal::ASTNode
      @locals = {} of String => Span
      @top = {} of UInt32 => Array(Binding)
      @owner : Crystal::Type?
      @definition : Crystal::Def?
      @signature : UInt32?
      @substitution : UInt32?
      @scope : Scope?
      @requires = {} of {String?, String} => Array(String)

      def initialize(@program : Crystal::Program, root : String, @index : Index,
                     @extraction : SnapshotExtraction = SnapshotExtraction.new, @collect_edges : Bool = false)
        @root = Utils.directory_prefix(File.expand_path(root))
        @lib = File.join(@root, "lib", "")
        @program.recorded_requires.each_with_index do |edge, i|
          if targets = @program.resolved_requires[i]?
            @requires[{edge.relative_to, edge.filename}] = targets
          end
        end
      end

      def extract(node)
        collect(@program)
        @program.file_modules.each_value { |type| collect(type) }
        @program.const_initializers.each { |init| init.value.accept(self) }
        @program.class_var_initializers.each { |init| init.node.accept(self) }
        node.accept(self)
        scanner = (@scanner ||= ForeignDefScanner.new(self, @visited_ast_nodes))
        until @queue.empty?
          definition = @queue.pop
          unless may_contain_authored?(definition)
            definition.accept(scanner) if owner_in_workspace?(definition.owner?)
            next
          end
          @locals.clear
          @owner = definition.owner?
          @definition = definition
          @signature = @substitution = nil
          @scope = scope_for(definition)
          bind_arguments(definition)
          if @collect_edges
            definition.args.each { |arg| arg.default_value.try(&.accept(self)) }
          end
          definition.body.accept(self)
        end
        @top.each do |id, bindings|
          add_scope(Scope.new(Span.new(id, 0_u32, 0_u32, @lines[@strings[id]].size.to_u32, 0_u32), 0_u32, false, bindings))
        end
        sites = {} of UInt32 => Array(Site)
        variants = Array(Variant).new(@groups.sum { |_, group| group.size })
        @groups.keys.sort_by! { |s| {s.file_id, s.start_line, s.start_col, s.end_line, s.end_col} }.each do |span|
          group = @groups[span]
          (sites[span.file_id] ||= [] of Site) << Site.new(span, variants.size.to_u32, group.size.to_u32)
          variants.concat(group)
        end
        @scopes.each_value(&.uniq!)
        compiled_sites = CompiledSiteIndex.new(@strings, @files, @types, sites, variants, @scopes)
        compiled_edges = if @collect_edges
                           digests = @program.source_digests.select { |file, _| @edge_sources.includes?(file) }
                           ReferenceIndex::CompiledEdges.new(@edges, digests)
                         else
                           ReferenceIndex::CompiledEdges.new([] of ResolvedEdge, {} of String => String)
                         end
        {compiled_sites, compiled_edges}
      end

      private def collect(type : Crystal::Type) : Nil
        return unless @visited.add?(type)
        if type.is_a?(Crystal::NamedType | Crystal::Program | Crystal::FileModule)
          type.types?.try(&.each_value { |inner| collect(inner) })
        end
        if type.is_a?(Crystal::GenericType)
          type.each_instantiated_type { |instance| collect(instance) }
        elsif type.is_a?(Crystal::InstanceVarInitializerContainer)
          type.instance_vars_initializers.try &.each { |init| init.value.accept(self) }
        end
        if type.is_a?(Crystal::ClassType)
          vt = type.virtual_type
          collect(vt) if vt != type
        end
        collect(type.metaclass) if type.metaclass != type
        if type.is_a?(Crystal::DefInstanceContainer)
          type.def_instances.each_value { |definition| enqueue(definition) }
        end
      end

      private def owner_in_workspace?(owner : Crystal::Type?) : Bool
        return false unless owner
        @owner_ws_cache.fetch(owner) do
          base = owner.instance_type
          base = base.base_type if base.is_a?(Crystal::VirtualType)
          base = base.generic_type.as(Crystal::Type) if base.is_a?(Crystal::GenericInstanceType)
          in_ws = base.locations.try(&.any? { |loc| (f = loc.filename).is_a?(String) && f.starts_with?(@root) && !f.starts_with?(@lib) }) || false
          @owner_ws_cache[owner] = in_ws
        end
      end

      private def may_contain_authored?(definition : Crystal::Def) : Bool
        return true if definition.block_arity || definition.block_arg || definition.uses_block_arg?
        loc = definition.location
        return true unless loc
        fname = loc.filename
        return true unless fname.is_a?(String)
        fname.starts_with?(@root) && !fname.starts_with?(@lib)
      end

      def enqueue(definition)
        return if definition.new? || definition.body.is_a?(Crystal::Primitive)
        return unless @queued.add?(definition)
        # A foreign definition may still contain an authored block or reach authored overrides.
        @queue << definition
      end

      private def intern(value : String?) : UInt32
        return 0_u32 unless value
        @offsets[value] ||= begin
          offset = @next_offset
          @next_offset += 4_u32 + value.bytesize.to_u32
          @strings[offset] = value
          offset
        end
      end

      private def source(file)
        @lines[file] ||= begin
          bytes = @program.file_overrides.try(&.[file]?) || File.read(file)
          if file.starts_with?(@root) && (expected = @program.source_digests[file]?) && Digest::SHA256.hexdigest(bytes) != expected
            raise IO::Error.new("Compiler input changed during extraction: #{file}")
          end
          bytes.lines
        end
      end

      private def physical(span : DetachedSpan?) : Span?
        return unless span && @program.source_digests.has_key?(span.file)
        return if span.start_line < 0 || span.start_col < 0
        id = @files[span.file] ||= intern(File.expand_path(span.file))
        if (lines = @lines[span.file]?) || ((span.file.starts_with?(@root) && !span.file.starts_with?(@lib)) || @program.source_non_bmp.includes?(span.file))
          lines ||= source(span.file)
          first = lines[span.start_line]? || ""
          last = lines[span.end_line]? || ""
          return Span.new(id, span.start_line.to_u32, PositionUtils.char_to_utf16_index(first, span.start_col).to_u32,
            span.end_line.to_u32, PositionUtils.char_to_utf16_index(last, span.end_col).to_u32)
        end
        Span.new(id, span.start_line.to_u32, span.start_col.to_u32, span.end_line.to_u32, span.end_col.to_u32)
      end

      private def token_location(location)
        location && (@program.spliced_tokens[location]? || location)
      end

      private def authored?(location)
        file = location.try(&.filename).as?(String)
        file && file.starts_with?(@root) && !file.starts_with?(@lib) && @program.source_digests.has_key?(file)
      end

      private def starts_with_at?(line : String, col : Int32, text : String) : Bool
        return false if col < 0
        if line.ascii_only? && text.ascii_only?
          return false if col + text.bytesize > line.bytesize
          line.to_slice[col, text.bytesize] == text.to_slice
        else
          line[col, text.size]? == text
        end
      end

      private def setter_assign_at?(line : String, col : Int32, base : String) : Bool
        return false unless starts_with_at?(line, col, base)
        if line.ascii_only? && base.ascii_only?
          slice = line.to_slice
          pos = col + base.bytesize
          while pos < slice.size
            b = slice[pos]
            break unless b == 0x20_u8 || (b >= 0x09_u8 && b <= 0x0D_u8)
            pos += 1
          end
          pos < slice.size && slice[pos] == '='.ord.to_u8 && (pos + 1 >= slice.size || slice[pos + 1] != '='.ord.to_u8)
        else
          rest = line[(col + base.size)..].lstrip
          rest.starts_with?('=') && !rest.starts_with?("==")
        end
      end

      private def anchor(loc, text : String)
        loc = token_location(loc)
        return unless authored?(loc) && loc && !text.empty?
        file = loc.filename.as(String)
        row = source(file)[loc.line_number - 1]?
        return unless row && starts_with_at?(row, loc.column_number - 1, text)
        physical(DetachedSpan.from_location(loc, text.size))
      end

      private def declarations(type)
        @decl_cache.fetch(type) do
          @decl_cache[type] = compute_declarations(type)
        end
      end

      private def compute_declarations(type)
        name = @extraction.display(type)
        size = name.partition('(').first.rpartition("::").last.size
        if info = @index.types[name]?
          spans = info.declaration_locations.compact_map do |entry|
            physical(DetachedSpan.from_locations(entry.name_location, entry.name_end_location, size))
          end
          return spans.uniq unless spans.empty?
        end
        type.locations.try(&.compact_map { |loc| physical(DetachedSpan.from_location(loc, size)) }) || [] of Span
      end

      private def type_declarations(type : Crystal::Type) : Array(Span)
        @type_decl_cache.fetch(type) do
          @type_decl_cache[type] = compute_type_declarations(type, Set(Crystal::Type).new.compare_by_identity)
        end
      end

      private def compute_type_declarations(type : Crystal::Type, seen : Set(Crystal::Type)) : Array(Span)
        return [] of Span unless seen.add?(type)
        case type
        when Crystal::VoidType, Crystal::NoReturnType, Crystal::TypeParameter
          [] of Span
        when Crystal::UnionType
          arms = type.union_types.reject(&.nil_type?)
          arms = type.union_types if arms.empty?
          arms.flat_map { |arm| compute_type_declarations(arm, seen) }.uniq
        when Crystal::VirtualType
          compute_type_declarations(type.base_type, seen)
        when Crystal::MetaclassType, Crystal::VirtualMetaclassType
          compute_type_declarations(type.instance_type, seen)
        when Crystal::GenericInstanceType
          compute_type_declarations(type.generic_type.as(Crystal::Type), seen)
        else
          declarations(type)
        end
      end

      private def type_id(type : Crystal::Type?) : UInt32
        return 0_u32 unless type
        @type_ids[type] ||= begin
          spelling = @extraction.semantic(type, field: true)
          @types << TypeFact.new(intern(spelling), intern(type.doc), type_declarations(type), type.is_a?(Crystal::AliasType))
          @types.size.to_u32
        end
      end

      private def owner_name(type)
        return unless type
        type.is_a?(Crystal::Program | Crystal::FileModule) ? "::" : @extraction.display(type.instance_type)
      end

      private def owner_name_id(type : Crystal::Type?) : UInt32
        return 0_u32 unless type
        @owner_name_ids.fetch(type) { @owner_name_ids[type] = intern(owner_name(type)) }
      end

      private def specialization(definition)
        # Preserve Crystal's IO formatting here. Program#to_s(io) prints
        # "<Program>", whereas the string-returning overload prints "main".
        intern(String.build do |io|
          io << definition.owner? << '('
          definition.args.join(io, ", ") { |arg, out_io| out_io << arg.name << " : " << arg.type? }
          io << ')'
          if vars = definition.snapshot_free_vars
            io << " forall " << vars
          end
        end)
      end

      private def add(span : Span?, role : Role, name : String?, type : Crystal::Type?, *,
                      owner = @owner, signature = @signature, parameters = 0_u32, substitution = @substitution,
                      receiver : Crystal::Type? = nil, origin : Span? = nil, expanded : String? = nil,
                      doc : String? = nil, definitions : Array(Span)? = nil)
        return unless span
        # Only intern signatures for instantiated bodies with authored
        # sites. Most of the reachable compiler graph is in dependencies.
        if definition = @definition
          signature ||= (@signature ||= intern(Utils.format_def(definition)))
          substitution ||= (@substitution ||= specialization(definition))
        end
        exact = !receiver || !(receiver.virtual? || receiver.virtual_metaclass? || receiver.is_a?(Crystal::UnionType) || receiver.module?)
        variant = Variant.new(role, intern(name), type_id(type), owner_name_id(owner), !!owner.try(&.metaclass?),
          signature || 0_u32, parameters, substitution || 0_u32, type_id(receiver), exact, origin, intern(expanded), intern(doc), definitions)
        group = @groups[span] ||= Array(Variant).new(1)
        group << variant unless group.includes?(variant)
      end

      private def add_scope(scope)
        (@scopes[scope.span.file_id] ||= [] of Scope) << scope
        scope
      end

      private def scope_for(node)
        return unless authored?(node.location)
        return unless span = physical(DetachedSpan.from_locations(node.location, node.end_location))
        add_scope(Scope.new(span, owner_name_id(@owner), !!@owner.try(&.metaclass?), [] of Binding))
      end

      private def bind(name, type, location)
        return unless span = anchor(location, name)
        @locals[name] ||= span
        return unless type
        bindings = @scope.try(&.bindings) || (@top[span.file_id] ||= [] of Binding)
        binding = Binding.new(intern(name), type_id(type), span)
        bindings << binding unless bindings.includes?(binding)
      end

      private def bind_arguments(node)
        node.args.each do |arg|
          @locals.delete(arg.name)
          bind(arg.name, arg.type?, arg.location)
          if (span = @locals[arg.name]?) && arg.type?
            add(span, Role::Parameter, arg.name, arg.type?, definitions: [span])
          end
        end
        node.vars.try &.each do |name, var|
          bind(name, var.type?, var.location) unless @locals.has_key?(name)
        end
      end

      def visit_any(node)
        @nodes << node
        true
      end

      def end_visit_any(node)
        @nodes.pop
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::FileNode
          outer = @locals
          @locals = {} of String => Span
          node.node.accept(self)
          @locals = outer
          return false
        when Crystal::Require
          if authored?(node.location)
            paths = @requires[{node.location.try(&.original_filename), node.string}]?
            targets = paths.try(&.compact_map { |path| physical(DetachedSpan.new(path, 0, 0, 0, 1)) })
            add(physical(DetachedSpan.from_locations(node.location, node.end_location)), Role::Require, node.string, nil, definitions: targets)
          end
          node.expanded.try(&.accept(self))
          return false
        when Crystal::Def, Crystal::Macro
          if span = anchor(node.name_location, node.name)
            role = node.is_a?(Crystal::Def) ? Role::Def : Role::Macro
            add(span, role, node.name, nil, owner: node.owner?, signature: intern(Utils.format_def(node)), doc: node.doc, definitions: [span])
            node.args.each { |arg| arg.restriction.try(&.accept(self)) }
            node.return_type.try(&.accept(self)) if node.is_a?(Crystal::Def)
          end
          return false
        when Crystal::Block
          saved = @locals
          scope = @scope
          @locals = saved.dup
          @scope = scope_for(node) || scope
          bind_arguments(node)
          node.body.accept(self)
          @locals = saved
          @scope = scope
          return false
        when Crystal::Call
          node.target_defs.try(&.each { |target| enqueue(target) })
          node.block.try(&.fun_literal).try(&.accept(self))
          node.expanded.try(&.accept(self))
          record_call(node)
        when Crystal::Assign
          if target = node.target.as?(Crystal::Var)
            bind(target.name, node.value.type? || target.type?, target.location)
          end
        when Crystal::Path
          record_path(node) if authored?(token_location(node.location))
        when Crystal::Union
          if authored?(node.location)
            targets = Utils.locations_from_union(node, @nodes).compact_map { |start, finish| physical(DetachedSpan.from_locations(start, finish)) }
            add(physical(DetachedSpan.from_locations(node.location, node.end_location)), Role::Union, nil, node.type?, definitions: targets) unless targets.empty?
          end
        when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar
          if span = anchor(node.location, node.name)
            case node
            when Crystal::InstanceVar
              role = Role::InstanceVar
              # offsetof(T, @field) names a field of T, even in a class
              # method where the enclosing metaclass has no instance vars.
              offset = @nodes[-2]?.as?(Crystal::OffsetOf)
              owner = offset ? offset.offsetof_type.type? : @owner
              location = owner.lookup_instance_var?(node.name).try(&.location) if owner.is_a?(Crystal::InstanceVarContainer)
              target = physical(DetachedSpan.from_location(location, node.name.size))
            when Crystal::ClassVar
              role = Role::ClassVar
              location = @owner.try(&.lookup_class_var?(node.name)).try(&.location)
              target = physical(DetachedSpan.from_location(location, node.name.size))
            else
              role = Role::Var
              target = @locals[node.name]?
            end
            add(span, role, node.name, node.type?, definitions: target ? [target] : nil) if node.type? || target
          end
        when Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor
          if expanded = node.expanded
            if authored?(node.location)
              add(physical(DetachedSpan.from_locations(node.location, node.end_location)), Role::Expansion, nil, node.type?, expanded: expanded.to_s)
            end
            expanded.accept(self)
          end
          return false
        when Crystal::NumberLiteral, Crystal::BoolLiteral, Crystal::CharLiteral, Crystal::SymbolLiteral, Crystal::NilLiteral,
             Crystal::ArrayLiteral, Crystal::HashLiteral, Crystal::TupleLiteral, Crystal::NamedTupleLiteral, Crystal::RangeLiteral,
             Crystal::Cast, Crystal::NilableCast, Crystal::IsA, Crystal::RespondsTo, Crystal::Not, Crystal::SizeOf, Crystal::OffsetOf, Crystal::TypeOf
          if node.type? && authored?(node.location)
            add(physical(DetachedSpan.from_locations(node.location, node.end_location)), Role::Expression, nil, node.type?)
          end
        else
          if node.responds_to?(:resolved_type?) && (resolved = node.resolved_type?) && authored?(node.location)
            if node.responds_to?(:name) && (span = anchor(node.name_location, node.name.to_s))
              add(span, Role::Path, node.name.to_s, resolved, doc: resolved.doc, definitions: declarations(resolved))
            end
          end
        end
        true
      end

      private def record_path(node)
        loc = node.location.not_nil!
        col = loc.column_number + (node.global? ? 2 : 0)
        node.names.each_with_index do |name, i|
          prefix = Utils.path_prefix_at(node, col)
          col += name.size + 2
          next unless span = anchor(loc, prefix.to_s)
          full = i == node.names.size - 1
          target = (full ? node.target_const || node.target_type : nil) || Utils.resolve_path(prefix, @nodes, @program)
          next unless target.is_a?(Crystal::Type | Crystal::Const)
          # The compiler can also visit the original, untyped copy of a
          # generic path. It is a fallback, not another instantiation.
          if full && node.type?
            @groups[span]?.try(&.reject!(&.role.path?)) if @typed_paths.add?(span)
          elsif @typed_paths.includes?(span)
            next
          end
          # A written alias denotes its declaration, a value its expanded type.
          type = if target.is_a?(Crystal::AliasType)
                   target
                 elsif full && node.type?
                   node.type?
                 elsif target.is_a?(Crystal::Const)
                   target.value.type?
                 else
                   target
                 end
          defs = declarations(target)
          add(span, Role::Path, prefix.to_s, type, doc: target.doc, definitions: defs.empty? ? nil : defs)
        end
      end

      private def collect_call_edges(node : Crystal::Call, loc : Crystal::Location, targets : Array(Crystal::Def)) : Nil
        fname = loc.filename.as?(String)
        return unless fname && loc.line_number > 0 && loc.column_number > 0
        return unless fname.starts_with?(@root) && !fname.starts_with?(@lib)
        line0 = loc.line_number - 1
        col0 = loc.column_number - 1
        lines = source(fname)
        @edge_sources << fname
        ln = lines[line0]?
        return unless ln && col0 < ln.size
        name = node.name
        direct = starts_with_at?(ln, col0, name)
        matched = direct
        if !matched && name.ends_with?('=') && name[0]?.try { |ch| ch.ascii_letter? || ch == '_' }
          base = name.rchop('=')
          matched = setter_assign_at?(ln, col0, base)
        end
        return unless matched
        span_len = if !direct && name.ends_with?('=')
                     name.size - 1
                   else
                     name.size > 0 ? name.size : 1
                   end
        from_span = DetachedSpan.new(fname, line0, col0, line0, col0 + span_len)
        exact = targets.size == 1
        targets.each do |tdef|
          sym = @edge_target_ids.fetch(tdef) { @edge_target_ids[tdef] = ReferenceIndex.target_id_for(tdef, @extraction) }
          next unless sym
          next unless @seen_edges.add?({from_span, sym})
          @edges << ResolvedEdge.new(fname, from_span, sym, exact)
        end
      end

      private def record_call(node)
        loc = token_location(node.name_location || node.location)
        if @collect_edges && loc && (targets = node.target_defs)
          collect_call_edges(node, loc, targets)
        end
        return unless authored?(loc)
        name = node.name
        span = anchor(loc, name)
        span ||= anchor(loc, name.rchop('=')) if name.ends_with?('=')
        span ||= anchor(loc, "[") if name.starts_with?("[]")
        return unless span
        receiver = node.obj ? node.obj.try(&.type?) : @owner
        if (targets = node.target_defs) && !targets.empty?
          name_id = intern(name)
          receiver_id = type_id(receiver)
          exact = !receiver || !(receiver.virtual? || receiver.virtual_metaclass? || receiver.is_a?(Crystal::UnionType) || receiver.module?)
          group = @groups[span] ||= Array(Variant).new(1)
          targets.each do |target|
            meta = call_target_meta(target)
            variant = Variant.new(Role::Call, name_id, type_id(node.type? || target.type?), meta.owner, meta.class_method,
              meta.signature, meta.parameters, meta.substitution, receiver_id, exact, meta.origin, 0_u32, meta.doc, meta.definitions)
            group << variant unless group.includes?(variant)
          end
        elsif definition = node.expanded_macro
          target = physical(DetachedSpan.from_location(definition.name_location || definition.location, definition.name.size))
          add(span, Role::Call, name, node.type?, owner: definition.owner?, signature: intern(Utils.format_def(definition)),
            receiver: receiver, origin: span, expanded: node.expanded.try(&.to_s), doc: definition.doc, definitions: target ? [target] : nil)
        elsif node.type?
          add(span, Role::Call, name, node.type?, receiver: receiver, signature: 0_u32)
        end
      end

      private def call_target_meta(target : Crystal::Def) : CallTargetMeta
        @call_target_meta.fetch(target) do
          start, size = Lightweight.method_name_origin(target, @extraction)
          definition = physical(DetachedSpan.from_location(start || target.location, size))
          target_owner = target.owner?
          authored = Lightweight.authored_def(target) || target
          @call_target_meta[target] = CallTargetMeta.new(
            owner: owner_name_id(target_owner),
            class_method: target.is_a?(Crystal::External) || !!target_owner.try(&.metaclass?),
            signature: intern(Utils.format_def(authored)),
            parameters: intern(Utils.format_parameters(authored)),
            substitution: specialization(target),
            origin: physical(DetachedSymbolId.macro_span(target)),
            doc: intern(authored.doc || target.doc),
            definitions: definition ? [definition] : nil,
          )
        end
      end
    end
  end
end

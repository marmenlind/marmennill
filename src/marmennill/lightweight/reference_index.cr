require "compiler/crystal/syntax"
require "./detached_snapshot"
require "../utils"

module Marmennill::Lightweight
  # Extracts pointer-free cross-file reference edges from a compiled
  # Crystal::Program and provides indexed lookups for clean snapshots while
  # tracking AST caches for live incremental verification.
  class ReferenceIndex
    MAX_CACHED_ASTS = 512

    record ParsedEntry, content_hash : String, ast : Crystal::ASTNode, lines : Array(String)
    alias CompiledEdge = ResolvedEdge

    # Both directions belong to the generation. A request holding an older
    # snapshot never consults the current project's reverse map.
    class CompiledEdges
      @by_target = {} of DetachedSymbolId => Array(Int32)
      @by_site = {} of {String, Int32, Int32} => Array(Int32)

      def initialize(@edges : Array(CompiledEdge), @sources : Hash(String, String))
        @edges = @edges.dup
        @sources = @sources.dup
        @edges.each_with_index do |edge, i|
          site = {edge.from_file, edge.from_span.start_line, edge.from_span.start_col}
          (@by_target[edge.target] ||= [] of Int32) << i
          (@by_site[site] ||= [] of Int32) << i
        end
      end

      def edges
        @edges.dup
      end

      def source_digests
        @sources.dup
      end

      def current?(file) : Bool
        return false unless digest = @sources[file]?
        Digest::SHA256.hexdigest(File.read(file)) == digest
      rescue IO::Error
        false
      end

      def each_for_target(id, &)
        @by_target[id]?.try &.each { |i| yield @edges[i] }
      end

      def targets_at(file, line, col)
        @by_site[{file, line, col}]?.try &.map { |i| @edges[i].target }
      end
    end

    private class DiskEntry
      getter info : File::Info
      getter content : String
      property parsed : ParsedEntry?

      def initialize(@info : File::Info, @content : String, @parsed : ParsedEntry? = nil)
      end
    end

    @compiled : CompiledEdges?
    @parsed_cache = Hash(String, ParsedEntry).new
    @disk_cache = Hash(String, DiskEntry).new
    @cache_lock = Mutex.new

    def self.extract_compiled_edges(program : Crystal::Program, root_path : String, top_node : Crystal::ASTNode) : CompiledEdges
      extractor = CompiledEdgeExtractor.new(root_path, program.file_overrides)
      extractor.collect(program, top_node)
      CompiledEdges.new(extractor.edges, program.source_digests.select { |file, _| extractor.sources.includes?(file) })
    end

    def load_edges(compiled : CompiledEdges?) : Nil
      @cache_lock.synchronize { @compiled = compiled }
    end

    def edges_for_targets(target_keys : Set(DetachedSymbolId), compiled : CompiledEdges? = @cache_lock.synchronize { @compiled }) : Array(ResolvedEdge)
      return [] of ResolvedEdge unless compiled
      current = {} of String => Bool
      out = [] of ResolvedEdge
      target_keys.each do |key|
        compiled.each_for_target(key) do |edge|
          file = edge.from_file
          fresh = current.fetch(file) do
            current[file] = compiled.current?(file)
          end
          out << edge if fresh
        end
      end
      out
    end

    def targets_at(compiled : CompiledEdges, file : String, line : Int32, col : Int32)
      return unless targets = compiled.targets_at(file, line, col)
      return unless compiled.current?(file)
      targets
    end

    def read_disk_source(path : String) : String?
      info = File.info?(path)
      return nil unless info && info.file?

      @cache_lock.synchronize do
        if cached = @disk_cache[path]?
          return cached.content if same_source?(info, cached.info)
        end
      end

      content = begin
        File.read(path)
      rescue File::Error
        return nil
      end

      @cache_lock.synchronize do
        @disk_cache.shift? if @disk_cache.size >= MAX_CACHED_ASTS
        @disk_cache[path] = DiskEntry.new(info, content)
      end
      content
    end

    private def same_source?(info : File::Info, previous : File::Info) : Bool
      info.size == previous.size && info.modification_time == previous.modification_time && info.same_file?(previous)
    end

    def parsed_file(path : String, source : String) : ParsedEntry?
      disk_hit = false
      digest : String? = nil
      @cache_lock.synchronize do
        if (disk = @disk_cache[path]?) && disk.content.same?(source)
          disk_hit = true
          if cached = disk.parsed
            return cached
          end
        end
      end

      unless disk_hit
        d = Digest::SHA256.hexdigest(source)
        digest = d
        @cache_lock.synchronize do
          if cached = @parsed_cache[path]?
            return cached if cached.content_hash == d
          end
        end
      end

      ast = begin
        parser = Crystal::Parser.new(source)
        parser.filename = path
        parser.wants_doc = false
        parser.parse
      rescue Crystal::SyntaxException
        return nil
      end

      lines = source.lines(chomp: false)
      entry = ParsedEntry.new(digest || "", ast, lines)
      @cache_lock.synchronize do
        if disk_hit && (disk = @disk_cache[path]?) && disk.content.same?(source)
          disk.parsed = entry
        else
          @parsed_cache.shift? if @parsed_cache.size >= MAX_CACHED_ASTS
          @parsed_cache[path] = entry
        end
      end
      entry
    end

    private class CompiledEdgeExtractor < Crystal::Visitor
      getter edges = [] of ResolvedEdge
      getter sources = Set(String).new
      @visited_defs = Set(Crystal::Def).new.compare_by_identity
      @visited_types = Set(Crystal::Type).new.compare_by_identity
      @visited_ast_nodes = Set(UInt64).new
      @visited_initializers = Set(UInt64).new
      @seen_edges = Set({DetachedSpan, DetachedSymbolId}).new
      @file_lines = Hash(String, Array(String)).new
      @target_ids = Hash(Crystal::Def, DetachedSymbolId?).new.compare_by_identity

      def initialize(root_path : String, @overrides : Hash(String, String)?)
        @root_prefix = root_path.ends_with?('/') ? root_path : "#{root_path}/"
        @lib_prefix = "#{@root_prefix}lib/"
      end

      def collect(program : Crystal::Program, top_node : Crystal::ASTNode) : Nil
        process_type(program)
        program.file_modules.each_value { |fm| process_type(fm) }
        program.class_var_initializers.each do |init|
          next unless @visited_initializers.add?(init.object_id)
          init.node.accept(self)
        end
        program.const_initializers.each do |const|
          next unless @visited_initializers.add?(const.object_id)
          const.value.accept(self)
        end
        top_node.accept(self)
      end

      private def process_type(type : Crystal::Type) : Nil
        return unless @visited_types.add?(type)
        if type.is_a?(Crystal::NamedType) || type.is_a?(Crystal::Program) || type.is_a?(Crystal::FileModule)
          type.types?.try(&.each_value { |inner| process_type(inner) })
        end
        if type.is_a?(Crystal::GenericType)
          type.each_instantiated_type { |inst| process_type(inst) }
        end
        if !type.is_a?(Crystal::GenericType) && type.is_a?(Crystal::InstanceVarInitializerContainer)
          type.instance_vars_initializers.try &.each do |init|
            next unless @visited_initializers.add?(init.object_id)
            init.value.accept(self)
          end
        end
        process_type(type.metaclass) if type.metaclass != type
        if type.is_a?(Crystal::DefInstanceContainer)
          type.def_instances.each_value do |typed_def|
            next if typed_def.body.is_a?(Crystal::Primitive)
            next unless may_contain_authored?(typed_def)
            next unless @visited_defs.add?(typed_def)
            typed_def.accept(self)
          end
        end
      end

      def visit(node : Crystal::Call)
        if defs = node.target_defs
          if (loc = call_source_location(node)) && (src = in_workspace?(loc))
            line0 = loc.line_number - 1
            col0 = loc.column_number - 1
            if token_at_source?(src[0], line0, col0, node.name)
              exact = defs.size == 1
              span_len = call_span_length(node, src[0], line0, col0)
              from_span = DetachedSpan.new(src[0], line0, col0, line0, col0 + span_len)
              defs.each do |tdef|
                next unless sym = target_id(tdef)
                next unless @seen_edges.add?({from_span, sym})
                @edges << ResolvedEdge.new(src[0], from_span, sym, exact)
              end
            end
          end
          defs.each do |tdef|
            next if tdef.body.is_a?(Crystal::Primitive)
            next unless may_contain_authored?(tdef)
            next unless @visited_defs.add?(tdef)
            tdef.accept(self)
          end
        end
        if fun_lit = node.block.try(&.fun_literal)
          fun_lit.accept(self) if @visited_ast_nodes.add?(fun_lit.object_id)
        end
        if expanded = node.expanded
          expanded.accept(self) if @visited_ast_nodes.add?(expanded.object_id)
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        if node.is_a?(Crystal::MacroIf | Crystal::MacroFor | Crystal::MacroExpression)
          if expanded = node.expanded
            expanded.accept(self) if @visited_ast_nodes.add?(expanded.object_id)
          end
        end
        true
      end

      private def may_contain_authored?(definition : Crystal::Def) : Bool
        return true if definition.block_arity || definition.block_arg || definition.uses_block_arg?
        loc = definition.location
        return true unless loc
        fname = loc.filename
        return true unless fname.is_a?(String)
        fname.starts_with?(@root_prefix) && !fname.starts_with?(@lib_prefix)
      end

      private def target_id(typed : Crystal::Def) : DetachedSymbolId?
        @target_ids.fetch(typed) { @target_ids[typed] = compute_target_id(typed) }
      end

      private def compute_target_id(typed : Crystal::Def) : DetachedSymbolId?
        owner = typed.original_owner? || typed.owner
        side = owner.metaclass?
        type = side ? owner.instance_type : owner
        name = type.is_a?(Crystal::Program | Crystal::FileModule) ? "::" : type.to_s
        # Default/named argument expansion can change the typed signature.
        # Recover the declaration at its exact AST position, including column.
        original = owner.defs.try(&.[typed.name]?).try(&.find { |item| item.def.location == typed.location }).try(&.def)
        if (original || typed).new?
          init = type.defs.try(&.["initialize"]?).try(&.find { |item| item.def.location == typed.location }).try(&.def)
          return DetachedSymbolId.for_def(init, name, side).try(&.copy_with(name: "new")) if init
        end
        DetachedSymbolId.for_def(original || typed, name, side)
      end

      private def call_source_location(node : Crystal::Call) : Crystal::Location?
        loc = node.name_location || node.location
        loc if loc && loc.filename.is_a?(String)
      end

      private def call_span_length(node : Crystal::Call, file : String, line0 : Int32, col0 : Int32) : Int32
        lines = lines_for(file)
        ln = lines[line0]?
        if ln && node.name.ends_with?('=') && col0 >= 0 && !ln[col0..]?.try(&.starts_with?(node.name))
          return node.name.size - 1
        end
        node.name.size > 0 ? node.name.size : 1
      end

      private def in_workspace?(loc : Crystal::Location) : {String}?
        fname = loc.filename.as?(String)
        return nil unless fname && loc.line_number > 0 && loc.column_number > 0
        return nil unless fname.starts_with?(@root_prefix) && !fname.starts_with?(@lib_prefix)
        {fname}
      end

      private def token_at_source?(file : String, line0 : Int32, col0 : Int32, symbol : String) : Bool
        return false if symbol.empty? || line0 < 0 || col0 < 0
        lines = lines_for(file)
        ln = lines[line0]?
        return false unless ln && col0 < ln.size
        suffix = ln[col0..]
        return true if suffix.starts_with?(symbol)
        if symbol.ends_with?('=') && symbol[0]?.try { |ch| ch.ascii_letter? || ch == '_' }
          base = symbol.rchop('=')
          if suffix.starts_with?(base)
            rest = suffix[base.size..].lstrip
            return rest.starts_with?('=') && !rest.starts_with?("==")
          end
        end
        false
      end

      private def lines_for(file : String) : Array(String)
        @file_lines[file] ||= begin
          if bytes = @overrides.try(&.[file]?)
            @sources << file
            bytes.lines(chomp: false)
          elsif (info = File.info?(file)) && info.file?
            @sources << file
            File.read_lines(file, chomp: false)
          else
            [] of String
          end
        rescue File::Error
          [] of String
        end
      end
    end
  end
end

require "./reference_index"
require "./summary"
require "./compiled_site_extractor"
require "../project_call_diagnostics"
require "../diagnostic_store"

module Marmennill::Lightweight
  # The compiler hands off one complete generation. Index and Summary are
  # prepared privately and thereafter only queried. No live document state
  # or parse caches belong to this object.
  class ProjectSnapshot
    @@sequence = Atomic(UInt64).new(0_u64)

    def self.next_id : UInt64
      @@sequence.add(1_u64) + 1_u64
    end

    alias Resolutions = Array(Tuple(String, String?, Array(String)))

    @earlier_candidates = Set(String).new
    @dynamic_requires = Resolutions.new
    @watched_source_digests = [] of {String, String}

    getter id : UInt64
    getter generation : AnalysisGeneration
    getter index : Index
    getter summary : Summary
    getter call_diagnostics : ProjectCallDiagnostics
    getter detached_snapshot : DetachedSnapshot
    @compiled_sites : CompiledSiteIndex | SnapshotCodec::Deferred(CompiledSiteIndex)

    def compiled_sites : CompiledSiteIndex
      sites = @compiled_sites
      sites.is_a?(CompiledSiteIndex) ? sites : sites.get
    end

    getter compiled_edges : ReferenceIndex::CompiledEdges?

    def initialize(@generation, @dependencies : Set(String), @compiled_requires : Hash(String, Array(String)),
                   @index, @summary, @call_diagnostics, @detached_snapshot, @compiled_edges = nil,
                   @id = ProjectSnapshot.next_id, @compiled_sites = CompiledSiteIndex.new,
                   @search_paths = [] of String, @doc_versions = {} of String => DiagnosticStore::DocumentVersion,
                   @resolutions = Resolutions.new, *, prepare_parent_caches : Bool = true)
      @resolutions = @resolutions.map { |name, from, paths| {name, from, paths.dup} }
      @search_paths = @search_paths.dup
      @doc_versions = @doc_versions.dup
      @generation = @generation.clone
      @dependencies = @dependencies.dup
      @compiled_requires = @compiled_requires.transform_values(&.dup)
      if prepare_parent_caches
        prepare_require_checks
        prepare_watched_source_digests
      end
    end

    # The digest pass validates the selected files. For ordinary requires,
    # only a new file earlier in Crystal's search order can supersede them.
    # Cache those candidate names once. Globs still need a directory scan.
    private def prepare_require_checks
      dir = Dir.current
      resolver = Crystal::CrystalPath.new(@search_paths.dup)
      @resolutions.each_with_index do |edge, i|
        Fiber.yield if (i & 63) == 63
        name, from, paths = edge
        if name.ends_with?('*') || paths.size != 1 || !includes?(paths.first)
          @dynamic_requires << edge
          next
        end
        roots = from ? [File.dirname(from)] : @search_paths
        found = false
        roots.each do |root|
          resolver.each_file_expansion(name, root) do |candidate|
            path = File.expand_path(candidate, dir: dir)
            if path == paths.first
              found = true
              break
            end
            @earlier_candidates << path
          end
          break if found
        end
        @dynamic_requires << edge unless found
      end
    end

    private def prepare_watched_source_digests
      temp_root = File.expand_path(Dir.tempdir)
      temp_prefix = temp_root.ends_with?(File::SEPARATOR) ? temp_root : "#{temp_root}#{File::SEPARATOR}"
      target = File.expand_path(@generation.target)
      stdlib_prefixes = @search_paths.compact_map do |dir|
        expanded = File.expand_path(dir)
        next unless File.file?(File.join(expanded, "prelude.cr"))
        next if expanded == temp_root || expanded.starts_with?(temp_prefix)
        prefix = expanded.ends_with?(File::SEPARATOR) ? expanded : "#{expanded}#{File::SEPARATOR}"
        next if target.starts_with?(prefix)
        prefix
      end
      @generation.each_source_digest do |file, digest|
        next if stdlib_prefixes.any? { |prefix| file.starts_with?(prefix) }
        @watched_source_digests << {file, digest}
      end
    end

    # Reuse the read buffer and OpenSSL context across the closure. Allocating
    # a new copy of every source for every cursor is expensive.
    def changed_inputs(external : Hash(String, String)) : Bool
      scratch = Bytes.new(16 * 1024)
      hex = Bytes.new(64)
      sha = Digest::SHA256.new
      stale = false
      @watched_source_digests.each do |(file, digest)|
        begin
          sha.reset
          File.open(file) do |input|
            input.read_buffering = false
            while (count = input.read(scratch)) > 0
              sha.update(scratch[0, count])
            end
          end
          sha.hexfinal(hex)
          next if hex == digest.to_slice
          external[file] = File.read(file) if includes?(file)
        rescue IO::Error
          external[file] = "" if includes?(file)
        end
        stale = true
      end
      stale
    end

    def inputs_match?(lib_path : String) : Bool
      return false unless @dependencies.all? { |file| @generation.source_digest(file) }
      resolver = Crystal::CrystalPath.for_project(lib_path)
      return false unless @search_paths == resolver.entries
      return false if @earlier_candidates.any? { |candidate| File.file?(candidate) }
      @dynamic_requires.all? { |name, from, paths| resolver.find(name, from) == paths }
    rescue IO::Error | Crystal::CrystalPath::NotFoundError
      false
    end

    def search_paths
      @search_paths.dup
    end

    def doc_versions
      @doc_versions.dup
    end

    def dependencies
      @dependencies.dup
    end

    def includes?(path : String)
      @dependencies.includes?(path)
    end

    def compiled_requires
      @compiled_requires.transform_values(&.dup)
    end

    def self.build(result : Crystal::Compiler::Result, root : String, dispatch : DiagnosticStore::DispatchSnapshot, mode : SnapshotMode, *, prepare_parent_caches : Bool = true)
      program = result.program
      dependencies = program.requires.dup
      target = program.filename.not_nil!
      dependencies << target
      imports = RequireGraph.compiled_imports(program)
      versions = {} of String => Int32
      closure = Digest::SHA256.hexdigest do |digest|
        dependencies.to_a.sort.each do |path|
          if doc = dispatch.doc_versions["file://#{path}"]?
            versions[path] = doc.version || 0
          end
          digest.update(path)
          digest.update("\0")
        end
      end
      generation = AnalysisGeneration.new(target, dispatch.flags.dup, closure, versions, Crystal::VERSION,
        dispatch.project_epoch, mode, program.source_digests.dup)
      index = Index.from_program(program, prepare_lookups: prepare_parent_caches)
      summary = Summary.from_result(result, prepare_lookups: prepare_parent_caches)
      calls = ProjectCallDiagnostics.new(program)
      if mode.full_semantic?
        sites, edges = CompiledSiteIndex.from_result_with_edges(result, root, index)
        detached = DetachedSnapshot.from_index(generation, index, resolved_edges: edges.edges)
      else
        sites = CompiledSiteIndex.new
        edges = nil
        detached = DetachedSnapshot.new(generation)
      end
      resolutions = program.recorded_requires.map_with_index do |edge, i|
        # Non-relative requires search the same paths from every file.
        from = edge.relative_to if edge.filename.starts_with?('.')
        {edge.filename, from, program.resolved_requires[i]}
      end.uniq
      new(generation, dependencies, imports, index, summary, calls, detached, edges, dispatch.id,
        sites, program.crystal_path.entries, dispatch.doc_versions, resolutions, prepare_parent_caches: prepare_parent_caches)
    end
  end
end

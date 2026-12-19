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

    {% unless flag?(:win32) %}
      private record VerifiedStat,
        dev : UInt64, ino : UInt64, mode : UInt32, nlink : UInt64, size : Int64,
        mtime_sec : Int64, mtime_nsec : Int64, ctime_sec : Int64, ctime_nsec : Int64

      private RACY_MARGIN_SECS = 2_i64

      private def self.from_stat(st : LibC::Stat) : VerifiedStat
        {% if flag?(:darwin) %}
          mt, ct = st.st_mtimespec, st.st_ctimespec
        {% else %}
          mt, ct = st.st_mtim, st.st_ctim
        {% end %}
        VerifiedStat.new(
          st.st_dev.to_u64, st.st_ino.to_u64, st.st_mode.to_u32, st.st_nlink.to_u64, st.st_size.to_i64,
          mt.tv_sec.to_i64, mt.tv_nsec.to_i64, ct.tv_sec.to_i64, ct.tv_nsec.to_i64,
        )
      end

      protected def self.stat_path(path : String) : VerifiedStat?
        return if path.includes?('\0')
        st = uninitialized LibC::Stat
        return unless LibC.stat(path, pointerof(st)) == 0
        from_stat(st)
      end

      protected def self.fstat_fd(fd : Int32) : VerifiedStat?
        st = uninitialized LibC::Stat
        return unless LibC.fstat(fd, pointerof(st)) == 0
        from_stat(st)
      end

      protected def self.lstat_exists?(path : String) : Bool
        return true if path.includes?('\0')
        st = uninitialized LibC::Stat
        LibC.lstat(path, pointerof(st)) == 0
      end

      protected def self.cacheable_stat?(st : VerifiedStat, now_sec : Int64) : Bool
        st.ctime_sec <= now_sec - RACY_MARGIN_SECS && st.mtime_sec <= now_sec - RACY_MARGIN_SECS
      end

      @verified_files = [] of VerifiedStat?
      @verified_dirs : Array(Tuple(String, VerifiedStat))? = nil
      @verified_lock = Mutex.new
    {% end %}

    @earlier_candidates = {} of String => Set(String)
    @dynamic_requires = Resolutions.new
    @digest_entries : Array(Tuple(String, Bytes, Bool))
    @all_deps_digested : Bool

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
      @search_paths = @search_paths.map { |path| File.expand_path(path) }
      @doc_versions = @doc_versions.dup
      @generation = @generation.clone
      @dependencies = @dependencies.dup
      @compiled_requires = @compiled_requires.transform_values(&.dup)
      entries = [] of Tuple(String, Bytes, Bool)
      @generation.each_source_digest do |file, digest|
        entries << {file, digest.to_slice, @dependencies.includes?(file)}
      end
      @digest_entries = entries
      @all_deps_digested = @dependencies.all? { |file| !@generation.source_digest(file).nil? }
      {% unless flag?(:win32) %}
        @verified_files = Array(VerifiedStat?).new(entries.size, nil)
      {% end %}
      prepare_require_checks if prepare_parent_caches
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
            (@earlier_candidates[File.dirname(path)] ||= Set(String).new) << path
          end
          break if found
        end
        @dynamic_requires << edge unless found
      end
    end

    # Validate every recorded input against its snapshot digest. On POSIX, once
    # a regular file's bytes match and its kernel-maintained ctime and mtime
    # are strictly older than the racy-timestamp margin, repeat checks reuse
    # its full stat identity (dev, ino, mode, nlink, size, mtime, ctime) so a
    # same-size, same-mtime rewrite or unlink still forces a full SHA-256 read.
    def changed_inputs(external : Hash(String, String)?, *, macro_only = false, overlays : Hash(String, String)? = nil) : Bool
      {% if flag?(:win32) %}
        changed_inputs_full(external, macro_only: macro_only, overlays: overlays)
      {% else %}
        changed_inputs_posix(external, macro_only: macro_only, overlays: overlays)
      {% end %}
    end

    {% if flag?(:win32) %}
      private def changed_inputs_full(external : Hash(String, String)?, *, macro_only : Bool, overlays : Hash(String, String)?) : Bool
        scratch = Bytes.new(16 * 1024)
        hex = Bytes.new(64)
        sha = Digest::SHA256.new
        stale = false
        @digest_entries.each do |file, digest, is_dep|
          next if macro_only && is_dep
          begin
            sha.reset
            File.open(file) do |input|
              input.read_buffering = false
              while (count = input.read(scratch)) > 0
                sha.update(scratch[0, count])
              end
            end
            sha.hexfinal(hex)
            next if hex == digest
            # Never exempt an unreadable input or a non-source macro dependency.
            next if overlays && is_dep && file.ends_with?(".cr") && (live = overlays[file]?) && hex == live.to_slice
            external[file] = File.read(file) if external && is_dep
          rescue IO::Error
            external[file] = "" if external && is_dep
          end
          return true unless external
          stale = true
        end
        stale
      end
    {% else %}
      private def changed_inputs_posix(external : Hash(String, String)?, *, macro_only : Bool, overlays : Hash(String, String)?) : Bool
        scratch : Bytes? = nil
        hex : Bytes? = nil
        sha : Digest::SHA256? = nil
        stale = false
        cached = @verified_lock.synchronize { @verified_files }
        updates : Array(Tuple(Int32, VerifiedStat?))? = nil
        now_sec = Time.utc.to_unix
        begin
          @digest_entries.each_with_index do |(file, digest, is_dep), i|
            next if macro_only && is_dep
            before = ProjectSnapshot.stat_path(file)
            prev = cached[i]
            next if before && prev && prev == before
            begin
              buf = scratch ||= Bytes.new(16 * 1024)
              out_hex = hex ||= Bytes.new(64)
              hasher = (sha ||= Digest::SHA256.new)
              hasher.reset
              after : VerifiedStat? = nil
              File.open(file) do |input|
                input.read_buffering = false
                while (count = input.read(buf)) > 0
                  hasher.update(buf[0, count])
                end
                after = ProjectSnapshot.fstat_fd(input.fd)
              end
              hasher.hexfinal(out_hex)
              if out_hex == digest
                if before && after && before == after && (after.mode & LibC::S_IFMT) == LibC::S_IFREG &&
                   ProjectSnapshot.cacheable_stat?(after, now_sec)
                  (updates ||= [] of Tuple(Int32, VerifiedStat?)) << {i, after} unless prev == after
                elsif prev
                  (updates ||= [] of Tuple(Int32, VerifiedStat?)) << {i, nil}
                end
                next
              end
              (updates ||= [] of Tuple(Int32, VerifiedStat?)) << {i, nil} if prev
              # Never exempt an unreadable input or a non-source macro dependency.
              next if overlays && is_dep && file.ends_with?(".cr") && (live = overlays[file]?) && out_hex == live.to_slice
              external[file] = File.read(file) if external && is_dep
            rescue IO::Error
              (updates ||= [] of Tuple(Int32, VerifiedStat?)) << {i, nil} if prev
              external[file] = "" if external && is_dep
            end
            return true unless external
            stale = true
          end
        ensure
          if pending = updates
            @verified_lock.synchronize do
              copy = @verified_files.dup
              pending.each { |idx, val| copy[idx] = val }
              @verified_files = copy
            end
          end
        end
        stale
      end
    {% end %}

    # An editor-only file can win an earlier require candidate or join a
    # glob before the filesystem check can see it.
    def additional_input?(path : String) : Bool
      return true if @earlier_candidates[File.dirname(path)]?.try(&.includes?(path))
      @dynamic_requires.any? do |name, from, _|
        next false unless name.ends_with?('*')
        roots = from ? [File.dirname(from)] : @search_paths
        roots.any? do |root|
          dir = File.expand_path(File.dirname(name), dir: root)
          name.ends_with?("**") ? path.starts_with?(Utils.directory_prefix(dir)) : File.dirname(path) == dir
        end
      end
    end

    {% unless flag?(:win32) %}
      private def record_missing_or_existing_dir(dir : String, dirs : Set(String)) : Bool
        current = dir
        loop do
          if Dir.exists?(current)
            dirs << current
            return true
          end
          return false if ProjectSnapshot.lstat_exists?(current)
          parent = File.dirname(current)
          return false if parent == current
          current = parent
        end
      end

      private def record_dir_tree(base : String, dirs : Set(String), *, recursive : Bool) : Bool
        return record_missing_or_existing_dir(base, dirs) unless Dir.exists?(base)
        seen = Set(String).new
        pending = [base]
        while current = pending.pop?
          next unless seen.add?(current)
          dirs << current
          Dir.each_child(current) do |child|
            path = File.join(current, child)
            return false if path.includes?('\0')
            st = uninitialized LibC::Stat
            return false unless LibC.lstat(path, pointerof(st)) == 0
            kind = st.st_mode & LibC::S_IFMT
            return false if kind == LibC::S_IFLNK
            pending << path if recursive && kind == LibC::S_IFDIR
          end
        end
        true
      rescue IO::Error
        false
      end
    {% end %}

    def inputs_match?(lib_path : String) : Bool
      return false unless @all_deps_digested
      resolver = Crystal::CrystalPath.for_project(lib_path)
      return false unless @search_paths == resolver.entries
      {% unless flag?(:win32) %}
        if watched = @verified_lock.synchronize { @verified_dirs }
          return true if watched.all? { |path, expected| ProjectSnapshot.stat_path(path) == expected }
          @verified_lock.synchronize { @verified_dirs = nil }
        end
        now_sec = Time.utc.to_unix
        dirs = Set(String).new
        cacheable = true
      {% end %}
      @earlier_candidates.each do |dir, candidates|
        exists = Dir.exists?(dir)
        {% unless flag?(:win32) %}
          if cacheable
            if exists
              dirs << dir
            else
              cacheable = record_missing_or_existing_dir(dir, dirs)
            end
          end
        {% end %}
        next if !exists
        candidates.each do |candidate|
          return false if File.file?(candidate)
          {% unless flag?(:win32) %}
            cacheable = false if cacheable && ProjectSnapshot.lstat_exists?(candidate)
          {% end %}
        end
      end
      @dynamic_requires.each do |name, from, paths|
        return false unless resolver.find(name, from) == paths
        {% unless flag?(:win32) %}
          next unless cacheable
          unless name.ends_with?('*')
            cacheable = false
            next
          end
          roots = from ? [File.dirname(from)] : @search_paths
          recursive = name.ends_with?("**")
          roots.each do |root|
            base = File.expand_path(File.dirname(name), dir: root)
            cacheable = record_dir_tree(base, dirs, recursive: recursive)
            break unless cacheable
          end
        {% end %}
      end
      {% unless flag?(:win32) %}
        if cacheable
          watched = Array(Tuple(String, VerifiedStat)).new(dirs.size)
          dirs.each do |dir|
            st = ProjectSnapshot.stat_path(dir)
            if st && (st.mode & LibC::S_IFMT) == LibC::S_IFDIR && ProjectSnapshot.cacheable_stat?(st, now_sec)
              watched << {dir, st}
            else
              cacheable = false
              break
            end
          end
          @verified_lock.synchronize { @verified_dirs = cacheable ? watched : nil }
        else
          @verified_lock.synchronize { @verified_dirs = nil }
        end
      {% end %}
      true
    rescue IO::Error | Crystal::CrystalPath::NotFoundError
      {% unless flag?(:win32) %}
        @verified_lock.synchronize { @verified_dirs = nil }
      {% end %}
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

    def dependencies_equal?(other : Set(String)) : Bool
      @dependencies == other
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
          if doc = dispatch.doc_versions[Utils.path_to_uri(path)]?
            versions[path] = doc.version || 0
          end
          digest.update(path)
          digest.update("\0")
        end
      end
      generation = AnalysisGeneration.new(target, dispatch.flags.dup, closure, versions, Crystal::VERSION,
        dispatch.project_epoch, mode, program.source_digests.dup)
      extraction = SnapshotExtraction.new
      index = Index.from_program(program, prepare_lookups: prepare_parent_caches, extraction: extraction)
      summary = Summary.from_result(result, prepare_lookups: prepare_parent_caches, extraction: extraction)
      calls = ProjectCallDiagnostics.new(program)
      if mode.full_semantic?
        sites, edges = CompiledSiteIndex.from_result_with_edges(result, root, index, extraction)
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

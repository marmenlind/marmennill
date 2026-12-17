require "digest/crc32"
require "digest/sha256"
require "../version"
require "../cache_paths"
require "../project"
require "./snapshot_codec"

module Marmennill::Lightweight::SnapshotCache
  MAGIC            = "MSNP"
  FORMAT_VERSION   = 5_u16
  HEADER_SIZE      =    54
  MAX_CACHED_FILES =    16
  TMP_STALE_AGE    = 1.hour
  FORMAT           = IO::ByteFormat::LittleEndian

  enum RestoreKind
    ExactHit
    WarmStale
  end

  record DiskMeta,
    crystal_version : String,
    marmennill_version : String,
    snapshot_magic : String,
    project_root : String,
    entry_point : String,
    entry_kind : String,
    flags : Array(String),
    lib_path : String,
    crystal_path : String?,
    shard_yaml_sha256 : String?,
    shard_lock_sha256 : String?,
    outcome : CompileOutcome,
    fingerprint_data : Project::CompileFingerprintData,
    body_seeds : BodySeeds do
    include SnapshotCodec::Value
  end

  record Restored,
    kind : RestoreKind,
    snapshot : ProjectSnapshot,
    fingerprint : Project::CompileFingerprint?,
    macro_env : Hash(String, String?)?,
    macro_file_exists : Hash(String, Bool),
    cache_path : String,
    snapshot_bytes : Int64,
    body_seeds : BodySeeds

  record LoadResult, report : CacheStatus, restored : Restored? = nil do
    delegate status, issue, message, to: report
  end

  class Incompatible < Exception
  end

  def self.enabled? : Bool
    ENV["MARMENNILL_SNAPSHOT_CACHE"]? != "0"
  end

  def self.store_dir : String?
    if raw = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
      return nil if raw.empty?
      return File.expand_path(raw)
    end
    CachePaths.root_dir.try { |dir| File.expand_path(File.join(dir, "snapshots")) }
  rescue
    nil
  end

  def self.cache_path(project_root : String, config : Project::Configuration, *, dir : String? = store_dir) : String?
    return unless dir
    return unless entry = config.entry_point
    expanded_root = File.expand_path(project_root)
    expanded_entry = File.expand_path(Utils.uri_to_path(entry))
    key = Digest::SHA256.hexdigest do |digest|
      digest.update(Crystal::VERSION)
      digest.update("\0")
      digest.update(Marmennill::VERSION)
      digest.update("\0")
      digest.update(SnapshotCodec::MAGIC)
      digest.update("\0")
      digest.update(expanded_root)
      digest.update("\0")
      digest.update(expanded_entry)
      digest.update("\0")
      config.flags.each do |flag|
        digest.update(flag)
        digest.update("\0")
      end
    end
    File.join(dir, "snap-#{key[0, 24]}.bin")
  rescue
    nil
  end

  private def self.encode_meta(meta : DiskMeta, budget) : Bytes
    writer = SnapshotCodec::Writer.new(budget: budget, code: "cache_metadata_too_large", stage: "cache_save", data_capacity: 16 * 1024, string_capacity: 256)
    writer.table("disk_meta", 1) { writer.write(meta, DiskMeta) }
    io = IO::Memory.new(32 * 1024)
    writer.finish(io)
    io.to_slice
  end

  private def self.decode_meta(bytes : Bytes, budget) : DiskMeta
    io = IO::Memory.new(bytes)
    reader = SnapshotCodec::Reader.new(io, budget: budget, current: true)
    meta = reader.read(DiskMeta)
    reader.finish("Trailing snapshot meta data")
    meta
  end

  private def self.checksums(meta_bytes : Bytes, snap_bytes : Bytes) : {UInt32, Bytes}
    crc = Digest::CRC32.checksum(meta_bytes)
    crc = Digest::CRC32.update(snap_bytes, crc)
    sha = Digest::SHA256.new
    sha.update(meta_bytes)
    sha.update(snap_bytes)
    {crc, sha.final}
  end

  private def self.prune_store(dir : String, keep_path : String) : Nil
    now = Time.utc
    snaps = [] of {Time, String}
    Dir.each_child(dir) do |entry|
      full = File.join(dir, entry)
      info = File.info?(full)
      next unless info && info.file?
      if entry.starts_with?("snap-") && entry.includes?(".bin.tmp.")
        File.delete?(full) if now - info.modification_time > TMP_STALE_AGE
      elsif entry.starts_with?("snap-") && entry.ends_with?(".bin") && full != keep_path
        snaps << {info.modification_time, full}
      end
    end
    excess = snaps.size + 1 - MAX_CACHED_FILES
    return if excess <= 0
    snaps.sort_by(&.[0]).first(excess).each { |(_, old_path)| File.delete?(old_path) }
  rescue IO::Error
  end

  private def self.consistent?(snapshot, entry, config, data) : Bool
    generation = snapshot.generation
    generation.mode.full_semantic? &&
      generation.compiler_version == Crystal::VERSION &&
      generation.target == Utils.uri_to_path(entry) &&
      generation.flags == config.flags &&
      snapshot.search_paths == data.search_paths &&
      generation.source_digests == data.digests &&
      data.recorded_requires.size == data.resolved_requires.size &&
      snapshot.dependencies == data.dependencies.to_set.add(generation.target) &&
      snapshot.dependencies.all? { |file| data.digests.has_key?(file) }
  end

  def self.save(
    project_root : String,
    config : Project::Configuration,
    outcome : CompileOutcome,
    snapshot : ProjectSnapshot,
    fingerprint_data : Project::CompileFingerprintData,
    *,
    snapshot_bytes : Bytes? = nil,
    body_seeds : BodySeeds? = nil,
    current : (-> Bool)? = nil,
    dir : String? = store_dir,
  ) : CacheStatus
    path = cache_path(project_root, config, dir: dir)
    unless enabled? && (store = dir)
      return CacheStatus.failure("disabled", SnapshotIssue.new("cache_disabled", "cache_save", "Snapshot cache disabled."), path)
    end
    unless path && outcome.complete_semantic? && config.shard_yaml_sha256 && (entry = config.entry_point) &&
           consistent?(snapshot, entry, config, fingerprint_data)
      return CacheStatus.new("skipped", "No reusable full snapshot.", path)
    end
    return superseded(path) if current && !current.call
    limits = config.limits
    if snap_slice = snapshot_bytes
      if snap_slice.size > limits.snapshot_bytes
        raise SnapshotError.new(SnapshotIssue.size("cache_snapshot_too_large", "cache_save", snap_slice.size, limits.snapshot_bytes))
      end
      return CacheStatus.new("skipped", "Empty snapshot.", path) if snap_slice.empty?
      body_seeds ||= snapshot.serialized_stats(limits.snapshot_bytes).body_seeds
    else
      io = IO::Memory.new
      body_seeds = snapshot.serialize(io, limits.snapshot_bytes).body_seeds
      snap_slice = io.to_slice
    end

    meta = DiskMeta.new(
      Crystal::VERSION,
      Marmennill::VERSION,
      SnapshotCodec::MAGIC,
      File.expand_path(project_root),
      File.expand_path(Utils.uri_to_path(entry)),
      config.kind.to_s,
      config.flags.dup,
      File.expand_path(config.lib_path),
      Crystal::CrystalPath.normalized_path,
      config.shard_yaml_sha256,
      config.shard_lock_sha256,
      outcome,
      fingerprint_data,
      body_seeds.not_nil!,
    )
    meta_bytes = encode_meta(meta, limits.metadata_bytes)

    crc, sha256 = checksums(meta_bytes, snap_slice)
    Dir.mkdir_p(store)
    File.open(File.join(store, ".lock"), "a+") do |lock|
      lock.flock_exclusive do
        # An older writer can finish encoding after a newer publication.
        return superseded(path) if current && !current.call
        CachePaths.write_atomic(path) do |io|
          io << MAGIC
          io.write_bytes(FORMAT_VERSION, FORMAT)
          io.write_bytes(meta_bytes.size.to_u32, FORMAT)
          io.write_bytes(snap_slice.size.to_u64, FORMAT)
          io.write_bytes(crc, FORMAT)
          io.write(sha256)
          io.write(meta_bytes)
          io.write(snap_slice)
        end
        prune_store(store, path)
      end
    end
    CacheStatus.new("saved", "Saved snapshot.", path)
  rescue ex : SnapshotError
    issue = ex.issue
    code = issue.code == "snapshot_too_large" ? "cache_snapshot_too_large" : issue.code
    CacheStatus.failure("oversize", issue.copy_with(code: code, stage: "cache_save", limit_source: config.limit_source), path)
  rescue ex
    CacheStatus.failure("io_error", SnapshotIssue.new("cache_io_error", "cache_save", "Could not save snapshot: #{ex.message}"), path)
  end

  def self.superseded(path)
    CacheStatus.new("superseded", "A newer generation replaced this save.", path)
  end

  # Writers publish by atomic rename. Validate lengths against the same
  # open file that provides the bytes, before allocating either section.
  private def self.read_entry(file, info, limits)
    header = Bytes.new(HEADER_SIZE)
    file.read_fully(header)
    io = IO::Memory.new(header)
    raise ArgumentError.new("Invalid disk snapshot header") unless io.read_string(4) == MAGIC
    version = io.read_bytes(UInt16, FORMAT)
    raise Incompatible.new("Expected MSNP #{FORMAT_VERSION}, found #{version}.") unless version == FORMAT_VERSION
    meta_len = io.read_bytes(UInt32, FORMAT)
    snap_len = io.read_bytes(UInt64, FORMAT)
    if meta_len == 0 || snap_len == 0 || snap_len > Int64::MAX ||
       HEADER_SIZE.to_u64 + meta_len + snap_len != info.size.to_u64
      raise ArgumentError.new("Invalid disk snapshot size")
    end
    if meta_len > limits.metadata_bytes
      raise SnapshotError.new(SnapshotIssue.size("cache_metadata_too_large", "cache_load", meta_len, limits.metadata_bytes, limits.source))
    end
    if snap_len > limits.snapshot_bytes
      raise SnapshotError.new(SnapshotIssue.size("cache_snapshot_too_large", "cache_load", snap_len, limits.snapshot_bytes, limits.source))
    end
    raise ArgumentError.new("Invalid disk snapshot size") if info.size > Int32::MAX
    expected_crc = io.read_bytes(UInt32, FORMAT)
    expected_sha = io.peek
    length = (info.size - HEADER_SIZE).to_i
    bytes = Bytes.new(GC.malloc_atomic(length).as(UInt8*), length)
    file.read_fully(bytes)
    meta, snap = bytes[0, meta_len], bytes[meta_len.to_i..]
    crc, sha = checksums(meta, snap)
    raise ArgumentError.new("Invalid disk snapshot checksum") unless crc == expected_crc && sha == expected_sha
    {meta, snap}.each do |section|
      if section.size >= 5 && section[0, 4] == "MPRJ".to_slice && section[4] != SnapshotCodec::VERSION
        raise Incompatible.new("Expected MPRJ #{SnapshotCodec::VERSION}, found #{section[4]}.")
      end
    end
    {meta, snap}
  end

  # Validation yields while decoding. Never unlink another writer's replacement.
  private def self.discard(path, store, info, cancel)
    File.open(File.join(store, ".lock"), "a+") do |lock|
      lock.flock_exclusive do
        if (current = File.info?(path)) && current.same_file?(info) &&
           current.size == info.size && current.modification_time == info.modification_time
          File.delete?(path) unless cancel.try(&.closed?)
        end
      end
    end
  rescue IO::Error
  end

  def self.load(
    project_root : String,
    config : Project::Configuration,
    *,
    epoch : UInt64,
    snapshot_id : UInt64 = ProjectSnapshot.next_id,
    dir : String? = store_dir,
    cancel : Channel(Nil)? = nil,
    read_only : Bool = false,
  ) : LoadResult
    path = cache_path(project_root, config, dir: dir)
    unless enabled? && (store = dir)
      return LoadResult.new(CacheStatus.failure("disabled", SnapshotIssue.new("cache_disabled", "cache_load", "Snapshot cache disabled."), path))
    end
    miss = LoadResult.new(CacheStatus.new("miss", "No cached snapshot.", path))
    return miss unless path && config.shard_yaml_sha256 && (entry = config.entry_point) && !cancel.try(&.closed?)
    info = nil
    meta_bytes, snap_bytes = File.open(path) do |file|
      info = file.info
      read_entry(file, info, config.limits)
    end
    meta = decode_meta(meta_bytes, config.limits.metadata_bytes)
    expanded_root = File.expand_path(project_root)
    expanded_entry = File.expand_path(Utils.uri_to_path(entry))
    expanded_lib = File.expand_path(config.lib_path)
    raise Incompatible.new("Snapshot configuration changed.") unless meta.crystal_version == Crystal::VERSION &&
                                                                     meta.marmennill_version == Marmennill::VERSION &&
                                                                     meta.snapshot_magic == SnapshotCodec::MAGIC &&
                                                                     meta.outcome.complete_semantic? &&
                                                                     meta.project_root == expanded_root &&
                                                                     meta.entry_point == expanded_entry &&
                                                                     meta.entry_kind == config.kind.to_s &&
                                                                     meta.flags == config.flags &&
                                                                     meta.lib_path == expanded_lib &&
                                                                     meta.crystal_path == Crystal::CrystalPath.normalized_path &&
                                                                     meta.shard_yaml_sha256 == config.shard_yaml_sha256 &&
                                                                     meta.shard_lock_sha256 == config.shard_lock_sha256

    raise Incompatible.new("Crystal search paths changed.") unless Crystal::CrystalPath.for_project(config.lib_path).entries == meta.fingerprint_data.search_paths

    snapshot = ProjectSnapshot.deserialize(
      IO::Memory.new(snap_bytes),
      cancel: cancel,
      override_id: snapshot_id,
      override_epoch: epoch,
      clear_doc_versions: true,
      defer_tables: true,
      budget: config.limits.snapshot_bytes,
    )
    raise Incompatible.new("Snapshot inputs changed.") unless consistent?(snapshot, entry, config, meta.fingerprint_data)

    fingerprint = Project::CompileFingerprint.from_data(meta.outcome, config, meta.fingerprint_data)
    exact_hit = fingerprint.matches?(config)
    seeds = meta.body_seeds
    # Refresh a previously exact entry once the full seed table fits.
    if seeds.status == "omitted_size_limit" && seeds.bytes <= config.limits.snapshot_bytes - snap_bytes.size
      exact_hit = false
    end
    macro_env = meta.fingerprint_data.macro_env if exact_hit || fingerprint.macro_inputs_match?
    return miss if cancel.try(&.closed?)
    kind = exact_hit ? RestoreKind::ExactHit : RestoreKind::WarmStale
    restored = Restored.new(kind, snapshot, exact_hit ? fingerprint : nil, macro_env, meta.fingerprint_data.macro_file_exists, path,
      snap_bytes.size.to_i64, seeds)
    LoadResult.new(CacheStatus.new(exact_hit ? "exact" : "warm_stale", "Loaded snapshot.", path), restored)
  rescue File::NotFoundError | SnapshotCodec::CancelledError
    LoadResult.new(CacheStatus.new("miss", "No cached snapshot.", path))
  rescue ex : Incompatible
    LoadResult.new(CacheStatus.failure("incompatible", SnapshotIssue.new("cache_incompatible", "cache_load", ex.message.not_nil!), path))
  rescue ex : ArgumentError | IO::EOFError | OverflowError | IndexError
    if ex.is_a?(SnapshotError) && (ex.issue.stage == "cache_load" || ex.issue.code == "collection_too_large")
      issue = ex.issue.copy_with(stage: "cache_load", limit_source: config.limit_source)
      return LoadResult.new(CacheStatus.failure("oversize", issue, path))
    end
    discard(path, store, info, cancel) if !read_only && !cancel.try(&.closed?) && path && store && info
    LoadResult.new(CacheStatus.failure("corrupt", SnapshotIssue.new("cache_corrupt", "cache_load", "Cached snapshot invalid: #{ex.message}"), path))
  rescue ex
    LoadResult.new(CacheStatus.failure("io_error", SnapshotIssue.new("cache_io_error", "cache_load", "Could not load snapshot: #{ex.message}"), path))
  end
end

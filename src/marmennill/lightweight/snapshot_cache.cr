require "digest/crc32"
require "digest/sha256"
require "../version"
require "../cache_paths"
require "../project"
require "./snapshot_codec"

module Marmennill::Lightweight::SnapshotCache
  MAGIC              = "MSNP"
  FORMAT_VERSION     = 3_u16
  HEADER_SIZE        =    54
  MAX_META_BYTES     = 16_u32 * 1024 * 1024
  MAX_SNAPSHOT_BYTES = 64_u64 * 1024 * 1024
  MAX_CACHED_FILES   = 16
  TMP_STALE_AGE      = 1.hour
  FORMAT             = IO::ByteFormat::LittleEndian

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
    fingerprint_data : Project::CompileFingerprintData do
    include SnapshotCodec::Value
  end

  record Restored,
    kind : RestoreKind,
    snapshot : ProjectSnapshot,
    fingerprint : Project::CompileFingerprint?,
    macro_env : Hash(String, String?)?,
    macro_file_exists : Hash(String, Bool),
    cache_path : String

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

  private def self.encode_meta(meta : DiskMeta) : Bytes
    writer = SnapshotCodec::Writer.new(pool_capacity: 8 * 1024, data_capacity: 16 * 1024, string_capacity: 256)
    writer.table("disk_meta", 1) { writer.write(meta, DiskMeta) }
    io = IO::Memory.new(32 * 1024)
    writer.finish(io)
    io.to_slice
  end

  private def self.decode_meta(bytes : Bytes) : DiskMeta
    io = IO::Memory.new(bytes)
    reader = SnapshotCodec::Reader.new(io)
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
    current : (-> Bool)? = nil,
    dir : String? = store_dir,
  ) : Bool
    return false unless enabled? && outcome.complete_semantic? && config.shard_yaml_sha256
    return false unless entry = config.entry_point
    return false unless consistent?(snapshot, entry, config, fingerprint_data)
    return false unless path = cache_path(project_root, config, dir: dir)
    store = dir || return false

    snap_slice = snapshot_bytes || begin
      io = IO::Memory.new(16 * 1024 * 1024)
      snapshot.serialize(io)
      io.to_slice
    end
    return false if snap_slice.empty? || snap_slice.size.to_u64 > MAX_SNAPSHOT_BYTES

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
    )
    meta_bytes = encode_meta(meta)
    return false if meta_bytes.size.to_u32 > MAX_META_BYTES

    crc, sha256 = checksums(meta_bytes, snap_slice)
    Dir.mkdir_p(store)
    File.open(File.join(store, ".lock"), "a+") do |lock|
      lock.flock_exclusive do
        # An older writer can finish encoding after a newer publication.
        return false if current && !current.call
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
    true
  rescue ex : IO::Error | ArgumentError
    LSP::Log.debug(exception: ex) { "[snapshot-cache] save failed: #{ex.message}" }
    false
  end

  private def self.read_entry(path, store, read_only)
    # Writers use atomic replacement. A doctor probe can read the open
    # file without creating a lock or removing a corrupt entry.
    return read_bytes(path) if read_only
    File.open(File.join(store, ".lock"), "a+") do |lock|
      lock.flock_shared { read_bytes(path) }
    end
  end

  private def self.read_bytes(path)
    File.open(path) do |file|
      info = file.info
      max_bytes = HEADER_SIZE + MAX_META_BYTES + MAX_SNAPSHOT_BYTES
      return {info, Bytes.empty} unless info.size.in?(HEADER_SIZE..max_bytes)
      # read_fully fills the entire private buffer or raises. Avoid
      # zero-filling a second copy of the snapshot's worth of bytes.
      bytes = Bytes.new(GC.malloc_atomic(info.size).as(UInt8*), info.size.to_i)
      file.read_fully(bytes)
      {info, bytes}
    end
  end

  # Validation yields while decoding. Never unlink another writer's replacement.
  private def self.discard(path, store, info)
    File.open(File.join(store, ".lock"), "a+") do |lock|
      lock.flock_exclusive do
        if (current = File.info?(path)) && current.same_file?(info) &&
           current.size == info.size && current.modification_time == info.modification_time
          File.delete?(path)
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
  ) : Restored?
    return unless enabled? && config.shard_yaml_sha256 && !cancel.try(&.closed?)
    return unless entry = config.entry_point
    return unless path = cache_path(project_root, config, dir: dir)
    store = dir || return
    return unless File.file?(path)

    info, raw = read_entry(path, store, read_only)
    io = IO::Memory.new(raw)
    unless io.read_string(MAGIC.bytesize) == MAGIC && io.read_bytes(UInt16, FORMAT) == FORMAT_VERSION
      raise ArgumentError.new("Invalid disk snapshot header")
    end
    meta_len = io.read_bytes(UInt32, FORMAT)
    snap_len = io.read_bytes(UInt64, FORMAT)
    expected_crc = io.read_bytes(UInt32, FORMAT)
    expected_sha = Bytes.new(32)
    io.read_fully(expected_sha)
    if meta_len == 0 || meta_len > MAX_META_BYTES || snap_len == 0 || snap_len > MAX_SNAPSHOT_BYTES ||
       io.pos.to_u64 + meta_len.to_u64 + snap_len != raw.size.to_u64
      raise ArgumentError.new("Invalid disk snapshot size")
    end

    meta_bytes = raw[io.pos, meta_len]
    snap_bytes = raw[io.pos + meta_len.to_i, snap_len.to_i]
    crc, sha256 = checksums(meta_bytes, snap_bytes)
    raise ArgumentError.new("Invalid disk snapshot checksum") unless crc == expected_crc && sha256 == expected_sha

    meta = decode_meta(meta_bytes)
    expanded_root = File.expand_path(project_root)
    expanded_entry = File.expand_path(Utils.uri_to_path(entry))
    expanded_lib = File.expand_path(config.lib_path)
    return unless meta.crystal_version == Crystal::VERSION &&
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

    return unless Crystal::CrystalPath.for_project(config.lib_path).entries == meta.fingerprint_data.search_paths

    snapshot = ProjectSnapshot.deserialize(
      IO::Memory.new(snap_bytes),
      cancel: cancel,
      override_id: snapshot_id,
      override_epoch: epoch,
      clear_doc_versions: true,
      defer_tables: true,
    )
    return unless consistent?(snapshot, entry, config, meta.fingerprint_data)

    fingerprint = Project::CompileFingerprint.from_data(meta.outcome, config, meta.fingerprint_data)
    exact_hit = fingerprint.matches?(config)
    macro_env = meta.fingerprint_data.macro_env if exact_hit || fingerprint.macro_inputs_match?
    return if cancel.try(&.closed?)
    kind = exact_hit ? RestoreKind::ExactHit : RestoreKind::WarmStale
    Restored.new(kind, snapshot, exact_hit ? fingerprint : nil, macro_env, meta.fingerprint_data.macro_file_exists, path)
  rescue SnapshotCodec::CancelledError
    nil
  rescue ex : ArgumentError | IO::EOFError
    discard(path, store, info) if !read_only && path && store && info
    LSP::Log.debug(exception: ex) { "[snapshot-cache] discarded corrupt cache: #{ex.message}" }
    nil
  rescue ex : IO::Error
    LSP::Log.debug(exception: ex) { "[snapshot-cache] read failed: #{ex.message}" }
    nil
  end
end

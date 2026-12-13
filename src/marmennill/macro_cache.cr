require "file_utils"
require "json"
require "random/secure"

module Marmennill::MacroCache
  record SnapshotEntry, mtime : Time, size : UInt64

  def self.store_dir : String?
    base = ENV["XDG_CACHE_HOME"]? ||
           (ENV["HOME"]?.try { |home| File.join(home, ".cache") }) ||
           ENV["LOCALAPPDATA"]? ||
           Dir.tempdir
    File.expand_path(File.join(base, "marmennill", "macro-cache"))
  rescue
    nil
  end

  private def self.fallback_seed_dir : String?
    return unless raw = ENV["CRYSTAL_CACHE_DIR"]?
    return if raw.empty?
    expanded = File.expand_path(raw)
    expanded if Dir.exists?(expanded)
  rescue
    nil
  end

  private def self.executable_name(dir : String) : String?
    {% if flag?(:win32) %}
      return "macro_run.exe" if File.file?(File.join(dir, "macro_run.exe"))
    {% end %}
    return "macro_run" if File.file?(File.join(dir, "macro_run"))
    nil
  end

  private def self.valid_bundle?(dir : String) : String?
    return unless exe = executable_name(dir)
    exe_path = File.join(dir, exe)
    rec_path = File.join(dir, "recorded_requires")
    req_path = File.join(dir, "requires")
    return unless (exe_info = File.info?(exe_path)) && exe_info.file? && exe_info.size > 0
    return unless File.file?(rec_path) && File.file?(req_path)
    JSON.parse(File.read(rec_path))
    JSON.parse(File.read(req_path))
    exe
  rescue IO::Error | JSON::ParseException
    nil
  end

  private def self.copy_bundle(src_dir : String, dst_dir : String, exe_name : String) : Bool
    Dir.mkdir_p(dst_dir)
    ["recorded_requires", "requires", exe_name].each do |name|
      src = File.join(src_dir, name)
      dst = File.join(dst_dir, name)
      File.copy(src, dst)
      {% unless flag?(:win32) %}
        File.chmod(dst, name == exe_name ? 0o755 : 0o644)
      {% end %}
    end
    true
  rescue IO::Error
    false
  end

  def self.seed(gen_cache : String, *, store : String? = store_dir, fallback : String? = fallback_seed_dir) : Hash(String, SnapshotEntry)
    seeded = {} of String => SnapshotEntry
    return seeded unless store
    begin
      Dir.mkdir_p(store)
      File.open(File.join(store, ".lock"), "a+") do |lock|
        lock.flock_shared do
          Dir.each_child(store) do |entry|
            next if entry.starts_with?('.')
            src = File.join(store, entry)
            next unless File.directory?(src) && (exe = valid_bundle?(src))
            dst = File.join(gen_cache, entry)
            next unless copy_bundle(src, dst, exe)
            if info = File.info?(File.join(dst, exe))
              seeded[entry] = SnapshotEntry.new(info.modification_time, info.size.to_u64)
            end
          end
        end
      end
      if fallback && fallback != store && File.expand_path(fallback) != File.expand_path(gen_cache)
        Dir.each_child(fallback) do |entry|
          next if entry.starts_with?('.') || seeded.has_key?(entry)
          src = File.join(fallback, entry)
          next unless File.directory?(src) && (exe = valid_bundle?(src))
          dst = File.join(gen_cache, entry)
          next if Dir.exists?(dst)
          # Read-only seed from pre-warmed CRYSTAL_CACHE_DIR; promotion writes into `store` only.
          copy_bundle(src, dst, exe)
        end
      end
    rescue IO::Error
    end
    seeded
  end

  def self.promote(gen_cache : String, seeded : Hash(String, SnapshotEntry), *, store : String? = store_dir) : Int32
    promoted = 0
    return promoted unless store && Dir.exists?(gen_cache)
    begin
      Dir.mkdir_p(store)
      File.open(File.join(store, ".lock"), "a+") do |lock|
        lock.flock_exclusive do
          Dir.each_child(gen_cache) do |entry|
            next if entry.starts_with?('.')
            src = File.join(gen_cache, entry)
            next unless File.directory?(src) && (exe = valid_bundle?(src))
            next unless info = File.info?(File.join(src, exe))
            if (prev = seeded[entry]?) && prev.mtime == info.modification_time && prev.size == info.size.to_u64
              next
            end
            tmp = File.join(store, ".tmp-#{entry}-#{Process.pid}-#{Random::Secure.hex(4)}")
            dst = File.join(store, entry)
            bak : String? = nil
            begin
              next unless copy_bundle(src, tmp, exe) && valid_bundle?(tmp)
              if File.exists?(dst)
                old = File.join(store, ".old-#{entry}-#{Process.pid}-#{Random::Secure.hex(4)}")
                File.rename(dst, old)
                bak = old
              end
              File.rename(tmp, dst)
              FileUtils.rm_rf(bak) if bak
              promoted += 1
            rescue
              if bak && !File.exists?(dst) && File.exists?(bak)
                File.rename(bak, dst) rescue nil
              end
              FileUtils.rm_rf(tmp) if File.exists?(tmp)
            end
          end
        end
      end
    rescue IO::Error
    end
    promoted
  end
end

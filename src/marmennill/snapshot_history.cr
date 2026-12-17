require "./cache_paths"
require "./snapshot_issue"
require "./version"

module Marmennill
  record SnapshotStatus, generation : UInt64 = 0_u64, last_failure : SnapshotIssue? = nil,
    snapshot_bytes : Int64? = nil, body_seeds : BodySeeds? = nil,
    cache_load : CacheStatus? = nil, cache_save : CacheStatus? = nil do
    def payload(limits)
      {lastFailure: last_failure.try(&.payload), snapshotBytes: snapshot_bytes,
       limitBytes: limits.snapshot_bytes, limitSource: limits.source,
       bodySeeds: body_seeds.try(&.payload), cacheLoad: cache_load.try(&.payload), cacheSave: cache_save.try(&.payload)}
    end

    def rows(limits)
      rows = ["Snapshot limit: #{limits.description}", "Body seeds: #{body_seeds.try(&.description) || "unavailable"}"]
      if bytes = snapshot_bytes
        rows << "Snapshot size: #{SnapshotLimits.size(bytes)}"
      end
      if load = cache_load
        rows << "Cache load: #{load.status} (#{load.message})"
      end
      if save = cache_save
        rows << "Cache save: #{save.status} (#{save.message})"
      end
      if issue = last_failure
        rows << "Last failure: #{issue.description}"
      end
      rows
    end
  end

  module SnapshotHistory
    private def self.path(root, config)
      return if ENV["MARMENNILL_SNAPSHOT_CACHE"]? == "0"
      return unless (dir = CachePaths.root_dir) && (target = config.entry_point)
      key = Digest::SHA256.hexdigest("#{root}\0#{target}")
      File.join(dir, "attempt-#{key[0, 24]}.json")
    end

    private def self.identity(config)
      Digest::SHA256.hexdigest({config.entry_point.to_s, config.kind.to_s, config.flags, config.lib_path}.to_json)
    end

    # Arbitrary compiler exceptions and stderr can contain source or secrets.
    # Persist generated limit messages and bounded, generic failure summaries.
    private def self.sanitized(issue : SnapshotIssue)
      if (observed = issue.observed_bytes) && (allowed = issue.allowed_bytes)
        return SnapshotIssue.size(issue.code, issue.stage, observed, allowed, issue.limit_source)
      end
      message = case issue.code
                when "worker_timeout"           then "Worker timed out."
                when "worker_exited"            then "Worker exited unexpectedly."
                when "worker_protocol_mismatch" then "Worker protocol mismatch. Check MARMENNILL_WORKER_BIN."
                else                                 "Full analysis failed. Check the server log for details."
                end
      issue.copy_with(message: message, action: nil)
    end

    def self.write(root, config, status)
      return unless file = path(root, config)
      failure = status.last_failure.try { |issue| sanitized(issue) }
      clean = status.copy_with(last_failure: failure)
      data = clean.payload(config.limits).merge(timestamp: Time.utc.to_rfc3339, toolVersion: VERSION,
        configIdentity: identity(config))
      CachePaths.write_atomic(file, data.to_json.to_slice)
    rescue ex
      SnapshotIssue.new("cache_io_error", "cache_save", "Cannot record snapshot history: #{ex.message}").log
    end

    def self.failure(root, config)
      return unless (file = path(root, config)) && File.file?(file) && File.size(file) <= 64 * 1024
      data = JSON.parse(File.read(file))
      return unless data["toolVersion"] == VERSION && data["configIdentity"] == identity(config)
      return unless issue = data["lastFailure"].as_h?
      limit = SnapshotLimits.size(data["limitBytes"].as_i64)
      SnapshotIssue.clean("Last failure: #{issue["code"]} (#{issue["stage"]}) #{issue["message"]} #{issue["action"]} " +
                          "at #{data["timestamp"]}, limit #{limit} from #{data["limitSource"]}")
    rescue ex
      SnapshotIssue.new("cache_io_error", "cache_load", "Cannot read snapshot history: #{ex.message}").log
      nil
    end
  end
end

require "./snapshot_limits"

module Marmennill
  record SnapshotIssue, code : String, stage : String, message : String,
    observed_bytes : Int64? = nil, allowed_bytes : Int64? = nil,
    limit_source : String? = nil, action : String? = nil do
    def payload
      {code: code, stage: stage, message: message, observedBytes: observed_bytes,
       allowedBytes: allowed_bytes, limitSource: limit_source, action: action}
    end

    def description
      "#{code} (#{stage}): #{message} #{action}".strip
    end

    def self.size(code, stage, observed, allowed, source = nil)
      name = code.rchop("_too_large").tr("_", " ").capitalize
      message = "#{name} is #{SnapshotLimits.size(observed)}. The limit is #{SnapshotLimits.size(allowed)}."
      action = "Raise max_snapshot_mb in .marmennill.yml or MARMENNILL_MAX_SNAPSHOT_MB (maximum 512 MiB). Editor settings override the environment, which overrides project files."
      new(code, stage, message, observed <= Int64::MAX ? observed.to_i64 : nil, allowed.to_i64, source, action)
    end

    def self.from(ex : Exception, stage : String, code = "worker_internal_error")
      return ex.issue if ex.is_a?(SnapshotError)
      new(code, stage, ex.message.try(&.presence) || "Worker failed during #{stage} (#{ex.class.name}).")
    end

    def self.clean(text : String, limit = 1024)
      text = text.scrub.gsub(/[[:cntrl:]]/, " ")
      return text if text.bytesize <= limit
      marker = "...[truncated]"
      return marker.byte_slice(0, Math.max(0, limit)) if limit < marker.bytesize
      n = limit - marker.bytesize
      while (text.byte_at(n) & 0xc0) == 0x80
        n -= 1
      end
      text.byte_slice(0, n) + marker
    end

    def log
      LSP::Log.warn { description }
      self
    end
  end

  class SnapshotError < ArgumentError
    getter issue : SnapshotIssue

    def initialize(@issue)
      super(@issue.description)
    end
  end

  record BodySeeds, status : String, eligible : Int32, included : Int32, capped : Int32,
    skipped_size : Int32, records : Int32, bytes : Int64 do
    def payload
      {status: status, eligible: eligible, included: included, capped: capped,
       skippedSize: skipped_size, records: records, bytes: bytes}
    end

    def description
      "#{status} (eligible=#{eligible}, included=#{included}, capped=#{capped}, skippedSize=#{skipped_size}, records=#{records}, bytes=#{bytes})"
    end
  end

  record CacheStatus, status : String, message : String, path : String? = nil, issue : SnapshotIssue? = nil do
    def payload
      {status: status, message: message, path: path,
       observedBytes: issue.try(&.observed_bytes), allowedBytes: issue.try(&.allowed_bytes)}
    end

    def self.failure(status, issue, path)
      issue.log unless status == "disabled"
      new(status, issue.description, path, issue)
    end
  end
end

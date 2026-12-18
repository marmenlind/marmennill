module Marmennill
  struct SnapshotLimits
    MIB        = 1_048_576_i64
    DEFAULT_MB =           256
    RANGE      = 1..512
    getter mb : Int32
    getter source : String
    getter snapshot_bytes : Int64
    getter metadata_bytes : Int64

    def initialize(@mb = DEFAULT_MB, @source = "default")
      raise ArgumentError.new("max_snapshot_mb must be in 1..512") unless RANGE.includes?(@mb)
      @snapshot_bytes = (@mb.to_u64 * MIB.to_u64).to_i64
      @metadata_bytes = Math.max(16_i64 * MIB, @snapshot_bytes // 4)
    end

    def self.parse(value, *, allow_string = true) : Int32?
      return unless value.is_a?(Int) || (allow_string && value.is_a?(String) && value.matches?(/\A[+-]?\d+\z/))
      n = value.to_s.to_i? || return
      n if RANGE.includes?(n)
    end

    def self.count_limit(budget)
      Math.max(2_000_000_i64, budget // 32)
    end

    def self.size(bytes)
      "#{bytes.format} bytes (%.2f MiB)" % (bytes / MIB)
    end

    def description
      "#{SnapshotLimits.size(snapshot_bytes)}, source #{source}"
    end
  end
end

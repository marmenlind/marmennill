require "digest/crc32"
require "digest/sha256"
require "./lightweight/snapshot_codec"
require "./ext/process_tree"
require "./project"

module Marmennill::ProcessStreams
  {% if flag?(:win32) %}
    private def self.duplicate(which)
      process = LibC.GetCurrentProcess
      handle = LibC.GetStdHandle(which)
      if LibC.DuplicateHandle(process, handle, process, out copy, 0, 0, LibC::DUPLICATE_SAME_ACCESS) == 0
        raise IO::Error.from_winerror("DuplicateHandle")
      end
      IO::FileDescriptor.new(handle: copy.address, blocking: true)
    end
  {% else %}
    private def self.duplicate(fd)
      copy = LibC.dup(fd)
      raise IO::Error.from_errno("dup") if copy < 0
      raise IO::Error.from_errno("fcntl") if LibC.fcntl(copy, LibC::F_SETFD, LibC::FD_CLOEXEC) < 0
      IO::FileDescriptor.set_blocking(copy, false)
      IO::FileDescriptor.new(handle: copy)
    end
  {% end %}

  # Reserve the original pipe for protocol frames, including when a library
  # or a subprocess writes directly to the standard output descriptor.
  def self.isolate_stdout : IO::FileDescriptor
    output : IO::FileDescriptor
    {% if flag?(:win32) %}
      output = duplicate(LibC::STD_OUTPUT_HANDLE)
      old_out = STDOUT.fd
      STDOUT.reopen(STDERR)
      if LibC.SetStdHandle(LibC::STD_OUTPUT_HANDLE, LibC.GetStdHandle(LibC::STD_ERROR_HANDLE)) == 0
        raise IO::Error.from_winerror("SetStdHandle")
      end
      LibC.CloseHandle(LibC::HANDLE.new(old_out))
    {% else %}
      output = duplicate(1)
      raise IO::Error.from_errno("dup2 stdout") if LibC.dup2(2, 1) < 0
    {% end %}
    output.tap { |io| io.sync = true }
  end

  def self.isolate_worker_stdio : {IO::FileDescriptor, IO::FileDescriptor}
    input : IO::FileDescriptor
    {% if flag?(:win32) %}
      input = duplicate(LibC::STD_INPUT_HANDLE)
      old_in = STDIN.fd
      File.open(File::NULL, "r") { |file| STDIN.reopen(file) }
      if LibC.SetStdHandle(LibC::STD_INPUT_HANDLE, LibC::HANDLE.new(STDIN.fd)) == 0
        raise IO::Error.from_winerror("SetStdHandle")
      end
      LibC.CloseHandle(LibC::HANDLE.new(old_in))
    {% else %}
      input = duplicate(0)
      File.open(File::NULL, "r") do |file|
        raise IO::Error.from_errno("dup2 stdin") if LibC.dup2(file.fd, 0) < 0
      end
    {% end %}
    {input, isolate_stdout}
  end
end

struct Marmennill::DiagnosticStore::DispatchSnapshot
  include Marmennill::Lightweight::SnapshotCodec::Value
end

class Marmennill::Diagnostics
  # The LSP serializer owns all fields, including the integer/string code
  # union. Syntax membership must refer to the reconstructed instances.
  alias WireReports = Hash(String, Array({String, Bool}))

  def write_snapshot(writer)
    writer.write(@outcome, Marmennill::CompileOutcome)
    writer.write(@diagnostics.transform_values do |items|
      items.map { |d| {d.to_json, @syntax_diagnostics.includes?(d)} }
    end, WireReports)
  end

  def initialize(@outcome : Marmennill::CompileOutcome, reports : WireReports)
    @sources = nil
    @clamp_disk = true
    reports.each do |uri, items|
      @diagnostics[uri] = items.map do |(json, syntax)|
        parser = JSON::PullParser.new(json)
        diagnostic = LSP::Diagnostic.new(parser)
        raise ArgumentError.new("Trailing diagnostic data") unless parser.kind.eof?
        @syntax_diagnostics << diagnostic if syntax
        diagnostic
      end
    end
  end

  def self.read_snapshot(reader)
    new(reader.read(Marmennill::CompileOutcome), reader.read(WireReports))
  end
end

module Marmennill
  enum WorkerOperation : UInt8
    TopLevel
    FullProject
    StandaloneOverlay
    Prelude
  end

  module WorkerProtocol
    MAGIC           = "MARW"
    VERSION         = 4_u16
    FORMAT          = IO::ByteFormat::LittleEndian
    MAX_CHUNK_BYTES = 262_144_u32
    READY_BYTES     =      25_i64 # MPRJ and two Int64s
    BEGIN_BYTES     =       8_i64
    ACK_BYTES       =      17_i64 # MPRJ and two UInt32s

    def self.stream_budget(limits : SnapshotLimits, from_worker : Bool)
      s, m, c = limits.snapshot_bytes, limits.metadata_bytes, MAX_CHUNK_BYTES.to_i64
      if from_worker
        READY_BYTES + BEGIN_BYTES + s + 2 * (m + (m + c - 2) // (c - 1))
      else
        m + ((s + c - 1) // c) * ACK_BYTES
      end
    end

    enum MsgKind : UInt16
      WorkerReady                 = 1
      AnalyzeRequest
      AckCredit
      ProvisionalDiagnosticsChunk
      SnapshotChunk
      CommitSnapshot
      WorkerError
      BeginSnapshot               = 8
    end

    record WorkerReady, pid : Int64, pgid : Int64
    record AnalyzeRequest, operation : WorkerOperation, project_root : String, target_path : String,
      lib_path : String?, flags : Array(String), wants_doc : Bool, ignore_diagnostics : Bool,
      fail_fast : Bool, cache_dir : String, dispatch : DiagnosticStore::DispatchSnapshot,
      file_overrides : Hash(String, String), sources : Array({String, String}),
      max_snapshot_mb : Int32 = SnapshotLimits::DEFAULT_MB, limit_source : String = "default" do
      def limits
        SnapshotLimits.new(max_snapshot_mb, limit_source)
      end
    end
    record AckCredit, acked_seq : UInt32, credits : UInt32
    record WorkerError, outcome : CompileOutcome, issue : SnapshotIssue do
      delegate message, to: issue
    end

    class TerminalError < Exception
      getter error : WorkerError

      def initialize(@error)
        super(@error.message)
      end
    end

    record CommitSnapshot, outcome : CompileOutcome, total_blob_bytes : UInt64, blob_sha256 : Bytes,
      blob_crc32 : UInt32, fingerprint_data : Project::CompileFingerprintData?, diagnostics : Diagnostics, body_seeds : BodySeeds? = nil do
      def verify(blob : Bytes)
        raise ArgumentError.new("Invalid blob size") unless total_blob_bytes == blob.size
        raise ArgumentError.new("Invalid CRC32") unless blob_crc32 == Digest::CRC32.checksum(blob)
        raise ArgumentError.new("Invalid SHA-256") unless blob_sha256 == Digest::SHA256.digest(blob)
        raise ArgumentError.new("Inconsistent diagnostics") unless diagnostics.outcome == outcome
      end
    end

    {% for name in [WorkerReady, AnalyzeRequest, AckCredit, WorkerError, CommitSnapshot] %}
      struct ::{{name}}
        include Marmennill::Lightweight::SnapshotCodec::Value
      end
    {% end %}

    def self.encode(value : T, budget = SnapshotLimits.new.metadata_bytes, code = "metadata_too_large", stage = "worker_encode") : Bytes forall T
      writer = Lightweight::SnapshotCodec::Writer.new(budget: budget, code: code, stage: stage)
      writer.write(value, T)
      io = IO::Memory.new
      writer.finish(io)
      io.to_slice
    end

    def self.decode(bytes : Bytes, type : T.class, budget = SnapshotLimits.new.metadata_bytes) : T forall T
      io = IO::Memory.new(bytes)
      reader = Lightweight::SnapshotCodec::Reader.new(io, budget: budget, current: true)
      value = reader.read(T)
      reader.finish("Trailing worker data")
      value
    end

    record Frame, kind : MsgKind, seq : UInt32, payload : Bytes

    # One instance per direction. The generation is passed on the command
    # line so even the startup barrier is checked against it.
    class Stream
      @seq = 0_u32
      @total = 0_u64

      @terminal = false
      @max_total_bytes : UInt64
      @writing = false

      def initialize(@io : IO, @gen_id : UInt64, @from_worker : Bool,
                     @limits : SnapshotLimits = SnapshotLimits.new, *, max_total_bytes : Int? = nil)
        @max_total_bytes = (max_total_bytes || WorkerProtocol.stream_budget(@limits, @from_worker)).to_u64
      end

      private def check(kind, size)
        raise ArgumentError.new("Trailing worker frames") if @terminal
        request = kind.analyze_request? || kind.ack_credit?
        raise ArgumentError.new("Wrong frame direction") if request == @from_worker
        limit = kind.analyze_request? ? @limits.metadata_bytes : MAX_CHUNK_BYTES
        if kind.analyze_request? && size > limit
          raise SnapshotError.new(SnapshotIssue.size("request_too_large", "worker_request", size, limit))
        end
        raise ArgumentError.new("Invalid frame length") if size == 0 || size > limit
        raise ArgumentError.new("Invalid BeginSnapshot length") if kind.begin_snapshot? && size != BEGIN_BYTES
        if kind.worker_error?
          @terminal = true
          return
        end
        raise ArgumentError.new("Reserved terminal sequence") if @seq == UInt32::MAX
        raise ArgumentError.new("Stream too large") if size > @max_total_bytes - @total
        @total += size
      end

      private def advance
        seq = @seq
        @seq += 1 unless @terminal
        seq
      end

      def write(kind : MsgKind, bytes : Bytes) : UInt32
        raise IO::Error.new("Previous frame write failed") if @writing
        check(kind, bytes.size.to_u32)
        header = uninitialized UInt8[24]
        io = IO::Memory.new(header.to_slice)
        io << MAGIC
        io.write_bytes(VERSION, FORMAT)
        io.write_bytes(kind.value, FORMAT)
        io.write_bytes(@gen_id, FORMAT)
        io.write_bytes(@seq, FORMAT)
        io.write_bytes(bytes.size.to_u32, FORMAT)
        @writing = true
        @io.write(header.to_slice)
        @io.write(bytes)
        @io.flush
        @writing = false
        advance
      end

      def read(snapshot_tail : Bytes? = nil) : Frame
        raise ArgumentError.new("Trailing worker frames") if @terminal
        raise ArgumentError.new("Bad magic") unless @io.read_string(4) == MAGIC
        version = @io.read_bytes(UInt16, FORMAT)
        if version != VERSION
          hint = ENV.has_key?("MARMENNILL_WORKER_BIN") ? "Check MARMENNILL_WORKER_BIN." : "Restart with a matching worker binary."
          raise SnapshotError.new(SnapshotIssue.new("worker_protocol_mismatch", "worker_transfer",
            "Worker protocol mismatch: expected version #{VERSION}, observed #{version}.", action: hint))
        end
        kind = MsgKind.from_value(@io.read_bytes(UInt16, FORMAT))
        raise ArgumentError.new("Bad generation") unless @io.read_bytes(UInt64, FORMAT) == @gen_id
        raise ArgumentError.new("Bad sequence") unless @io.read_bytes(UInt32, FORMAT) == @seq
        size = @io.read_bytes(UInt32, FORMAT)
        check(kind, size)
        bytes = if kind.snapshot_chunk? && snapshot_tail
                  raise ArgumentError.new("Snapshot exceeds declared length") if size > snapshot_tail.size
                  snapshot_tail[0, size]
                else
                  Bytes.new(size.to_i)
                end
        @io.read_fully(bytes)
        Frame.new(kind, advance, bytes)
      end

      def expect(kind : MsgKind, type : T.class) : T forall T
        frame = read
        check_terminal(frame) unless kind.worker_error?
        raise ArgumentError.new("Expected #{kind}") unless frame.kind == kind
        WorkerProtocol.decode(frame.payload, T, @limits.metadata_bytes)
      end

      def check_terminal(frame)
        if frame.kind.worker_error?
          raise TerminalError.new(WorkerProtocol.decode(frame.payload, WorkerError))
        end
      end

      def begin_snapshot(size : UInt64)
        bytes = Bytes.new(8)
        FORMAT.encode(size, bytes)
        write(:begin_snapshot, bytes)
      end

      def write_error(error : WorkerError)
        bytes = begin
          empty = error.copy_with(issue: error.issue.copy_with(message: ""))
          overhead = WorkerProtocol.encode(empty).size
          message = SnapshotIssue.clean(error.message, MAX_CHUNK_BYTES.to_i - overhead)
          WorkerProtocol.encode(error.copy_with(issue: error.issue.copy_with(message: message)), MAX_CHUNK_BYTES.to_i64)
        rescue
          WorkerProtocol.encode(WorkerError.new(:internal_failure,
            SnapshotIssue.new("worker_internal_error", "worker_transfer", "Could not encode worker error.")))
        end
        write(:worker_error, bytes)
      end

      # Metadata (including final diagnostics and fingerprints) can also
      # exceed the frame limit. Each fragment starts with a done byte.
      def write_message(kind : MsgKind, value)
        if value.is_a?(WorkerError)
          raise ArgumentError.new("Expected WorkerError frame") unless kind.worker_error?
          return write_error(value)
        end
        bytes = WorkerProtocol.encode(value, @limits.metadata_bytes)
        until bytes.empty?
          n = Math.min(bytes.size, MAX_CHUNK_BYTES.to_i - 1)
          part = Bytes.new(n + 1)
          part[0] = n == bytes.size ? 1_u8 : 0_u8
          part[1..].copy_from(bytes[0, n])
          write(kind, part)
          bytes = bytes[n..]
        end
      end

      def message(frame : Frame, type : T.class) : T forall T
        {% if T == WorkerError %}
          raise ArgumentError.new("Expected WorkerError") unless frame.kind.worker_error?
          return WorkerProtocol.decode(frame.payload, WorkerError)
        {% end %}
        kind = frame.kind
        io = IO::Memory.new
        loop do
          check_terminal(frame)
          part = frame.payload
          raise ArgumentError.new("Bad continuation") unless frame.kind == kind && part.size > 1 && part[0] <= 1
          if io.size + part.size - 1 > @limits.metadata_bytes
            raise SnapshotError.new(SnapshotIssue.new("metadata_too_large", "worker_transfer",
              "Worker metadata exceeds #{SnapshotLimits.size(@limits.metadata_bytes)}.", allowed_bytes: @limits.metadata_bytes))
          end
          io.write(part[1..])
          break if part[0] == 1
          frame = read
        end
        WorkerProtocol.decode(io.to_slice, T, @limits.metadata_bytes)
      end
    end
  end
end

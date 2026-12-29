require "file_utils"
require "random/secure"
require "./worker_protocol"
require "./macro_cache"
require "./snapshot_buffer"

class Marmennill::WorkerClient
  include WorkerProtocol

  record Result, outcome : CompileOutcome, diagnostics : Diagnostics,
    snapshot : Lightweight::ProjectSnapshot? = nil, prelude_bytes : Bytes? = nil,
    fingerprint_data : Project::CompileFingerprintData? = nil, issue : SnapshotIssue? = nil,
    snapshot_bytes : SnapshotBuffer? = nil, body_seeds : BodySeeds? = nil do
    def error
      issue.try(&.description)
    end

    def take_snapshot_bytes
      bytes = @snapshot_bytes
      @snapshot_bytes = nil
      bytes
    end
  end

  getter stderr_tail = Deque(String).new
  getter pid : Int64?
  getter gen_dir : String?

  def initialize(@base : String = Dir.tempdir)
  end

  def self.external? : Bool
    Marmennill.binary_entrypoint? || ENV.has_key?("MARMENNILL_WORKER_BIN")
  end

  # A crystal spec executable would recursively start the suite on --analyze.
  private def run_in_process_for_specs(request, callback)
    Analysis.run_dedicated do
      CompilerQueue.instance.run { WorkerMain.execute_request(request, callback) }.not_nil!
    end
  end

  private def executable
    path = ENV["MARMENNILL_WORKER_BIN"]?
    path ||= Process.executable_path if Marmennill.binary_entrypoint?
    raise "Missing or non-executable worker" unless path && File.file?(path) && File::Info.executable?(path)
    File.expand_path(path)
  end

  private def launch(binary, gen_id, cache, limits)
    args = [binary, "--analyze", gen_id.to_s, "--max-snapshot-mb", limits.mb.to_s]
    env = {"CRYSTAL_CACHE_DIR" => cache, "MARMENNILL_PARENT_PID" => Process.pid.to_s} of String => String?
    env["GC_PRINT_STATS"] = nil unless ENV["MARMENNILL_WORKER_GC_STATS"]? == "1"
    env["GC_MARKERS"] = "4" unless ENV.has_key?("GC_MARKERS")
    {% if flag?(:win32) %}
      ProcessTree.spawn_worker_in_job(args, env)
    {% else %}
      ProcessTree::Handle.new(Process.new(args: args, env: env, input: :pipe, output: :pipe, error: :pipe))
    {% end %}
  end

  private def failure(outcome : CompileOutcome, issue : SnapshotIssue)
    reports = Diagnostics.new
    reports.outcome = outcome
    Result.new(outcome, reports, issue: issue)
  end

  def run(request : AnalyzeRequest, gen_id : UInt64 = request.dispatch.id, *,
          cancel : Channel(Nil)? = nil, timeout : Time::Span = 2.minutes,
          on_provisional_diagnostics : Proc(Diagnostics, Nil)? = nil) : Result
    result = run_worker(request, gen_id, cancel, timeout, on_provisional_diagnostics)
    if issue = result.issue
      issue = issue.copy_with(limit_source: request.limit_source) if issue.allowed_bytes
      if result.outcome.cancelled?
        LSP::Log.info { issue.description }
      else
        LSP::Log.error { issue.description }
      end
      result = result.copy_with(issue: issue)
    end
    if (seeds = result.body_seeds) && seeds.status == "omitted_size_limit"
      LSP::Log.warn { "Body seeds: #{seeds.description}. Snapshot limit: #{request.limits.description}." }
    end
    result
  end

  private def cancelled
    failure(:cancelled, SnapshotIssue.new("worker_cancelled", "analysis", "Worker cancelled."))
  end

  private def run_worker(request, gen_id, cancel, timeout, on_provisional_diagnostics)
    return cancelled if cancel.try(&.closed?)
    stage = "worker_launch"
    @stderr_tail.clear
    limits = request.limits
    binary = executable if WorkerClient.external?
    dir = File.expand_path(File.join(@base, "marmennill-gen-#{Process.pid}-#{gen_id}-#{Random::Secure.hex(4)}"))
    Dir.mkdir(dir, 0o700)
    @gen_dir = dir
    begin
      cache = File.join(dir, "cache")
      Dir.mkdir(cache, 0o700)
      unless binary
        stage = "analysis"
        reply = run_in_process_for_specs(request.copy_with(cache_dir: cache), on_provisional_diagnostics)
        return WorkerMain.encode_snapshot(reply, limits)
      end
      promote_macros = !request.operation.prelude? && !request.operation.standalone_overlay?
      seeded = promote_macros ? MacroCache.seed(cache) : {} of String => MacroCache::SnapshotEntry
      stage = "worker_request"
      request = request.copy_with(cache_dir: cache)
      encoded = WorkerProtocol.encode(request, limits.metadata_bytes, "request_too_large", stage)
      stage = "worker_launch"
      buffer = SnapshotBuffer.new
      handle = launch(binary, gen_id, cache, limits)
      stage = "worker_transfer"
      @pid = handle.process.pid
      res = supervise(handle, request, encoded, gen_id, cancel, timeout, on_provisional_diagnostics, buffer)
      if snapshot_bytes = res.snapshot_bytes
        if cancel.try(&.closed?)
          return cancelled
        end
        stage = "worker_decode"
        res = decode_snapshot_result(res, snapshot_bytes, request.dispatch.id, cancel, limits)
      end
      if promote_macros && !res.error && !res.outcome.internal_failure? && !res.outcome.cancelled? && !res.outcome.timed_out?
        MacroCache.promote(cache, seeded)
      end
      retained = res.snapshot_bytes
      res
    ensure
      buffer.try(&.close) unless retained
      FileUtils.rm_rf(dir)
    end
  rescue ex
    issue = SnapshotIssue.from(ex, stage || "worker_launch")
    if ex.is_a?(IO::Error) && stage == "worker_transfer"
      tail = SnapshotIssue.clean(@stderr_tail.last? || "")
      issue = SnapshotIssue.new("worker_exited", "worker_transfer", "Worker connection closed unexpectedly. #{tail}".strip)
    end
    failure(:internal_failure, issue)
  end

  private def supervise(handle, request, encoded, gen_id, cancel, duration, callback, buffer)
    process = handle.process
    drained = Channel(Nil).new(1)
    finished = Channel(Result | Exception).new(1)
    spawn do
      begin
        while line = process.error.gets(4096, chomp: true)
          @stderr_tail.shift if @stderr_tail.size == 64
          @stderr_tail << line
        end
      rescue IO::Error
        # The supervisor closes all descriptors on cancellation.
      ensure
        drained.close
      end
    end
    spawn do
      begin
        reply = exchange(handle, request, encoded, gen_id, callback, buffer)
        raise "Trailing worker frames" if process.output.read_byte
        drained.receive?
        exit_deadline = Time.instant + 2.seconds
        until process.terminated?
          raise "Worker did not exit after EOF" if Time.instant >= exit_deadline
          sleep 5.milliseconds
        end
        finished.send(reply)
      rescue ex
        finished.send(ex)
      end
    end
    stop = cancel || Channel(Nil).new
    begin
      select
      when reply = finished.receive
        joined = true
        raise reply if reply.is_a?(Exception)
        complete = true
        reply
      when stop.receive?
        cancelled
      when timeout(duration)
        failure(:timed_out, SnapshotIssue.new("worker_timeout", "analysis", "Worker timed out after #{duration.total_seconds} seconds."))
      end
    ensure
      begin
        handle.terminate_tree unless complete
      ensure
        # Do not close stderr before the reader has consumed the worker's
        # final fallback record. A descendant can inherit the descriptor.
        select
        when drained.receive?
        when timeout(1.second)
        end
        begin
          process.close
        ensure
          finished.receive unless joined
        end
        drained.receive?
        status = handle.reap
        if complete && status && !status.success? && !reply.as(Result).error
          raise SnapshotError.new(SnapshotIssue.new("worker_exited", "worker_transfer",
            "Worker exited abnormally. #{SnapshotIssue.clean(@stderr_tail.last? || "")}".strip))
        end
      end
    end
  end

  private def decode_snapshot_result(res : Result, buffer : SnapshotBuffer, expected_id : UInt64, cancel : Channel(Nil)?, limits) : Result
    snapshot = Lightweight::ProjectSnapshot.deserialize(IO::Memory.new(buffer.to_slice), cancel: cancel, budget: limits.snapshot_bytes)
    raise "Snapshot dispatch mismatch" unless snapshot.id == expected_id
    keep_bytes = buffer if res.outcome.complete_semantic? && snapshot.generation.mode.full_semantic?
    res.copy_with(snapshot: snapshot, snapshot_bytes: keep_bytes)
  rescue Lightweight::SnapshotCodec::CancelledError
    cancelled
  end

  private def exchange(handle, request, encoded, gen_id, callback, buffer)
    process = handle.process
    limits = request.limits
    rx = Stream.new(process.output, gen_id, true, limits)
    tx = Stream.new(process.input, gen_id, false, limits)
    ready = rx.expect(:worker_ready, WorkerReady)
    raise "Wrong worker PID" unless ready.pid == process.pid
    handle.set_verified_pgid(ready.pgid)
    tx.write(:analyze_request, encoded)
    blob : Bytes? = nil
    offset = 0
    provisional = false
    loop do
      frame = rx.read(blob.try { |bytes| bytes[offset..] })
      rx.check_terminal(frame)
      case frame.kind
      when .provisional_diagnostics_chunk?
        raise "Unexpected diagnostics" if provisional || blob || request.ignore_diagnostics ||
                                          request.operation.prelude? || request.operation.standalone_overlay?
        diagnostics = rx.message(frame, Diagnostics)
        raise "Incomplete provisional diagnostics" unless diagnostics.completed?
        provisional = true
        callback.try &.call(diagnostics)
      when .begin_snapshot?
        raise "Duplicate BeginSnapshot" if blob
        size = FORMAT.decode(UInt64, frame.payload)
        raise "Unexpected overlay snapshot" if request.operation.standalone_overlay? && size != 0
        raise "Empty prelude cache" if request.operation.prelude? && size == 0
        if size > limits.snapshot_bytes || size > Int32::MAX
          raise SnapshotError.new(SnapshotIssue.size("snapshot_too_large", "worker_transfer", size, limits.snapshot_bytes))
        end
        blob = if request.operation.prelude? || size == 0
                 Bytes.new(size.to_i)
               else
                 buffer.allocate(size.to_i)
               end
      when .snapshot_chunk?
        raise "Missing BeginSnapshot" unless blob
        offset += frame.payload.size
        tx.write(:ack_credit, WorkerProtocol.encode(AckCredit.new(frame.seq, 1_u32)))
      when .commit_snapshot?
        raise "Incomplete or missing snapshot" unless blob && offset == blob.size
        commit = rx.message(frame, CommitSnapshot)
        commit.verify(blob)
        snapshot_bytes : SnapshotBuffer? = nil
        if request.operation.prelude?
          raise "Empty prelude cache" if blob.size == 0
          prelude = blob
        elsif blob.size > 0
          raise "Missing fingerprint" unless commit.fingerprint_data
          snapshot_bytes = buffer
        elsif request.operation.full_project? && commit.outcome.complete_semantic?
          raise "Missing project snapshot"
        end
        return Result.new(commit.outcome, commit.diagnostics, nil, prelude, commit.fingerprint_data,
          snapshot_bytes: snapshot_bytes, body_seeds: commit.body_seeds)
      else
        raise "Unexpected #{frame.kind}"
      end
    end
  rescue ex : TerminalError
    failure(ex.error.outcome, ex.error.issue)
  end
end

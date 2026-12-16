require "file_utils"
require "random/secure"
require "./worker_protocol"
require "./macro_cache"

class Marmennill::WorkerClient
  include WorkerProtocol

  record Result, outcome : CompileOutcome, diagnostics : Diagnostics,
    snapshot : Lightweight::ProjectSnapshot? = nil, prelude_bytes : Bytes? = nil,
    fingerprint_data : Project::CompileFingerprintData? = nil, error : String? = nil,
    snapshot_bytes : Bytes? = nil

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

  private def launch(binary, gen_id, cache)
    args = [binary, "--analyze", gen_id.to_s]
    env = {"CRYSTAL_CACHE_DIR" => cache, "MARMENNILL_PARENT_PID" => Process.pid.to_s} of String => String?
    env["GC_PRINT_STATS"] = nil unless ENV["MARMENNILL_WORKER_GC_STATS"]? == "1"
    env["GC_MARKERS"] = "4" unless ENV.has_key?("GC_MARKERS")
    {% if flag?(:win32) %}
      ProcessTree.spawn_worker_in_job(args, env)
    {% else %}
      ProcessTree::Handle.new(Process.new(args: args, env: env, input: :pipe, output: :pipe, error: :pipe))
    {% end %}
  end

  private def failure(outcome : CompileOutcome, message : String)
    reports = Diagnostics.new
    reports.outcome = outcome
    Result.new(outcome, reports, error: message)
  end

  def run(request : AnalyzeRequest, gen_id : UInt64 = request.dispatch.id, *,
          cancel : Channel(Nil)? = nil, timeout : Time::Span = 2.minutes,
          on_provisional_diagnostics : Proc(Diagnostics, Nil)? = nil) : Result
    return failure(:cancelled, "Worker cancelled") if cancel.try(&.closed?)
    binary = executable if WorkerClient.external?
    dir = File.expand_path(File.join(@base, "marmennill-gen-#{Process.pid}-#{gen_id}-#{Random::Secure.hex(4)}"))
    Dir.mkdir(dir, 0o700)
    @gen_dir = dir
    begin
      cache = File.join(dir, "cache")
      Dir.mkdir(cache, 0o700)
      unless binary
        return run_in_process_for_specs(request.copy_with(cache_dir: cache), on_provisional_diagnostics)
      end
      promote_macros = !request.operation.prelude? && !request.operation.standalone_overlay?
      seeded = promote_macros ? MacroCache.seed(cache) : {} of String => MacroCache::SnapshotEntry
      handle = launch(binary, gen_id, cache)
      @pid = handle.process.pid
      res, snapshot_bytes = supervise(handle, request.copy_with(cache_dir: cache), gen_id, cancel, timeout, on_provisional_diagnostics)
      if snapshot_bytes
        if cancel.try(&.closed?)
          return failure(:cancelled, "Worker cancelled")
        end
        res = decode_snapshot_result(res, snapshot_bytes, request.dispatch.id, cancel)
      end
      if promote_macros && !res.error && !res.outcome.internal_failure? && !res.outcome.cancelled? && !res.outcome.timed_out?
        MacroCache.promote(cache, seeded)
      end
      res
    ensure
      FileUtils.rm_rf(dir)
    end
  rescue ex
    failure(:internal_failure, ex.message || ex.class.name)
  end

  private def supervise(handle, request, gen_id, cancel, duration, callback)
    process = handle.process
    drained = Channel(Nil).new(1)
    finished = Channel({Result, Bytes?} | Exception).new(1)
    @stderr_tail.clear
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
        reply = exchange(handle, request, gen_id, callback)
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
        {failure(:cancelled, "Worker cancelled"), nil}
      when timeout(duration)
        {failure(:timed_out, "Worker timed out"), nil}
      end
    ensure
      begin
        handle.terminate_tree unless complete
      ensure
        process.close
        finished.receive unless joined
        drained.receive?
        status = handle.reap
        raise "Worker exited abnormally" if complete && status && !status.success? && !reply.as({Result, Bytes?})[0].error
      end
    end
  end

  private def decode_snapshot_result(res : Result, bytes : Bytes, expected_id : UInt64, cancel : Channel(Nil)?) : Result
    snapshot = Lightweight::ProjectSnapshot.deserialize(IO::Memory.new(bytes), cancel: cancel)
    raise "Snapshot dispatch mismatch" unless snapshot.id == expected_id
    # Only the pending disk write needs the original wire buffer.
    keep_bytes = bytes if res.outcome.complete_semantic? && snapshot.generation.mode.full_semantic?
    res.copy_with(snapshot: snapshot, snapshot_bytes: keep_bytes)
  rescue Lightweight::SnapshotCodec::CancelledError
    failure(:cancelled, "Worker cancelled")
  end

  private def exchange(handle, request, gen_id, callback)
    process = handle.process
    rx = Stream.new(process.output, gen_id, true)
    tx = Stream.new(process.input, gen_id, false)
    ready = rx.expect(:worker_ready, WorkerReady)
    raise "Wrong worker PID" unless ready.pid == process.pid
    handle.set_verified_pgid(ready.pgid)
    tx.write(:analyze_request, WorkerProtocol.encode(request))

    blob = if request.operation.full_project?
             IO::Memory.new(32 * 1024 * 1024)
           elsif request.operation.standalone_overlay?
             IO::Memory.new
           else
             IO::Memory.new(4 * 1024 * 1024)
           end
    provisional = false
    loop do
      frame = rx.read
      case frame.kind
      when .provisional_diagnostics_chunk?
        raise "Unexpected diagnostics" if provisional || blob.size > 0 || request.ignore_diagnostics ||
                                          request.operation.prelude? || request.operation.standalone_overlay?
        diagnostics = rx.message(frame, Diagnostics)
        raise "Incomplete provisional diagnostics" unless diagnostics.completed?
        provisional = true
        callback.try &.call(diagnostics)
      when .snapshot_chunk?
        raise "Unexpected overlay snapshot" if request.operation.standalone_overlay?
        blob.write(frame.payload)
        tx.write(:ack_credit, WorkerProtocol.encode(AckCredit.new(frame.seq, 1_u32)))
      when .commit_snapshot?
        commit = rx.message(frame, CommitSnapshot)
        commit.verify(blob.to_slice)
        snapshot_bytes : Bytes? = nil
        if request.operation.prelude?
          raise "Empty prelude cache" if blob.size == 0
          prelude = blob.to_slice
        elsif blob.size > 0
          raise "Missing fingerprint" unless commit.fingerprint_data
          snapshot_bytes = blob.to_slice
        elsif request.operation.full_project? && commit.outcome.complete_semantic?
          raise "Missing project snapshot"
        end
        return {Result.new(commit.outcome, commit.diagnostics, nil, prelude, commit.fingerprint_data), snapshot_bytes}
      when .worker_error?
        error = rx.message(frame, WorkerError)
        if reports = error.diagnostics
          return {Result.new(error.outcome, reports, error: error.message), nil}
        end
        return {failure(error.outcome, error.message), nil}
      else
        raise "Unexpected #{frame.kind}"
      end
    end
  end
end

require "./worker_protocol"

module Marmennill::WorkerMain
  include WorkerProtocol

  def self.run(args : Array(String)) : Int32
    stage = "worker_launch"
    pgid = ProcessTree.enter_worker_process_group
    input, output = ProcessStreams.isolate_worker_stdio
    generation = args[args.index!("--analyze") + 1]?.try(&.to_u64) || 0_u64
    index = args.index!("--max-snapshot-mb")
    mb = SnapshotLimits.parse(args[index + 1]?) || raise ArgumentError.new("Invalid --max-snapshot-mb")
    limits = SnapshotLimits.new(mb)
    tx = Stream.new(output, generation, true, limits)
    rx = Stream.new(input, generation, false, limits)
    tx.write(:worker_ready, WorkerProtocol.encode(WorkerReady.new(Process.pid, pgid)))
    stage = "worker_request"
    req = rx.expect(:analyze_request, AnalyzeRequest)
    raise ArgumentError.new("AnalyzeRequest disagrees with --max-snapshot-mb") unless req.max_snapshot_mb == mb
    ENV["CRYSTAL_CACHE_DIR"] = req.cache_dir
    if ENV["CRYSTAL_PATH"]?
      EnvironmentConfig.ensure_crystal_path!
    else
      EnvironmentConfig.run(preserve_cache_dir: true)
    end
    unless File.expand_path(Crystal::CacheDir.instance.dir) == File.expand_path(req.cache_dir)
      raise "Worker cache directory mismatch"
    end
    Dir.cd(req.project_root) if !req.operation.prelude? && !req.project_root.empty? && Dir.exists?(req.project_root)
    stage = "analysis"
    reply = execute_request(req, ->(reports : Diagnostics) {
      tx.write_message(:provisional_diagnostics_chunk, reports)
      nil
    })
    if issue = reply.issue
      raise SnapshotError.new(issue)
    end
    stage = "worker_encode"
    reply = encode_snapshot(reply, limits)
    stage = "worker_transfer"
    send_result(reply, rx, tx, limits)
    0
  rescue ex
    issue = SnapshotIssue.from(ex, stage || "worker_launch")
    begin
      raise IO::Error.new("Worker pipe unavailable") unless tx
      tx.write_error(WorkerError.new(:internal_failure, issue))
    rescue secondary
      STDERR.puts SnapshotIssue.clean("Worker failure: #{issue.description}", 2048) +
                  SnapshotIssue.clean(" | Error transfer failed: #{secondary.message || secondary.class.name}", 1024)
    end
    1
  ensure
    output.try &.close
    input.try &.close
  end

  def self.execute_request(req : AnalyzeRequest, on_provisional_diagnostics : Proc(Diagnostics, Nil)? = nil) : WorkerClient::Result
    operation = req.operation
    top = operation.top_level? || operation.prelude?
    sources = if operation.prelude?
                path = File.join(req.cache_dir, "prelude.cr")
                code = "puts \"hello\"\n"
                File.write(path, code)
                [Crystal::Compiler::Source.new(path, code)]
              elsif operation.standalone_overlay?
                req.sources.map { |(name, code)| Crystal::Compiler::Source.new(name, code) }
              else
                target = req.target_path
                [Crystal::Compiler::Source.new(target, req.file_overrides[target]? || File.read(target))]
              end
    diagnostics = Diagnostics.new(req.file_overrides.merge(req.sources.to_h))
    result = Analysis.compile_worker(sources, diagnostics, lib_path: req.lib_path,
      file_overrides: req.file_overrides, ignore_diagnostics: req.ignore_diagnostics,
      wants_doc: req.wants_doc, fail_fast: req.fail_fast, top_level: top, compiler_flags: req.flags)
    if !operation.prelude? && !operation.standalone_overlay? && !req.ignore_diagnostics && diagnostics.completed?
      on_provisional_diagnostics.try &.call(diagnostics)
    end
    if diagnostics.outcome.internal_failure? || (!result && operation.prelude?)
      return WorkerClient::Result.new(:internal_failure, diagnostics, issue: SnapshotIssue.new("worker_internal_error", "analysis", "The compiler could not complete analysis."))
    end

    if result && operation.prelude?
      index = Lightweight::Index.from_program(result.program)
      if source = Lightweight::PreludeIndex.generate_source_index_for_worker
        index = Lightweight::Index.merge([index, source])
        index.imports = source.imports
      end
      prelude = Lightweight::PreludeIndex.write_cache_bytes(index)
    elsif result && !operation.standalone_overlay?
      fingerprint = Project::CompileFingerprintData.from_program(result.program)
      if top || diagnostics.outcome.complete_semantic?
        mode = top ? Lightweight::SnapshotMode::TopLevel : Lightweight::SnapshotMode::FullSemantic
        # In-process callers use the snapshot directly, without a decode pass.
        snapshot = Lightweight::ProjectSnapshot.build(result, req.project_root, req.dispatch, mode,
          prepare_parent_caches: !WorkerClient.external?)
      end
    end
    WorkerClient::Result.new(diagnostics.outcome, diagnostics, snapshot, prelude, fingerprint)
  ensure
    File.delete?(path) if path
  end

  # Keep the compiler graph out of scope while constructing the wire buffer.
  def self.encode_snapshot(reply : WorkerClient::Result, limits : SnapshotLimits)
    return reply unless snapshot = reply.snapshot
    io = IO::Memory.new(Math.min(limits.snapshot_bytes, 16 * 1024 * 1024).to_i)
    stats = snapshot.serialize(io, limits.snapshot_bytes)
    reply.copy_with(snapshot_bytes: SnapshotBuffer.new(io.to_slice), body_seeds: stats.body_seeds)
  end

  private def self.send_result(reply, rx, tx, limits)
    blob = reply.snapshot_bytes.try(&.to_slice) || reply.prelude_bytes || Bytes.empty
    if blob.size > limits.snapshot_bytes
      raise SnapshotError.new(SnapshotIssue.size("snapshot_too_large", "worker_encode", blob.size, limits.snapshot_bytes))
    end
    commit = CommitSnapshot.new(reply.outcome, blob.size.to_u64,
      Digest::SHA256.digest(blob), Digest::CRC32.checksum(blob), reply.fingerprint_data, reply.diagnostics, reply.body_seeds)
    tx.begin_snapshot(blob.size.to_u64)
    remaining = blob
    until remaining.empty?
      n = Math.min(remaining.size, MAX_CHUNK_BYTES.to_i)
      seq = tx.write(:snapshot_chunk, remaining[0, n])
      ack = rx.expect(:ack_credit, AckCredit)
      raise "Invalid snapshot credit" unless ack.acked_seq == seq && ack.credits == 1
      remaining = remaining[n..]
    end
    tx.write_message(:commit_snapshot, commit)
  end
end

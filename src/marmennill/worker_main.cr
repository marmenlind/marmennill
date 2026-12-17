require "./worker_protocol"

module Marmennill::WorkerMain
  include WorkerProtocol

  def self.run(args : Array(String)) : Int32
    pgid = ProcessTree.enter_worker_process_group
    input, output = ProcessStreams.isolate_worker_stdio
    generation = args[args.index!("--analyze") + 1]?.try(&.to_u64) || 0_u64
    tx = Stream.new(output, generation, true)
    rx = Stream.new(input, generation, false)
    tx.write(:worker_ready, WorkerProtocol.encode(WorkerReady.new(Process.pid, pgid)))
    req = rx.expect(:analyze_request, AnalyzeRequest)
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
    reply = execute_request(req, ->(reports : Diagnostics) {
      tx.write_message(:provisional_diagnostics_chunk, reports)
      nil
    })
    if error = reply.error
      tx.write_message(:worker_error, WorkerError.new(reply.outcome, error, reply.diagnostics))
    else
      send_result(reply, rx, tx)
    end
    0
  rescue ex
    begin
      tx.try &.write_message(:worker_error, WorkerError.new(:internal_failure, ex.message || ex.class.name))
    rescue
      # The parent may have already cancelled and closed the pipes.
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
      return WorkerClient::Result.new(diagnostics.outcome, diagnostics, error: "Compilation failed")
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

  private def self.send_result(reply, rx, tx)
    blob = reply.prelude_bytes || Bytes.empty
    if snapshot = reply.snapshot
      cap = snapshot.generation.mode.full_semantic? ? 16 * 1024 * 1024 : 4 * 1024 * 1024
      io = IO::Memory.new(cap)
      snapshot.serialize(io)
      blob = io.to_slice
    end
    remaining = blob
    until remaining.empty?
      n = Math.min(remaining.size, MAX_CHUNK_BYTES.to_i)
      seq = tx.write(:snapshot_chunk, remaining[0, n])
      ack = rx.expect(:ack_credit, AckCredit)
      raise "Invalid snapshot credit" unless ack.acked_seq == seq && ack.credits == 1
      remaining = remaining[n..]
    end
    tx.write_message(:commit_snapshot, CommitSnapshot.new(reply.outcome, blob.size.to_u64,
      Digest::SHA256.digest(blob), Digest::CRC32.checksum(blob), reply.fingerprint_data, reply.diagnostics))
  end
end

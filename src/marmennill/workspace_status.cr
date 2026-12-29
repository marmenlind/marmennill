require "./snapshot_history"

class Marmennill::Workspace
  # Serialize the write as well as sequence assignment so concurrent worker
  # and editor events cannot be delivered in reverse order.
  private def emit_project_status : Nil
    return unless @emit_project_status && !shutting_down?
    @status_lock.synchronize do
      active = @scheduler.active_count
      documents = @documents_mutex.synchronize { @opened_documents.values.select(&.unsaved?) }
      roots = @projects.empty? ? [nil] : @projects
      roots.each do |project|
        dirty = documents.count { |doc| !project || project_for_file(doc.uri, require_dependency: false).same?(project) }
        epoch = project.try(&.epoch) || 0_u64
        snapshot = project.try(&.snapshot)
        status = project.try(&.snapshot_status) || SnapshotStatus.new
        limits = project.try(&.configuration.limits) || SnapshotLimits.new
        state = if !compile_enabled?
                  "restricted"
                elsif active > 0
                  "analyzing"
                elsif dirty > 0
                  "modified"
                elsif !@startup_complete
                  "starting"
                elsif status.last_failure
                  "limited"
                elsif project.try(&.warm_stale?)
                  "warm_stale"
                elsif snapshot && snapshot.generation.epoch == epoch && snapshot.generation.mode.full_semantic?
                  "ready"
                else
                  "limited"
                end
        @status_seq += 1
        params = {
          root: project.try(&.root_path) || "", seq: @status_seq, activeCompiles: active,
          epoch: epoch.to_i64, dirtyDocs: dirty, state: state,
        }.merge(status.payload(limits))
        @server.send(LSP::ProjectStatusNotification.new(params: JSON.parse(params.to_json)))
      end
    end
  rescue IO::Error
    # The editor may have closed its pipe during worker teardown.
  end

  private def request_limits(config)
    limits = config.try(&.limits) || SnapshotLimits.new
    {max_snapshot_mb: limits.mb, limit_source: limits.source}
  end

  private def show_failure(server, project, issue)
    params = LSP::ShowMessageParams.new(type: LSP::MessageType::Warning, message: "#{project.root_path}: #{issue.description}")
    server.send(LSP::ShowMessageNotification.new(params: params))
  rescue IO::Error
    # The client may have disconnected during compilation.
  end

  private record SaveJob, config : Project::Configuration, outcome : CompileOutcome,
    snapshot : Lightweight::ProjectSnapshot, data : Project::CompileFingerprintData,
    bytes : SnapshotBuffer?, seeds : BodySeeds?

  @save_lock = Mutex.new
  @pending_saves = {} of Project => SaveJob
  @saving = Set(Project).new

  def saves_pending?
    @save_lock.synchronize { !@saving.empty? }
  end

  # One consumer and at most one waiting buffer per project. Replacing a
  # waiting job drops its buffer immediately, even while disk IO is blocked.
  private def schedule_snapshot_save(project, config, outcome, snapshot, data, bytes, seeds)
    unless compile_enabled?
      bytes.try(&.close)
      return
    end
    start = @save_lock.synchronize do
      if previous = @pending_saves[project]?
        previous.bytes.try(&.close)
        LSP::Log.info { "Superseded snapshot save #{previous.snapshot.id} for #{project.root_path}" }
      end
      @pending_saves[project] = SaveJob.new(config, outcome, snapshot, data, bytes, seeds)
      @saving.add?(project)
    end
    return unless start
    @snapshot_saves.add
    Analysis.run_background do
      loop do
        job = @save_lock.synchronize do
          pending = @pending_saves.delete(project)
          @saving.delete(project) unless pending
          pending
        end
        break unless job
        save_snapshot(project, job)
      end
    ensure
      @snapshot_saves.done
    end
  end

  private def save_snapshot(project, job)
    current = -> { project.snapshot_status.generation == job.snapshot.id && project.current_snapshot?(job.snapshot) }
    report = begin
      Lightweight::SnapshotCache.save(project.root_path, job.config, job.outcome, job.snapshot, job.data,
        snapshot_bytes: job.bytes.try(&.to_slice), body_seeds: job.seeds, current: current)
    ensure
      job.bytes.try(&.close)
    end
    if project.save_completed(job.snapshot.id, report)
      emit_project_status unless @scheduler.active_count > 0
    end
  end
end

class Marmennill::Project
  @snapshot_status = SnapshotStatus.new
  @warnings = Set({String, String, Int64}).new

  def snapshot_status
    synchronize { @snapshot_status }
  end

  private def reset_snapshot_policy(config)
    if (previous = @configuration) && previous != config
      @warnings.clear if previous.limits != config.limits
      @snapshot_status = SnapshotStatus.new
    end
  end

  def cache_checked(report)
    @snapshot_status = @snapshot_status.copy_with(cache_load: report)
  end

  def cache_restored(restored, kind)
    report = @snapshot_status.cache_load.not_nil!
    report = report.copy_with(status: "warm_stale") if kind.warm_stale?
    @snapshot_status = SnapshotStatus.new(restored.snapshot.id, snapshot_bytes: restored.snapshot_bytes,
      body_seeds: restored.body_seeds, cache_load: report)
    SnapshotHistory.write(root_path, configuration, @snapshot_status) if kind.exact_hit?
  end

  def analysis_failed(id, issue)
    synchronize do
      return if id < @snapshot_status.generation
      limits = configuration.limits
      @snapshot_status = @snapshot_status.copy_with(generation: id, last_failure: issue,
        cache_save: CacheStatus.new("skipped", "Full analysis failed.", nil))
      SnapshotHistory.write(root_path, configuration, @snapshot_status)
      @warnings.add?({issue.stage, issue.code, limits.snapshot_bytes})
    end
  end

  # Called under the publication lock after the dispatch and inputs match.
  def analysis_completed(id, result)
    @warnings.clear
    path = Lightweight::SnapshotCache.cache_path(root_path, configuration)
    save = if result.snapshot && result.outcome.complete_semantic?
             if Lightweight::SnapshotCache.enabled? && Lightweight::SnapshotCache.store_dir
               CacheStatus.new("pending", "Waiting for snapshot save.", path)
             else
               CacheStatus.new("disabled", "Snapshot cache disabled.", path)
             end
           else
             CacheStatus.new("skipped", "No complete semantic snapshot.", path)
           end
    @snapshot_status = SnapshotStatus.new(id, snapshot_bytes: result.snapshot_bytes.try(&.size.to_i64),
      body_seeds: result.body_seeds, cache_load: @snapshot_status.cache_load, cache_save: save)
    SnapshotHistory.write(root_path, configuration, @snapshot_status)
  end

  def save_completed(id, report)
    synchronize do
      return false unless @snapshot_status.generation == id && @snapshot_status.cache_save.try(&.status) == "pending"
      @snapshot_status = @snapshot_status.copy_with(cache_save: report)
      SnapshotHistory.write(root_path, configuration, @snapshot_status)
      true
    end
  end
end

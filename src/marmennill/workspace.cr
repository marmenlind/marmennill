require "./workspace_status"
require "uri"
require "yaml"
require "wait_group"
require "./text_document"
require "./workspace_read_view"
require "./progress"
require "./compile_scheduler"
require "./relative_requires"
require "./diagnostic_store"
require "./lightweight/code_actions"
require "./lightweight/completion"
require "./lightweight/hover"
require "./lightweight/definitions"
require "./lightweight/implementation"
require "./lightweight/inlay_hints"
require "./lightweight/rename"
require "./lightweight/snapshot_cache"
require "./analysis/*"

# A cache hit identifies an existing publication without committing a new one.
record Marmennill::CompileSummary, outcome : Marmennill::CompileOutcome, snapshot_id : UInt64?, committed : Bool

class Marmennill::Workspace
  # Guarded by @documents_mutex together with dispatch validation and publication.
  @compile_invalidations = {} of String => Time::Instant

  # Clean documents share a generation until an edit, close or reopen.
  # Each per-document entry additionally checks the individual open token.
  private record QueryGeneration, snapshot_id : UInt64, prelude : UInt64, lifetime : UInt64
  @query_cache = {} of String => {UInt64, Int32, QueryGeneration, Lightweight::Query}
  @clean_project_queries = {} of String => {QueryGeneration, Lightweight::Query}
  @hierarchies = {} of String => { {UInt64, UInt64}, Lightweight::Query::BaseHierarchyCache }
  @document_lifetime = 0_u64
  @query_cache_lock = Mutex.new
  # Guards @opened_documents against the background query warm-up, which runs
  # on the compile execution context while the main context mutates the map.
  @documents_mutex = Mutex.new
  getter scheduler : CompileScheduler
  getter? compile_enabled : Bool
  @background_analysis = Atomic(Int32).new(0)
  @full_dispatches = {} of String => UInt64
  @snapshot_saves = WaitGroup.new
  @diagnostic_store = DiagnosticStore.new
  # The workspace filesystem uri.
  getter root_uri : URI?
  # A list of documents that are openened in the text editor.
  getter opened_documents = {} of String => TextDocument
  # A list of projects in this workspace
  getter projects = [] of Project

  @status_lock = Mutex.new
  @status_seq = 0_i64
  @startup_complete = false

  def initialize(@server : LSP::Server, root_uri : String?, *, @emit_project_status = false, settings = Project::Settings.new, compile : Bool = true)
    @compile_enabled = compile
    @scheduler = CompileScheduler.new(enabled: compile)
    @scheduler.on_activity = -> { emit_project_status() } if @emit_project_status
    if (@root_uri = root_uri.try &->URI.parse(String))
      @projects = Project.find_in_workspace_root(@root_uri.not_nil!, settings)
      @projects.each(&.configuration)
      if @projects.size > 0
        LSP::Log.info {
          <<-LOG
          [workspace] Found projects:
          #{@projects.map(&.root_path).join('\n')}
          LOG
        }
      end
    end
  end

  def startup_restored : Nil
    @startup_complete = true
    emit_project_status
  end

  # Include work before scheduler admission (cache restore and watcher debounce).
  def spawn_analysis(&block : ->)
    @background_analysis.add(1)
    spawn do
      block.call
    ensure
      @background_analysis.sub(1)
    end
  end

  def analysis_pending? : Bool
    @background_analysis.get > 0 || scheduler.active_count > 0 || scheduler.pending_count > 0
  end

  def refresh_pending?(project)
    return false unless analysis_pending?
    return true unless project.compile_fingerprint.try(&.outcome.complete_semantic?)
    entry = project.entry_point? || return true
    @documents_mutex.synchronize { compile_invalidated?(entry.to_s) }
  end

  def current_diagnostics
    @documents_mutex.synchronize do
      @diagnostic_store.keys.to_h do |key|
        doc = @opened_documents[key]?
        {key, @diagnostic_store.effective_diagnostics(key, open_token: doc.try(&.open_token),
          version: doc.try(&.version?), saved_contents: doc.try(&.saved_contents), current_contents: doc.try(&.contents))}
      end
    end
  end

  def open_document(params : LSP::DidOpenTextDocumentParams, *, server : LSP::Server? = nil, disk_baseline : String? = nil)
    raw_uri = params.text_document.uri
    uri = URI.parse(raw_uri)
    return unless params.text_document.language_id == "crystal" || Utils.uri_to_path(uri).ends_with?(".cr")
    project = project_for_file(uri)
    document = TextDocument.new(uri, project, params.text_document.text, params.text_document.version)
    document.anchor_disk_overlay(disk_baseline) if disk_baseline
    previous = @documents_mutex.synchronize do
      old = @opened_documents[raw_uri]?
      supersede_overlay_locked(diagnostic_key(raw_uri, uri)) if old
      @opened_documents[raw_uri] = document
      old
    end
    owner = project || project_for_file(uri, require_dependency: false)
    syntax_error = update_syntax(document, owner, server)
    invalidate_document_caches(raw_uri, uri, document) if previous || changed_dependency?(document, owner.try(&.snapshot))
    publish_document_diagnostics(server, raw_uri, document, parsed_ast: document.parsed_ast, syntax_error: syntax_error) if server
    document.release_clean_ast
  ensure
    emit_project_status
  end

  def update_document(server : LSP::Server, params : LSP::DidChangeTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize do
      @opened_documents[file_uri]?.try do |opened_document|
        content_changes = params.content_changes.map { |change| {change.text, change.range} }
        return unless opened_document.update_contents(content_changes, version: params.text_document.version)
        supersede_overlay_locked(diagnostic_key(file_uri, parsed_uri))
        opened_document
      end
    end

    return unless document
    owner = document.project? || project_for_file(parsed_uri, require_dependency: false)
    syntax_error = update_syntax(document, owner, server)
    invalidate_document_caches(file_uri, parsed_uri, document)
    publish_document_diagnostics(server, file_uri, document, parsed_ast: document.parsed_ast, syntax_error: syntax_error)
  ensure
    emit_project_status
  end

  private def update_syntax(document, owner, server)
    return unless owner || (server && !server.client_capabilities?.try(&.ignore_diagnostics?))
    error = document.parse_syntax
    owner.try(&.overlay_state.replace_file_facts(document.path, document.contents, ast: document.parsed_ast, syntax_error: !!error))
    error
  end

  def close_document(server : LSP::Server, params : LSP::DidCloseTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize do
      return unless closed_document = @opened_documents.delete(file_uri)
      # A discarded overlay changes neither the disk epoch nor the saved
      # compiler inputs. The open token already invalidates late replies.
      key = diagnostic_key(file_uri, parsed_uri)
      supersede_overlay_locked(key)
      if server.client_capabilities?.try(&.ignore_diagnostics?)
        @diagnostic_store.delete(key)
        next closed_document
      end
      clear_cross_overlays_locked(server, key)
      if parsed_uri.scheme != "file" || !File.file?(Utils.uri_to_path(parsed_uri))
        @diagnostic_store.delete(key)
        Diagnostics.publish(server, file_uri, [] of LSP::Diagnostic)
      elsif @diagnostic_store.clear_on_close(key) || closed_document.unsaved? || !project_for_diagnostics(parsed_uri) ||
            (!compile_enabled? && @deferred_changes.includes?(closed_document.path))
        # A close may arrive before the save worker finishes. Check the
        # actual disk bytes, including when a dirty buffer is discarded.
        path = closed_document.path
        publish_closed_diagnostics_locked(server, file_uri, key, path, disk_source(path), closing: true)
      end
      closed_document
    end
    owner = document.project? || project_for_file(parsed_uri, require_dependency: false)
    @inlay_hints.close(document.path)
    @dirty_reuse.close(document.path)
    owner.try(&.reference_index.invalidate(document.path))
    owner.try(&.symbol_inventory.invalidate(document.path))
    if @documents_mutex.synchronize { @deferred_changes.delete(document.path) } && owner
      unless document.saved_contents == owner.reference_index.read_disk_source(document.path)
        owner.watched_source(document.path, deleted: !File.exists?(document.path))
        refresh_disk(server, owner)
      end
    end
    owner.try(&.overlay_state.remove_file_facts(Utils.uri_to_path(parsed_uri)))
    invalidate_document_caches(file_uri, parsed_uri, document, clear_source_index: true)
    if project = project_for_diagnostics(parsed_uri)
      refresh_project_call_diagnostics(server, project, except: file_uri)
    end
    emit_project_status
  end

  private def publish_closed_diagnostics_locked(server, uri, key, path, source, *, closing = false)
    syntax = disk_syntax(path, source) if source && source.valid_encoding?
    if compile_enabled?
      @diagnostic_store.rebase_saved(key, source)
    elsif syntax
      @diagnostic_store.set_syntax(key, syntax)
    else
      return unless @diagnostic_store.clear_syntax(key) || closing
    end
    Diagnostics.publish(server, uri, syntax || @diagnostic_store.saved_compiler(key))
  end

  private def disk_source(path)
    File.read(path)
  rescue IO::Error
    nil
  end

  def syntax_diagnostics(sources : Hash(String, String))
    diagnostics = {} of String => Array(LSP::Diagnostic)
    sources.each do |path, source|
      next unless source.valid_encoding?
      if reports = disk_syntax(path, source)
        diagnostics[Utils.path_to_uri(path)] = reports
      end
    end
    diagnostics
  end

  private def disk_syntax(path, source)
    parser = Crystal::Parser.new(source)
    parser.filename = path
    parser.parse
    nil
  rescue error : Crystal::SyntaxException
    reports = Diagnostics.new({path => source})
    reports.append_from_exception(error)
    reports[Utils.path_to_uri(path)]?
  end

  # An editor may send a watcher echo before didSave, or a disk change
  # while it is still deciding whether to reload an open document.
  @deferred_changes = Set(String).new

  def did_change_watched_files(server : LSP::Server, params : LSP::DidChangeWatchedFilesParams)
    ignore_diagnostics = server.client_capabilities?.try(&.ignore_diagnostics?)
    affected = Set(Project).new
    params.changes.each do |event|
      next unless event.type.in?(1, 2, 3)
      uri = URI.parse(event.uri)
      next unless uri.scheme == "file"
      path = File.expand_path(Utils.uri_to_path(uri))
      next unless path.ends_with?(".cr") || File.basename(path).in?("shard.yml", "shard.lock", ".marmennill.yml")
      next if Path[path].parts.includes?(".git")
      next unless project = project_for_file(Utils.parse_file_uri(path), require_dependency: false)
      key = Utils.path_to_uri(path)
      deferred = @documents_mutex.synchronize do
        if @opened_documents.any? { |_, document| document.path == path }
          @deferred_changes << path
          true
        else
          if event.type == 3
            supersede_overlay_locked(key)
            @diagnostic_store.delete(key)
            Diagnostics.publish(server, event.uri, [] of LSP::Diagnostic) unless ignore_diagnostics
          end
          false
        end
      end
      next if deferred
      affected << project
      project.watched_source(path, deleted: event.type == 3)
      project.reference_index.invalidate(path)
      project.symbol_inventory.invalidate(path)
      next if event.type == 3 || !project.workspace_source?(path)
      source = project.reference_index.read_disk_source(path)
      project.symbol_inventory.index(project.root_path, path, source) if source && source.valid_encoding?
      unless compile_enabled? || ignore_diagnostics
        @documents_mutex.synchronize do
          publish_closed_diagnostics_locked(server, event.uri, key, path, source)
        end
      end
    rescue URI::Error
      next
    end
    affected.each { |project| refresh_disk(server, project) }
    emit_project_status
  end

  def did_change_configuration(server, value : JSON::Any)
    settings = Project::Settings.from_lsp(value)
    @projects.each do |project|
      previous = project.configuration
      project.settings = settings
      config = project.read_configuration
      refresh_disk(server, project, config) unless previous == config
    end
    emit_project_status
  end

  private def refresh_disk(server, project, config = project.read_configuration)
    entry = config.entry_point
    dispatch = @documents_mutex.synchronize do
      project.entry_point?.try { |uri| @compile_invalidations[uri.to_s] = Time.instant }
      project.disk_changed(config)
      capture_dispatch_locked(project, entry || project.root_uri) if compile_enabled?
    end
    clear_query_caches(clear_hierarchies: true)
    schedule_disk_compile(server, project, entry, dispatch) if entry && dispatch
  end

  # Keep the installed generation for certified reads until the new disk
  # compilation passes the same dispatch and input checks as a save.
  def reanalyze_disk(server, project)
    return unless compile_enabled?
    return unless entry = project.entry_point?
    project.clear_source_index
    dispatch = @documents_mutex.synchronize do
      @compile_invalidations[entry.to_s] = Time.instant
      capture_dispatch_locked(project, entry)
    end
    clear_query_caches(clear_hierarchies: true)
    schedule_disk_compile(server, project, entry, dispatch)
  end

  private def schedule_disk_compile(server, project, entry, dispatch)
    spawn_analysis do
      select
      when @shutdown.receive?
        next
      when timeout(150.milliseconds)
      end
      # Superseding happens on the reader loop. Only the last generation
      # enters the scheduler, even for many individually delivered events.
      next if @scheduler.superseded?(coalesce_key_for_project(project, entry), dispatch.id)
      compile(server, entry, ignore_cached_result: true, wants_doc: true, dispatch: dispatch)
    end
  end

  # Return true only when the controller must dispatch a new compile.
  def handle_save(server : LSP::Server, params : LSP::DidSaveTextDocumentParams) : Bool
    !prepare_save_compile(server, params).nil?
  end

  def prepare_save_compile(server : LSP::Server, params : LSP::DidSaveTextDocumentParams) : DiagnosticStore::DispatchSnapshot?
    raw_uri = params.text_document.uri
    uri = URI.parse(raw_uri)
    path = Utils.uri_to_path(uri)
    unless path.ends_with?(".cr") || @documents_mutex.synchronize { @opened_documents.has_key?(raw_uri) }
      if File.basename(path).in?("shard.yml", "shard.lock", ".marmennill.yml") && (owner = project_for_file(uri, require_dependency: false))
        config = owner.read_configuration
        refresh_disk(server, owner, config) unless owner.configuration == config
      end
      return
    end
    key = diagnostic_key(raw_uri, uri)
    project = project_for_file(uri, require_dependency: false) || project_for_file(uri)
    document, before, fingerprint, epoch, snapshot = @documents_mutex.synchronize do
      doc = @opened_documents[raw_uri]?
      {doc, doc.try(&.save_snapshot), project.try(&.compile_fingerprint), project.try(&.epoch), project.try(&.snapshot)}
    end

    # Never trust the optional editor text as evidence of what is on disk.
    disk = disk_source(path) if uri.scheme == "file" && File.file?(path)
    config = project.try(&.read_configuration)
    unchanged = compile_enabled? && !project.try(&.snapshot_status.last_failure) && before && disk && (params.text || before.contents) == disk &&
                config && fingerprint &&
                fingerprint.matches?(config, path, disk, snapshot: snapshot, allow_opaque_commands: path.ends_with?(".cr")) &&
                config.entry_point.try { |entry| Utils.uri_to_path(entry) } == project.try(&.diagnostic_target(path))

    dispatch = @documents_mutex.synchronize do
      current = @opened_documents[raw_uri]?
      # A close/reopen or newer edit owns its own overlays and saved state.
      return unless current.same?(document) && current.try(&.save_snapshot) == before
      supersede_overlay_locked(key)
      clear_cross_overlays_locked(server, key)
      rebased = @diagnostic_store.rebase_saved(key, disk)
      if document
        if (text = params.text) && document.contents != text
          @diagnostic_store.clear_syntax(key)
          document.contents = text
          if !compile_enabled? && (reports = disk_syntax(path, text))
            @diagnostic_store.set_syntax(key, reports)
          end
        end
        document.mark_saved(disk)
        @dirty_reuse.close(path) unless document.unsaved?
        @deferred_changes.delete(path)
        project.try(&.overlay_state.replace_file_facts(path, document.contents)) if params.text
      end
      if unchanged && project && project.epoch == epoch && project.compile_fingerprint.same?(fingerprint)
        if @diagnostic_store.clear_on_close(key)
          Diagnostics.publish(server, raw_uri, @diagnostic_store.saved_compiler(key), version: document.try(&.version?))
        end
        nil
      else
        project.disk_changed(config) if project && config && config != project.configuration
        @diagnostic_store.clear_on_save(key)
        unless compile_enabled?
          publish_effective_locked(server, key, raw_uri) unless server.client_capabilities?.try(&.ignore_diagnostics?)
          next
        end
        target = project.try(&.diagnostic_target(path)) || path
        primary = config.try(&.entry_point).try { |entry| Utils.uri_to_path(entry) } == target
        if project && (primary || document.try(&.project?).same?(project))
          project.entry_point?.try { |entry| @compile_invalidations[entry.to_s] = Time.instant }
          project.epoch += 1_u64
          project.compile_fingerprint = nil
        end
        publish_effective_locked(server, key, raw_uri) if rebased
        capture_dispatch_locked(project, uri, target)
      end
    end
    if dispatch || !compile_enabled?
      invalidate_document_caches(raw_uri, uri, document, clear_source_index: true)
    end
    dispatch
  ensure
    emit_project_status
  end

  def format_document(params : LSP::DocumentFormattingParams) : {String, TextDocument}?
    @opened_documents[params.text_document.uri]?.try { |document|
      {Crystal.format(document.contents), document}
    }
  rescue e
    # swallow exceptions silently
  end

  def format_document(params : LSP::DocumentRangeFormattingParams) : {String, TextDocument}?
    @opened_documents[params.text_document.uri]?.try { |document|
      range = params.range
      source = document.contents(range)
      return {source, document} if source.blank?

      formatted = format_in_context(document, range, source) || Crystal.format(source)
      if range.start.character > 0
        leading = source.size - source.lstrip.size
        formatted = source[...leading] + formatted
      end
      if range.end.character > 0
        formatted = formatted.chomp + source[source.rstrip.size..]
      end
      {formatted, document}
    }
  rescue e
    # swallow exceptions silently
  end

  # Format complete lines with their enclosing blocks. Comment boundaries
  # survive the formatter inserting/removing lines elsewhere in the file.
  # Partial lines still use the exact half-open UTF-16 fragment above.
  private def format_in_context(document, range, source)
    return unless range.start.character == 0 && range.start.line > 0
    lines = document.contents.lines(chomp: false)
    last = range.end.line
    if range.end.character > 0
      return unless line = lines[last]?.try(&.chomp)
      return unless range.end.character == PositionUtils.char_to_utf16_index(line, line.size)
      last += 1
    end
    boundary = "# marmennill range boundary"
    return if document.contents.includes?(boundary)
    marked = String.build do |io|
      lines.first(range.start.line).each { |line| io << line }
      io << boundary << '\n' << source
      io << '\n' unless source.ends_with?('\n')
      io << boundary << '\n'
      lines.skip(last).each { |line| io << line }
    end
    formatted = Crystal.format(marked).lines(chomp: false)
    markers = formatted.each_index.select { |i| formatted[i].strip == boundary }.to_a
    return unless markers.size == 2
    formatted[markers.first + 1...markers.last].join
  rescue Crystal::SyntaxException
    # An unrelated incomplete expression need not prevent fragment formatting.
    nil
  end

  # Register before the LSP loop starts. Navigation waits for its own project
  # only, never for a dependency pass or a refresh compile. A slow filesystem
  # must still allow the usual cold-start fallback.
  @startup_restores = {} of Project => Channel(Nil)
  @shutdown = Channel(Nil).new

  def begin_startup_restore : Nil
    emit_project_status
    return unless compile_enabled? && Lightweight::SnapshotCache.enabled?
    @documents_mutex.synchronize do
      @projects.each { |project| @startup_restores[project] = Channel(Nil).new }
    end
  end

  def await_startup_restore(uri : URI? = nil) : Nil
    pending = @documents_mutex.synchronize do
      return if @startup_restores.empty?
      if uri
        return unless project = project_for_file(uri, require_dependency: false)
        return unless ready = @startup_restores[project]?
        [ready]
      else
        @startup_restores.values
      end
    end
    deadline = Time.instant + 250.milliseconds
    pending.each do |ready|
      remaining = deadline - Time.instant
      return if remaining <= Time::Span.zero
      select
      when ready.receive?
      when @shutdown.receive?
        return
      when timeout(remaining)
        return
      end
    end
  end

  def shutting_down?
    @shutdown.closed?
  end

  def restore_cached_snapshot(server : LSP::Server, project : Project) : Lightweight::SnapshotCache::RestoreKind?
    return unless compile_enabled?
    key = coalesce_key_for_project(project, project.root_uri)
    initial_epoch, snapshot_id = @documents_mutex.synchronize do
      return nil if @full_dispatches.has_key?(key) || project.snapshot
      {project.epoch, Lightweight::ProjectSnapshot.next_id}
    end
    config = project.configuration
    return nil unless config.entry_point && config == project.read_configuration

    started = Time.instant
    load = Analysis.run_dedicated do
      Lightweight::SnapshotCache.load(project.root_path, config, epoch: initial_epoch, snapshot_id: snapshot_id, cancel: @shutdown)
    end
    restored = load.restored

    installed_kind : Lightweight::SnapshotCache::RestoreKind? = nil
    @documents_mutex.synchronize do
      project.synchronize do
        next unless project.snapshot.nil? && project.epoch == initial_epoch &&
                    !@full_dispatches.has_key?(key) && !@scheduler.superseded?(key, snapshot_id) &&
                    project.configuration == config && config == project.read_configuration
        project.cache_checked(load.report)
        next unless restored
        kind = restored.kind
        changed = @opened_documents.any? do |_, doc|
          restored.snapshot.includes?(doc.path) && changed_dependency?(doc, restored.snapshot)
        end
        if kind.exact_hit? && changed
          kind = Lightweight::SnapshotCache::RestoreKind::WarmStale
        end
        if project.install_snapshot(restored.snapshot, initial_epoch, warm_stale: kind.warm_stale?, macro_env: restored.macro_env, macro_file_exists: restored.macro_file_exists)
          project.compile_fingerprint = kind.exact_hit? ? restored.fingerprint : nil
          project.cache_restored(restored, kind)
          installed_kind = kind
        end
      end
    end
    return nil unless (final_kind = installed_kind) && restored

    snapshot_installed(server, project, restored.snapshot)
    elapsed_ms = (Time.instant - started).total_milliseconds.round(1)
    LSP::Log.info { "[snapshot-cache] restored #{final_kind} for #{project.root_path} in #{elapsed_ms}ms (#{restored.snapshot.index.types.size} types)" }
    final_kind
  rescue ex
    SnapshotIssue.from(ex, "cache_load", "cache_io_error").log
    nil
  ensure
    @documents_mutex.synchronize { @startup_restores.delete(project) }.try(&.close)
  end

  # Run a top level semantic analysis to compute dependencies.
  def recalculate_dependencies(server, project)
    return unless compile_enabled?
    key = coalesce_key_for_project(project, project.root_uri)
    config, target, dispatch = @documents_mutex.synchronize do
      return if @full_dispatches.has_key?(key)
      config = project.configuration
      return unless target = config.entry_point
      {config, target, capture_dispatch_locked(project, target)}
    end
    Analysis.run_background { project.prepare_member_bindings }
    @scheduler.run(gen_id: dispatch.id, priority: :dependency, coalesce_key: key) do |cancel, client|
      request = project_request(project, target, config, dispatch, true, false, true)
      result = client.run(request, cancel: cancel)
      next unless (snapshot = result.snapshot) && (data = result.fingerprint_data)
      inputs = Project::CompileFingerprint.from_data(result.outcome, config, data)
      installed = commit_dispatch(project, dispatch, inputs, dependencies_only: true) do
        next false if cancel.closed? || @scheduler.superseded?(key, dispatch.id)
        project.install_snapshot(snapshot, dispatch.project_epoch, macro_env: data.macro_env, macro_file_exists: data.macro_file_exists)
      end
      if installed
        snapshot_installed(server, project, snapshot)
        Analysis.run_background { project.prepare_member_bindings }
      end
    end
  rescue ex
    LSP::Log.debug(exception: ex) { "Dependency recalculation failed" }
  end

  def shutdown : Nil
    @shutdown.close
    @scheduler.shutdown_all
    @snapshot_saves.wait
  end

  # Called under @documents_mutex. A successful publication consumes earlier
  # invalidations, but an edit during the run supersedes the whole dispatch.
  private def compile_invalidated?(key : String, since : Time::Instant? = nil) : Bool
    return false unless invalidated = @compile_invalidations[key]?
    !since || invalidated > since
  end

  private def reusable_compile(project, target) : CompileSummary?
    return if project.snapshot_status.last_failure
    key = target.to_s
    snapshot, inputs = @documents_mutex.synchronize do
      return if compile_invalidated?(key)
      {project.snapshot, project.compile_fingerprint}
    end
    return unless snapshot && inputs && snapshot.generation.mode.full_semantic?
    return unless snapshot.generation.target == Utils.uri_to_path(target) && snapshot.dependencies == project.dependencies
    return unless changed_dependencies(project, snapshot).empty?
    return unless inputs.matches?(project.read_configuration)
    @documents_mutex.synchronize do
      return if compile_invalidated?(key) || project.epoch != snapshot.generation.epoch
      return unless project.snapshot.same?(snapshot) && project.compile_fingerprint.same?(inputs)
      CompileSummary.new(inputs.outcome, snapshot.id, committed: false)
    end
  end

  def compile(
    server : LSP::Server,
    file_uri : URI,
    *,
    ignore_diagnostics = server.client_capabilities?.try(&.ignore_diagnostics?) || false,
    ignore_cached_result = false,
    wants_doc = false,
    top_level = false,
    priority : CompilerQueue::Priority = CompilerQueue::Priority::Save,
    dispatch : DiagnosticStore::DispatchSnapshot? = nil,
  ) : CompileSummary?
    return unless compile_enabled?
    project = project_for_file(file_uri, require_dependency: false) || project_for_file(file_uri)
    path = Utils.uri_to_path(file_uri)
    target_path = dispatch.try(&.entry_point) || project.try(&.diagnostic_target(path)) || path
    unless project.try(&.entry_point?).try { |entry| Utils.uri_to_path(entry) } == target_path
      return compile_independent(server, file_uri, project, target_path, dispatch, ignore_diagnostics, priority)
    end
    coalesce_key = coalesce_key_for_project(project, file_uri)
    started = Time.instant
    config, generation = @documents_mutex.synchronize do
      config = project.try(&.configuration)
      return if (top_level || priority.startup?) && @full_dispatches.has_key?(coalesce_key)
      current = dispatch || capture_dispatch_locked(project, file_uri)
      return if @scheduler.superseded?(coalesce_key, current.id)
      @full_dispatches[coalesce_key] = current.id unless top_level
      {config, current}
    end
    entry_point = config.try(&.entry_point)
    target = entry_point || file_uri
    key = target.to_s
    if project && !ignore_cached_result && !top_level && (hit = reusable_compile(project, target))
      return hit
    end

    progress = Progress.new(token: "workspace/compile", title: entry_point ? "Building project" : "Building", message: Utils.uri_to_path(target))
    summary = nil
    with_compile_progress(server, progress, coalesce_key, generation) do
      @scheduler.run(gen_id: generation.id, priority: priority, coalesce_key: coalesce_key) do |cancel, client|
        next "Cancelled." if progress.cancelled?
        request = project_request(project, target, config, generation, top_level, wants_doc, ignore_diagnostics)
        if !top_level && entry_point
          callback = ->(reports : Diagnostics) {
            @documents_mutex.synchronize do
              unless cancel.closed? || progress.cancelled? || compile_invalidated?(key, started) ||
                     @scheduler.superseded?(coalesce_key, generation.id)
                stage_provisional_locked(server, generation, reports, coalesce_key, project)
              end
            end
            nil
          }
        end
        begin
          result = client.run(request, gen_id: generation.id, cancel: cancel, timeout: 120.seconds,
            on_provisional_diagnostics: callback)
          outcome = result.outcome
          diagnostics = result.diagnostics
          snapshot = result.snapshot
          if issue = result.issue
            next "Cancelled." if cancel.closed? || progress.cancelled? || outcome.cancelled?
            if project && !top_level
              warning = @documents_mutex.synchronize do
                next nil if compile_invalidated?(key, started) || @scheduler.superseded?(coalesce_key, generation.id) ||
                            cancel.closed? || project.epoch != generation.project_epoch || project.read_configuration != config
                project.analysis_failed(generation.id, issue)
              end
              next "Superseded." if warning.nil?
              show_failure(server, project, issue) if warning
            end
            next issue.description
          end
          next outcome.to_s unless diagnostics.completed? || (top_level && snapshot)
          if config && (data = result.fingerprint_data)
            inputs = Project::CompileFingerprint.from_data(outcome, config, data)
          end
          saved_path = Utils.uri_to_path(file_uri) if dispatch && entry_point && !top_level
          committed = commit_dispatch(project, generation, inputs, saved_path: saved_path) do
            next false if compile_invalidated?(key, started) || progress.cancelled? || cancel.closed? ||
                          @scheduler.superseded?(coalesce_key, generation.id)
            next false if project && snapshot && !project.install_snapshot(snapshot, generation.project_epoch, macro_env: data.try(&.macro_env), macro_file_exists: data.try(&.macro_file_exists) || {} of String => Bool)
            if project && snapshot
              @opened_documents.each_value do |doc|
                next unless doc.disk_overlay? && snapshot.includes?(doc.path) && snapshot.generation.source_digest(doc.path) == doc.content_sha256
                doc.mark_saved
                @dirty_reuse.close(doc.path)
              end
            end
            project.compile_fingerprint = inputs if project
            if project && !top_level && diagnostics.completed?
              project.analysis_completed(generation.id, result)
            end
            staged = @diagnostic_store.promote_provisional(generation.id)
            if diagnostics.completed? && !ignore_diagnostics
              publish_compiler_diagnostics_locked(server, diagnostics, true, generation, staged, coalesce_key, project)
            end
            @compile_invalidations.delete(key) if outcome.complete_semantic?
            true
          end
          unless committed
            if !top_level && priority.startup? && outcome.recoverable_source_errors? && !ignore_diagnostics &&
               project && config && inputs && reconcile_startup_reports(project, generation, config, inputs, diagnostics, coalesce_key, cancel, progress)
              refresh_project_call_diagnostics(server, project, force_publish: true)
            end
            next "Superseded."
          end
          if project && snapshot
            snapshot_installed(server, project, snapshot)
            if !top_level && outcome.complete_semantic? && snapshot.generation.mode.full_semantic? && config && (data = result.fingerprint_data) &&
               Lightweight::SnapshotCache.enabled? && Lightweight::SnapshotCache.store_dir
              schedule_snapshot_save(project, config, outcome, snapshot, data, result.take_snapshot_bytes, result.body_seeds)
            end
          elsif project && diagnostics.completed?
            refresh_project_call_diagnostics(server, project, force_publish: true)
          end
          next outcome.to_s unless outcome.complete_semantic?
          summary = CompileSummary.new(outcome, snapshot.try(&.id), committed: true)
          "Completed successfully."
        ensure
          result.try(&.snapshot_bytes).try(&.close)
          rollback_and_republish_provisional(server, generation.id) unless committed
        end
      end || "Cancelled."
    end
    summary
  ensure
    if generation && coalesce_key && !top_level
      @documents_mutex.synchronize do
        @full_dispatches.delete(coalesce_key) if @full_dispatches[coalesce_key]? == generation.id
      end
    end
  end

  private def with_compile_progress(server, progress, coalesce_key, generation, &)
    progress.report(server) do
      done = Channel(Nil).new
      spawn do
        select
        when progress.cancellation.receive?
          @scheduler.cancel_generation(coalesce_key, generation.id)
        when done.receive?
        end
      end
      begin
        yield
      ensure
        done.close
      end
    end
  end

  private def project_request(project, target, config, dispatch, top_level, wants_doc, ignore_diagnostics)
    operation = top_level ? WorkerOperation::TopLevel : WorkerOperation::FullProject
    WorkerProtocol::AnalyzeRequest.new(operation, project.try(&.root_path) || File.dirname(Utils.uri_to_path(target)),
      Utils.uri_to_path(target), config.try(&.lib_path), dispatch.flags, wants_doc, ignore_diagnostics, false, "",
      dispatch, {} of String => String, [] of {String, String}, **request_limits(config))
  end

  # Diagnostics for specs and secondary executables have their own
  # generation. They never install a snapshot over the primary entrypoint.
  private def compile_independent(server, uri, project, target, dispatch, ignore_diagnostics, priority)
    config, generation = @documents_mutex.synchronize do
      {project.try(&.configuration), dispatch || capture_dispatch_locked(project, uri, target)}
    end
    owner = independent_key(target)
    key = diagnostic_key(uri.to_s, uri)
    summary = nil
    progress = Progress.new(token: "workspace/compile", title: "Building", message: target)
    with_compile_progress(server, progress, owner, generation) do
      @scheduler.run(gen_id: generation.id, priority: priority, coalesce_key: owner) do |cancel, client|
        next "Cancelled." if progress.cancelled?
        next "Missing target." unless source = disk_source(target)
        request = WorkerProtocol::AnalyzeRequest.new(:standalone_overlay, project.try(&.root_path) || File.dirname(target),
          target, config.try(&.lib_path), generation.flags, false, ignore_diagnostics, false, "",
          generation, {} of String => String, [{target, source}], **request_limits(config))
        result = client.run(request, cancel: cancel)
        next result.error if result.issue
        next result.outcome.to_s unless result.diagnostics.completed?
        committed = @documents_mutex.synchronize do
          next false if cancel.closed? || progress.cancelled? || @scheduler.superseded?(owner, generation.id)
          next false unless project.try(&.configuration) == config && config == project.try(&.read_configuration) &&
                            generation.flags == (config.try(&.flags) || [] of String) && disk_source(target) == source
          next false unless @diagnostic_store.snapshot_valid?(generation, generation.project_epoch, current_doc_versions_locked, key)
          unless ignore_diagnostics
            reports = result.diagnostics.init_value(key)
            publish_compiler_diagnostics_locked(server, reports, false, generation, nil, owner, project, key)
          end
          true
        end
        next "Superseded." unless committed
        next result.outcome.to_s unless result.outcome.complete_semantic?
        summary = CompileSummary.new(result.outcome, nil, committed: true)
        "Completed successfully."
      end || "Cancelled."
    end
    summary
  end

  private def diagnostic_owned?(key, project)
    return true unless project && @projects.size > 1
    owner = project_for_file(URI.parse(key), require_dependency: false)
    !owner || owner.same?(project)
  end

  private def stage_provisional_locked(server, dispatch, diagnostics, owner, project)
    docs = current_doc_versions_locked
    open_uris = @opened_documents.to_h { |raw, doc| {diagnostic_key(raw, doc.uri), raw} }
    diagnostics.each do |key, reports|
      next if docs[key]?.try(&.unsaved) || @diagnostic_store.has_syntax?(key)
      next unless @diagnostic_store.snapshot_valid?(dispatch, dispatch.project_epoch, docs, key)
      next if reports == @diagnostic_store.saved_compiler(key, owner)
      next unless diagnostic_owned?(key, project)
      @diagnostic_store.stage_provisional(dispatch.id, key, reports, owner)
      publish_effective_locked(server, key, open_uris[key]? || key)
    end
  end

  private def publish_effective_locked(server, key, raw, checked = nil)
    uri = raw || @opened_documents.find { |name, doc| diagnostic_key(name, doc.uri) == key }.try(&.[0]) || key
    doc = @opened_documents[uri]?
    reports = @diagnostic_store.effective_diagnostics(key, open_token: doc.try(&.open_token),
      version: doc.try(&.version?), saved_contents: doc.try(&.saved_contents), current_contents: doc.try(&.contents), checked: checked)
    Diagnostics.publish(server, uri, reports, version: doc.try(&.version?))
  end

  private def rollback_and_republish_provisional(server, gen_id)
    @documents_mutex.synchronize do
      @diagnostic_store.rollback_provisional(gen_id).each do |key|
        publish_effective_locked(server, key, nil)
      end
    end
  end

  private def project_for_file(file_uri : URI, *, require_dependency = true) : Project?
    Project.best_fit_for_file(@projects, file_uri, require_dependency: require_dependency)
  end

  private def coalesce_key_for_project(project, uri)
    project ? "project:#{project.root_uri}" : "standalone:#{diagnostic_key(uri.to_s, uri)}"
  end

  private def independent_key(target)
    "save:#{Utils.path_to_uri(target)}"
  end

  private def capture_dispatch_locked(project, uri, target = nil)
    entry = project.try(&.entry_point?).try { |file| Utils.uri_to_path(file) }
    target ||= entry || Utils.uri_to_path(uri)
    dispatch = DiagnosticStore::DispatchSnapshot.new(project.try(&.epoch) || 0_u64,
      target, project.try(&.flags.dup) || [] of String,
      current_doc_versions_locked, Lightweight::ProjectSnapshot.next_id)
    key = target == entry ? coalesce_key_for_project(project, uri) : independent_key(target)
    @scheduler.supersede(key, dispatch.id)
    dispatch
  end

  private def current_doc_versions_locked : Hash(String, DiagnosticStore::DocumentVersion)
    @opened_documents.to_h do |raw_uri, document|
      version = DiagnosticStore::DocumentVersion.new(document.open_token, document.version?, document.unsaved?)
      {diagnostic_key(raw_uri, document.uri), version}
    end
  end

  private def commit_dispatch(project, dispatch, inputs, *, dependencies_only = false, saved_path : String? = nil, &)
    @documents_mutex.synchronize do
      return yield unless project
      project.synchronize do
        return false unless project.epoch == dispatch.project_epoch
        return false unless project.entry_point?.try { |uri| Utils.uri_to_path(uri) } == dispatch.entry_point && project.flags == dispatch.flags
        return false unless project.configuration == project.read_configuration
        docs = current_doc_versions_locked
        dependencies = inputs.try(&.dependencies) || project.dependencies
        dependencies.each do |path|
          key = Utils.path_to_uri(path)
          captured = dispatch.doc_versions[key]?
          current = docs[key]?
          if captured.try(&.unsaved) || current.try(&.unsaved)
            return false unless current && current == captured
            # Only a disk-backed buffer can be committed against its live
            # contents. Validate both the dispatch identity and compiler bytes.
            if (overlay = @opened_documents[key]?) && overlay.disk_overlay? && overlay.open_token == current.open_token
              return false unless inputs ? inputs.digests[path]? == overlay.content_sha256 : disk_source(path) == overlay.contents
              next
            end
            # A stable dirty sibling is an overlay on the disk compilation.
            # Even a syntax failure can return diagnostics without a fingerprint.
            return false unless saved_path && path != saved_path
            return false if inputs && !inputs.digests.has_key?(saved_path)
          else
            next if @diagnostic_store.snapshot_valid?(dispatch, project.epoch, docs, key)
            return false unless dependencies_only || !project.dependencies.includes?(path)
            return false unless current && current.open_token == captured.try(&.open_token)
          end
          return false unless document = @opened_documents.each_value.find { |doc| doc.open_token == current.open_token }
          if inputs
            return false unless inputs.digests[path]? == document.saved_sha256
          else
            return false unless document.saved_contents == disk_source(path)
          end
        end
        return false if inputs && (!inputs.inputs_current? || !inputs.macro_inputs_match?)
        yield
      end
    end
  end

  # A first open can invalidate the disk snapshot while leaving every
  # reported location in the entry point intact. Keep only those reports.
  private def reconcile_startup_reports(project, dispatch, config, inputs, diagnostics, owner, cancel, progress) : Bool
    @documents_mutex.synchronize do
      project.synchronize do
        return false unless project.epoch == dispatch.project_epoch && project.configuration == config
        return false unless entry = config.entry_point
        path = Utils.uri_to_path(entry)
        key = Utils.path_to_uri(path)
        return false unless path == dispatch.entry_point && config.flags == dispatch.flags
        return false if dispatch.doc_versions.has_key?(key) || @diagnostic_store.has_syntax?(key)
        return false unless diagnostic_owned?(key, project) && (reports = diagnostics[key]?) && !reports.empty?
        return false unless document = @opened_documents.each_value.find { |doc| doc.path == path }
        return false if document.dirty? || !document.unsaved? || document.syntax_error? || document.disk_overlay?
        return false unless (saved = document.saved_contents) && document.saved_sha256 == inputs.digests[path]?
        contents = document.contents
        return false unless saved.ends_with?('\n') && contents.starts_with?(saved) && contents.ends_with?('\n')
        contents.byte_slice(saved.bytesize..).each_line do |line|
          return false unless line.blank? || line.lstrip.starts_with?('#')
        end

        docs = current_doc_versions_locked
        inputs.dependencies.each do |dependency|
          next if dependency == path
          uri = Utils.path_to_uri(dependency)
          current = docs[uri]?
          return false if current.try(&.unsaved) || current != dispatch.doc_versions[uri]?
        end
        return false unless project.read_configuration == config && inputs.inputs_current? && inputs.macro_inputs_match?
        return false if cancel.closed? || progress.cancelled? || @scheduler.superseded?(owner, dispatch.id)
        @diagnostic_store.set_saved_compiler(key, reports, owner, saved)
        true
      end
    end
  end

  private def publish_compiler_diagnostics_locked(server, diagnostics, project_compile, dispatch : DiagnosticStore::DispatchSnapshot? = nil,
                                                  staged : Set(String)? = nil, owner = "", project : Project? = nil, focus : String? = nil)
    open_uris = @opened_documents.to_h { |raw_uri, document| {diagnostic_key(raw_uri, document.uri), raw_uri} }
    current_docs = current_doc_versions_locked
    # A missing URI on a completed run can mean a require was removed.
    previous = @diagnostic_store.saved_keys(owner).to_set
    dropped = previous.reject { |key| diagnostics.has_key?(key) }.to_set
    dropped.each { |key| diagnostics.init_value(key) }
    diagnostics.each do |key, reports|
      if reports.empty? && key != focus && !previous.includes?(key)
        next unless project_compile
        # The compiler lists every require, including the entire prelude.
        # Only send an external clear when this target had reports there.
        next if project && !project.owns_path?(Utils.uri_to_path(key))
      end
      next unless diagnostic_owned?(key, project)
      next if dispatch && !dropped.includes?(key) && !@diagnostic_store.snapshot_valid?(dispatch, dispatch.project_epoch, current_docs, key)
      uri = open_uris[key]? || key
      opened = @opened_documents[uri]?
      unless reports.empty?
        source = opened.try { |doc| doc.disk_overlay? ? doc.contents : doc.saved_contents } || disk_source(Utils.uri_to_path(key))
      end
      published = staged.try(&.includes?(key)) && @diagnostic_store.saved_compiler(key, owner).to_json == reports.to_json
      @diagnostic_store.set_saved_compiler(key, reports, owner, source)
      next if published || @diagnostic_store.has_syntax?(key) || (opened.try(&.unsaved?) && !dropped.includes?(key))
      publish_effective_locked(server, key, uri)
    end
  end

  private def publish_syntax_diagnostic(server : LSP::Server, file_uri : String, document : TextDocument, key : String, error : Crystal::SyntaxException)
    uri = document.uri
    diagnostics = Diagnostics.new({document.path => document.contents})
    diagnostics.append_from_exception(error)
    @documents_mutex.synchronize do
      clear_cross_overlays_locked(server, key)
      @diagnostic_store.set_syntax(key, diagnostics.values.flatten)
      Diagnostics.publish(server, file_uri, @diagnostic_store.effective_diagnostics(key, open_token: document.open_token, version: document.version?), version: document.version?)
    end
    if project = project_for_diagnostics(uri)
      refresh_project_call_diagnostics(server, project, except: file_uri)
    end
  end

  private def publish_document_diagnostics(server : LSP::Server, file_uri : String, document : TextDocument, *, parsed_ast : Crystal::ASTNode? = nil, syntax_error : Crystal::SyntaxException? = nil)
    return if server.client_capabilities?.try(&.ignore_diagnostics?)

    uri = document.uri
    contents = document.contents
    key = diagnostic_key(file_uri, uri)
    if syntax_error
      publish_syntax_diagnostic(server, file_uri, document, key, syntax_error)
      return
    end
    ast = parsed_ast || begin
      parser = Crystal::Parser.new(contents)
      parser.filename = document.path
      parser.parse
    rescue error : Crystal::SyntaxException
      publish_syntax_diagnostic(server, file_uri, document, key, error)
      return
    end

    if project = project_for_diagnostics(uri)
      publish_project_call_diagnostics(server, file_uri, document, project, ast)
      refresh_project_call_diagnostics(server, project, except: file_uri)
      return
    end
    @documents_mutex.synchronize do
      if @diagnostic_store.clear_syntax(key)
        Diagnostics.publish(server, file_uri, @diagnostic_store.saved_compiler(key), version: document.version?)
      end
    end
    return unless uri.scheme == "file"

    project = project_for_file(uri, require_dependency: false)
    target = project.try(&.diagnostic_target(document.path)) || document.path
    # Retain immediate local proofs while a secondary target is queued.
    if project && document.unsaved? && document.path.starts_with?(File.join(project.root_path, "src", ""))
      publish_project_call_diagnostics(server, file_uri, document, project, ast)
    end
    return unless compile_enabled?
    version = document.version?
    token = document.open_token
    dispatch, overrides = @documents_mutex.synchronize do
      return unless @opened_documents[file_uri]?.same?(document) && document.version? == version && document.contents == contents
      snapshot = DiagnosticStore::DispatchSnapshot.new(project.try(&.epoch) || 0_u64, target, project.try(&.flags.dup) || [] of String,
        current_doc_versions_locked, supersede_overlay_locked(key))
      {snapshot, standalone_overrides_locked(document)}
    end
    spawn_analysis do
      @scheduler.run(gen_id: dispatch.id, priority: :interactive, coalesce_key: "standalone:#{key}") do |cancel, client|
        source = overrides[target]? || disk_source(target)
        next unless source
        request = WorkerProtocol::AnalyzeRequest.new(:standalone_overlay, project.try(&.root_path) || "", target, project.try(&.default_lib_path),
          dispatch.flags, false, false, true, "", dispatch, overrides, [{target, source}], **request_limits(project.try(&.configuration)))
        diagnostics = client.run(request, cancel: cancel).diagnostics
        @documents_mutex.synchronize do
          next if cancel.closed? || !diagnostics.completed? || @diagnostic_store.has_syntax?(key)
          next unless @opened_documents[file_uri]?.same?(document) && document.open_token == token &&
                      document.version? == version && document.contents == contents && !project_for_diagnostics(uri)
          next unless dispatch.flags == (project.try(&.flags) || [] of String) && dispatch.entry_point == (project.try(&.diagnostic_target(document.path)) || document.path)
          docs = current_doc_versions_locked
          # A sibling may have been edited, saved, closed or reopened while
          # this request was queued. Validate the entire input set atomically.
          next unless overrides == standalone_overrides_locked(document)
          next unless dispatch.doc_versions.all? { |name, captured| !captured.unsaved || docs[name]? == captured }
          affected = @diagnostic_store.clear_cross_overlays(key).to_set
          diagnostics.each do |other, reports|
            next if other == key || reports.empty? || !diagnostic_owned?(other, project)
            next unless @diagnostic_store.snapshot_valid?(dispatch, dispatch.project_epoch, docs, other)
            @diagnostic_store.set_cross_overlay(key, other, reports)
            affected << other
          end
          affected.each { |other| publish_effective_locked(server, other, nil) }
          @diagnostic_store.set_overlay_compiler(key, diagnostics.init_value(key)[key], token, version)
          publish_effective_locked(server, key, file_uri)
        end
      end
    end
  end

  private def standalone_overrides_locked(document)
    overrides = {document.path => document.contents}
    @opened_documents.each_value do |other|
      overrides[other.path] = other.contents if other.path.ends_with?(".cr") && other.unsaved?
    end
    overrides
  end

  private def clear_cross_overlays_locked(server, key)
    @diagnostic_store.clear_cross_overlays(key).each { |other| publish_effective_locked(server, other, nil) }
  end

  private def supersede_overlay_locked(key)
    id = Lightweight::ProjectSnapshot.next_id
    @scheduler.supersede("standalone:#{key}", id)
    id
  end

  private def unsaved_siblings_locked(path, project, snap)
    @opened_documents.values.compact_map do |opened|
      other_path = opened.path
      next if other_path == path || !opened.unsaved?
      next unless snap ? snap.includes?(other_path) : project.dependencies.includes?(other_path)
      {other_path, opened.contents, opened.saved_contents}
    end
  end

  private def publish_project_call_diagnostics(server, file_uri, document, project, ast, *, force_publish = false)
    key = diagnostic_key(file_uri, document.uri)
    path = document.path
    version = document.version?
    contents = document.contents
    saved = document.saved_contents
    needs_check = document.unsaved? && saved && contents.bytesize <= ProjectCallDiagnostics::MAX_SOURCE_BYTES
    snap = project.snapshot
    if needs_check && !snap
      await_startup_restore(document.uri)
      snap = project.snapshot
      return if snap.try(&.includes?(path)) && !@diagnostic_store.has_syntax?(key)
    end
    epoch = project.epoch
    if needs_check && saved
      siblings = @documents_mutex.synchronize { unsaved_siblings_locked(path, project, snap) }
      if !snap || project.editor_snapshot?(snap) { saved_inputs_match?(snap) }
        checker = if snap && snap.includes?(path)
                    snap.call_diagnostics
                  else
                    ProjectCallDiagnostics.from_indexes(snap.try(&.index) || project.source_index, Lightweight::PreludeIndex.available[0])
                  end
        result = checker.try(&.check(path, ast, saved, siblings, source: contents))
      end
    end
    @documents_mutex.synchronize do
      return unless @opened_documents[file_uri]?.same?(document) && document.version? == version && document.contents == contents
      return unless snap.same?(project.snapshot) && project.epoch == epoch && document.saved_contents == saved
      return if siblings && siblings != unsaved_siblings_locked(path, project, snap)
      cleared_syntax = @diagnostic_store.clear_syntax(key)
      had_tracking = @diagnostic_store.tracking_local?(key)
      saved_reports = @diagnostic_store.saved_compiler(key)
      retained = @diagnostic_store.retain_saved_diagnostics(saved_reports, saved, contents, result.try(&.checked))
      reports = result.try(&.diagnostics) || [] of LSP::Diagnostic
      current = reports + retained
      track = document.unsaved? && (had_tracking || !current.empty? || retained != saved_reports)
      @diagnostic_store.set_local_proved(key, document.unsaved? ? reports : [] of LSP::Diagnostic, track: track)
      if cleared_syntax || had_tracking || !reports.empty? || retained != saved_reports || force_publish
        publish_effective_locked(server, key, file_uri, result.try(&.checked))
      end
    end
  end

  private def refresh_project_call_diagnostics(server, project, *, except : String? = nil, force_publish = false)
    return if server.client_capabilities?.try(&.ignore_diagnostics?)
    documents = @documents_mutex.synchronize { @opened_documents.to_a }
    documents.each do |file_uri, document|
      next if file_uri == except || !document.unsaved? || !project.dependencies.includes?(document.path) || !diagnostic_owned?(file_uri, project)
      key = diagnostic_key(file_uri, document.uri)
      next if @diagnostic_store.has_syntax?(key)
      next if except && !@diagnostic_store.tracking_local?(key)
      parser = Crystal::Parser.new(document.contents)
      parser.filename = document.path
      publish_project_call_diagnostics(server, file_uri, document, project, parser.parse, force_publish: force_publish)
    rescue Crystal::SyntaxException
    end
  end

  private def diagnostic_key(file_uri : String, uri : URI) : String
    uri.scheme == "file" ? Utils.path_to_uri(Utils.uri_to_path(uri)) : file_uri
  end

  private def project_for_diagnostics(uri : URI) : Project?
    return unless uri.scheme == "file"
    project = project_for_file(uri, require_dependency: false) || project_for_file(uri)
    return unless project && (entry = project.entry_point?)
    project if project.diagnostic_target(Utils.uri_to_path(uri)) == Utils.uri_to_path(entry)
  end

  private def snapshot_installed(server, project, snapshot)
    clear_query_caches(clear_hierarchies: true)
    warm_query_cache(project, snapshot.id)
    refresh_project_call_diagnostics(server, project, force_publish: snapshot.generation.mode.full_semantic?)
  end

  private def lightweight_query_for(document : TextDocument, completion_source : String? = nil, *, cache : Bool = true, parsed_ast : Crystal::ASTNode? = nil,
                                    project = document.project? || project_for_file(document.uri, require_dependency: false),
                                    snap = project.try(&.snapshot), external = {} of String => String, extra_roots = nil) : Lightweight::Query?
    cache_document = cache && completion_source.nil? && external.empty?
    cache_key = document.uri.to_s
    version = document.version_number
    if project && !snap && !Lightweight::PreludeIndex.get
      project.source_snapshot
    end
    # A full semantic index already includes its compiled stdlib. Use the
    # additional source prelude as soon as its generation is published.
    prelude, prelude_generation = if snap.try(&.generation.mode.full_semantic?)
                                    Lightweight::PreludeIndex.snapshot
                                  else
                                    Lightweight::PreludeIndex.available
                                  end
    generation = @query_cache_lock.synchronize do
      key = QueryGeneration.new(snap.try(&.id) || 0_u64, prelude_generation, @document_lifetime)
      if cache_document && (cached = @query_cache[cache_key]?) && cached[0] == document.open_token && cached[1] == version && cached[2] == key
        return cached[3]
      end
      key
    end

    hierarchy_key = {generation.snapshot_id, generation.prelude}
    if project
      root = project.root_uri.to_s
      hierarchy = @query_cache_lock.synchronize do
        entry = @hierarchies[root]?
        entry && entry[0] == hierarchy_key ? entry[1] : Lightweight::Query::BaseHierarchyCache.new
      end
    end
    query = if project && snap
              edited = Lightweight::MemberSources.new
              overlay = project_overlay(document, completion_source, project, snap, external, edited, parsed_ast: parsed_ast)
              if overlay.nil? && !completion_source
                clean = true
                shared_clean_query(project, snap, prelude, generation, hierarchy)
              else
                replaced = external.keys.to_set unless external.empty?
                Lightweight::Query.new(snap.index, snap.summary, overlay: overlay, secondary: prelude,
                  base_hierarchy: hierarchy, replaced_files: replaced, completion_overlay: !!completion_source)
              end
            else
              base, overlay = relative_require_indexes(document, completion_source, project.try(&.source_snapshot), extra_roots)
              if base
                Lightweight::Query.new(base, overlay: overlay, secondary: prelude, base_hierarchy: hierarchy)
              elsif overlay || prelude
                Lightweight::Query.new(overlay || Lightweight::Index.new, secondary: prelude)
              end
            end

    # Clean executable snapshots already contain instantiated method bodies.
    # Overlays, library templates and top-level passes need source witnesses.
    if query && project && !query.source_member_body && source_bindings?(project, snap, query)
      source_changes = -> {
        changes = changed_dependencies(project, snap, include_uncompiled: true).to_h do |doc|
          source = doc.same?(document) ? completion_source || doc.contents : doc.contents
          {doc.path, source}
        end
        external.merge(changes)
      }
      query.source_member_body = ->(definition : Crystal::Def, filename : String, owner : String) do
        project.member_body(definition, filename, owner, source_changes.call, prelude)
      end
      query.source_members = -> { project.member_bindings(source_changes.call, prelude) }
      query.source_callers = ->(filename : String, method : String) do
        project.sources_calling(filename, method, source_changes.call, prelude.try(&.imports), edited)
      end
    end
    if root && hierarchy && query
      @documents_mutex.synchronize do
        if project.try(&.snapshot).try(&.id) == snap.try(&.id) && Lightweight::PreludeIndex.snapshot[1] == prelude_generation
          @query_cache_lock.synchronize do
            @hierarchies[root] = {hierarchy_key, hierarchy}
          end
        end
      end
    end
    return query unless cache_document && query
    @documents_mutex.synchronize do
      return query unless @opened_documents[cache_key]?.same?(document) && document.version_number == version
      return query unless project.try(&.snapshot).try(&.id) == snap.try(&.id) && Lightweight::PreludeIndex.snapshot[1] == generation.prelude
      @query_cache_lock.synchronize do
        return query unless @document_lifetime == generation.lifetime
        @query_cache[cache_key] = {document.open_token, version, generation, query}
        if root && hierarchy
          @hierarchies[root] = {hierarchy_key, hierarchy}
          @clean_project_queries[root] = {generation, query} if clean
        end
      end
    end
    query
  end

  private def source_bindings?(project, snap, query)
    query.overlay? || project.library_mode? || !snap.try(&.generation.mode.full_semantic?)
  end

  private def shared_clean_query(project, snap, prelude, generation, hierarchy) : Lightweight::Query
    key = project.root_uri.to_s
    @query_cache_lock.synchronize do
      if cached = @clean_project_queries[key]?
        return cached[1] if cached[0] == generation
      end
    end
    query = Lightweight::Query.new(snap.index, snap.summary, secondary: prelude, base_hierarchy: hierarchy)
    if project.library_mode?
      empty_changes = {} of String => String
      query.source_member_body = ->(definition : Crystal::Def, filename : String, owner : String) do
        project.member_body(definition, filename, owner, empty_changes, prelude)
      end
      query.source_members = -> { project.member_bindings(empty_changes, prelude) }
      query.source_callers = ->(filename : String, method : String) do
        project.sources_calling(filename, method, empty_changes, prelude.try(&.imports))
      end
    end
    query
  end

  private def warm_query_cache(project, snapshot_id)
    spawn do
      documents = @documents_mutex.synchronize { @opened_documents.values.dup }
      documents.each_with_index do |document, i|
        break unless (snap = project.snapshot) && snap.id == snapshot_id
        owner = document.project? || project_for_file(document.uri, require_dependency: false)
        next unless owner.same?(project)
        lightweight_query_for(document, project: project, snap: snap)
        Fiber.yield if (i & 7) == 7
      end
    end
  end

  private def invalidate_document_caches(
    file_uri : String,
    parsed_uri : URI,
    document : TextDocument?,
    *,
    clear_source_index : Bool = false,
  )
    project = project_for_file(parsed_uri)
    doc_project = document.try(&.project?)
    if clear_source_index
      (project || doc_project || project_for_file(parsed_uri, require_dependency: false)).try(&.clear_source_index)
    end
    @documents_mutex.synchronize do
      now = Time.instant
      @compile_invalidations[file_uri] = now
      [doc_project, project].compact.uniq.each do |target_project|
        target_project.entry_point?.try { |entry| @compile_invalidations[entry.to_s] = now }
      end
    end

    clear_query_caches
  end

  private def clear_query_caches(*, clear_hierarchies : Bool = false)
    @query_cache_lock.synchronize do
      @document_lifetime += 1
      @hierarchies.clear if clear_hierarchies
      @query_cache.clear
      @clean_project_queries.clear
    end
  end

  private def changed_dependencies(project : Project, snap, *, include_uncompiled = false, include_macro_inputs = false)
    dependencies = snap.try(&.dependencies) || project.dependencies
    dependencies_incomplete = include_uncompiled || dependencies.size <= 1
    @documents_mutex.synchronize do
      @opened_documents.values.select do |opened|
        path = opened.path
        dependency = dependencies.includes?(path) || (include_macro_inputs && snap.try(&.generation.source_digest(path))) ||
                     dependencies_incomplete && project.owns_path?(path)
        dependency && changed_dependency?(opened, snap)
      end
    end
  end

  private def changed_dependency?(document : TextDocument, snap) : Bool
    return true if document.dirty? || document.unsaved?
    return false unless snap
    path = document.path
    return snap.includes?(path) unless digest = snap.generation.source_digest(path)
    document.content_sha256 != digest
  end

  private def saved_inputs_match?(snap)
    @documents_mutex.synchronize do
      @opened_documents.each_value.all? do |opened|
        next true unless digest = snap.generation.source_digest(opened.path)
        if snap.includes?(opened.path)
          opened.saved_sha256 == digest
        else
          !changed_dependency?(opened, snap)
        end
      end
    end
  end

  private def project_overlay(document : TextDocument, completion_source : String?, project : Project, snap, external, edited, *, parsed_ast : Crystal::ASTNode? = nil) : Lightweight::Index?
    path = document.path
    sources = external.merge(changed_dependencies(project, snap).to_h { |opened| {opened.path, opened.contents} })
    if document.dirty? || completion_source || !snap.includes?(path) || external.has_key?(path)
      sources[path] = completion_source || document.contents
    end
    return if sources.empty?

    opened_sources = open_buffer_sources.merge!(sources)
    RelativeRequires.new(opened_sources).overlay(sources.keys, snap, flags: project.require_graph.flags,
      members: edited, parsed_path: path, parsed_ast: parsed_ast)
  end

  private def open_buffer_sources
    @documents_mutex.synchronize do
      @opened_documents.values.to_h { |opened| {File.expand_path(opened.path), opened.contents} }
    end
  end

  private def relative_require_indexes(document : TextDocument, completion_source : String?, snapshot : Project::SourceIndex?, extra_roots)
    root = File.expand_path(document.path)
    opened_sources = open_buffer_sources
    opened_sources[root] = completion_source || document.contents
    RelativeRequires.new(opened_sources, snapshot).indexes(root, extra_roots)
  end

  private def request_query(document, state, completion_source = nil, *, parsed_ast = nil, cache = true, extra_roots = nil)
    query = lightweight_query_for(document, completion_source, cache: cache, parsed_ast: parsed_ast,
      project: state.project, snap: state.snapshot, external: state.external, extra_roots: extra_roots)
    # Keep read-specific permissions out of shared query caches.
    return query unless query && (seed = state.seed) && !completion_source
    query.dup.tap do |copy|
      copy.seed_alignment = seed
      copy.provenance = state.view.try(&.provenance)
    end
  end

  private def body_filename(uri, query, state)
    # A filename enables method-body inference. Exclude stale compiled bodies
    # when there is neither eligible site evidence nor a source-backed query.
    project = state.project
    Utils.uri_to_path(uri) if !query.summary? || state.compiled || (project && source_bindings?(project, state.snapshot, query))
  end

  private def cursor_facts(document, position, view)
    facts = view.maps[document.path]?.try(&.current) || Lightweight::DocumentFacts.new(document.uri.to_s, document.contents, document.version_number)
    token = facts.authored_token_at(position.line, position.character)
    {facts, token, token.try(&.role.comment_or_string?)}
  end

  def hover(server : LSP::Server, file_uri : URI, position : LSP::Position, *, provenance : Lightweight::ReadProvenance? = nil)
    with_read_view(file_uri, :hover, provenance) do |text_document, state, view|
      _, token, excluded = cursor_facts(text_document, position, view)
      next if excluded
      if hover = view.hover(text_document.path, position, token)
        next hover
      end
      source = fix_source(text_document.contents)
      if query = request_query(text_document, state)
        filename = body_filename(file_uri, query, state)
        hover, reason = Marmennill::Lightweight::Hover.hover_and_reason(source, position.line, position.character, query,
          filename: filename, read_source: ->hover_source(String))
        # A library may never instantiate a generic. Its typed shorthand
        # fields can then be absent from the compiled index.
        if !hover && state.project.try(&.library_mode?) && state.snapshot && token.try(&.text.starts_with?('@'))
          if local = Lightweight::Index.from_source(source, text_document.path)
            hover = Lightweight::Hover.hover(source, position.line, position.character, Lightweight::Query.new(local), filename: filename)
          end
        end
        if hover
          LSP::Log.info { "[hover] lightweight hit: #{text_document.path}:#{position.line}:#{position.character}" }
          next hover
        end

        next if reason == "token inside comment or string"

        LSP::Log.info { "[hover] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=#{reason}" }
      else
        LSP::Log.info { "[hover] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=no lightweight query" }
      end
      nil
    end
  rescue error : LSP::Exception
    raise error
  rescue
    nil
  end

  private def hover_source(path : String) : String?
    buffer = @documents_mutex.synchronize do
      @opened_documents.each_value.find { |document| document.path == path }.try(&.contents)
    end
    return fix_source(buffer) if buffer
    if (info = File.info?(path)) && info.file? && info.size <= Lightweight::Inference::MAX_CALL_SOURCE_BYTES
      File.read(path)
    end
  end

  def type_definitions(server : LSP::Server, file_uri : URI, position : LSP::Position, *, cancelled : (-> Bool)? = nil, provenance : Lightweight::ReadProvenance? = nil)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    result = with_read_view(file_uri, :type_definition, provenance, cancelled: cancelled) do |text_document, state, view|
      _, token, excluded = cursor_facts(text_document, position, view)
      next if excluded
      if targets = view.lookup(text_document.path, position.line, position.character, token).try(&.type_definitions)
        next targets
      end
      source = fix_source(text_document.contents)
      project, snap = state.project, state.snapshot
      query = request_query(text_document, state)
      if project
        scope = -> {
          sources = @documents_mutex.synchronize do
            @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.path, doc.contents} }
          end
          project.required_files(text_document.path, sources, query.try(&.prelude_imports), snap: snap)
        }
      end
      filename = body_filename(file_uri, query, state) if query
      locations, reason = Marmennill::Lightweight::TypeDefinition.type_definitions_and_reason(
        source, file_uri, position.line, position.character, query, scope, filename: filename, read_source: ->hover_source(String)
      )
      if locations
        LSP::Log.info { "[typeDefinition] lightweight hit: #{text_document.path}:#{position.line}:#{position.character} (#{reason})" }
        next locations
      end
      LSP::Log.info { "[typeDefinition] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=#{reason}" }
      nil
    end

    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    result || [] of LSP::Location
  rescue ex : LSP::Exception
    raise ex
  rescue
    [] of LSP::Location
  end

  def implementations(server : LSP::Server, file_uri : URI, position : LSP::Position, *, cancelled : (-> Bool)? = nil, provenance : Lightweight::ReadProvenance? = nil)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    result = with_read_view(file_uri, :implementation, provenance, cancelled: cancelled) do |document, state, view|
      _, token, excluded = cursor_facts(document, position, view)
      next if excluded || !token || position.character >= token.span.end_utf16
      if match = view.lookup(document.path, position.line, position.character, token)
        receivers = state.snapshot.try(&.compiled_sites).try(&.call_receivers(match))
      end
      # Implementers can live outside the requesting file's require closure.
      if project = state.project
        changed_dependencies(project, state.snapshot, include_uncompiled: true).each do |opened|
          next if state.snapshot.try(&.includes?(opened.path))
          state.external[opened.path] = opened.contents
        end
      end
      source = document.contents
      unless ast = document.parsed_ast
        source, ast = fix_source_with_ast(source, filename: document.path)
      end
      extra_roots = state.external.keys unless state.snapshot
      next unless ast && (query = request_query(document, state, parsed_ast: ast, extra_roots: extra_roots))
      Lightweight::Implementation.implementations(source, file_uri, position.line, position.character, query,
        filename: body_filename(file_uri, query, state), read_source: ->hover_source(String), ast: ast, token: token, receivers: receivers)
    end
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    result || [] of LSP::Location
  rescue ex : LSP::Exception
    raise ex
  rescue
    [] of LSP::Location
  end

  def references(server : LSP::Server, file_uri : URI, position : LSP::Position, *, include_declaration : Bool = true, cancelled : (-> Bool)? = nil, provenance : Lightweight::ReadProvenance? = nil)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    opened = @documents_mutex.synchronize { @opened_documents[file_uri.to_s]? }
    project = opened.try(&.project?) || project_for_file(file_uri, require_dependency: false)
    document = opened || begin
      return [] of LSP::Location unless project && file_uri.scheme == "file" && File.file?(Utils.uri_to_path(file_uri))
      TextDocument.new(file_uri, project, File.read(Utils.uri_to_path(file_uri)))
    end
    state = request_state(document, project)
    if provenance
      provenance.stale = !state.external.empty?
    end
    query = request_query(document, state, cache: !opened.nil?)
    snap = state.snapshot
    source = fix_source(document.contents)
    open_buffers, has_unsaved = @documents_mutex.synchronize do
      docs = @opened_documents.values
      {docs.to_h { |doc| {doc.path, doc.contents} }, docs.any?(&.unsaved?)}
    end
    open_buffers = state.external.merge(open_buffers)
    scope = if project
              -> {
                sources = @documents_mutex.synchronize do
                  @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.path, doc.contents} }
                end
                project.required_files(document.path, sources, query.try(&.prelude_imports), snap: snap)
              }
            end
    filename = body_filename(file_uri, query, state) if query
    Marmennill::Lightweight::References.references(
      source,
      file_uri,
      position.line,
      position.character,
      query,
      project,
      open_buffers,
      include_declaration: include_declaration,
      scope: scope,
      filename: filename,
      cancelled: cancelled,
      has_unsaved: has_unsaved || !state.compiled,
      provenance: provenance,
      snapshot: snap,
    )
  rescue ex : LSP::Exception
    raise ex
  rescue
    [] of LSP::Location
  end

  private def link_support?(server)
    server.client_capabilities?.try(&.text_document).try(&.definition).try(&.link_support) == true
  end

  private def definition_response(server, targets, origin)
    return targets unless link_support?(server)
    targets.map do |target|
      LSP::LocationLink.new(target_uri: target.uri, origin_selection_range: origin,
        target_range: target.range, target_selection_range: target.range)
    end
  end

  def definitions(server : LSP::Server, file_uri : URI, position : LSP::Position, *, provenance : Lightweight::ReadProvenance? = nil)
    with_read_view(file_uri, :definition, provenance) do |text_document, state, view|
      facts, token, excluded = cursor_facts(text_document, position, view)
      next if excluded && !facts.lines[position.line]?.try(&.matches?(/\A\s*require\s+["']/))
      if (match = view.lookup(text_document.path, position.line, position.character, token)) && (targets = match.definitions)
        next definition_response(server, targets, match.span.range)
      end
      source, parsed_ast = fix_source_with_ast(text_document.contents, filename: text_document.path, wants_doc: true)
      project, snap = state.project, state.snapshot
      query = request_query(text_document, state, parsed_ast: parsed_ast)
      if project
        scope = -> {
          sources = @documents_mutex.synchronize do
            @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.path, doc.contents} }
          end
          project.required_files(text_document.path, sources, query.try(&.prelude_imports), snap: snap)
        }
      end
      filename = body_filename(file_uri, query, state) if query
      locations, reason = Marmennill::Lightweight::Definitions.definitions_and_reason(source, file_uri, position.line, position.character, query, scope, filename: filename, read_source: ->hover_source(String), ast: parsed_ast)
      if locations
        LSP::Log.info { "[definitions] lightweight hit: #{text_document.path}:#{position.line}:#{position.character}" }
        next definition_response(server, locations, token.try { |cursor| facts.lsp_range(cursor.span) })
      end

      LSP::Log.info { "[definitions] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=#{reason}" }
      nil
    end
  rescue error : LSP::Exception
    raise error
  rescue
    nil
  end

  def completion(server : LSP::Server, file_uri : URI, position : LSP::Position, trigger_character : String?)
    text_document = @opened_documents[file_uri.to_s]?
    return unless text_document

    source = text_document.contents
    line = source.lines[position.line]?
    return unless line
    facts = Lightweight::DocumentFacts.new(file_uri.to_s, source, text_document.version_number)
    if paths = Lightweight::Completion.require_items(line, position.line, position.character, text_document.path, facts.mask)
      return build_completion_list(paths)
    end
    completion_context = CompletionContext.detect(line, position.character, trigger_character, facts.mask, position.line)
    return unless completion_context
    incomplete_method = completion_context.trigger_character == "." && position.character == PositionUtils.char_to_utf16_index(line, line.size) &&
                        line[completion_context.analysis_column..].in?(".as", ".as?", ".is_a?", ".responds_to?")
    if incomplete_method
      lines = source.lines
      lines[position.line] = line[0...completion_context.replace_start]
      source = lines.join("\n")
    end
    cursor_dot = completion_context.analysis_column if completion_context.trigger_character == "."
    trailing_dot = cursor_dot && line[cursor_dot]? == '.' && line[cursor_dot + 1..].strip.empty?
    source, parsed_ast = if trailing_dot
                           fixed = BrokenSourceFixer.fix(source, cursor_line: position.line, cursor_dot: cursor_dot)
                           {fixed, parse_source_ast(fixed, text_document.path, wants_doc: true)}
                         else
                           fix_source_with_ast(source, filename: text_document.path, cursor_line: position.line, cursor_dot: cursor_dot, wants_doc: true)
                         end

    return if facts.mask.comment_or_string?(position.line, completion_context.analysis_column)
    with_read_view(file_uri, :completion) do |document, state, _|
      next unless document.same?(text_document) && facts.source.same?(document.contents)
      compiled = state.sites.try(&.context(text_document.path, facts, position.line, completion_context))
      if query = request_query(text_document, state, source != text_document.contents ? source : nil, parsed_ast: parsed_ast)
        completion_items, reason = Marmennill::Lightweight::Completion.complete_and_reason(source, position.line, completion_context, query,
          filename: body_filename(file_uri, query, state), ast: parsed_ast, compiled: compiled, document_path: text_document.path)
        if completion_items
          # A resolved completion can legitimately contain zero matches.
          LSP::Log.info { "[completion] lightweight hit: #{text_document.path}:#{position.line}:#{position.character} items=#{completion_items.size}" }
          next build_completion_list(completion_items)
        end

        LSP::Log.info { "[completion] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=#{reason}" }
      else
        LSP::Log.info { "[completion] lightweight miss: #{text_document.path}:#{position.line}:#{position.character} reason=no lightweight query" }
      end

      nil
    end
  rescue error : LSP::Exception
    raise error
  rescue
    nil
  end

  private def build_completion_list(completion_items : Array(LSP::CompletionItem)) : LSP::CompletionList
    selected_element_index = nil
    completion_items.each_with_index do |elt, i|
      sort_text = elt.sort_text || elt.label
      selected_element_index ||= i
      target = completion_items[selected_element_index].try { |e| e.sort_text || e.label }
      if (sort_text <=> target) < 0
        selected_element_index = i
      end
    end

    if selected_element_index
      selected_element = completion_items[selected_element_index]
      selected_element.preselect = true
      completion_items[selected_element_index] = selected_element
    end

    LSP::CompletionList.new(
      is_incomplete: false,
      items: completion_items,
    )
  end

  def document_symbols(server : LSP::Server, file_uri : URI)
    @opened_documents[file_uri.to_s]?.try { |text_document|
      _, ast = fix_source_with_ast(text_document.contents, filename: text_document.path)
      return unless ast
      Analysis::DocumentSymbolsVisitor.new(text_document.contents.lines).tap { |visitor|
        ast.accept(visitor)
      }.symbols
    }
  end

  # The semantic tokens of an open document. Computed from the buffer itself:
  # the edits and ranges of the client apply to it, not to the repaired text.
  def semantic_tokens(file_uri : URI) : LSP::SemanticTokens?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      Marmennill::Lightweight::SemanticTokens.tokens(text_document.contents)
    }
  end

  def folding_ranges(file_uri : URI) : Array(LSP::FoldingRange)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      Marmennill::Lightweight::FoldingRange.ranges(text_document.contents)
    }
  end

  def selection_ranges(file_uri : URI, positions : Array(LSP::Position)) : Array(LSP::SelectionRange)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      lines = text_document.contents.lines(chomp: false)
      Marmennill::Lightweight::SelectionRange.ranges(text_document.contents, positions, lines)
    }
  end

  def document_highlights(file_uri : URI, position : LSP::Position) : Array(LSP::DocumentHighlight)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      source = text_document.contents
      Lightweight::DocumentHighlight.locals(source, position.line, position.character) ||
        Lightweight::DocumentHighlight.resolved(source, position.line, position.character, file_uri, request_query(text_document, request_state(text_document)))
    }
  end

  def code_actions(params : LSP::CodeActionParams) : Array(LSP::CodeAction)
    uri = params.text_document.uri
    return [] of LSP::CodeAction unless document = @opened_documents[uri]?
    project = project_for_file(document.uri, require_dependency: false)
    provider = Lightweight::CodeActions.new(document, params, project, @opened_documents.values)
    provider.actions do
      @documents_mutex.synchronize do
        @diagnostic_store.effective_diagnostics(diagnostic_key(uri, document.uri),
          open_token: document.open_token, version: document.version?,
          saved_contents: document.saved_contents, current_contents: document.contents)
      end
    end
  end

  def rename(file_uri : URI, position : LSP::Position, new_name : String? = nil, *, cancelled : (-> Bool)? = nil)
    document = @opened_documents[file_uri.to_s]?
    project = project_for_file(file_uri, require_dependency: false)
    unless document && project && file_uri.scheme == "file" && document.path.ends_with?(".cr")
      return unless new_name
      raise LSP::Exception.new(code: :invalid_params, message: "Open a Crystal file in the workspace to rename a symbol.")
    end

    Lightweight::Rename.new(document, position, project, @opened_documents.values, cancelled).run(new_name) do |ast|
      state = request_state(document, project)
      if !state.compiled && (snap = state.snapshot)
        changed_dependencies(project, snap).each { |doc| state.external[doc.path] = doc.contents }
      end
      query = request_query(document, state, parsed_ast: ast) if state.snapshot
      edges = state.snapshot.try(&.compiled_edges) if state.compiled
      {query, edges}
    end
  end

  @inlay_hints = Lightweight::InlayHints.new

  def inlay_hints(file_uri : URI, range : LSP::Range) : Array(LSP::InlayHint)
    with_read_view(file_uri, :inlay_hint) do |document, state, view|
      @inlay_hints.hints(document, range) do |ast|
        # Replace saved declarations so a parameter rename cannot create a spurious overload.
        if !state.compiled && (project = state.project) && (snap = state.snapshot)
          changed_dependencies(project, snap).each { |doc| state.external[doc.path] = doc.contents }
        end
        query = request_query(document, state, parsed_ast: ast)
        filename = body_filename(file_uri, query, state) if query
        Lightweight::InlayHints::Context.new(query, filename, state.sites, state.project.try(&.overlay_state), view)
      end
    end || [] of LSP::InlayHint
  end

  def signature_help(file_uri : URI, position : LSP::Position) : LSP::SignatureHelp?
    return unless text_document = @opened_documents[file_uri.to_s]?
    source, ast = fix_source_with_ast(text_document.contents, filename: text_document.path, cursor_line: position.line, wants_doc: true)
    return unless query = request_query(text_document, request_state(text_document), source != text_document.contents ? source : nil, parsed_ast: ast)

    Marmennill::Lightweight::SignatureHelp.help(text_document.contents, position.line, position.character, query, ast)
  end

  # The symbols of the project sources matching *query*.
  def workspace_symbols(query : String) : Array(LSP::SymbolInformation)
    buffers = @documents_mutex.synchronize do
      @opened_documents.values.to_h { |doc| {doc.path, doc.contents} }
    end
    needle = query.downcase
    @projects.flat_map do |project|
      snapshot = project.snapshot
      snapshot = nil if snapshot && (!project.macro_inputs_match?(snapshot) || snapshot.changed_inputs(nil, macro_only: true))
      project.symbol_inventory.symbols(project, snapshot, buffers, query)
    end.uniq do |symbol|
      Lightweight::WorkspaceSymbol.key(symbol)
    end.sort_by { |symbol| {symbol.name.downcase.starts_with?(needle) ? 0 : 1, symbol.name} }
  end

  private def parse_source_ast(source : String, filename : String? = nil, *, wants_doc : Bool = false) : Crystal::ASTNode?
    parser = Crystal::Parser.new(source)
    parser.wants_doc = wants_doc
    parser.filename = filename if filename
    parser.parse
  rescue
    nil
  end

  private def fix_source_with_ast(source : String, *, filename : String? = nil, cursor_line : Int32? = nil, cursor_dot : Int32? = nil, wants_doc : Bool = false) : {String, Crystal::ASTNode?}
    if ast = parse_source_ast(source, filename, wants_doc: wants_doc)
      return {source, ast}
    end
    fixed = BrokenSourceFixer.fix(source, cursor_line: cursor_line, cursor_dot: cursor_dot)
    {fixed, parse_source_ast(fixed, filename, wants_doc: wants_doc)}
  end

  private def fix_source(source : String, cursor_line : Int32? = nil, cursor_dot : Int32? = nil) : String
    Crystal::Parser.parse(source)
    source
  rescue
    BrokenSourceFixer.fix(source, cursor_line: cursor_line, cursor_dot: cursor_dot)
  end
end

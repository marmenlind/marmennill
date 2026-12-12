require "uri"
require "yaml"
require "./text_document"
require "./progress"
require "./relative_requires"
require "./diagnostic_store"
require "./result_cache"
require "./lightweight/completion"
require "./lightweight/hover"
require "./lightweight/definitions"
require "./analysis/*"

class Marmennill::Workspace
  # The previous compilation results, indexed by compilation entry point.
  @result_cache : Marmennill::ResultCache = Marmennill::ResultCache.new
  # Last successful semantic analysis results, used as a fast fallback for interactive features.
  # The cache survives document edits (only the compile-result dedup cache is invalidated);
  # semantic_cache_allowed? refuses to serve files that changed on disk after the compile.
  @semantic_cache : Hash(String, Crystal::Compiler::Result) = {} of String => Crystal::Compiler::Result
  # On-disk modification time of every source file at the last successful compile.
  @compiled_source_mtimes : Hash(String, Time) = {} of String => Time
  # Clean documents share a generation until an edit, close or reopen.
  # Each per-document entry additionally checks the individual open token.
  private record QueryGeneration, snapshot_id : UInt64, prelude : UInt64, lifetime : UInt64
  @query_cache = {} of String => {UInt64, Int32, QueryGeneration, Lightweight::Query}
  @clean_project_queries = {} of String => {QueryGeneration, Lightweight::Query}
  @hierarchies = {} of String => {QueryGeneration, Lightweight::Query::BaseHierarchyCache}
  @document_lifetime = 0_u64
  @query_cache_lock = Mutex.new
  # Guards @opened_documents against the background query warm-up, which runs
  # on the compile execution context while the main context mutates the map.
  @documents_mutex = Mutex.new
  @diagnostic_store = DiagnosticStore.new
  # The workspace filesystem uri.
  getter root_uri : URI?
  # A list of documents that are openened in the text editor.
  getter opened_documents = {} of String => TextDocument
  # A list of projects in this workspace
  getter projects = [] of Project

  def initialize(server : LSP::Server, root_uri : String?)
    if (@root_uri = root_uri.try &->URI.parse(String))
      @projects = Project.find_in_workspace_root @root_uri.not_nil!
      if @projects.size > 0
        LSP::Log.info {
          <<-LOG
          "[workspace] Found projects:
          #{@projects.map(&.root_uri.decoded_path).join('\n')}
          LOG
        }
      end
    end
  end

  def open_document(params : LSP::DidOpenTextDocumentParams, *, server : LSP::Server? = nil)
    raw_uri = params.text_document.uri
    uri = URI.parse(raw_uri)
    project = project_for_file(uri)
    document = TextDocument.new(uri, project, params.text_document.text, params.text_document.version)
    previous = @documents_mutex.synchronize do
      old = @opened_documents[raw_uri]?
      @opened_documents[raw_uri] = document
      old
    end
    owner = project || project_for_file(uri, require_dependency: false)
    owner.try(&.overlay_state.replace_file_facts(uri.decoded_path, document.contents))
    unchanged_dependency = !document.unsaved? && !changed_dependency?(document)
    invalidate_document_caches(raw_uri, uri, document) if previous || !unchanged_dependency
    publish_document_diagnostics(server, raw_uri, document) if server
  end

  def update_document(server : LSP::Server, params : LSP::DidChangeTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize do
      @opened_documents[file_uri]?.try do |opened_document|
        content_changes = params.content_changes.map { |change| {change.text, change.range} }
        opened_document.update_contents(content_changes, version: params.text_document.version)
        opened_document
      end
    end

    parsed_ast : Crystal::ASTNode? = nil
    syntax_error : Crystal::SyntaxException? = nil
    if document
      overlay = (document.project? || project_for_file(parsed_uri, require_dependency: false)).try(&.overlay_state)
      needs_diags = !server.client_capabilities?.try(&.ignore_diagnostics?)
      if overlay || needs_diags
        parser = Crystal::Parser.new(document.contents)
        parser.filename = parsed_uri.decoded_path
        begin
          parsed_ast = parser.parse
        rescue error : Crystal::SyntaxException
          syntax_error = error
        end
      end
      overlay.try(&.replace_file_facts(parsed_uri.decoded_path, document.contents, ast: parsed_ast, syntax_error: !syntax_error.nil?))
    end
    invalidate_document_caches(file_uri, parsed_uri, document)
    publish_document_diagnostics(server, file_uri, document, parsed_ast: parsed_ast, syntax_error: syntax_error) if document
  end

  def close_document(server : LSP::Server, params : LSP::DidCloseTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize do
      closed_document = @opened_documents.delete(file_uri)
      if closed_document.try(&.unsaved?) && (project = project_for_diagnostics(parsed_uri))
        project.epoch += 1_u64
      end
      key = diagnostic_key(file_uri, parsed_uri)
      cleared = @diagnostic_store.clear_on_close(key)
      if cleared || !project_for_diagnostics(parsed_uri)
        Diagnostics.publish(server, file_uri, @diagnostic_store.saved_compiler(key), version: nil)
      end
      closed_document
    end
    owner = document.try(&.project?) || project_for_file(parsed_uri, require_dependency: false)
    owner.try(&.overlay_state.remove_file_facts(parsed_uri.decoded_path))
    invalidate_document_caches(file_uri, parsed_uri, document, clear_source_index: true)
    if project = project_for_diagnostics(parsed_uri)
      refresh_project_call_diagnostics(server, project, except: file_uri)
    end
  end

  # Return true only when the controller must dispatch a new compile.
  def handle_save(server : LSP::Server, params : LSP::DidSaveTextDocumentParams) : Bool
    raw_uri = params.text_document.uri
    uri = URI.parse(raw_uri)
    path = uri.decoded_path
    key = diagnostic_key(raw_uri, uri)
    project = project_for_diagnostics(uri) || project_for_file(uri, require_dependency: false)
    document, before, fingerprint, epoch = @documents_mutex.synchronize do
      doc = @opened_documents[raw_uri]?
      {doc, doc.try(&.save_snapshot), project.try(&.compile_fingerprint), project.try(&.epoch)}
    end

    # Never trust the optional editor text as evidence of what is on disk.
    disk, mtime = begin
      if uri.scheme == "file" && (info = File.info?(path)) && info.file?
        {File.read(path), info.modification_time}
      else
        {nil, nil}
      end
    rescue File::Error | IO::Error
      {nil, nil}
    end
    config = project.try(&.read_configuration)
    unchanged = before && disk && (params.text || before.contents) == disk &&
                config && fingerprint && fingerprint.matches?(config, path, disk)

    skip = @documents_mutex.synchronize do
      current = @opened_documents[raw_uri]?
      # A close/reopen or newer edit owns its own overlays and saved state.
      return true unless current.same?(document) && current.try(&.save_snapshot) == before
      if document
        params.text.try { |text| document.contents = text }
        document.mark_saved(disk, mtime)
        project.try(&.overlay_state.replace_file_facts(path, document.contents)) if params.text
      end
      if unchanged && project && project.epoch == epoch && project.compile_fingerprint.same?(fingerprint)
        # A byte-identical save can still advance mtime. Keep the existing
        # semantic cache eligible after verifying the compiled bytes.
        @compiled_source_mtimes[path] = mtime if mtime
        if @diagnostic_store.clear_on_close(key)
          Diagnostics.publish(server, raw_uri, @diagnostic_store.saved_compiler(key), version: document.try(&.version?))
        end
        true
      else
        if project && config
          project.entry_point?.try { |entry| @result_cache.invalidate(entry.to_s) }
          project.apply_configuration(config)
          project.entry_point?.try { |entry| @result_cache.invalidate(entry.to_s) }
          project.epoch += 1_u64
          project.compile_fingerprint = nil
        end
        @diagnostic_store.clear_on_save(key)
        false
      end
    end
    unless skip
      invalidate_document_caches(raw_uri, uri, document, clear_source_index: true)
    end
    !skip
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
      contents_lines = document.contents.lines(chomp: false)[range.start.line..range.end.line]
      contents_lines[-1] = contents_lines.last[...range.end.character] if range.end.character > 0
      contents_lines[0] = contents_lines.first[range.start.character...]
      {Crystal.format(contents_lines.join), document}
    }
  rescue e
    # swallow exceptions silently
  end

  # Run a top level semantic analysis to compute dependencies.
  def recalculate_dependencies(server, project)
    config = project.configuration
    return unless target = config.entry_point
    dispatch = capture_dispatch_snapshot(project, target.decoded_path, config.flags)
    Analysis.run_dedicated { project.prepare_member_bindings }
    LSP::Log.info { "[compile] dependency recalculation: #{target.decoded_path}" }
    result = Analysis.compile(server, target, lib_path: config.lib_path, ignore_diagnostics: true, wants_doc: true,
      top_level: true, compiler_flags: dispatch.flags, priority: CompilerQueue::Priority::Dependency)
    return unless result
    snapshot = build_project_snapshot(project, result, dispatch, Lightweight::SnapshotMode::TopLevel)
    inputs = Project::CompileFingerprint.new(CompileOutcome::IncompleteAnalysis, config, result.program)
    installed = commit_dispatch(project, dispatch, inputs) do
      project.install_snapshot(snapshot, dispatch.project_epoch)
    end
    if installed
      snapshot_installed(server, project, snapshot)
      Analysis.run_dedicated { project.prepare_member_bindings }
    end
  rescue ex
    LSP::Log.debug(exception: ex) { "Dependency recalculation failed" }
  end

  # Allow one compilation at a time.
  class_getter compilation_lock = Mutex.new

  # Use the crystal compiler to typecheck the program.
  def compile(
    server : LSP::Server,
    file_uri : URI,
    *,
    ignore_diagnostics = server.client_capabilities?.try(&.ignore_diagnostics?) || false,
    ignore_cached_result = false,
    wants_doc = false,
    top_level = false,
    discard_nil_cached_result = false,
    priority : CompilerQueue::Priority = CompilerQueue::Priority::Save,
  )
    @projects.each do |project|
      # If the project has less than 1 dependency, it could mean that the last
      # dependency calculation failed (likely because of a syntax error). So we
      # try again.
      recalculate_dependencies(server, project) if project.dependencies.size < 2
    end

    project = Project.best_fit_for_file(@projects, file_uri) || project_for_diagnostics(file_uri)
    entry_point = project.try(&.entry_point?)
    epoch = project.try(&.epoch)
    target = entry_point || file_uri
    progress = Progress.new(
      token: "workspace/compile",
      title: entry_point ? "Building project" : "Building",
      message: target.decoded_path
    )

    target_string = target.to_s
    LSP::Log.info do
      source_kind = if top_level
                      "top-level"
                    else
                      "filesystem"
                    end
      "[compile] request: target=#{target.decoded_path} source=#{source_kind} ignore_cached=#{ignore_cached_result} discard_nil_cached=#{discard_nil_cached_result}"
    end
    # Check if we can serve the result from the cache.
    if !ignore_cached_result && @result_cache.exists?(target_string) && !@result_cache.invalidated?(target_string)
      cached_result = @result_cache.get(target_string)
      LSP::Log.info { "[compile] cache hit: #{target.decoded_path}" }
      return cached_result unless cached_result.nil? && discard_nil_cached_result
    end

    # Wait for pending compilations to finish…
    @@compilation_lock.synchronize do
      return if project && project.epoch != epoch
      # Check again the cache in case some previous compilation that ran while waiting for the mutex to unlock is still valid.
      if !ignore_cached_result && @result_cache.exists?(target_string) && !@result_cache.invalidated?(target_string)
        cached_result = @result_cache.get(target_string)
        LSP::Log.info { "[compile] cache hit after wait: #{target.decoded_path}" }
        return cached_result unless cached_result.nil? && discard_nil_cached_result
      end

      compilation_start = @result_cache.monotonic_now
      config = project.try(&.configuration)
      flags = config.try(&.flags) || [] of String
      dispatch = capture_dispatch_snapshot(project, entry_point.try(&.decoded_path), flags)
      result = nil
      progress.report(server) do
        prepared = compile_with_timeout(progress) do
          LSP::Log.info { "[compile] analysis start: #{target.decoded_path}" }
          diagnostics = Diagnostics.new
          compiled = Analysis.compile(server, target, lib_path: config.try(&.lib_path), ignore_diagnostics: ignore_diagnostics,
            wants_doc: wants_doc, top_level: top_level, compiler_flags: flags, diagnostics: diagnostics, priority: priority)
          if compiled && project && (diagnostics.outcome.complete_semantic? || top_level)
            mode = top_level ? Lightweight::SnapshotMode::TopLevel : Lightweight::SnapshotMode::FullSemantic
            snapshot = build_project_snapshot(project, compiled, dispatch, mode)
          end
          {compiled, diagnostics, snapshot}
        end

        if prepared.is_a?(CompileOutcome)
          outcome = prepared
        else
          result, diagnostics, snapshot = prepared
          outcome = diagnostics.outcome
        end

        fingerprint = Project::CompileFingerprint.new(outcome, config, result.try(&.program)) if config
        committed = commit_dispatch(project, dispatch, result ? fingerprint : nil) do
          next false if @result_cache.invalidated?(target_string, since: compilation_start)
          next false if project && snapshot && !project.install_snapshot(snapshot, dispatch.project_epoch)
          if result && outcome.complete_semantic?
            @result_cache.set(target_string, result, unless_invalidated_since: compilation_start)
            unless semantic_cache_disabled?
              @semantic_cache[target_string] = result
              stamp_compiled_sources(result)
            end
          end
          project.compile_fingerprint = fingerprint if project && fingerprint
          if diagnostics && diagnostics.completed?
            publish_compiler_diagnostics_locked(server, diagnostics, !entry_point.nil?, dispatch)
          end
          true
        end
        next "Superseded." unless committed
        if project && snapshot
          snapshot_installed(server, project, snapshot)
        elsif project && diagnostics.try(&.completed?)
          refresh_project_call_diagnostics(server, project, force_publish: true)
        end
        outcome.complete_semantic? ? "Completed successfully." : outcome.to_s
      end
      result
    end
  end

  # Only the receiving fiber can publish. An in-process compiler that outlives
  # cancellation or timeout can finish into the buffer without touching caches.
  private def compile_with_timeout(progress : Progress, limit : Time::Span = 120.seconds, &work : -> T) : T | CompileOutcome forall T
    replies = Channel(T | Exception).new(1)
    spawn do
      replies.send(work.call)
    rescue ex
      replies.send(ex)
    end
    select
    when reply = replies.receive
      return CompileOutcome::Cancelled if progress.cancelled?
      if reply.is_a?(Exception)
        LSP::Log.warn(exception: reply) { "Compilation failed" }
        CompileOutcome::InternalFailure
      else
        reply
      end
    when progress.cancellation.receive?
      CompileOutcome::Cancelled
    when timeout limit
      CompileOutcome::TimedOut
    end
  end

  private def project_for_file(file_uri : URI, *, require_dependency = true) : Project?
    Project.best_fit_for_file(@projects, file_uri, require_dependency: require_dependency)
  end

  private def capture_dispatch_snapshot(project : Project?, entry_point : String?, flags : Array(String)) : DiagnosticStore::DispatchSnapshot
    @documents_mutex.synchronize do
      DiagnosticStore::DispatchSnapshot.new(
        project.try(&.epoch) || 0_u64,
        entry_point,
        flags.dup,
        current_doc_versions_locked,
        Lightweight::ProjectSnapshot.next_id,
      )
    end
  end

  private def current_doc_versions_locked : Hash(String, DiagnosticStore::DocumentVersion)
    versions = {} of String => DiagnosticStore::DocumentVersion
    @opened_documents.each do |raw_uri, document|
      key = diagnostic_key(raw_uri, document.uri)
      versions[key] = DiagnosticStore::DocumentVersion.new(document.open_token, document.version?, document.unsaved?)
    end
    versions
  end

  private def commit_dispatch(project, dispatch, inputs, &)
    @documents_mutex.synchronize do
      return yield unless project
      project.synchronize do
        return false unless project.epoch == dispatch.project_epoch
        return false unless project.entry_point?.try(&.decoded_path) == dispatch.entry_point && project.flags == dispatch.flags
        return false unless project.configuration == project.read_configuration
        docs = current_doc_versions_locked
        dependencies = inputs.try(&.dependencies) || project.dependencies
        dependencies.each do |path|
          key = "file://#{path}"
          return false if dispatch.doc_versions[key]?.try(&.unsaved) || docs[key]?.try(&.unsaved)
        end
        return false if inputs && !inputs.inputs_current?
        yield
      end
    end
  end

  private def publish_compiler_diagnostics_locked(server, diagnostics, project_compile, dispatch : DiagnosticStore::DispatchSnapshot? = nil)
    open_uris = @opened_documents.to_h { |raw_uri, document| {diagnostic_key(raw_uri, document.uri), raw_uri} }
    current_docs = current_doc_versions_locked
    diagnostics.each do |compiler_uri, reports|
      next if dispatch && !@diagnostic_store.snapshot_valid?(dispatch, dispatch.project_epoch, current_docs, compiler_uri)
      if project_compile
        semantic = reports.empty? ? reports : diagnostics.semantic_diagnostics(compiler_uri)
        @diagnostic_store.set_saved_compiler(compiler_uri, semantic)
      end
      uri = open_uris[compiler_uri]? || "file://#{URI.encode_path(compiler_uri.lchop("file://"))}"
      opened = @opened_documents[uri]?
      unless @diagnostic_store.has_syntax?(compiler_uri) || (project_compile && opened.try(&.unsaved?))
        Diagnostics.publish(server, uri, reports, version: opened.try(&.version?))
      end
    end
  end

  private def publish_syntax_diagnostic(server : LSP::Server, file_uri : String, document : TextDocument, key : String, error : Crystal::SyntaxException)
    uri = document.uri
    diagnostics = Diagnostics.new({uri.decoded_path => document.contents})
    diagnostics.append_from_exception(error)
    @documents_mutex.synchronize do
      @diagnostic_store.set_syntax(key, diagnostics["file://#{error.true_filename}"])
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
      parser.filename = uri.decoded_path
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
    version = document.version?
    token = document.open_token
    source = Crystal::Compiler::Source.new(uri.decoded_path, contents)
    spawn do
      stale_check = -> do
        !@documents_mutex.synchronize do
          @opened_documents[file_uri]?.same?(document) && document.open_token == token &&
            document.version? == version && document.contents == contents && !project_for_diagnostics(uri)
        end
      end
      next if stale_check.call
      diagnostics = Diagnostics.new({uri.decoded_path => contents}).init_value(key)
      Analysis.compile(
        server,
        [source],
        lib_path: project.try(&.default_lib_path),
        compiler_flags: project.try(&.flags) || [] of String,
        fail_fast: true,
        diagnostics: diagnostics,
        priority: CompilerQueue::Priority::Interactive,
        coalesce_key: "standalone:#{key}",
        stale: stale_check,
      )
      @documents_mutex.synchronize do
        current_ok = @opened_documents[file_uri]?.same?(document) && document.open_token == token &&
                     document.version? == version && document.contents == contents && !project_for_diagnostics(uri)
        if current_ok && diagnostics.completed? && !@diagnostic_store.has_syntax?(key)
          @diagnostic_store.set_overlay_compiler(key, diagnostics[key], token, version)
          Diagnostics.publish(server, file_uri, @diagnostic_store.effective_diagnostics(key, open_token: token, version: version), version: version)
        end
      end
    end
  end

  private def publish_project_call_diagnostics(server, file_uri, document, project, ast, *, force_publish = false)
    key = diagnostic_key(file_uri, document.uri)
    path = document.uri.decoded_path
    version = document.version?
    contents = document.contents
    saved = document.saved_contents
    snap = project.snapshot
    checker = snap.call_diagnostics if snap && snap.generation.epoch == project.epoch
    checker ||= ProjectCallDiagnostics.from_indexes(snap.try(&.index) || project.source_index, Lightweight::PreludeIndex.available[0])
    result = if document.unsaved? && saved && checker && contents.bytesize <= ProjectCallDiagnostics::MAX_SOURCE_BYTES
               siblings = @documents_mutex.synchronize do
                 @opened_documents.values.compact_map do |opened|
                   other_path = opened.uri.decoded_path
                   if other_path != path && (snap ? snap.includes?(other_path) : project.dependencies.includes?(other_path)) && opened.unsaved?
                     {other_path, opened.contents, opened.saved_contents}
                   end
                 end
               end
               checker.check(path, ast, saved, siblings, source: contents)
             end
    @documents_mutex.synchronize do
      return unless @opened_documents[file_uri]?.same?(document) && document.version? == version && document.contents == contents
      return unless snap.same?(project.snapshot)
      cleared_syntax = @diagnostic_store.clear_syntax(key)
      had_tracking = @diagnostic_store.tracking_local?(key)
      saved_reports = @diagnostic_store.saved_compiler(key)
      retained = @diagnostic_store.retain_saved_diagnostics(saved_reports, saved, contents, result.try(&.checked))
      reports = result.try(&.diagnostics) || [] of LSP::Diagnostic
      current = reports + retained
      track = document.unsaved? && (had_tracking || !current.empty? || retained != saved_reports)
      @diagnostic_store.set_local_proved(key, document.unsaved? ? reports : [] of LSP::Diagnostic, track: track)
      if cleared_syntax || had_tracking || !reports.empty? || retained != saved_reports || force_publish
        Diagnostics.publish(server, file_uri, current, version: version)
      end
    end
  end

  private def refresh_project_call_diagnostics(server, project, *, except : String? = nil, force_publish = false)
    return if server.client_capabilities?.try(&.ignore_diagnostics?)
    documents = @documents_mutex.synchronize { @opened_documents.to_a }
    documents.each do |file_uri, document|
      next if file_uri == except || !document.unsaved? || !project.dependencies.includes?(document.uri.decoded_path)
      key = diagnostic_key(file_uri, document.uri)
      next if @diagnostic_store.has_syntax?(key)
      next if except && !@diagnostic_store.tracking_local?(key)
      parser = Crystal::Parser.new(document.contents)
      parser.filename = document.uri.decoded_path
      publish_project_call_diagnostics(server, file_uri, document, project, parser.parse, force_publish: force_publish)
    rescue Crystal::SyntaxException
    end
  end

  private def diagnostic_key(file_uri : String, uri : URI) : String
    uri.scheme == "file" ? "file://#{uri.decoded_path}" : file_uri
  end

  private def project_for_diagnostics(uri : URI) : Project?
    return unless uri.scheme == "file"
    path = uri.decoded_path
    project = project_for_file(uri)
    return project if project && project.entry_point? && project.dependencies.includes?(path)
    project = project_for_file(uri, require_dependency: false)
    return unless project && project.entry_point?

    first_part = Path[path].relative_to?(project.root_uri.decoded_path).try(&.parts.first?)
    project if first_part == "src" || first_part == "lib"
  end

  private def build_project_snapshot(project, result, dispatch, mode)
    Analysis.run_dedicated do
      Lightweight::ProjectSnapshot.build(result, project.root_uri.decoded_path, dispatch, mode)
    end
  end

  private def snapshot_installed(server, project, snapshot)
    clear_query_caches
    warm_query_cache(project, snapshot.id)
    refresh_project_call_diagnostics(server, project, force_publish: snapshot.generation.mode.full_semantic?)
  end

  private def lightweight_query_for(document : TextDocument, completion_source : String? = nil, *, cache : Bool = true, parsed_ast : Crystal::ASTNode? = nil,
                                    project = document.project? || project_for_file(document.uri, require_dependency: false),
                                    snap = project.try(&.snapshot), external = {} of String => String) : Lightweight::Query?
    cache_document = cache && completion_source.nil? && external.empty?
    cache_key = document.uri.to_s
    version = document.version_number
    if project && !snap && !Lightweight::PreludeIndex.get
      project.source_snapshot
    end
    prelude, prelude_generation = Lightweight::PreludeIndex.available
    generation = @query_cache_lock.synchronize do
      key = QueryGeneration.new(snap.try(&.id) || 0_u64, prelude_generation, @document_lifetime)
      if cache_document && (cached = @query_cache[cache_key]?) && cached[0] == document.open_token && cached[1] == version && cached[2] == key
        return cached[3]
      end
      key
    end

    if project
      root = project.root_uri.to_s
      hierarchy = @query_cache_lock.synchronize do
        entry = @hierarchies[root]?
        entry && entry[0] == generation ? entry[1] : Lightweight::Query::BaseHierarchyCache.new
      end
    end
    query = if project && snap
              overlay = project_overlay(document, completion_source, project, snap, external, parsed_ast: parsed_ast)
              if overlay.nil? && !completion_source
                clean = true
                shared_clean_query(project, snap, prelude, generation, hierarchy)
              else
                Lightweight::Query.new(snap.index, snap.summary, overlay: overlay, secondary: prelude, base_hierarchy: hierarchy)
              end
            else
              base, overlay = relative_require_indexes(document, completion_source, project.try(&.source_snapshot))
              if base
                Lightweight::Query.new(base, overlay: overlay, secondary: prelude, base_hierarchy: hierarchy)
              elsif overlay || prelude
                Lightweight::Query.new(overlay || Lightweight::Index.new, secondary: prelude)
              end
            end

    if query && project && !query.source_member_body && (query.overlay? || project.library_mode? || !snap.try(&.generation.mode.full_semantic?))
      source_changes = -> {
        changes = changed_dependencies(project, snap, include_uncompiled: true).to_h do |doc|
          source = doc.same?(document) ? completion_source || doc.contents : doc.contents
          {doc.uri.decoded_path, source}
        end
        external.merge(changes)
      }
      query.source_member_body = ->(definition : Crystal::Def, filename : String, owner : String) do
        project.member_body(definition, filename, owner, source_changes.call, prelude)
      end
      query.source_callers = ->(filename : String, method : String) do
        project.sources_calling(filename, method, source_changes.call, prelude.try(&.imports))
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
          @hierarchies[root] = {generation, hierarchy}
          @clean_project_queries[root] = {generation, query} if clean
        end
      end
    end
    query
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
      query.source_callers = ->(filename : String, method : String) do
        project.sources_calling(filename, method, empty_changes, prelude.try(&.imports))
      end
    end
    query
  end

  private def warm_query_cache(project, snapshot_id)
    spawn do
      documents = @documents_mutex.synchronize { @opened_documents.values.dup }
      documents.each do |document|
        break unless (snap = project.snapshot) && snap.id == snapshot_id
        owner = document.project? || project_for_file(document.uri, require_dependency: false)
        next unless owner.same?(project)
        lightweight_query_for(document, project: project, snap: snap)
      end
    end
  end

  private def semantic_cache_key(file_uri : URI) : String
    if (project = project_for_file(file_uri)) && (entry_point = project.entry_point?)
      entry_point.to_s
    else
      file_uri.to_s
    end
  end

  private def invalidate_document_caches(
    file_uri : String,
    parsed_uri : URI,
    document : TextDocument?,
    *,
    clear_source_index : Bool = false,
  )
    @result_cache.invalidate(file_uri)
    project = project_for_file(parsed_uri)
    doc_project = document.try(&.project?)
    if clear_source_index
      (project || doc_project || project_for_file(parsed_uri, require_dependency: false)).try(&.clear_source_index)
    end
    [doc_project, project].compact.uniq.each do |target_project|
      target_project.entry_point?.try { |entry| @result_cache.invalidate(entry.to_s) }
    end

    clear_query_caches
  end

  private def clear_query_caches
    @query_cache_lock.synchronize do
      @document_lifetime += 1
      @hierarchies.clear
      @query_cache.clear
      @clean_project_queries.clear
    end
  end

  private def changed_dependencies(project : Project, snap = project.snapshot, *, include_uncompiled = false)
    root = project.root_uri.decoded_path
    dependencies = snap.try(&.dependencies) || project.dependencies
    dependencies_incomplete = include_uncompiled || dependencies.size <= 1
    @documents_mutex.synchronize do
      @opened_documents.values.select do |opened|
        path = opened.uri.decoded_path
        dependency = dependencies.includes?(path) ||
                     dependencies_incomplete && path.starts_with?(root + "/")
        dependency && changed_dependency?(opened, snap)
      end
    end
  end

  private def changed_dependency?(document : TextDocument, snap = document.project?.try(&.snapshot)) : Bool
    return true if document.unsaved?
    if digest = snap.try(&.generation.source_digest(document.uri.decoded_path))
      return Digest::SHA256.hexdigest(document.contents) != digest
    end
    return false if semantic_cache_disabled?
    compiled_mtime = @compiled_source_mtimes[document.uri.decoded_path]?
    saved_mtime = document.saved_mtime
    !!(compiled_mtime && saved_mtime && saved_mtime != compiled_mtime)
  end

  private def project_overlay(document : TextDocument, completion_source : String?, project : Project, snap, external, *, parsed_ast : Crystal::ASTNode? = nil) : Lightweight::Index?
    path = document.uri.decoded_path
    sources = external.merge(changed_dependencies(project, snap).to_h { |opened| {opened.uri.decoded_path, opened.contents} })
    if document.dirty? || completion_source || !snap.includes?(path) || external.has_key?(path)
      sources[path] = completion_source || document.contents
    end
    indexes = sources.map do |file, contents|
      if file == path && parsed_ast
        Lightweight::Index.from_source(contents, file, ast: parsed_ast) || Lightweight::Index.new.tap(&.source_files.add(file))
      else
        fixed_contents = (file == path && completion_source) ? contents : fix_source(contents)
        Lightweight::Index.from_source(fixed_contents, file) || Lightweight::Index.new.tap(&.source_files.add(file))
      end
    end
    indexes.size <= 1 ? indexes.first? : Lightweight::Index.merge(indexes)
  end

  private def relative_require_indexes(document : TextDocument, completion_source : String?, snapshot : Project::SourceIndex?)
    root = File.expand_path(document.uri.decoded_path)
    opened_sources = @documents_mutex.synchronize do
      @opened_documents.values.to_h { |opened| {File.expand_path(opened.uri.decoded_path), opened.contents} }
    end
    opened_sources[root] = completion_source || document.contents
    RelativeRequires.new(opened_sources, snapshot).indexes(root)
  end

  private def semantic_cache_disabled?
    ENV["MARMENNILL_DISABLE_SEMANTIC_CACHE"]? == "1"
  end

  private def semantic_result_for(feature : String, file_uri : URI, position : LSP::Position) : Crystal::Compiler::Result?
    return if semantic_cache_disabled?
    unless semantic_cache_allowed?(file_uri)
      LSP::Log.info { "[#{feature}] bail on dirty buffer: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    result = @semantic_cache[semantic_cache_key(file_uri)]?
    unless result
      LSP::Log.info { "[#{feature}] bail without compile: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    LSP::Log.info { "[#{feature}] semantic cache hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
    result
  end

  private def semantic_cache_allowed?(file_uri : URI) : Bool
    document = @opened_documents[file_uri.to_s]?
    return false if document.try(&.dirty?)
    if project = project_for_file(file_uri)
      if snap = project.snapshot
        return false unless document && request_state(document, project, snap).sites
      end
      return false unless changed_dependencies(project).empty?
    end

    # The semantic cache holds the last successful compile. Only serve it
    # for files whose on-disk content is the one that was compiled, so a
    # save whose compile failed (or an external edit) cannot poison other
    # files' requests with stale results.
    return true unless file_uri.scheme == "file"

    path = file_uri.decoded_path
    mtime = @compiled_source_mtimes[path]?
    return true unless mtime

    File.info(path).modification_time == mtime
  rescue File::NotFoundError
    false
  end

  private def stamp_compiled_sources(result : Crystal::Compiler::Result)
    stamps = {} of String => Time
    result.program.requires.each do |filename|
      begin
        stamps[filename] = File.info(filename).modification_time
      rescue File::NotFoundError
      end
    end
    @compiled_source_mtimes = stamps
  end

  private def append_markdown_doc(contents : Array(String), doc : String?)
    if doc
      contents << "----------"
      contents << <<-MARKDOWN
      #{doc}
      MARKDOWN
    end
  end

  private def code_markdown(str : String?, *, language = "") : String
    if str
      <<-MARKDOWN
      ```#{language}
      #{str}
      ```
      MARKDOWN
    else
      ""
    end
  end

  # Capture one publication and check the actual inputs before looking up
  # either sites or shared queries. A closed provider may change without a
  # notification (even with identical size and mtime).
  private record RequestState, project : Project?, snapshot : Lightweight::ProjectSnapshot?,
    sites : Lightweight::CompiledSiteIndex?, external : Hash(String, String)

  private def request_state(document, project = document.project? || project_for_file(document.uri, require_dependency: false),
                            snap = project.try(&.snapshot)) : RequestState
    external = {} of String => String
    fallback = RequestState.new(project, snap, nil, external)
    return fallback unless project && snap
    generation = snap.generation
    return fallback unless generation.mode.full_semantic?
    path = document.uri.decoded_path
    return fallback if snap.changed_inputs(external) || document.unsaved? || document.dirty? || project.library_mode?
    return fallback unless snap.includes?(path) && generation.source_digest(path) == Digest::SHA256.hexdigest(document.contents)
    return fallback if @diagnostic_store.has_syntax?(diagnostic_key(document.uri.to_s, document.uri))
    return fallback unless changed_dependencies(project, snap).empty?
    config = project.configuration
    return fallback unless config.entry_point.try(&.decoded_path) == generation.target && config.flags == generation.flags
    return fallback unless config == project.read_configuration && project.epoch == generation.epoch && project.snapshot.same?(snap)
    return fallback unless project.dependencies == snap.dependencies && snap.inputs_match?(config.lib_path)
    RequestState.new(project, snap, snap.compiled_sites, external)
  end

  private def request_query(document, state, completion_source = nil, *, parsed_ast = nil, cache = true)
    lightweight_query_for(document, completion_source, cache: cache, parsed_ast: parsed_ast,
      project: state.project, snap: state.snapshot, external: state.external)
  end

  private def body_filename(uri, query, state)
    uri.decoded_path if !query.summary? || query.overlay? || state.sites || state.project.try(&.library_mode?) || state.snapshot.try(&.generation.mode.top_level?)
  end

  private def cursor_facts(document, position)
    facts = Lightweight::DocumentFacts.new(document.uri.to_s, document.contents, document.version_number)
    token = facts.authored_token_at(position.line, position.character)
    {facts, token, token.try(&.role.comment_or_string?)}
  end

  private def compiled_match(state, uri, position, token)
    return unless sites = state.sites
    # These are special authored operations in Resolver and Definitions.
    return if token && (token.role.named_tuple_key? || token.text.in?("super", "select"))
    sites.lookup(uri.decoded_path, position.line, position.character, token)
  end

  def hover(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      _, token, excluded = cursor_facts(text_document, position)
      return if excluded
      state = request_state(text_document)
      if (match = compiled_match(state, file_uri, position, token)) && (sites = state.sites)
        if hover = sites.hover(match)
          return hover
        end
      end
      source = fix_source(text_document.contents)
      if query = request_query(text_document, state)
        filename = body_filename(file_uri, query, state)
        hover, reason = Marmennill::Lightweight::Hover.hover_and_reason(source, position.line, position.character, query,
          filename: filename, read_source: ->hover_source(String))
        if hover
          LSP::Log.info { "[hover] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
          return hover
        end

        return if reason == "token inside comment or string"

        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
      else
        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=no lightweight query" }
      end
    end

    return unless result = semantic_result_for("hover", file_uri, position)
    location = crystal_location_for(file_uri, position)
    result.try { |r|
      Analysis.nodes_at_cursor(r, location)
    }.try do |nodes, _context|
      n = nodes.last?
      contents = [] of String

      # LSP::Log.info { "Node at cursor: #{n}" }
      # LSP::Log.info { "Node class: #{n.class}" }
      # LSP::Log.info { "Node expansion: #{n.expanded if n.responds_to? :expanded}" }
      # LSP::Log.info { "Node type: #{n.try &.type?}" }
      # LSP::Log.info { "Node type class: #{n.try &.type?.try &.class}" }
      # LSP::Log.info { "Nodes classes: #{nodes.map &.class}" }
      # LSP::Log.info { "Context: #{_context}" }

      if n.is_a? Crystal::StringLiteral
        return
      elsif n.is_a? Crystal::Def || n.is_a? Crystal::Macro
        contents << code_markdown(Utils.format_def(n), language: "crystal")
        append_markdown_doc contents, n.doc
      elsif (n.is_a? Crystal::MacroExpression || n.is_a? Crystal::MacroIf) && n.expanded
        contents << code_markdown(n.expanded.to_s, language: "crystal")
      elsif n.responds_to? :resolved_type
        str = ""
        if n.responds_to? :name
          str += "#{n.name}: #{n.resolved_type}"
        else
          str += n.resolved_type.to_s
          str = n.to_s if str.empty?
        end
        contents << code_markdown(str, language: "crystal")
        append_markdown_doc contents, n.resolved_type.doc
      elsif n.is_a? Crystal::Call
        if (definition = n.target_defs.try &.first?)
          contents << code_markdown(Utils.format_def(definition), language: "crystal")
        elsif n.expanded && n.expanded_macro
          contents << code_markdown(n.expanded.to_s, language: "crystal")
        end
        append_markdown_doc contents, (definition || n.expanded_macro).try &.doc
      elsif n.is_a? Crystal::Path
        target_path = Utils.path_prefix_at(n, location.column_number)
        node_type = if target_path == n
                      n.type? || Utils.resolve_path(n, nodes, result.program)
                    else
                      Utils.resolve_path(target_path, nodes, result.program)
                    end
        if node_type
          contents << code_markdown(node_type.to_s, language: "crystal")
          append_markdown_doc contents, node_type.doc
        end
      elsif n
        str = ""
        if n.responds_to? :name
          str += "#{n.name}: #{n.type? || "?"}"
        else
          str += n.type?.to_s
          str = n.to_s if str.empty?
        end
        contents << code_markdown(str, language: "crystal")
        append_markdown_doc contents, n.doc
      end

      LSP::Hover.new(
        contents: LSP::MarkupContent.new(
          kind: LSP::MarkupKind::MarkDown,
          value: contents.join "\n",
        ),
      )
    end
  rescue
    nil
  end

  private def crystal_location_for(file_uri : URI, position : LSP::Position) : Crystal::Location
    path = file_uri.decoded_path
    line = source_line_for(file_uri, path, position.line)
    char_col = line ? PositionUtils.utf16_to_char_index(line, position.character) : position.character
    Crystal::Location.new(path, line_number: position.line + 1, column_number: char_col + 1)
  end

  private def utf16_origin_range(file_uri : URI, origin_start : Crystal::Location, origin_end : Crystal::Location) : LSP::Range
    path = file_uri.decoded_path
    start_line = source_line_for(file_uri, path, origin_start.line_number - 1)
    end_line = source_line_for(file_uri, path, origin_end.line_number - 1)
    s_char = origin_start.column_number - 1
    e_char = origin_end.column_number
    LSP::Range.new(
      start: LSP::Position.new(
        line: origin_start.line_number - 1,
        character: start_line ? PositionUtils.char_to_utf16_index(start_line, s_char) : s_char,
      ),
      end: LSP::Position.new(
        line: origin_end.line_number - 1,
        character: end_line ? PositionUtils.char_to_utf16_index(end_line, e_char) : e_char,
      ),
    )
  end

  private def source_line_for(file_uri : URI, path : String, line_number : Int32) : String?
    return nil if line_number < 0
    if doc = @documents_mutex.synchronize { @opened_documents[file_uri.to_s]? }
      return doc.contents.lines(chomp: false)[line_number]?
    end
    hover_source(path).try(&.lines(chomp: false)[line_number]?)
  end

  private def hover_source(path : String) : String?
    buffer = @documents_mutex.synchronize do
      @opened_documents.each_value.find { |document| document.uri.decoded_path == path }.try(&.contents)
    end
    return fix_source(buffer) if buffer
    if (info = File.info?(path)) && info.file? && info.size <= Lightweight::Inference::MAX_CALL_SOURCE_BYTES
      File.read(path)
    end
  end

  def type_definitions(server : LSP::Server, file_uri : URI, position : LSP::Position, *, cancelled : (-> Bool)? = nil)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    if text_document = @documents_mutex.synchronize { @opened_documents[file_uri.to_s]? }
      _, token, excluded = cursor_facts(text_document, position)
      return [] of LSP::Location if excluded
      state = request_state(text_document)
      if targets = compiled_match(state, file_uri, position, token).try(&.type_definitions)
        return targets
      end
      source = fix_source(text_document.contents)
      project, snap = state.project, state.snapshot
      query = request_query(text_document, state)
      if project
        scope = -> {
          sources = @documents_mutex.synchronize do
            @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.uri.decoded_path, doc.contents} }
          end
          project.required_files(file_uri.decoded_path, sources, query.try(&.prelude_imports), snap: snap)
        }
      end
      filename = body_filename(file_uri, query, state) if query
      locations, reason = Marmennill::Lightweight::TypeDefinition.type_definitions_and_reason(
        source, file_uri, position.line, position.character, query, scope, filename: filename, read_source: ->hover_source(String)
      )
      if locations
        LSP::Log.info { "[typeDefinition] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character} (#{reason})" }
        return locations
      end
      LSP::Log.info { "[typeDefinition] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    end

    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    return [] of LSP::Location unless result = semantic_result_for("typeDefinition", file_uri, position)
    location = crystal_location_for(file_uri, position)
    nodes, _context = Analysis.nodes_at_cursor(result, location)
    n = nodes.last?
    return [] of LSP::Location unless n
    return [] of LSP::Location if n.is_a?(Crystal::StringLiteral | Crystal::StringInterpolation)

    crystal_type = if n.is_a?(Crystal::Path)
                     target_path = Utils.path_prefix_at(n, location.column_number)
                     resolved = target_path == n ? (n.type? || Utils.resolve_path(n, nodes, result.program)) : Utils.resolve_path(target_path, nodes, result.program)
                     resolved.as?(Crystal::Type)
                   else
                     (n.responds_to?(:resolved_type) ? n.resolved_type : nil) || n.type?
                   end
    return [] of LSP::Location unless crystal_type

    collect_compiler_type_def_locations(crystal_type)
  rescue ex : LSP::Exception
    raise ex
  rescue
    [] of LSP::Location
  end

  private def collect_compiler_type_def_locations(crystal_type : Crystal::Type) : Array(LSP::Location)
    locs = [] of LSP::Location
    seen_keys = Set({String, Int32, Int32, Int32, Int32}).new
    seen_types = Set(Crystal::Type).new.compare_by_identity
    collect_type_decl_recursive(crystal_type, locs, seen_keys, seen_types)
    locs
  end

  private def collect_type_decl_recursive(type : Crystal::Type, out_locs : Array(LSP::Location), seen_keys : Set({String, Int32, Int32, Int32, Int32}), seen_types : Set(Crystal::Type)) : Nil
    return unless seen_types.add?(type)
    case type
    when Crystal::VoidType, Crystal::NoReturnType, Crystal::TypeParameter
      return
    when Crystal::UnionType
      non_nil = type.union_types.reject(&.is_a?(Crystal::NilType))
      arms = non_nil.empty? ? type.union_types : non_nil
      arms.each { |arm| collect_type_decl_recursive(arm, out_locs, seen_keys, seen_types) }
      return
    when Crystal::VirtualType
      collect_type_decl_recursive(type.base_type, out_locs, seen_keys, seen_types)
      return
    when Crystal::VirtualMetaclassType
      collect_type_decl_recursive(type.instance_type.base_type, out_locs, seen_keys, seen_types)
      return
    when Crystal::MetaclassType
      collect_type_decl_recursive(type.instance_type, out_locs, seen_keys, seen_types)
      return
    when Crystal::GenericInstanceType
      collect_type_decl_recursive(type.generic_type.as(Crystal::Type), out_locs, seen_keys, seen_types)
      return
    end

    type.locations.try(&.each do |raw_loc|
      next unless loc = Utils.definition_location(raw_loc, raw_loc)
      key = {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character}
      next unless seen_keys.add?(key)
      out_locs << loc
    end)
  end

  def references(server : LSP::Server, file_uri : URI, position : LSP::Position, *, include_declaration : Bool = true, cancelled : (-> Bool)? = nil)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
    text_document = @documents_mutex.synchronize { @opened_documents[file_uri.to_s]? }
    raw_source : String
    query : Marmennill::Lightweight::Query?
    project : Project?
    if text_document
      raw_source = text_document.contents
      project = text_document.project? || project_for_file(file_uri, require_dependency: false)
      state = request_state(text_document, project)
      query = request_query(text_document, state)
    else
      return [] of LSP::Location unless file_uri.scheme == "file"
      disk_path = file_uri.decoded_path
      return [] of LSP::Location unless File.file?(disk_path)
      project = project_for_file(file_uri, require_dependency: false)
      return [] of LSP::Location unless project
      raw_source = File.read(disk_path)
      transient = TextDocument.new(file_uri, project, raw_source)
      state = request_state(transient, project)
      query = request_query(transient, state, cache: false)
    end
    snap = state.snapshot
    source = fix_source(raw_source)
    open_buffers, has_unsaved = @documents_mutex.synchronize do
      docs = @opened_documents.values
      {docs.to_h { |doc| {doc.uri.decoded_path, doc.contents} }, docs.any?(&.unsaved?)}
    end
    open_buffers = state.external.merge(open_buffers)
    has_stale = has_unsaved || state.sites.nil?
    scope = if project
              -> {
                sources = @documents_mutex.synchronize do
                  @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.uri.decoded_path, doc.contents} }
                end
                project.required_files(file_uri.decoded_path, sources, query.try(&.prelude_imports), snap: snap)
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
      has_unsaved: has_stale,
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

  def definitions(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      facts, token, excluded = cursor_facts(text_document, position)
      return if excluded && !facts.lines[position.line]?.try(&.matches?(/\A\s*require\s+["']/))
      state = request_state(text_document)
      if (match = compiled_match(state, file_uri, position, token)) && (targets = match.definitions)
        return definition_response(server, targets, match.span.range)
      end
      source, parsed_ast = fix_source_with_ast(text_document.contents, filename: file_uri.decoded_path, wants_doc: true)
      project, snap = state.project, state.snapshot
      query = request_query(text_document, state, parsed_ast: parsed_ast)
      if project
        scope = -> {
          sources = @documents_mutex.synchronize do
            @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.uri.decoded_path, doc.contents} }
          end
          project.required_files(file_uri.decoded_path, sources, query.try(&.prelude_imports), snap: snap)
        }
      end
      filename = body_filename(file_uri, query, state) if query
      locations, reason = Marmennill::Lightweight::Definitions.definitions_and_reason(source, file_uri, position.line, position.character, query, scope, filename: filename, read_source: ->hover_source(String), ast: parsed_ast)
      if locations
        LSP::Log.info { "[definitions] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
        return definition_response(server, locations, token.try { |cursor| facts.lsp_range(cursor.span) })
      end

      LSP::Log.info { "[definitions] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    end

    return unless result = semantic_result_for("definitions", file_uri, position)

    location = crystal_location_for(file_uri, position)
    result.try { |r|
      Analysis.definitions_at_cursor(r, location)
    }.try do |definitions|
      node = definitions.node
      definitions.locations.try do |pairs|
        targets = pairs.compact_map { |start_loc, end_loc| Utils.definition_location(start_loc, end_loc) }
        targets.uniq! { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
        if node.is_a?(Crystal::Path) || node.is_a?(Crystal::Require)
          origin_node = node.is_a?(Crystal::Path) ? Utils.path_prefix_at(node, location.column_number) : node
          origin_location = origin_node.location.not_nil!
          origin_end_location = origin_node.end_location || Crystal::Location.new(
            file_uri.decoded_path,
            line_number: origin_location.line_number + 1,
            column_number: 0
          )

          origin_selection_range = utf16_origin_range(file_uri, origin_location, origin_end_location)
        end
        definition_response(server, targets, origin_selection_range)
      end
    end
  rescue
    nil
  end

  def completion(server : LSP::Server, file_uri : URI, position : LSP::Position, trigger_character : String?)
    text_document = @opened_documents[file_uri.to_s]?
    return unless text_document

    source = text_document.contents
    line = source.lines[position.line]?
    return unless line
    completion_context = CompletionContext.detect(line, position.character, trigger_character)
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
                           {fixed, parse_source_ast(fixed, file_uri.decoded_path, wants_doc: true)}
                         else
                           fix_source_with_ast(source, filename: file_uri.decoded_path, cursor_line: position.line, cursor_dot: cursor_dot, wants_doc: true)
                         end

    trigger_character = completion_context.trigger_character

    facts = Lightweight::DocumentFacts.new(file_uri.to_s, text_document.contents, text_document.version_number)
    return if facts.mask.comment_or_string?(position.line, completion_context.analysis_column)
    state = request_state(text_document)
    compiled = state.sites.try(&.context(file_uri.decoded_path, facts, position.line, completion_context))
    if query = request_query(text_document, state, source != text_document.contents ? source : nil, parsed_ast: parsed_ast)
      completion_items, reason = Marmennill::Lightweight::Completion.complete_and_reason(source, position.line, completion_context, query,
        filename: body_filename(file_uri, query, state), ast: parsed_ast, compiled: compiled)
      if completion_items
        # A resolved completion may legitimately be empty (e.g. no ivars
        # match a fragment): only a miss (nil) falls through to the
        # compiled fallback.
        LSP::Log.info { "[completion] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character} items=#{completion_items.size}" }
        return build_completion_list(completion_items)
      end

      LSP::Log.info { "[completion] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    else
      LSP::Log.info { "[completion] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=no lightweight query" }
    end

    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: completion_context.analysis_column,
    )

    return unless result = semantic_result_for("completion", file_uri, position)

    nodes, _ = Analysis.nodes_at_cursor(result, location)
    nodes.last?.try do |n|
      completion_items = [] of LSP::CompletionItem

      # LSP::Log.info { "Node at cursor: #{n}" }
      # LSP::Log.info { "Node class: #{n.class}" }
      # LSP::Log.info { "Node type: #{n.type?}" }
      # LSP::Log.info { "Node type class: #{n.type?.try &.class}" }
      # LSP::Log.info { "Node type defs: #{n.type?.try &.defs}" }

      range = completion_context.completion_range(position.line)

      case trigger_character
      when "."
        node_type = n.type?
        node_type = node_type.base_type if node_type.responds_to? :base_type

        # We are looking for methods…
        if node_type.responds_to? :defs
          Analysis.all_defs(node_type.not_nil!).each { |def_name, definition, owner_type, nesting|
            owner_prefix = "*Inherited from: #{owner_type.name}*\n\n" if owner_type.responds_to? :name && owner_type != n.type
            owner_prefix ||= ""
            documentation = (owner_prefix + (definition.doc || ""))

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: def_name,
            )

            completion_items << LSP::CompletionItem.new(
              label: Utils.format_def(definition, short: true),
              insert_text: def_name,
              kind: LSP::CompletionItemKind::Function,
              filter_text: def_name,
              detail: Utils.format_def(definition),
              text_edit: text_edit,
              sort_text: (nesting + 1).chr.to_s + def_name,
              documentation: documentation.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }

          Analysis.all_macros(n.type).each { |macro_name, macro_def, owner_type, nesting|
            owner_prefix = "*Inherited from: #{owner_type.name}*\n\n" if owner_type.responds_to? :name && owner_type != n.type
            owner_prefix ||= ""
            documentation = (owner_prefix + (macro_def.doc || ""))

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: macro_name,
            )

            completion_items << LSP::CompletionItem.new(
              label: Utils.format_def(macro_def, short: true),
              insert_text: macro_name,
              kind: LSP::CompletionItemKind::Method,
              filter_text: macro_name,
              detail: Utils.format_def(macro_def),
              text_edit: text_edit,
              sort_text: (nesting + 1).chr.to_s + macro_name,
              documentation: documentation.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }
        end
      when ":"
        # We are looking for module types…
        node_type = n.type?

        if n.is_a? Crystal::Path
          node_type ||= Utils.resolve_path(n, nodes)
        end

        if node_type.is_a? Crystal::MetaclassType
          node_type = node_type.instance_type

          Analysis.all_submodules(result, node_type).uniq(&.to_s).each { |type|
            type_string = type.to_s

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: type_string.lchop(node_type.to_s).lchop(trigger_character || ':'),
            )

            completion_items << LSP::CompletionItem.new(
              label: type_string,
              text_edit: text_edit,
              kind: Marmennill::Utils.map_completion_kind(type, default: LSP::CompletionItemKind::Module),
              documentation: type.doc.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }
        end
      else
        # Context autocompletion.
        context = Analysis.context_at(result, location)
        if trigger_character == "@"
          context.try &.select!(&.starts_with?("@"))
        end
        context.try &.each { |name, type|
          label = "#{name} : #{type}"
          text_edit = LSP::TextEdit.new(
            range: range,
            new_text: name.lchop(trigger_character || ""),
          )
          completion_items << LSP::CompletionItem.new(
            label: label,
            text_edit: text_edit,
            kind: LSP::CompletionItemKind::Variable,
            documentation: type.doc.try { |doc|
              LSP::MarkupContent.new(
                kind: LSP::MarkupKind::MarkDown,
                value: doc,
              )
            },
          )
        }
      end

      build_completion_list(completion_items)
    end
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
      parser = Crystal::Parser.new(fix_source(text_document.contents))
      parser.filename = file_uri.decoded_path
      parser.wants_doc = false

      Analysis::DocumentSymbolsVisitor.new.tap { |visitor|
        parser.parse.accept(visitor)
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
      Marmennill::Lightweight::DocumentHighlight.highlights(text_document.contents, position.line, position.character)
    }
  end

  def signature_help(file_uri : URI, position : LSP::Position) : LSP::SignatureHelp?
    return unless text_document = @opened_documents[file_uri.to_s]?
    return unless query = request_query(text_document, request_state(text_document))

    Marmennill::Lightweight::SignatureHelp.help(text_document.contents, position.line, position.character, query)
  end

  # The symbols of the project sources matching *query*.
  def workspace_symbols(query : String) : Array(LSP::SymbolInformation)
    @projects.flat_map { |project|
      if index = project.snapshot.try(&.index) || project.source_index
        Marmennill::Lightweight::WorkspaceSymbol.symbols(index, project.root_uri.decoded_path, query)
      else
        [] of LSP::SymbolInformation
      end
    }.uniq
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

require "uri"
require "yaml"
require "./text_document"
require "./progress"
require "./relative_requires"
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
  @query_cache = {} of String => {Int32, UInt64, UInt64, Marmennill::Lightweight::Query}
  @clean_project_queries = {} of String => {UInt64, UInt64, Marmennill::Lightweight::Query}
  @project_generation = 0_u64
  @query_cache_lock = Mutex.new
  # Guards @opened_documents against the background query warm-up, which runs
  # on the compile execution context while the main context mutates the map.
  @documents_mutex = Mutex.new
  @interactive_syntax_diagnostics = Set(String).new
  @interactive_project_diagnostics = {} of String => Array(LSP::Diagnostic)
  @project_semantic_diagnostics = {} of String => Array(LSP::Diagnostic)
  @standalone_diagnostics_lock = Mutex.new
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
    unchanged_dependency = project.try(&.lightweight_index) && project.try(&.dependencies.includes?(uri.decoded_path)) &&
                           !changed_dependency?(document)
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

    invalidate_document_caches(file_uri, parsed_uri, document)
    publish_document_diagnostics(server, file_uri, document) if document
  end

  def close_document(server : LSP::Server, params : LSP::DidCloseTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize do
      closed_document = @opened_documents.delete(file_uri)
      cleared_syntax = clear_interactive_syntax_diagnostic(server, file_uri, parsed_uri)
      key = diagnostic_key(file_uri, parsed_uri)
      interactive = @interactive_project_diagnostics.delete(key)
      if !cleared_syntax && (interactive || !project_for_diagnostics(parsed_uri))
        Diagnostics.publish(server, file_uri, @project_semantic_diagnostics[key]? || [] of LSP::Diagnostic)
      end
      closed_document
    end
    invalidate_document_caches(file_uri, parsed_uri, document, clear_source_index: true)
    if project = project_for_diagnostics(parsed_uri)
      refresh_project_call_diagnostics(server, project, except: file_uri)
    end
  end

  def save_document(server : LSP::Server, params : LSP::DidSaveTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @opened_documents[file_uri]?

    if document
      if document.unsaved? && (project = project_for_diagnostics(parsed_uri))
        project.call_diagnostics = nil
        @project_semantic_diagnostics.delete(diagnostic_key(file_uri, parsed_uri))
      end
      document.mark_saved
    end
    invalidate_document_caches(file_uri, parsed_uri, document, clear_source_index: true)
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
    return unless (target = project.entry_point?)

    Analysis.run_dedicated { project.prepare_member_bindings }
    LSP::Log.info { "[compile] dependency recalculation: #{target.decoded_path}" }
    lib_path = project.default_lib_path
    Analysis.compile(server, target, lib_path: lib_path, ignore_diagnostics: true, wants_doc: true, top_level: true, compiler_flags: project.flags).try { |result|
      project.record_dependencies(result.program)
      Analysis.run_dedicated { project.prepare_member_bindings }
      summary, index, calls = build_lightweight_snapshot(result)
      publish_project_snapshot(server, project, summary, index, calls)
    }
  rescue
    nil
  end

  # Allow one compilation at a time.
  class_getter compilation_lock = Mutex.new

  # Use the crystal compiler to typecheck the program.
  def compile(
    server : LSP::Server,
    file_uri : URI,
    *,
    ignore_diagnostics = server.client_capabilities.ignore_diagnostics?,
    ignore_cached_result = false,
    wants_doc = false,
    top_level = false,
    discard_nil_cached_result = false,
  )
    @projects.each do |project|
      # If the project has less than 1 dependency, it could mean that the last
      # dependency calculation failed (likely because of a syntax error). So we
      # try again.
      recalculate_dependencies(server, project) if project.dependencies.size < 2
    end

    project = Project.best_fit_for_file(@projects, file_uri)
    entry_point = project.try(&.entry_point?)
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
      # Check again the cache in case some previous compilation that ran while waiting for the mutex to unlock is still valid.
      if !ignore_cached_result && @result_cache.exists?(target_string) && !@result_cache.invalidated?(target_string)
        cached_result = @result_cache.get(target_string)
        LSP::Log.info { "[compile] cache hit after wait: #{target.decoded_path}" }
        return cached_result unless cached_result.nil? && discard_nil_cached_result
      end

      # Buffered: when the compilation outlives the timeout below, nobody is left
      # to receive the result and an unbuffered channel would block its fiber forever.
      sync_channel = Channel(Crystal::Compiler::Result?).new(1)

      progress.report(server) do
        # Store the start of the compilation.
        compilation_start = @result_cache.monotonic_now

        lib_path = project.try(&.default_lib_path)
        LSP::Log.info { "[compile] analysis start: #{target.decoded_path}" }
        diagnostics = Diagnostics.new
        result = Analysis.compile(server, target, lib_path: lib_path, ignore_diagnostics: ignore_diagnostics, wants_doc: wants_doc, top_level: top_level, compiler_flags: project.try(&.flags) || [] of String, diagnostics: diagnostics)
        publish_compiler_diagnostics(server, diagnostics, project_compile: !entry_point.nil?)
        # Store the result in the cache, unless a client event invalided the previous cache.
        # For instance if a compilation is running, but the user saved the document in the meantime (before completion)
        # then we discard the result because it is already outdated.
        @result_cache.set(target_string, result, unless_invalidated_since: compilation_start)

        if result && !top_level && !@result_cache.invalidated?(target_string)
          if project
            summary, index, calls = build_lightweight_snapshot(result)
            unless @result_cache.invalidated?(target_string)
              @semantic_cache[target_string] = result
              stamp_compiled_sources(result)
              publish_project_snapshot(server, project, summary, index, calls)
            end
          else
            @semantic_cache[target_string] = result
            stamp_compiled_sources(result)
          end
        end

        if result
          if project.try(&.entry_point?)
            # Store the project dependencies.
            project.not_nil!.record_dependencies(result.program)
          end
          "Completed successfully."
        else
          "Completed with errors."
        end
      ensure
        sync_channel.send(result)
      end

      select
      when result = sync_channel.receive
        result
        # Just in case…
      when timeout 120.seconds
        progress.send_progress_end(server)
        nil
      end
    end
  end

  private def project_for_file(file_uri : URI, *, require_dependency = true) : Project?
    Project.best_fit_for_file(@projects, file_uri, require_dependency: require_dependency)
  end

  private def publish_compiler_diagnostics(server : LSP::Server, diagnostics : Diagnostics, *, project_compile : Bool)
    open_uris = @documents_mutex.synchronize do
      @opened_documents.to_h { |raw_uri, document| {diagnostic_key(raw_uri, document.uri), raw_uri} }
    end
    diagnostics.each do |compiler_uri, reports|
      @documents_mutex.synchronize do
        if project_compile
          semantic = reports.empty? ? reports : diagnostics.semantic_diagnostics(compiler_uri)
          if semantic.empty?
            @project_semantic_diagnostics.delete(compiler_uri)
          else
            @project_semantic_diagnostics[compiler_uri] = semantic
          end
        end
        uri = open_uris[compiler_uri]? || "file://#{URI.encode_path(compiler_uri.lchop("file://"))}"
        opened = @opened_documents[uri]?
        unless @interactive_syntax_diagnostics.includes?(compiler_uri) || (project_compile && opened.try(&.unsaved?))
          Diagnostics.publish(server, uri, reports, version: opened.try(&.version?))
        end
      end
    end
    if project_compile
      @projects.each do |project|
        refresh_project_call_diagnostics(server, project, force_publish: true)
      end
    end
  end

  private def publish_document_diagnostics(server : LSP::Server, file_uri : String, document : TextDocument)
    return if server.client_capabilities?.try(&.ignore_diagnostics?)

    uri = document.uri
    contents = document.contents
    parser = Crystal::Parser.new(contents)
    parser.filename = uri.decoded_path
    ast = begin
      parser.parse
    rescue error : Crystal::SyntaxException
      diagnostics = Diagnostics.new
      diagnostics.append_from_exception(error)
      @documents_mutex.synchronize do
        @interactive_syntax_diagnostics.add(diagnostic_key(file_uri, uri))
        Diagnostics.publish(server, file_uri, diagnostics["file://#{error.true_filename}"], version: document.version?)
      end
      if project = project_for_diagnostics(uri)
        refresh_project_call_diagnostics(server, project, except: file_uri)
      end
      return
    end

    if project = project_for_diagnostics(uri)
      publish_project_call_diagnostics(server, file_uri, document, project, ast)
      refresh_project_call_diagnostics(server, project, except: file_uri)
      return
    end
    @documents_mutex.synchronize { clear_interactive_syntax_diagnostic(server, file_uri, uri) }
    return unless uri.scheme == "file"

    project = project_for_file(uri, require_dependency: false)
    version = document.version_number
    source = Crystal::Compiler::Source.new(uri.decoded_path, contents)
    spawn do
      @standalone_diagnostics_lock.synchronize do
        current = -> do
          @opened_documents[file_uri]?.same?(document) && document.version_number == version &&
            document.contents == contents && !project_for_diagnostics(uri)
        end
        if @documents_mutex.synchronize { current.call }
          key = diagnostic_key(file_uri, uri)
          diagnostics = Diagnostics.new.init_value(key)
          Analysis.compile(server, [source], lib_path: project.try(&.default_lib_path),
            compiler_flags: project.try(&.flags) || [] of String, fail_fast: true, diagnostics: diagnostics)
          @documents_mutex.synchronize do
            Diagnostics.publish(server, file_uri, diagnostics[key], version: document.version?) if current.call
          end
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
    result = if document.unsaved? && saved && (checker = project.call_diagnostics) &&
                contents.bytesize <= ProjectCallDiagnostics::MAX_SOURCE_BYTES
               siblings = @documents_mutex.synchronize do
                 @opened_documents.values.compact_map do |opened|
                   other_path = opened.uri.decoded_path
                   if other_path != path && project.dependencies.includes?(other_path) && opened.unsaved?
                     {other_path, opened.contents, opened.saved_contents}
                   end
                 end
               end
               checker.check(path, ast, saved, siblings)
             end
    @documents_mutex.synchronize do
      return unless @opened_documents[file_uri]?.same?(document) && document.version? == version && document.contents == contents
      cleared_syntax = @interactive_syntax_diagnostics.delete(key)
      previous = @interactive_project_diagnostics[key]?
      compiler_reports = @project_semantic_diagnostics[key]? || [] of LSP::Diagnostic
      retained = retain_project_diagnostics(compiler_reports, saved, contents, result)
      reports = result.try(&.diagnostics) || [] of LSP::Diagnostic
      current = reports + retained
      if document.unsaved? && (previous || !current.empty? || retained != compiler_reports)
        @interactive_project_diagnostics[key] = current
      else
        @interactive_project_diagnostics.delete(key)
      end
      if cleared_syntax || previous || !reports.empty? || retained != compiler_reports || force_publish
        Diagnostics.publish(server, file_uri, current, version: version)
      end
    end
  end

  private def retain_project_diagnostics(reports, saved, contents, result)
    return reports if reports.empty? || saved == contents
    return [] of LSP::Diagnostic unless saved

    before = saved.lines
    after = contents.lines
    reports.compact_map do |report|
      start = report.range.start
      original_line = before[start.line]?
      next unless original_line
      matches = after.each_with_index.select { |line_text, _| line_text == original_line }.to_a
      next if matches.empty?
      line = if matches.size == 1
               matches.first[1]
             elsif after[start.line]? == original_line
               start.line
             else
               matches.find do |_, candidate|
                 previous_matches = start.line == 0 || before[start.line - 1]? == after[candidate - 1]?
                 next_matches = start.line + 1 >= before.size || before[start.line + 1]? == after[candidate + 1]?
                 previous_matches && next_matches
               end.try(&.[1]) || next
             end
      next if result.try(&.checked.includes?({line, start.character}))
      next report if line == start.line

      shifted = report.dup
      shifted.range = LSP::Range.new(
        start: LSP::Position.new(line: line, character: start.character),
        end: LSP::Position.new(line: line + report.range.end.line - start.line, character: report.range.end.character),
      )
      shifted
    end
  end

  private def refresh_project_call_diagnostics(server, project, *, except : String? = nil, force_publish = false)
    return if server.client_capabilities?.try(&.ignore_diagnostics?)
    return if except && @interactive_project_diagnostics.empty?
    documents = @documents_mutex.synchronize { @opened_documents.to_a }
    documents.each do |file_uri, document|
      next if file_uri == except || !document.unsaved? || !project.dependencies.includes?(document.uri.decoded_path)
      key = diagnostic_key(file_uri, document.uri)
      next if @interactive_syntax_diagnostics.includes?(key)
      next if except && !@interactive_project_diagnostics.has_key?(key)
      parser = Crystal::Parser.new(document.contents)
      parser.filename = document.uri.decoded_path
      publish_project_call_diagnostics(server, file_uri, document, project, parser.parse, force_publish: force_publish)
    rescue Crystal::SyntaxException
    end
  end

  private def clear_interactive_syntax_diagnostic(server : LSP::Server, file_uri : String, uri : URI) : Bool
    key = diagnostic_key(file_uri, uri)
    return false unless @interactive_syntax_diagnostics.delete(key)

    Diagnostics.publish(server, file_uri, @project_semantic_diagnostics[key]? || [] of LSP::Diagnostic)
    true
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
    return unless project && project.entry_point? && project.dependencies.size <= 1

    first_part = Path[path].relative_to?(project.root_uri.decoded_path).try(&.parts.first?)
    project if first_part == "src" || first_part == "lib"
  end

  private def build_lightweight_snapshot(result : Crystal::Compiler::Result)
    Analysis.run_dedicated do
      {
        Marmennill::Lightweight::Summary.from_result(result),
        Marmennill::Lightweight::Index.from_program(result.program),
        ProjectCallDiagnostics.new(result.program),
      }
    end
  end

  private def publish_project_snapshot(
    server : LSP::Server,
    project : Project,
    summary : Marmennill::Lightweight::Summary,
    index : Marmennill::Lightweight::Index,
    calls : ProjectCallDiagnostics,
  )
    project.semantic_summary = summary
    project.lightweight_index = index
    project.call_diagnostics = calls
    @query_cache_lock.synchronize do
      @project_generation += 1
      @query_cache.clear
      @clean_project_queries.clear
    end
    warm_query_cache
    refresh_project_call_diagnostics(server, project)
  end

  private def lightweight_query_for(document : TextDocument, completion_source : String? = nil) : Marmennill::Lightweight::Query?
    cache_key = document.uri.to_s
    version = document.version_number
    project = document.project? || project_for_file(document.uri, require_dependency: false)
    if project && !project.lightweight_index && !Lightweight::PreludeIndex.get
      project.source_snapshot
    end
    prelude, prelude_generation = Marmennill::Lightweight::PreludeIndex.available
    project_generation, cached = @query_cache_lock.synchronize do
      {@project_generation, @query_cache[cache_key]?}
    end
    if !completion_source && cached && cached[0] == version && cached[1] == prelude_generation && cached[2] == project_generation
      return cached[3]
    end

    query = if project_index = project.try(&.lightweight_index)
              overlay = project_overlay(document, completion_source, project.not_nil!)
              if overlay.nil? && !completion_source
                shared_clean_query(project.not_nil!, project_index, prelude, prelude_generation, project_generation)
              else
                Marmennill::Lightweight::Query.new(project_index, project.not_nil!.semantic_summary, overlay: overlay, secondary: prelude)
              end
            else
              base, overlay = relative_require_indexes(document, completion_source, project.try(&.source_snapshot))
              if base
                Lightweight::Query.new(base, overlay: overlay, secondary: prelude)
              elsif prelude
                Lightweight::Query.new(overlay || Lightweight::Index.new, secondary: prelude)
              elsif overlay
                Lightweight::Query.new(overlay)
              end
            end

    if query && project && !query.source_member_body && (query.overlay? || !@semantic_cache.has_key?(project.entry_point?.to_s))
      source_changes = ->{
        changed_dependencies(project, include_uncompiled: true).to_h do |doc|
          source = doc.same?(document) ? completion_source || doc.contents : doc.contents
          {doc.uri.decoded_path, source}
        end
      }
      query.source_member_body = ->(definition : Crystal::Def, filename : String, owner : String) do
        project.member_body(definition, filename, owner, source_changes.call, prelude)
      end
      query.source_callers = ->(filename : String, method : String) do
        project.sources_calling(filename, method, source_changes.call, prelude.try(&.imports))
      end
    end
    return query if completion_source
    @query_cache_lock.synchronize do
      if @project_generation == project_generation && document.version_number == version
        if query
          @query_cache[cache_key] = {version, prelude_generation, project_generation, query}
        else
          @query_cache.delete(cache_key)
        end
      end
    end
    query
  end

  private def shared_clean_query(
    project : Project,
    project_index : Marmennill::Lightweight::Index,
    prelude : Marmennill::Lightweight::Index?,
    prelude_generation : UInt64,
    project_generation : UInt64,
  ) : Marmennill::Lightweight::Query
    key = project.root_uri.to_s
    @query_cache_lock.synchronize do
      if cached = @clean_project_queries[key]?
        return cached[2] if cached[0] == prelude_generation && cached[1] == project_generation
      end
      query = Marmennill::Lightweight::Query.new(project_index, project.semantic_summary, secondary: prelude)
      if @project_generation == project_generation
        @clean_project_queries[key] = {prelude_generation, project_generation, query}
      end
      query
    end
  end

  # Rebuild the cached lightweight query of every opened document in the
  # background, so the first interactive request after a compile does not pay
  # the project-index merge. Runs on the compile context: snapshot the open
  # documents under a lock before touching them.
  private def warm_query_cache
    spawn do
      documents = @documents_mutex.synchronize { @opened_documents.values.dup }
      documents.each do |document|
        lightweight_query_for(document)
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

    @query_cache_lock.synchronize do
      @project_generation += 1
      @query_cache.clear
      @clean_project_queries.clear
    end
  end

  private def changed_dependencies(project : Project, *, include_uncompiled = false)
    root = project.root_uri.decoded_path
    dependencies_incomplete = include_uncompiled || project.dependencies.size <= 1
    @documents_mutex.synchronize do
      @opened_documents.values.select do |opened|
        path = opened.uri.decoded_path
        dependency = project.dependencies.includes?(path) ||
                     dependencies_incomplete && path.starts_with?(root + "/")
        dependency && changed_dependency?(opened)
      end
    end
  end

  private def changed_dependency?(document : TextDocument) : Bool
    return true if document.unsaved?
    compiled_mtime = @compiled_source_mtimes[document.uri.decoded_path]?
    saved_mtime = document.saved_mtime
    !!(compiled_mtime && saved_mtime && saved_mtime != compiled_mtime)
  end

  private def project_overlay(document : TextDocument, completion_source : String?, project : Project) : Lightweight::Index?
    path = document.uri.decoded_path
    sources = changed_dependencies(project).to_h { |opened| {opened.uri.decoded_path, opened.contents} }
    if document.dirty? || completion_source || !project.dependencies.includes?(path)
      sources[path] = completion_source || document.contents
    end
    indexes = sources.map do |file, contents|
      Lightweight::Index.from_source(fix_source(contents), file) || Lightweight::Index.new.tap(&.source_files.add(file))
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

  private def semantic_result_for(feature : String, file_uri : URI, position : LSP::Position) : Crystal::Compiler::Result?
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

  private def body_filename(uri, query)
    uri.decoded_path if !query.summary? || query.overlay? || semantic_cache_allowed?(uri)
  end

  def hover(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      source = fix_source(text_document.contents)
      if query = lightweight_query_for(text_document)
        filename = body_filename(file_uri, query)
        hover, reason = Marmennill::Lightweight::Hover.hover_and_reason(source, position.line, position.character, query,
          filename: filename, read_source: ->hover_source(String))
        if hover
          LSP::Log.info { "[hover] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
          return hover
        end

        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
      else
        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=no lightweight query" }
      end
    end

    return unless result = semantic_result_for("hover", file_uri, position)
    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: position.character + 1
    )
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

      if n.is_a? Crystal::Def || n.is_a? Crystal::Macro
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
        node_type = n.type? || Utils.resolve_path(n, nodes)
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

  private def hover_source(path : String) : String?
    buffer = @documents_mutex.synchronize do
      @opened_documents.each_value.find { |document| document.uri.decoded_path == path }.try(&.contents)
    end
    return fix_source(buffer) if buffer
    if (info = File.info?(path)) && info.file? && info.size <= Lightweight::Inference::MAX_CALL_SOURCE_BYTES
      File.read(path)
    end
  end

  def definitions(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      source = fix_source(text_document.contents)
      query = lightweight_query_for(text_document)
      if project = text_document.project? || project_for_file(file_uri, require_dependency: false)
        scope = ->{
          sources = @documents_mutex.synchronize do
            @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.uri.decoded_path, doc.contents} }
          end
          project.required_files(file_uri.decoded_path, sources, query.try(&.prelude_imports))
        }
      end
      filename = body_filename(file_uri, query) if query
      locations, reason = Marmennill::Lightweight::Definitions.definitions_and_reason(source, file_uri, position.line, position.character, query, scope, filename: filename)
      if locations
        LSP::Log.info { "[definitions] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
        return locations
      end

      LSP::Log.info { "[definitions] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    end

    return unless result = semantic_result_for("definitions", file_uri, position)

    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: position.character + 1
    )
    result.try { |r|
      Analysis.definitions_at_cursor(r, location)
    }.try do |definitions|
      node = definitions.node
      definitions.locations.try &.compact_map { |start_loc, end_loc|
        next unless target = Utils.definition_location(start_loc, end_loc)
        if node.is_a? Crystal::Path || node.is_a? Crystal::Require
          origin_location = node.location.not_nil!
          origin_end_location = definitions.node.end_location || Crystal::Location.new(
            file_uri.decoded_path,
            line_number: origin_location.line_number + 1,
            column_number: 0
          )

          origin_selection_range = LSP::Range.new(
            start: LSP::Position.new(line: origin_location.line_number - 1, character: origin_location.column_number - 1),
            end: LSP::Position.new(line: origin_end_location.line_number - 1, character: origin_end_location.column_number),
          )
          LSP::LocationLink.new(
            target_uri: target.uri,
            origin_selection_range: origin_selection_range,
            target_range: target.range,
            target_selection_range: target.range,
          )
        else
          target
        end
      }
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
    source = fix_source(source, cursor_line: position.line)

    trigger_character = completion_context.trigger_character

    if query = lightweight_query_for(text_document, source != text_document.contents ? source : nil)
      completion_items, reason = Marmennill::Lightweight::Completion.complete_and_reason(source, position.line, completion_context, query, filename: body_filename(file_uri, query))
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
    return unless query = lightweight_query_for(text_document)

    Marmennill::Lightweight::SignatureHelp.help(text_document.contents, position.line, position.character, query)
  end

  # The symbols of the project sources matching *query*.
  def workspace_symbols(query : String) : Array(LSP::SymbolInformation)
    @projects.flat_map { |project|
      if index = project.lightweight_index || project.source_index
        Marmennill::Lightweight::WorkspaceSymbol.symbols(index, project.root_uri.decoded_path, query)
      else
        [] of LSP::SymbolInformation
      end
    }.uniq
  end

  private def fix_source(source : String, cursor_line : Int32? = nil) : String
    Crystal::Parser.parse(source)
    source
  rescue
    BrokenSourceFixer.fix(source, cursor_line: cursor_line)
  end
end

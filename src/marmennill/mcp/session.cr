require "digest/sha256"
require "../controller"
require "./schema"

module Marmennill::Mcp
  # The host edits files directly. Keep one disk baseline for the session and
  # let Workspace own all buffers, index invalidation and compiler generations.
  class Session
    getter root : String
    getter lsp : LSP::Server
    getter workspace : Workspace
    @digests : Hash(String, String)?
    @sources = {} of String => String

    def initialize(@root, @lsp, *, @compile : Bool = true)
      @workspace = start_workspace
    end

    private def start_workspace
      controller = Controller.new(@lsp, start: false, compile: @compile)
      controller.on_init(LSP::InitializeParams.new(root_uri: Utils.path_to_uri(@root), capabilities: LSP::ClientCapabilities.new))
      controller.when_ready
      controller.workspace
    end

    def shutdown
      @workspace.shutdown
    end

    # The source scan does not enumerate external requires, macro reads or
    # file-existence probes. Recheck the compiler closure before promising
    # current diagnostics or waiting for the latest disk revision.
    def check_compiler_inputs
      return unless @workspace.compile_enabled?
      return if @workspace.analysis_pending?
      @workspace.projects.each do |project|
        next if project.snapshot_status.last_failure
        next unless (snapshot = project.snapshot) && project.compile_fingerprint.try(&.outcome.complete_semantic?)
        @workspace.reanalyze_disk(@lsp, project) unless project.current_snapshot?(snapshot)
      end
    end

    def diagnostics(document)
      return @workspace.current_diagnostics if document || @compile
      @workspace.syntax_diagnostics(@sources)
    end

    def sync(file : String?) : TextDocument?
      path = File.expand_path(file, dir: @root) if file && !file.includes?('\0')
      current, sources = scan(path)
      if previous = @digests
        changes = (current.keys | previous.keys).select { |key| current[key]? != previous[key]? }.to_set
        # A file may also have changed between the previous scan and open.
        @workspace.opened_documents.each_value do |doc|
          changes << doc.path if doc.content_sha256 != current[doc.path]?
        end
        refresh(changes, previous, current, sources) unless changes.empty?
      end
      @digests = current
      @sources = sources
      return unless file
      raise ToolError.new("File not found: #{file}") unless path && File.file?(path)
      raise ToolError.new("Expected a Crystal (.cr) file: #{file}") unless path.ends_with?(".cr")
      @workspace.opened_documents[Utils.path_to_uri(path)]? || open_file(path)
    end

    # Hash contents even on coarse timestamp filesystems and after edits that
    # preserve both length and mtime. Keep one revision so even the first
    # query in a previously closed file can prove its compiled baseline.
    private def scan(requested)
      paths = @workspace.opened_documents.values.to_h { |doc| {doc.path, false} }
      paths[requested] = false if requested && requested.ends_with?(".cr")
      pending = [{@root, true}]
      while item = pending.pop?
        dir, included = item
        begin
          Dir.each_child(dir) do |child|
            next if child == ".git"
            path = File.join(dir, child)
            if File.directory?(path)
              next if File.symlink?(path)
              ignored = Project.ignored_source_directory?(child) { dir == @root || File.file?(File.join(dir, "shard.yml")) }
              pending << {path, included && !ignored}
            elsif child.ends_with?(".cr") || child.in?("shard.yml", "shard.lock", ".marmennill.yml")
              paths[path] = included
            end
          end
        rescue File::Error
          next
        end
      end
      digests = {} of String => String
      sources = {} of String => String
      paths.each do |path, included|
        next unless File.file?(path)
        text = File.read(path)
        digests[path] = Digest::SHA256.hexdigest(text)
        sources[path] = text if path.ends_with?(".cr") && (@compile || included)
      rescue File::Error
        next
      end
      {digests, sources}
    end

    private def refresh(changes, previous, current, sources)
      if changes.any? { |path| File.basename(path) == "shard.yml" }
        # A manifest can add/remove nested projects or change ownership.
        paths = @workspace.opened_documents.values.map(&.path)
        shutdown
        @workspace = start_workspace
        paths.each { |path| open_file(path) if current.has_key?(path) }
        return
      end
      overlays = {} of String => Tuple(Project, String)
      invalidate = Set(Project).new
      changes.each do |path|
        uri = Utils.parse_file_uri(path)
        next unless project = Project.best_fit_for_file(@workspace.projects, uri, require_dependency: false)
        if previous.has_key?(path) && sources.has_key?(path) && (snapshot = project.snapshot) &&
           snapshot.includes?(path) && snapshot.generation.mode.full_semantic? &&
           (expected = snapshot.generation.source_digest(path))
          opened = @workspace.opened_documents[uri.to_s]?
          baseline = if opened && opened.saved_sha256 == expected
                       opened.saved_contents
                     elsif previous[path] == expected
                       @sources[path]?
                     end
          if baseline
            overlays[path] = {project, baseline}
            next
          end
        end
        invalidate << project
      end

      refresh = Set(Project).new
      overlays.each do |path, (project, baseline)|
        next if invalidate.includes?(project)
        open_file(path, sources[path], baseline)
        changes.delete(path)
        refresh << project
      end
      reopen = [] of String
      @workspace.opened_documents.values.each do |doc|
        path = doc.path
        # Standalone checks have no project worker to refresh them when
        # a required sibling changes. Reopen these buffers as well.
        unless changes.includes?(path)
          project = Project.best_fit_for_file(@workspace.projects, doc.uri, require_dependency: false)
          next unless project
          next if !invalidate.includes?(project) && (entry = project.entry_point?) && project.diagnostic_target(path) == Utils.uri_to_path(entry)
        end
        # Watcher events for open editor buffers are deferred by design.
        document = LSP::TextDocumentIdentifier.new(uri: doc.uri.to_s)
        @workspace.close_document(@lsp, LSP::DidCloseTextDocumentParams.new(text_document: document))
        reopen << path if current.has_key?(path)
      end
      events = changes.map do |path|
        type = !current.has_key?(path) ? 3 : (previous.has_key?(path) ? 2 : 1)
        LSP::FileEvent.new(uri: Utils.path_to_uri(path), type: type)
      end
      unless events.empty?
        @workspace.did_change_watched_files(@lsp, LSP::DidChangeWatchedFilesParams.new(changes: events))
      end
      reopen.each { |path| open_file(path) }
      refresh.each { |project| @workspace.reanalyze_disk(@lsp, project) }
    end

    private def open_file(path, text = File.read(path), baseline = nil)
      raise ToolError.new("Invalid UTF-8 in #{path}") unless text.valid_encoding?
      uri = Utils.path_to_uri(path)
      item = LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: text)
      @workspace.open_document(LSP::DidOpenTextDocumentParams.new(text_document: item), server: @lsp, disk_baseline: baseline)
      @workspace.opened_documents[uri]
    end
  end
end

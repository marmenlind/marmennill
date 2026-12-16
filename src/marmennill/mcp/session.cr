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

    def initialize(@root, @lsp)
      @workspace = start_workspace
    end

    private def start_workspace
      controller = Controller.new(@lsp, start: false)
      controller.on_init(LSP::InitializeParams.new(root_uri: Utils.path_to_uri(@root), capabilities: LSP::ClientCapabilities.new))
      controller.when_ready
      controller.workspace
    end

    def shutdown
      @workspace.shutdown
    end

    def sync(file : String?) : TextDocument?
      path = File.expand_path(file, dir: @root) if file && !file.includes?('\0')
      current = scan(path)
      if previous = @digests
        changes = (current.keys | previous.keys).select { |key| current[key]? != previous[key]? }.to_set
        # A file may also have changed between the previous scan and open.
        @workspace.opened_documents.each_value do |doc|
          changes << doc.path if doc.content_sha256 != current[doc.path]?
        end
        refresh(changes, previous, current) unless changes.empty?
      end
      @digests = current
      return unless file
      raise ToolError.new("File not found: #{file}") unless path && File.file?(path)
      raise ToolError.new("Expected a Crystal (.cr) file: #{file}") unless path.ends_with?(".cr")
      @workspace.opened_documents[Utils.path_to_uri(path)]? || open_file(path)
    end

    # Hash contents even on coarse timestamp filesystems and after edits that
    # preserve both length and mtime. Do not retain source text for closed files.
    private def scan(requested)
      paths = @workspace.opened_documents.values.map(&.path).to_set
      paths << requested if requested && requested.ends_with?(".cr")
      pending = [@root]
      while dir = pending.pop?
        begin
          Dir.each_child(dir) do |child|
            next if child == ".git"
            path = File.join(dir, child)
            if File.directory?(path)
              pending << path unless File.symlink?(path)
            elsif child.ends_with?(".cr") || child.in?("shard.yml", "shard.lock", ".marmennill.yml")
              paths << path
            end
          end
        rescue File::Error
          next
        end
      end
      digests = {} of String => String
      sha = Digest::SHA256.new
      paths.each do |path|
        next unless File.file?(path)
        sha.reset
        digests[path] = sha.file(path).hexfinal
      rescue File::Error
        next
      end
      digests
    end

    private def refresh(changes, previous, current)
      if changes.any? { |path| File.basename(path) == "shard.yml" }
        # A manifest can add/remove nested projects or change ownership.
        paths = @workspace.opened_documents.values.map(&.path)
        shutdown
        @workspace = start_workspace
        paths.each { |path| open_file(path) if current.has_key?(path) }
        return
      end
      reopen = [] of String
      @workspace.opened_documents.values.each do |doc|
        path = doc.path
        # Standalone checks have no project worker to refresh them when
        # a required sibling changes. Reopen these buffers as well.
        unless changes.includes?(path)
          project = Project.best_fit_for_file(@workspace.projects, doc.uri, require_dependency: false)
          next unless project
          next if (entry = project.entry_point?) && project.diagnostic_target(path) == Utils.uri_to_path(entry)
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
      @workspace.did_change_watched_files(@lsp, LSP::DidChangeWatchedFilesParams.new(changes: events))
      reopen.each { |path| open_file(path) }
    end

    private def open_file(path)
      text = File.read(path)
      raise ToolError.new("Invalid UTF-8 in #{path}") unless text.valid_encoding?
      uri = Utils.path_to_uri(path)
      item = LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: text)
      @workspace.open_document(LSP::DidOpenTextDocumentParams.new(text_document: item), server: @lsp)
      @workspace.opened_documents[uri]
    end
  end
end

require "./workspace"

class Marmennill::Controller
  # The project workspace.
  getter! workspace : Workspace
  # Pending & pre-spawn cancelled request IDs, guarded atomically across fibers.
  @requests_lock = Mutex.new
  @pending_requests : Set(LSP::RequestMessage::RequestId) = Set(LSP::RequestMessage::RequestId).new
  @cancelled_requests = Set(LSP::RequestMessage::RequestId).new
  MAX_CANCELLED_TRACKED = 256
  # Used to process certain requests synchronously.
  @documents_lock = Mutex.new

  def initialize(@server : LSP::Server, *, start : Bool = true, @compile : Bool = true)
    @server.start(self) if start
  end

  def on_init(init_params : LSP::InitializeParams) : Nil
    options = init_params.initialization_options.try(&.as_h?)
    nested = options.try(&.["marmennill"]?).try(&.as_h?)
    compile = @compile && options.try(&.["compile"]?).try(&.as_bool?) != false &&
              nested.try(&.["compile"]?).try(&.as_bool?) != false
    emit_status = options.try(&.["projectStatus"]?).try(&.as_bool?) == true ||
                  nested.try(&.["projectStatus"]?).try(&.as_bool?) == true
    @workspace = Workspace.new(@server, init_params.root_uri, emit_project_status: emit_status, compile: compile,
      settings: Project::Settings.from_lsp(init_params.initialization_options))
  end

  def on_shutdown : Nil
    @workspace.try(&.shutdown)
  end

  def when_ready : Nil
    return workspace.startup_restored unless workspace.compile_enabled?
    workspace.begin_startup_restore
    workspace.spawn_analysis do
      # Restore every project before a cold dependency pass can occupy the worker.
      startup = workspace.projects.map do |project|
        {project, workspace.restore_cached_snapshot(@server, project)}
      end

      workspace.startup_restored
      # Let requests woken by publication run before spawning a refresh worker.
      Fiber.yield if startup.any?(&.[1])
      next if workspace.shutting_down?
      prelude_ready = Lightweight::PreludeIndex.ensure_loaded(scheduler: workspace.scheduler)
      startup.each do |project, restored|
        if restored && project.library_mode?
          # Only library templates need source witnesses on a clean full snapshot.
          Analysis.run_background do
            prelude_ready.receive?
            project.prepare_member_bindings unless workspace.shutting_down?
          end
        elsif !restored && !project.snapshot
          workspace.recalculate_dependencies(@server, project)
        end
      end

      startup.each do |project, restored|
        next if restored.try(&.exact_hit?)
        if (entry_point = project.entry_point?)
          LSP::Log.info { "[compile] startup: #{Utils.uri_to_path(entry_point)}" }
          workspace.compile(@server, entry_point, wants_doc: true, priority: CompilerQueue::Priority::Startup)
        end
      end
    end
  end

  private def navigation_uri(raw, cancelled)
    uri = URI.parse(raw)
    workspace.await_startup_restore(uri)
    check_cancelled(cancelled)
    uri
  end

  private def check_cancelled(cancelled : -> Bool)
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.call
  end

  # The compiler unfortunately prevents declaring the following signature for the time being:
  # def on_request(message : LSP::RequestMessage(T)) : T forall T
  def on_request(message : LSP::RequestMessage)
    pre_cancelled = @requests_lock.synchronize do
      if @cancelled_requests.delete(message.id)
        true
      else
        @pending_requests << message.id
        false
      end
    end
    raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if pre_cancelled

    cancelled = -> { @requests_lock.synchronize { !@pending_requests.includes?(message.id) } }
    case message
    when LSP::DocumentFormattingRequest
      @documents_lock.synchronize {
        workspace.format_document(message.params).try { |(formatted_document, document)|
          range = LSP::Range.new(
            start: LSP::Position.new(line: 0, character: 0),
            end: document.eof_position,
          )
          [
            LSP::TextEdit.new(
              range: range,
              new_text: formatted_document,
            ),
          ]
        }
      }
    when LSP::DocumentRangeFormattingRequest
      @documents_lock.synchronize {
        workspace.format_document(message.params).try { |(formatted_document, document)|
          [
            LSP::TextEdit.new(
              range: message.params.range,
              new_text: formatted_document,
            ),
          ]
        }
      }
    when LSP::HoverRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.hover(@server, file_uri, message.params.position)
    when LSP::DefinitionRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.definitions(@server, file_uri, message.params.position)
    when LSP::TypeDefinitionRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.type_definitions(@server, file_uri, message.params.position, cancelled: cancelled)
    when LSP::ImplementationRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.implementations(@server, file_uri, message.params.position, cancelled: cancelled)
    when LSP::PrepareRenameRequest, LSP::RenameRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      new_name = message.params.new_name if message.is_a?(LSP::RenameRequest)
      @documents_lock.synchronize { workspace.rename(file_uri, message.params.position, new_name, cancelled: cancelled) }
    when LSP::ReferencesRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.references(@server, file_uri, message.params.position, include_declaration: message.params.context.include_declaration, cancelled: cancelled)
    when LSP::CompletionRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.completion(@server, file_uri, message.params.position, message.params.context.try &.trigger_character)
    when LSP::DocumentSymbolsRequest
      @documents_lock.synchronize do
        file_uri = URI.parse message.params.text_document.uri
        document_symbols = workspace.document_symbols(@server, file_uri)

        if @server.client_capabilities.text_document.try &.document_symbol.try &.hierarchical_document_symbol_support
          document_symbols
        else
          document_symbols.try &.reduce([] of LSP::SymbolInformation) { |acc, document_symbol|
            acc.concat(document_symbol.to_symbol_information_array(message.params.text_document.uri))
          }
        end
      end
    when LSP::SemanticTokensRequest
      check_cancelled(cancelled)
      @documents_lock.synchronize do
        file_uri = URI.parse message.params.text_document.uri
        workspace.semantic_tokens(file_uri)
      end
    when LSP::FoldingRangeRequest
      check_cancelled(cancelled)
      @documents_lock.synchronize do
        file_uri = URI.parse message.params.text_document.uri
        workspace.folding_ranges(file_uri)
      end
    when LSP::SelectionRangeRequest
      check_cancelled(cancelled)
      @documents_lock.synchronize do
        file_uri = URI.parse message.params.text_document.uri
        workspace.selection_ranges(file_uri, message.params.positions)
      end
    when LSP::DocumentHighlightRequest
      check_cancelled(cancelled)
      @documents_lock.synchronize do
        file_uri = URI.parse message.params.text_document.uri
        workspace.document_highlights(file_uri, message.params.position)
      end
    when LSP::CodeActionRequest
      check_cancelled(cancelled)
      @documents_lock.synchronize { workspace.code_actions(message.params) }
    when LSP::InlayHintRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      @documents_lock.synchronize { workspace.inlay_hints(file_uri, message.params.range) }
    when LSP::SignatureHelpRequest
      file_uri = navigation_uri(message.params.text_document.uri, cancelled)
      workspace.signature_help(file_uri, message.params.position)
    when LSP::WorkspaceSymbolRequest
      workspace.await_startup_restore
      check_cancelled(cancelled)
      workspace.workspace_symbols(message.params.query)
    else
      nil
    end
  rescue e : Crystal::TypeException
    LSP::Log.warn(exception: e) { e.to_s }
    nil
  rescue e : Crystal::SyntaxException
    LSP::Log.warn(exception: e) { e.to_s }
    nil
  ensure
    @requests_lock.synchronize do
      @pending_requests.delete(message.id)
      @cancelled_requests.delete(message.id)
    end
  end

  def on_notification(message : LSP::NotificationMessage) : Nil
    case message
    when LSP::InitializedNotification
      if @server.client_capabilities?.try(&.workspace).try(&.did_change_watched_files).try(&.dynamic_registration)
        watchers = %w(**/*.cr **/shard.yml **/shard.lock **/.marmennill.yml).map { |pattern| {globPattern: pattern} }
        registration = {id: "marmennill-files", method: "workspace/didChangeWatchedFiles", registerOptions: {watchers: watchers}}
        @server.send(LSP::RegisterCapabilityRequest.new(id: @server.next_request_id,
          params: JSON.parse({registrations: [registration]}.to_json)))
      end
    when LSP::DidChangeConfigurationNotification
      @documents_lock.synchronize { workspace.did_change_configuration(@server, message.params.settings) }
    when LSP::DidChangeWatchedFilesNotification
      @documents_lock.synchronize { workspace.did_change_watched_files(@server, message.params) }
    when LSP::DidOpenNotification
      @documents_lock.synchronize {
        workspace.open_document(message.params, server: @server)
      }
    when LSP::DidChangeNotification
      @documents_lock.synchronize {
        workspace.update_document(@server, message.params)
      }
    when LSP::DidCloseNotification
      @documents_lock.synchronize {
        workspace.close_document(@server, message.params)
      }
    when LSP::DidSaveNotification
      save_document(message.params)
    when LSP::WorkDoneProgressCancelNotification
      @server.progress_registry.cancel(message.params.token)
    when LSP::CancelNotification
      @requests_lock.synchronize do
        unless @pending_requests.delete(message.params.id)
          @cancelled_requests.clear if @cancelled_requests.size >= MAX_CANCELLED_TRACKED
          @cancelled_requests << message.params.id
        end
      end
    end
  rescue e : Crystal::TypeException
    LSP::Log.warn(exception: e) { e.to_s }
  rescue e : Crystal::SyntaxException
    LSP::Log.warn(exception: e) { e.to_s }
  end

  private def save_document(params : LSP::DidSaveTextDocumentParams)
    return unless dispatch = @documents_lock.synchronize { workspace.prepare_save_compile(@server, params) }
    file_uri = params.text_document.uri
    spawn do
      parsed_uri = URI.parse(file_uri)
      LSP::Log.info { "[compile] save: #{Utils.uri_to_path(parsed_uri)}" }
      workspace.compile(
        @server,
        parsed_uri,
        ignore_cached_result: true,
        wants_doc: true,
        priority: CompilerQueue::Priority::Save,
        dispatch: dispatch,
      )
    end
  end

  def on_response(message : LSP::ResponseMessage, original_message : LSP::RequestMessage?) : Nil
    original_message.try &.on_response(message.result, message.error)
  rescue e : Crystal::TypeException
    LSP::Log.warn(exception: e) { e.to_s }
  rescue e : Crystal::SyntaxException
    LSP::Log.warn(exception: e) { e.to_s }
  end
end

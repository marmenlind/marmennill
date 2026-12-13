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

  def initialize(@server : LSP::Server, *, start : Bool = true)
    @server.start(self) if start
  end

  def on_init(init_params : LSP::InitializeParams) : Nil
    @workspace = Workspace.new(@server, init_params.root_uri)
  end

  def on_shutdown : Nil
    @workspace.try(&.shutdown)
  end

  def when_ready : Nil
    spawn do
      # Ensure the disk-cached stdlib index is available for single-file
      # queries issued before the project index exists: instant on cache
      # hits, generated in the background on the first run.
      Marmennill::Lightweight::PreludeIndex.ensure_loaded(scheduler: workspace.scheduler)

      # Restore every project before a cold dependency pass can occupy the worker.
      startup = workspace.projects.map do |project|
        {project, workspace.restore_cached_snapshot(@server, project)}
      end

      startup.each do |project, restored|
        workspace.recalculate_dependencies(@server, project) unless restored || project.snapshot
      end

      startup.each do |project, restored|
        next if restored.try(&.exact_hit?)
        if (entry_point = project.entry_point?)
          LSP::Log.info { "[compile] startup: #{entry_point.decoded_path}" }
          workspace.compile(@server, entry_point, wants_doc: true, priority: CompilerQueue::Priority::Startup)
        end
      end
    end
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
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
      workspace.hover(@server, file_uri, message.params.position)
    when LSP::DefinitionRequest
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
      workspace.definitions(@server, file_uri, message.params.position)
    when LSP::TypeDefinitionRequest
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
      workspace.type_definitions(@server, file_uri, message.params.position, cancelled: cancelled)
    when LSP::ReferencesRequest
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
      workspace.references(@server, file_uri, message.params.position, include_declaration: message.params.context.include_declaration, cancelled: cancelled)
    when LSP::CompletionRequest
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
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
    when LSP::SignatureHelpRequest
      check_cancelled(cancelled)
      file_uri = URI.parse message.params.text_document.uri
      workspace.signature_help(file_uri, message.params.position)
    when LSP::WorkspaceSymbolRequest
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
      LSP::Log.info { "[compile] save: #{parsed_uri.decoded_path}" }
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

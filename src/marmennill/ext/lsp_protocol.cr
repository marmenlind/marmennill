module LSP
  struct ServerCapabilities
    @[JSON::Field(key: "inlayHintProvider")]
    property inlay_hint_provider : Bool?
  end

  struct ReferenceContext
    include Initializer
    include JSON::Serializable

    @[JSON::Field(key: "includeDeclaration")]
    property include_declaration : Bool = true
  end

  struct ReferenceParams
    include TextDocumentPositionParams
    include WorkDoneProgressParams
    include PartialResultParams
    include Initializer
    include JSON::Serializable

    property context : ReferenceContext = ReferenceContext.new
  end

  class MalformedRequest < RequestMessage(Nil)
    getter parse_error : String
  end

  class ReferencesRequest < RequestMessage(Array(Location)?)
    @method = "textDocument/references"
    property params : ReferenceParams
  end

  class TypeDefinitionRequest < RequestMessage((Location | Array(Location) | Array(LocationLink))?)
    @method = "textDocument/typeDefinition"
    property params : DefinitionParams
  end

  class ImplementationRequest < RequestMessage(Array(Location))
    @method = "textDocument/implementation"
    property params : DefinitionParams
  end

  # Reopen LSP::RequestMessage(Result) because lib/lsp's json_discriminator
  # expands statically at load time. Peek "method" from raw JSON to construct
  # additional request types without modifying lib/lsp/.
  module TrackedRequest
  end

  class RequestMessage(Result)
    include TrackedRequest

    def self.new(pull : ::JSON::PullParser)
      raw = pull.read_raw
      method_name = nil
      parser = ::JSON::PullParser.new(raw)
      parser.read_object do |key|
        if key == "method"
          method_name = parser.read_string
        else
          parser.skip
        end
      end

      case method_name
      when "textDocument/codeAction"
        CodeActionRequest.from_json(raw)
      when "textDocument/inlayHint"
        InlayHintRequest.from_json(raw)
      when "textDocument/references"
        ReferencesRequest.from_json(raw)
      when "textDocument/typeDefinition"
        TypeDefinitionRequest.from_json(raw)
      when "textDocument/implementation"
        ImplementationRequest.from_json(raw)
      else
        previous_def(::JSON::PullParser.new(raw))
      end
    end
  end
end

module LSP
  # Server#on_exception rescues ::Exception, bypassing the shard's narrower overload.
  struct ResponseError
    def initialize(e : ::Exception)
      previous_def
      @code, @data = e.code.value, nil if e.is_a?(LSP::Exception)
    end
  end

  struct ResponseMessage(Result)
    def to_json(json : ::JSON::Builder)
      json.object do
        json.field "jsonrpc", @jsonrpc
        json.field "id", @id
        if error = @error
          json.field "error", error
        else
          json.field "result", @result
        end
      end
    end
  end

  struct WorkDoneProgressCancelParams
    include Initializer
    include JSON::Serializable

    property token : ProgressToken
  end

  class WorkDoneProgressCancelNotification < NotificationMessage
    @method = "window/workDoneProgress/cancel"
    property params : WorkDoneProgressCancelParams
  end

  struct DidChangeConfigurationParams
    include Initializer
    include JSON::Serializable

    property settings : JSON::Any
  end

  class DidChangeConfigurationNotification < NotificationMessage
    @method = "workspace/didChangeConfiguration"
    property params : DidChangeConfigurationParams
  end

  struct FileEvent
    include Initializer
    include JSON::Serializable

    property uri : String
    property type : Int32
  end

  struct DidChangeWatchedFilesParams
    include Initializer
    include JSON::Serializable

    property changes : Array(FileEvent)
  end

  class DidChangeWatchedFilesNotification < NotificationMessage
    @method = "workspace/didChangeWatchedFiles"
    property params : DidChangeWatchedFilesParams
  end

  class RegisterCapabilityRequest < RequestMessage(Nil)
    @method = "client/registerCapability"
    property params : JSON::Any
  end

  class ProjectStatusNotification < NotificationMessage
    @method = "marmennill/projectStatus"
    property params : JSON::Any
  end

  class NotificationMessage
    def self.new(pull : ::JSON::PullParser)
      raw = pull.read_raw
      parser = ::JSON::PullParser.new(raw)
      method_name = nil
      parser.read_object do |key|
        if key == "method"
          method_name = parser.read_string
        else
          parser.skip
        end
      end
      case method_name
      when "workspace/didChangeConfiguration"
        DidChangeConfigurationNotification.from_json(raw)
      when "workspace/didChangeWatchedFiles"
        DidChangeWatchedFilesNotification.from_json(raw)
      when "window/workDoneProgress/cancel"
        WorkDoneProgressCancelNotification.from_json(raw)
      else
        previous_def(::JSON::PullParser.new(raw))
      end
    end
  end

  class Server
    @requests_lock = Mutex.new
    @tracked_requests = {} of RequestMessage::RequestId => TrackedRequest
    getter progress_registry = Marmennill::Progress::Registry.new

    def next_request_id : Int64
      loop do
        id = @max_request_id.add(1_i64) &+ 1_i64
        return id unless id.zero?
      end
    end

    # Keep the library getter usable for inspection without exposing the live map
    # or widening RequestMessage through mixed-struct LSP::Message unions.
    def requests_sent
      @requests_lock.synchronize { @tracked_requests.dup }
    end

    def pending_sent_count : Int32
      @requests_lock.synchronize { @tracked_requests.size }
    end

    def unregister_sent_request(id)
      @requests_lock.synchronize { @tracked_requests.delete(id) }
    end

    def send(message : RequestMessage, *, do_not_log = false)
      @requests_lock.synchronize { @tracked_requests[message.id] = message }
      write_message(message, do_not_log: do_not_log)
    rescue ex
      unregister_sent_request(message.id)
      raise ex
    end

    def send(message : LSP::Message, *, do_not_log = false)
      if message.is_a?(TrackedRequest)
        @requests_lock.synchronize { @tracked_requests[message.id] = message }
      end
      write_message(message, do_not_log: do_not_log)
    rescue ex
      unregister_sent_request(message.id) if message.is_a?(TrackedRequest)
      raise ex
    end

    private def write_message(message, *, do_not_log = false)
      json = message.to_json
      Log.debug { "[Server -> Client]\n" + json } unless do_not_log
      @out_lock.synchronize do
        @output << "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
        @output.flush
      end
    end

    private def delegate(controller, message : LSP::ResponseMessage)
      original = unregister_sent_request(message.id)
      if controller.responds_to? :on_response
        spawn do
          controller.on_response(message, original.as?(RequestMessage))
        rescue ex
          on_exception(message, ex)
        end
      end
    end
  end
end

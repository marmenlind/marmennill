module LSP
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

  class ReferencesRequest < RequestMessage(Array(Location)?)
    @method = "textDocument/references"
    property params : ReferenceParams
  end

  class TypeDefinitionRequest < RequestMessage((Location | Array(Location) | Array(LocationLink))?)
    @method = "textDocument/typeDefinition"
    property params : DefinitionParams
  end

  # Reopen LSP::RequestMessage(Result) because lib/lsp's json_discriminator
  # expands statically at load time. Peek "method" from raw JSON to construct
  # ReferencesRequest and TypeDefinitionRequest cleanly without modifying lib/lsp/.
  class RequestMessage(Result)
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
      when "textDocument/references"
        ReferencesRequest.from_json(raw)
      when "textDocument/typeDefinition"
        TypeDefinitionRequest.from_json(raw)
      else
        previous_def(::JSON::PullParser.new(raw))
      end
    end
  end
end

module LSP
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
      if method_name == "window/workDoneProgress/cancel"
        WorkDoneProgressCancelNotification.from_json(raw)
      else
        previous_def(::JSON::PullParser.new(raw))
      end
    end
  end

  class Server
    @requests_lock = Mutex.new
    getter progress_registry = Marmennill::Progress::Registry.new

    def next_request_id : Int64
      loop do
        id = @max_request_id.add(1_i64) &+ 1_i64
        return id unless id.zero?
      end
    end

    # Keep the library getter usable for inspection without exposing the live map.
    def requests_sent
      @requests_lock.synchronize { @requests_sent.dup }
    end

    def pending_sent_count : Int32
      @requests_lock.synchronize { @requests_sent.size }
    end

    def unregister_sent_request(id)
      @requests_lock.synchronize { @requests_sent.delete(id) }
    end

    def send(message : LSP::Message, *, do_not_log = false)
      if message.is_a?(RequestMessage)
        @requests_lock.synchronize { @requests_sent[message.id] = message }
      end
      json = message.to_json
      Log.debug { "[Server -> Client]\n" + json } unless do_not_log
      @out_lock.synchronize do
        @output << "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
        @output.flush
      end
    rescue ex
      unregister_sent_request(message.id) if message.is_a?(RequestMessage)
      raise ex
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

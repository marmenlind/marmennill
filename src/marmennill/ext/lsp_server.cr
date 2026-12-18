require "weak_ref"

class LSP::Server
  @shutdown_hook : Proc(Nil)?

  # The library replies to shutdown itself and calls exit directly on exit.
  def start(controller)
    if controller.responds_to?(:on_shutdown)
      weak = WeakRef.new(controller)
      hook = -> { weak.value.try(&.on_shutdown); nil }
      # Keep the controller live through the EOF ensure. Only the global
      # at_exit fallback needs a weak reference.
      @shutdown_hook = -> { controller.on_shutdown; nil }
      at_exit { hook.call }
    end
    previous_def
  ensure
    @shutdown_hook.try(&.call)
    @shutdown_hook = nil
  end

  def reply(request : LSP::RequestMessage, *, result : T, do_not_log = false) forall T
    @shutdown_hook.try(&.call) if request.is_a?(LSP::ShutdownRequest)
    previous_def
  end

  # Keep the raw frame until we know whether a failed parse needs a reply.
  protected def self.read(io : IO)
    {% if flag?(:win32) %}
      io.blocking = false if !io.same?(STDIN) && io.responds_to?(:blocking)
    {% else %}
      IO::FileDescriptor.set_blocking(io.fd, false) if io.is_a?(IO::FileDescriptor)
    {% end %}
    loop do
      raw = read_frame(io)
      next unless message = parse_frame(raw)
      LSP::Log.debug { "[Client -> Server](#{message.class})\nContent-Length:#{raw.bytesize}\n#{raw}" }
      return message
    end
  end

  private def self.read_frame(io)
    length = nil
    loop do
      header = io.gets || raise IO::EOFError.new
      break if header.empty?
      name, _, value = header.partition(':')
      case name
      when "Content-Length"
        length = value.to_i
      when "Content-Type"
        next
      else
        raise "Unrecognized header #{name}"
      end
    end
    io.read_string(length || raise "Content-Length is mandatory")
  end

  private def self.parse_frame(raw)
    LSP::RequestMessage.from_json(raw)
  rescue request_error
    begin
      LSP::ResponseMessage(JSON::Any?).from_json(raw)
    rescue
      parse_fallback(raw, request_error)
    end
  end

  private def self.parse_fallback(raw, request_error)
    parser = JSON::PullParser.new(raw)
    id = method = nil
    has_id = false
    response = false
    parser.read_object do |key|
      case key
      when "id"
        has_id = true
        case parser.kind
        when .int?    then id = parser.read_int
        when .string? then id = parser.read_string
        else               parser.skip
        end
      when "method"
        method = parser.read_string
      else
        response = true if key == "result" || key == "error"
        # Skip nested fields without converting parameter numbers to Int64.
        parser.skip
      end
    end
    return if response
    if has_id
      return unless id && method
      return LSP::MalformedRequest.new(id: id, method: method, parse_error: error_summary(request_error))
    end
    LSP::NotificationMessage.from_json(raw)
  rescue error
    LSP::Log.warn { "Cannot parse notification #{method}: #{error_summary(error)}" }
    nil
  end

  private def self.error_summary(error)
    (error.message || "Invalid parameters").partition('\n').first[0, 200]
  end

  # During the handshake the shard replies to every non-initialize request
  # with ServerNotInitialized. Preserve the more specific parse error here.
  def reply(request : LSP::MalformedRequest, *, exception, do_not_log = false)
    reply_invalid_params(request, do_not_log)
  end

  # The server loop delegates requests after initialization.
  private def delegate(controller, message : LSP::MalformedRequest)
    reply_invalid_params(message)
  end

  private def reply_invalid_params(request, do_not_log = false)
    error = LSP::ResponseError.new(code: LSP::ErrorCodes::InvalidParams.value, message: request.parse_error)
    send(LSP::ResponseMessage(Nil).new(id: request.id, error: error), do_not_log: do_not_log)
  end

  private def serial_notification?(message : LSP::NotificationMessage) : Bool
    message.is_a?(LSP::DidOpenNotification) ||
      message.is_a?(LSP::DidChangeNotification) ||
      message.is_a?(LSP::DidCloseNotification) ||
      message.is_a?(LSP::DidSaveNotification) ||
      message.is_a?(LSP::DidChangeConfigurationNotification) ||
      message.is_a?(LSP::DidChangeWatchedFilesNotification)
  end

  private def delegate(controller, message : LSP::NotificationMessage)
    if serial_notification?(message)
      if controller.responds_to? :on_notification
        controller.on_notification(message)
      end
    else
      previous_def
    end
  rescue e
    on_exception(message, e)
  end
end

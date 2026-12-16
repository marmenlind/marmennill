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

  # The upstream reader falls through with an uninitialized content length
  # on a clean EOF. Surface EOF as an IO error so the loop returns to start.
  protected def self.read(io : IO)
    {% unless flag?(:win32) %}
      IO::FileDescriptor.set_blocking(io.fd, false) if io.is_a?(IO::FileDescriptor)
    {% end %}
    raise IO::EOFError.new if io.peek.try(&.empty?)
    previous_def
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

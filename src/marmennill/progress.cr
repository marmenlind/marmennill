class Marmennill::Progress
  class Registry
    @lock = Mutex.new
    @active = {} of LSP::ProgressToken => Progress

    def register(progress : Progress)
      @lock.synchronize { @active[progress.token] = progress }
    end

    def cancel(token : LSP::ProgressToken)
      @lock.synchronize { @active[token]? }.try(&.cancel)
    end

    def remove(token : LSP::ProgressToken)
      @lock.synchronize { @active.delete(token) }
    end
  end

  @@token_id = Atomic(Int64).new(0)
  getter token : String
  getter cancellation = Channel(Nil).new
  @lock = Mutex.new
  @pending_create : Int64?
  @begun = false
  @terminal = false
  @cancelled = false

  def initialize(token : String, @title : String, @message : String? = nil)
    @token = "#{token}/#{@@token_id.add(1)}"
  end

  def cancelled? : Bool
    @lock.synchronize { @cancelled }
  end

  def cancel
    @lock.synchronize do
      return if @terminal || @cancelled
      @cancelled = true
      @cancellation.close
    end
  end

  def report(server : LSP::Server, & : -> String?)
    return yield unless server.client_capabilities?.try(&.window).try(&.work_done_progress) == true

    server.progress_registry.register(self)
    begin
      create(server)
      message = yield
    ensure
      finish(server, message)
      server.progress_registry.remove(@token)
    end
  end

  private def create(server)
    id = server.next_request_id
    request = LSP::WorkDoneProgressCreateRequest.new(
      id: id, params: LSP::WorkDoneProgressCreateParams.new(token: @token))
    @lock.synchronize { @pending_create = id }
    request.on_response do |_, error|
      @lock.synchronize do
        next unless @pending_create == id
        @pending_create = nil
        next if error || @terminal || @cancelled
        notify(server, LSP::WorkDoneProgressBegin.new(title: @title, message: @message, cancellable: true))
        @begun = true
      end
    end
    server.send(request)
  rescue ex
    @lock.synchronize { @pending_create = nil }
    LSP::Log.debug(exception: ex) { "Could not create compilation progress" }
  end

  # Serialize both notifications under the same lock so an acknowledgement
  # racing completion can never put a begin after the end.
  private def finish(server, message)
    @lock.synchronize do
      return if @terminal
      @terminal = true
      if id = @pending_create
        server.unregister_sent_request(id)
        @pending_create = nil
      end
      notify(server, LSP::WorkDoneProgressEnd.new(message: message)) if @begun
    end
  rescue ex
    LSP::Log.debug(exception: ex) { "Could not end compilation progress" }
  end

  private def notify(server, value)
    server.send(LSP::ProgressNotification.new(params: LSP::ProgressParams.new(token: @token, value: value)))
  end
end

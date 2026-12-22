require "./compiler_queue"
require "./worker_client"

class Marmennill::CompileScheduler
  alias Priority = CompilerQueue::Priority
  MAX_INTERACTIVE_STREAK = 3
  MAX_WAIT_DISPATCHES    = 6

  private class Entry
    getter gen_id : UInt64
    getter coalesce_key : String?
    getter priority : Priority
    getter owner = Fiber.current
    getter ready = Channel(Bool).new(1)
    getter cancel = Channel(Nil).new
    getter finished = Channel(Nil).new
    getter client = WorkerClient.new
    property age = 0

    def initialize(@gen_id, @coalesce_key, @priority)
    end

    def cancel!
      cancel.close
    end
  end

  # Notify outside the scheduler lock. Observers can inspect active_count
  # and acquire the workspace document lock.
  property on_activity : Proc(Nil)?
  @mutex = Mutex.new
  @latest_gen = {} of String => UInt64
  @waiting = [] of Entry
  @active : Entry?
  @shutdown = false
  @interactive_streak = 0
  @coalesced_count = 0_u64
  @dropped_stale_count = 0_u64
  @superseded_active_count = 0_u64

  {% for name in %w(coalesced_count dropped_stale_count superseded_active_count) %}
    def {{name.id}}
      @mutex.synchronize { @{{name.id}} }
    end
  {% end %}

  def initialize(*, @enabled : Bool = true)
  end

  def pending_count
    @mutex.synchronize { @waiting.size }
  end

  def active_count
    @mutex.synchronize { @active ? 1 : 0 }
  end

  def active_pid
    @mutex.synchronize { @active.try(&.client.pid) }
  end

  def superseded?(coalesce_key : String?, gen_id : UInt64) : Bool
    @mutex.synchronize { stale?(coalesce_key, gen_id) }
  end

  private def stale?(key, id)
    @shutdown || (!!key && (@latest_gen[key]? || 0_u64) > id)
  end

  # No blocking sends, callbacks or process waits under this lock. The
  # documents mutex may be held by the fiber announcing a new generation.
  def supersede(coalesce_key : String, gen_id : UInt64) : Nil
    @mutex.synchronize do
      return if stale?(coalesce_key, gen_id)
      @latest_gen[coalesce_key] = gen_id
      @waiting.reject! do |entry|
        next false unless entry.coalesce_key == coalesce_key && entry.gen_id < gen_id
        @coalesced_count += 1
        entry.ready.send(false)
        true
      end
      if (active = @active) && active.coalesce_key == coalesce_key && active.gen_id < gen_id && !active.cancel.closed?
        @superseded_active_count += 1
        active.cancel!
      end
    end
  end

  def cancel_generation(coalesce_key : String?, gen_id : UInt64) : Nil
    @mutex.synchronize do
      if (active = @active) && active.coalesce_key == coalesce_key && active.gen_id == gen_id
        active.cancel!
      end
      @waiting.reject! do |entry|
        next false unless entry.coalesce_key == coalesce_key && entry.gen_id == gen_id
        entry.ready.send(false)
        true
      end
    end
  end

  def run(*, gen_id : UInt64, priority : Priority = Priority::Save, coalesce_key : String? = nil, &)
    return unless @enabled
    entry = Entry.new(gen_id, coalesce_key, priority)
    nested = @mutex.synchronize do
      if stale?(coalesce_key, gen_id)
        @dropped_stale_count += 1
        return nil
      end
      if (active = @active) && active.owner.same?(Fiber.current)
        raise "Recursive worker admission" if WorkerClient.external?
        active
      else
        @waiting << entry
        admit unless @active
        nil
      end
    end
    return yield nested.cancel, nested.client if nested
    return nil unless entry.ready.receive
    begin
      @on_activity.try(&.call)
      yield entry.cancel, entry.client unless entry.cancel.closed?
    ensure
      # WorkerClient.run has returned, including reap and cache removal.
      @mutex.synchronize do
        @active = nil
        entry.finished.close
        admit
      end
      @on_activity.try(&.call)
    end
  end

  private def admit
    return if @waiting.empty?
    # min_by preserves FIFO ties. After three interactive admissions the
    # oldest aged background job gets first choice, then normal priorities.
    chosen = @waiting.min_by do |job|
      if job.priority.interactive? && @interactive_streak >= MAX_INTERACTIVE_STREAK
        Priority::Startup.value + 1
      elsif job.age >= MAX_WAIT_DISPATCHES
        -1
      else
        job.priority.value
      end
    end
    @waiting.delete(chosen)
    @waiting.each { |job| job.age += 1 }
    @interactive_streak = chosen.priority.interactive? ? @interactive_streak + 1 : 0
    @active = chosen
    chosen.ready.send(true)
  end

  def pause_slot_for_test(&)
    run(gen_id: 0_u64) { yield }
  end

  def shutdown_all : Nil
    active = @mutex.synchronize do
      @shutdown = true
      @waiting.each { |entry| entry.ready.send(false) }
      @waiting.clear
      @active.try(&.cancel!)
      @active
    end
    return unless active && !active.owner.same?(Fiber.current)
    select
    when active.finished.receive?
    when timeout(3.seconds)
      LSP::Log.warn { "Timed out waiting for worker shutdown" }
    end
  end
end

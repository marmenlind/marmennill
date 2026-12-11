module Marmennill
  # Single-owner reentrant admission queue for all compiler invocations.
  # Guarantees at most one Crystal::Program / LLVM target-machine construction
  # executes at any time while allowing nested reentrant calls (e.g.
  # PreludeIndex.generate) on the owning fiber without deadlocking.
  class CompilerQueue
    enum Priority
      Interactive = 0
      Save        = 1
      Dependency  = 2
      Startup     = 3
    end

    private class Entry
      getter id : UInt64
      getter fiber : Fiber
      getter priority : Priority
      getter coalesce_key : String?
      getter gate : Channel(Bool)

      def initialize(@id : UInt64, @fiber : Fiber, @priority : Priority, @coalesce_key : String?)
        @gate = Channel(Bool).new(1)
      end
    end

    MAX_INTERACTIVE_STREAK = 3

    class_getter instance : CompilerQueue = new

    @mutex = Mutex.new
    @owner : Fiber? = nil
    @depth = 0
    @next_id = 0_u64
    @interactive_streak = 0
    @waiting = [] of Entry
    @enqueued_count = 0_u64
    @coalesced_count = 0_u64
    @dropped_stale_count = 0_u64
    @active_workers = 0
    @max_concurrent_observed = 0

    def initialize
    end

    def enqueued_count : UInt64
      @mutex.synchronize { @enqueued_count }
    end

    def coalesced_count : UInt64
      @mutex.synchronize { @coalesced_count }
    end

    def dropped_stale_count : UInt64
      @mutex.synchronize { @dropped_stale_count }
    end

    def max_concurrent_observed : Int32
      @mutex.synchronize { @max_concurrent_observed }
    end

    def pending_count : Int32
      @mutex.synchronize { @waiting.size }
    end

    def owned_by_current? : Bool
      @mutex.synchronize { @owner.same?(Fiber.current) }
    end

    def run(*, priority : Priority = Priority::Save, coalesce_key : String? = nil, stale : (-> Bool)? = nil, &block : -> T) : T? forall T
      admitted_inline = false
      wait_entry : Entry? = nil
      superseded_gate : Channel(Bool)? = nil

      @mutex.synchronize do
        if @owner.same?(Fiber.current)
          @depth += 1
          admitted_inline = true
        elsif stale.try(&.call)
          @dropped_stale_count += 1
          return nil
        elsif @owner.nil?
          @owner = Fiber.current
          @depth = 1
          @active_workers += 1
          @max_concurrent_observed = @active_workers if @active_workers > @max_concurrent_observed
          admitted_inline = true
        else
          @next_id += 1_u64
          @enqueued_count += 1_u64
          if key = coalesce_key
            if idx = @waiting.index { |item| item.coalesce_key == key }
              superseded = @waiting.delete_at(idx)
              superseded_gate = superseded.gate
              @coalesced_count += 1_u64
            end
          end
          entry = Entry.new(@next_id, Fiber.current, priority, coalesce_key)
          @waiting << entry
          wait_entry = entry
        end
      end

      superseded_gate.try(&.send(false))

      if entry = wait_entry
        admitted = entry.gate.receive
        return nil unless admitted
        if stale.try(&.call)
          @mutex.synchronize { @dropped_stale_count += 1_u64 }
          release_slot
          return nil
        end
      end

      begin
        block.call
      ensure
        release_slot if admitted_inline || wait_entry
      end
    end

    private def release_slot : Nil
      next_gate : Channel(Bool)? = nil
      @mutex.synchronize do
        @depth -= 1
        return if @depth > 0

        @active_workers -= 1 if @active_workers > 0
        if @waiting.empty?
          @owner = nil
          return
        end

        idx = select_next_index
        chosen = @waiting.delete_at(idx)
        if chosen.priority.interactive?
          @interactive_streak += 1
        else
          @interactive_streak = 0
        end
        @owner = chosen.fiber
        @depth = 1
        @active_workers += 1
        @max_concurrent_observed = @active_workers if @active_workers > @max_concurrent_observed
        next_gate = chosen.gate
      end
      next_gate.try(&.send(true))
    end

    private def select_next_index : Int32
      if @interactive_streak >= MAX_INTERACTIVE_STREAK
        best_non_interactive : Int32? = nil
        @waiting.each_with_index do |entry, i|
          next if entry.priority.interactive?
          if best_non_interactive.nil? || entry.priority.value < @waiting[best_non_interactive.not_nil!].priority.value
            best_non_interactive = i
          end
        end
        return best_non_interactive if best_non_interactive
      end

      best_idx = 0
      best_prio = @waiting[0].priority.value
      @waiting.each_with_index do |entry, i|
        if entry.priority.value < best_prio
          best_prio = entry.priority.value
          best_idx = i
        end
      end
      best_idx
    end
  end
end

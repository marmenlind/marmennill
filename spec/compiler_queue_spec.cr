require "spec"
require "../src/marmennill/requires"
require "../src/marmennill/compiler_queue"

describe Marmennill::CompilerQueue do
  it "enforces single-slot exclusion and allows nested reentrant execution" do
    queue = Marmennill::CompilerQueue.new
    active = 0
    max_seen = 0
    done = Channel(Int32).new(6)

    5.times do |i|
      spawn do
        res = queue.run(priority: Marmennill::CompilerQueue::Priority::Save) do
          active += 1
          max_seen = active if active > max_seen
          nested = queue.run(priority: Marmennill::CompilerQueue::Priority::Dependency) do
            active.should eq(1)
            i * 10
          end
          sleep 5.milliseconds
          active -= 1
          nested.not_nil!
        end
        done.send(res.not_nil!)
      end
    end

    results = (0...5).map { done.receive }.sort
    results.should eq([0, 10, 20, 30, 40])
    max_seen.should eq(1)
    queue.max_concurrent_observed.should eq(1)
  end

  it "coalesces duplicate waiting interactive keys, honors aging, and skips stale jobs" do
    queue = Marmennill::CompilerQueue.new
    gate = Channel(Nil).new
    order = [] of String
    done = Channel(Nil).new

    spawn do
      queue.run(priority: Marmennill::CompilerQueue::Priority::Startup) do
        order << "holder"
        gate.receive
      end
      done.send(nil)
    end
    until queue.max_concurrent_observed == 1
      Fiber.yield
    end

    spawn do
      queue.run(priority: Marmennill::CompilerQueue::Priority::Save) do
        order << "save"
      end
      done.send(nil)
    end
    Fiber.yield

    5.times do |i|
      key = i < 2 ? "standalone:a" : "standalone:#{i}"
      spawn do
        res = queue.run(
          priority: Marmennill::CompilerQueue::Priority::Interactive,
          coalesce_key: key,
        ) do
          order << "int:#{i}"
          i
        end
        done.send(nil)
        res
      end
      Fiber.yield
    end

    is_stale = true
    spawn do
      queue.run(
        priority: Marmennill::CompilerQueue::Priority::Interactive,
        stale: -> { is_stale },
      ) do
        order << "stale_should_not_run"
      end
      done.send(nil)
    end
    Fiber.yield

    gate.send(nil)
    8.times { done.receive }

    queue.coalesced_count.should be >= 1_u64
    queue.dropped_stale_count.should be >= 1_u64
    order.should_not contain("int:0")
    order.should_not contain("stale_should_not_run")
    order.should contain("save")
    order.index("save").not_nil!.should be <= 4
  end
end

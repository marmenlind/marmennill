require "crystalline/main"

class Crystalline::Progress
  def report(server, *, async = false, &cb : Proc(String?))
    cb.call
  end
end

def measure_phase(name, &)
  started = Time.instant
  before = GC.prof_stats
  value = yield
  after = GC.prof_stats
  puts({phase: name, milliseconds: (Time.instant - started).total_milliseconds.round(2), allocated_bytes: after.bytes_before_gc + after.bytes_since_gc - before.bytes_before_gc - before.bytes_since_gc, collections: after.gc_no - before.gc_no, heap_bytes: after.heap_size, free_bytes: after.free_bytes, rss: File.read("/proc/self/status").lines.select { |line| line.starts_with?("VmHWM:") || line.starts_with?("VmRSS:") }}.to_json)
  value
end

Crystalline::EnvironmentConfig.run
server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
workspace = Crystalline::Workspace.new(server, "file:///corpora-dev/lavinmq")
measure_phase("prelude") do
  Crystalline::Lightweight::PreludeIndex.ensure_loaded
  deadline = Time.instant + 60.seconds
  until Crystalline::Lightweight::PreludeIndex.get
    raise "Prelude publication timed out" if Time.instant > deadline
    sleep 10.milliseconds
  end
end
workspace.projects.each do |project|
  measure_phase("dependencies") { workspace.recalculate_dependencies(server, project) }
  result = measure_phase("full_compile_and_publication") { workspace.compile(server, project.entry_point?.not_nil!, ignore_diagnostics: true, wants_doc: true) }.not_nil!
  location = Crystal::Location.new("/corpora-dev/lavinmq/src/lavinmq/amqp/queue/queue.cr", 101, 9)
  10.times do |i|
    nodes, context = measure_phase("query_#{i}") { Crystalline::Analysis.nodes_at_cursor(result, location) }
    puts({nodes: nodes.size, variables: context.size}.to_json)
  end
end

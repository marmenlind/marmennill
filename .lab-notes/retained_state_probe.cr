require "crystalline/main"
require "weak_ref"

def snapshot(server, uri)
  started = Time.instant; before = GC.stats.total_bytes
  result = Crystalline::Analysis.compile(server, uri, lib_path: "/corpora-dev/lavinmq/lib", ignore_diagnostics: true, wants_doc: true, top_level: true).not_nil!
  puts "compile ms=#{(Time.instant - started).total_milliseconds.round(1)} allocated=#{GC.stats.total_bytes - before}"
  started = Time.instant; before = GC.stats.total_bytes
  index = Crystalline::Lightweight::Index.from_program(result.program)
  summary = Crystalline::Lightweight::Summary.from_result(result)
  locations = index.types.values.flat_map { |t| [t.location, t.name_location] + t.methods.flat_map { |m| [m.location, m.name_location] } }
  puts "index ms=#{(Time.instant - started).total_milliseconds.round(1)} allocated=#{GC.stats.total_bytes - before} locations=#{locations.size} virtual=#{locations.count { |l| l.try(&.filename).is_a?(Crystal::VirtualFile) }}"
  {index, summary, WeakRef.new(result.program)}
end

Crystalline::EnvironmentConfig.run
server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
uri = URI.parse("file:///corpora-dev/lavinmq/src/lavinmq.cr")
channel = Channel(Tuple(Crystalline::Lightweight::Index, Crystalline::Lightweight::Summary, WeakRef(Crystal::Program))).new
snapshots = [] of Tuple(Crystalline::Lightweight::Index, Crystalline::Lightweight::Summary, WeakRef(Crystal::Program))
2.times do
  spawn { channel.send(snapshot(server, uri)) }
  snapshots << channel.receive
end
sleep 100.milliseconds
GC.collect
puts "retained with snapshots=#{snapshots.map { |s| !!s[2].value }} live=#{GC.stats.heap_size - GC.stats.free_bytes}"
query = Crystalline::Lightweight::Query.new(snapshots.first[0], snapshots.first[1])
source = File.read("/corpora-dev/lavinmq/src/lavinmq/amqp/queue/queue.cr")
[100, 500, 1000, 1500].each do |line|
  before = GC.stats.total_bytes; started = Time.instant
  inference = Crystalline::Lightweight::Inference.for(source, line, 5, query)
  puts "inference line=#{line} ms=#{(Time.instant - started).total_milliseconds.round(1)} allocated=#{GC.stats.total_bytes - before} answer=#{!!inference}"
end
refs = snapshots.map(&.[2])
snapshots.clear
GC.collect
puts "retained without snapshots=#{refs.map { |r| !!r.value }} live=#{GC.stats.heap_size - GC.stats.free_bytes}"

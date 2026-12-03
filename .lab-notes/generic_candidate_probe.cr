require "../src/crystalline/requires"
require "../src/crystalline/main"
require "digest/sha256"

class Crystalline::Lightweight::Query
  @@calls = 0
  @@keys = 0_i64
  @@bytes = 0_u64
  @@elapsed = Time::Span.zero
  @@unique = Set({UInt64, String}).new
  @@arrays = Set(UInt64).new
  @@held = [] of Array(String)

  private def generic_candidate_names(base_name : String) : Array(String)
    before = GC.stats.total_bytes
    started = Time.instant
    result = previous_def
    @@elapsed += Time.instant - started
    @@bytes += GC.stats.total_bytes - before
    @@calls += 1
    @@unique << {object_id, base_name}
    unless @@arrays.includes?(result.object_id)
      @@arrays << result.object_id
      @@held << result
      @@keys += @index.types.size + (@overlay.try(&.types.size) || 0) + (@secondary.try(&.types.size) || 0) + (@summary.try(&.types.size) || 0)
    end
    result
  end

  def self.report
    {calls: @@calls, unique_query_keys: @@unique.size, scanned_keys: @@keys, candidate_ms: @@elapsed.total_milliseconds, candidate_bytes: @@bytes}
  end
end

Crystalline::EnvironmentConfig.run
root = "/corpora-dev/lavinmq"
server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
result = Crystalline::Analysis.compile(server, URI.parse("file://#{root}/src/lavinmq.cr"), lib_path: "#{root}/lib", ignore_diagnostics: true, top_level: true).not_nil!
index = Crystalline::Lightweight::Index.from_program(result.program)
summary = Crystalline::Lightweight::Summary.from_result(result)
secondary = Crystalline::Lightweight::PreludeIndex.ensure_loaded
outputs = [] of String
measurements = [] of NamedTuple(ms: Float64, bytes: UInt64)
File.read_lines("/corpora-dev/ground-truth/lavinmq-dev-sample.jsonl").select { |line| JSON.parse(line)["kind"] == "completion_mutation" }.first(20).each do |line|
  record = JSON.parse(line)
  source = record["mutated_text"].as_s
  begin
    Crystal::Parser.parse(source)
  rescue
    source = Crystalline::BrokenSourceFixer.fix(source)
  end
  row = record["line"].as_i - 1
  column = record["col"].as_i - 1
  overlay = Crystalline::Lightweight::Index.from_source(source, "#{root}/#{record["file"].as_s}")
  query = Crystalline::Lightweight::Query.new(index, summary, overlay, secondary)
  context = Crystalline::CompletionContext.detect(source.lines(chomp: false)[row], column, nil).not_nil!
  3.times do
    before = GC.stats.total_bytes
    started = Time.instant
    items = Crystalline::Lightweight::Completion.complete(source, row, context, query)
    measurements << {ms: (Time.instant - started).total_milliseconds, bytes: GC.stats.total_bytes - before}
    outputs << items.to_json
  end
end
puts({lookup: Crystalline::Lightweight::Query.report, completion_ms: measurements.sum(&.[:ms]), completion_bytes: measurements.sum(&.[:bytes]), requests: measurements.size, results_sha256: Digest::SHA256.hexdigest(outputs.join("\n"))}.to_json)

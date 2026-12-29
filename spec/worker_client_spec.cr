require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias Wire = Marmennill::WorkerProtocol
private alias Outcome = Marmennill::CompileOutcome
private alias Codec = Marmennill::Lightweight::SnapshotCodec
private alias Client = Marmennill::WorkerClient

private def worker_client_request(root, operation : Marmennill::WorkerOperation = :full_project)
  path = File.join(root, "main.cr")
  dispatch = Marmennill::DiagnosticStore::DispatchSnapshot.new(17_u64, path, [] of String,
    {} of String => Marmennill::DiagnosticStore::DocumentVersion, 123_u64)
  Wire::AnalyzeRequest.new(operation, root, path, nil, [] of String, true, false, false, "",
    dispatch, {} of String => String, [] of {String, String})
end

private def with_worker_client(source, *, requires_worker = true, &)
  if requires_worker && !ENV.has_key?("MARMENNILL_WORKER_BIN")
    pending!("Set MARMENNILL_WORKER_BIN to the built marmennill executable")
  end
  root = File.join(Dir.tempdir, "marmennill-test-#{Random::Secure.hex(6)}")
  Dir.mkdir(root)
  req = worker_client_request(root)
  File.write(req.target_path, source)
  yield Client.new(root), req
ensure
  FileUtils.rm_rf(root) if root
end

describe Marmennill::WorkerClient do
  it "isolates macro stdin, stdout and a large stderr burst while streaming a full snapshot" do
    with_worker_client(<<-'CR') do |client, req|
      {% if flag?(:win32) %}
        {% input = system("powershell.exe -NoProfile -NonInteractive -Command \"[Console]::In.ReadToEnd()\"") %}
        {% burst = system("powershell.exe -NoProfile -NonInteractive -Command \"[Console]::Error.Write('stderr-burst' * 100000)\"") %}
      {% else %}
        {% input = `cat` %}
        {% burst = system("yes stderr-burst | head -c 1200000 >&2") %}
      {% end %}
      {% noise = system("echo NOISY_STDOUT") %}
      {% puts "DIRECT_STDOUT" %}
      class SampleWorker
      end
      SampleWorker.new
      CR
      early = [] of Marmennill::Diagnostics
      result = client.run(req, on_provisional_diagnostics: ->(d : Marmennill::Diagnostics) { early << d; nil })
      result.error.should be_nil
      result.outcome.should eq(Outcome::CompleteSemantic)
      early.size.should eq(1)
      early.first.keys.should eq(result.diagnostics.keys)
      result.diagnostics.outcome.should eq(result.outcome)
      result.diagnostics.values.flatten.should be_empty
      client.stderr_tail.size.should eq(64)
      snap = result.snapshot.not_nil!
      buffer = result.take_snapshot_bytes.not_nil!
      result.snapshot_bytes.should be_nil
      buffer.should_not be_empty
      buffer.close
      expect_raises(IO::Error) { buffer.to_slice }
      snap.index.types.has_key?("SampleWorker").should be_true
      snap.generation.epoch.should eq(17)
      config = Marmennill::Project::Configuration.new(nil, :test, [] of String, "", nil, nil)
      fp = Marmennill::Project::CompileFingerprint.from_data(result.outcome, config, result.fingerprint_data.not_nil!)
      fp.has_opaque_macros.should be_true
      fp.digests[req.target_path].should eq(Digest::SHA256.hexdigest(File.read(req.target_path)))
      io = IO::Memory.new
      snap.serialize(io)
      io.write_byte(0_u8)
      io.rewind
      expect_raises(ArgumentError, /Trailing/) { Marmennill::Lightweight::ProjectSnapshot.deserialize(io) }
    end
  end
end

describe Marmennill::WorkerClient do
  it "returns top level indexes and honors in-memory target overrides" do
    with_worker_client("invalid +") do |client, req|
      result = client.run(req.copy_with(operation: Marmennill::WorkerOperation::TopLevel,
        file_overrides: {req.target_path => "class FromMemory\nend\n"}))
      result.error.should be_nil
      result.outcome.should eq(Outcome::IncompleteAnalysis)
      result.snapshot_bytes.should be_nil
      result.snapshot.not_nil!.generation.mode.top_level?.should be_true
      result.snapshot.not_nil!.index.types.has_key?("FromMemory").should be_true
    end
  end

  it "returns standalone syntax diagnostics with no snapshot" do
    with_worker_client("") do |client, req|
      result = client.run(req.copy_with(operation: Marmennill::WorkerOperation::StandaloneOverlay,
        fail_fast: true, sources: [{req.target_path, "def broken(\n"}]))
      result.error.should be_nil
      result.outcome.should eq(Outcome::RecoverableSourceErrors)
      result.snapshot.should be_nil
      uri = Marmennill::Utils.path_to_uri(req.target_path)
      result.diagnostics[uri].should_not be_empty
      result.diagnostics.semantic_diagnostics(uri).should be_empty
    end
  end

  it "builds a loadable binary prelude cache" do
    with_worker_client("") do |client, req|
      result = client.run(req.copy_with(operation: Marmennill::WorkerOperation::Prelude))
      result.error.should be_nil
      path = File.join(req.project_root, "cache")
      File.write(path, result.prelude_bytes.not_nil!)
      index = Marmennill::Lightweight::PreludeIndex.load_from_cache_for_test(path).not_nil!
      index.types.has_key?("String").should be_true
      Dir.exists?(client.gen_dir.not_nil!).should be_false
    end
  end

  it "compiles macro executables only in the transient cache" do
    with_worker_client(%({{ run("./generate.cr") }}\n)) do |client, req|
      parent = File.join(req.project_root, "parent-cache")
      Dir.mkdir(parent)
      marker = File.join(req.project_root, "cache-path")
      File.write(File.join(req.project_root, "generate.cr"),
        %(File.write(#{marker.inspect}, Process.executable_path.not_nil!)\nputs "42"\n))
      original = ENV["CRYSTAL_CACHE_DIR"]?
      begin
        ENV["CRYSTAL_CACHE_DIR"] = parent
        result = client.run(req)
        result.error.should be_nil
        result.outcome.should eq(Outcome::CompleteSemantic)
        gen_dir = client.gen_dir.not_nil!
        canonical_gen_dir = File.join(File.realpath(File.dirname(gen_dir)), File.basename(gen_dir))
        File.read(marker).starts_with?(File.join(canonical_gen_dir, "cache", "")).should be_true
        Dir.children(parent).should be_empty
        Dir.exists?(client.gen_dir.not_nil!).should be_false
      ensure
        ENV["CRYSTAL_CACHE_DIR"] = original
      end
    end
  end

  unless {{flag?(:win32)}}
    it "cancels the worker and reaps a background grandchild before removing the generation" do
      with_worker_client("") do |client, req|
        marker = File.join(req.project_root, "sleep-pid")
        File.write(req.target_path, %({% pid = system("sleep 60 & echo $! > #{marker}; wait") %}\n))
        cancel = Channel(Nil).new(1)
        spawn do
          1000.times do
            break if File.exists?(marker) && File.size(marker) > 0
            sleep 10.milliseconds
          end
          cancel.send(nil)
        end
        result = client.run(req, cancel: cancel, timeout: 15.seconds)
        result.outcome.should eq(Outcome::Cancelled)
        grandchild = File.read(marker).strip.to_i64
        Process.exists?(grandchild).should be_false
        Process.exists?(client.pid.not_nil!).should be_false
        Dir.glob(Path[req.project_root, "marmennill-gen-*"]).should be_empty
      end
    end
  end

  it "enforces a deadline even before WorkerReady" do
    with_worker_client("") do |client, req|
      client.run(req, timeout: 1.microsecond).outcome.should eq(Outcome::TimedOut)
      Process.exists?(client.pid.not_nil!).should be_false
      Dir.exists?(client.gen_dir.not_nil!).should be_false
    end
  end

  it "never falls back from an invalid explicit worker" do
    with_worker_client("", requires_worker: false) do |client, req|
      original = ENV["MARMENNILL_WORKER_BIN"]?
      begin
        [req.target_path, req.target_path + ".missing"].each do |bad|
          ENV["MARMENNILL_WORKER_BIN"] = bad
          client.run(req).outcome.should eq(Outcome::InternalFailure)
          client.pid.should be_nil
        end
      ensure
        ENV["MARMENNILL_WORKER_BIN"] = original
      end
    end
  end
end

private def worker_client_header(io, size = 1_u32, seq = 0_u32, kind = Wire::MsgKind::SnapshotChunk)
  io << "MARW"
  {Wire::VERSION, kind.value, 123_u64, seq, size}.each { |n| io.write_bytes(n, Wire::FORMAT) }
end

describe Marmennill::WorkerProtocol do
  it "reads snapshot chunks directly into successive slices without overwriting them with metadata" do
    io = IO::Memory.new
    tx = Wire::Stream.new(io, 123_u64, true)
    tx.write(:snapshot_chunk, Bytes[1, 2, 3])
    tx.write(:snapshot_chunk, Bytes[4])
    tx.write(:commit_snapshot, Bytes[1, 5])
    io.rewind
    rx = Wire::Stream.new(io, 123_u64, true)
    buffer = Marmennill::SnapshotBuffer.new
    bytes = buffer.allocate(4)
    first = rx.read(bytes)
    first.payload.to_unsafe.should eq(bytes.to_unsafe)
    rx.read(bytes[first.payload.size..]).payload.should eq(Bytes[4])
    rx.read(bytes[4..]).payload.should eq(Bytes[1, 5])
    buffer.to_slice.should eq(Bytes[1, 2, 3, 4])
  ensure
    buffer.try(&.close)
  end

  it "rejects a snapshot chunk larger than the remaining space before reading it" do
    io = IO::Memory.new
    worker_client_header(io, 2_u32)
    io.rewind
    expect_raises(ArgumentError, /exceeds declared length/) do
      Wire::Stream.new(io, 123_u64, true).read(Bytes.new(1))
    end
  end

  it "rejects bad magic, version, kind, generation, sequence and excessive length before reading payloads" do
    {0, 4, 6, 8, 16, 23}.each do |offset|
      io = IO::Memory.new
      worker_client_header(io)
      io.size.should eq(24)
      io.to_slice[offset] = 255_u8
      io.rewind
      expect_raises(ArgumentError) { Wire::Stream.new(io, 123_u64, true).read }
    end
    io = IO::Memory.new
    worker_client_header(io, Marmennill::SnapshotLimits.new.metadata_bytes.to_u32 + 1, kind: Wire::MsgKind::AnalyzeRequest)
    io.rewind
    expect_raises(ArgumentError, /request_too_large/) { Wire::Stream.new(io, 123_u64, false).read }
  end

  it "rejects replayed frames and truncated payloads" do
    io = IO::Memory.new
    2.times do
      worker_client_header(io)
      io << "x"
    end
    io.rewind
    rx = Wire::Stream.new(io, 123_u64, true)
    rx.read
    expect_raises(ArgumentError, /sequence/) { rx.read }
    io.clear
    worker_client_header(io, 2_u32)
    io << "x"
    io.rewind
    expect_raises(IO::EOFError) { Wire::Stream.new(io, 123_u64, true).read }
  end

  it "limits the aggregate stream before reading the overflowing frame" do
    io = IO::Memory.new
    rx = Wire::Stream.new(io, 123_u64, true, max_total_bytes: 2)
    worker_client_header(io, 2_u32)
    io << "ok"
    worker_client_header(io, 1_u32, 1_u32)
    io.rewind
    rx.read
    expect_raises(ArgumentError, /Stream too large/) { rx.read }
  end

  it "reserves one terminal frame even mid-message and keeps UTF-8 boundaries" do
    io = IO::Memory.new
    tx = Wire::Stream.new(io, 123_u64, true, max_total_bytes: 2)
    expect_raises(ArgumentError, /Stream too large/) { tx.write(:snapshot_chunk, Bytes.new(3)) }
    tx.write(:commit_snapshot, Bytes[0, 1])
    issue = Marmennill::SnapshotIssue.new("worker_internal_error", "analysis", "☃" * 100_000)
    error = Wire::WorkerError.new(:internal_failure, issue)
    tx.write_error(error)
    expect_raises(ArgumentError, /Trailing/) { tx.write(:worker_error, Bytes[1]) }
    expect_raises(ArgumentError, /Trailing/) { tx.write(:snapshot_chunk, Bytes[1]) }
    io.rewind
    rx = Wire::Stream.new(io, 123_u64, true, max_total_bytes: 2)
    ex = expect_raises(Wire::TerminalError) { rx.message(rx.read, Wire::CommitSnapshot) }
    ex.error.message.valid_encoding?.should be_true
    ex.error.message.should end_with("...[truncated]")
    expect_raises(ArgumentError, /Trailing/) { rx.read }
  end

  it "accounts for exact frame overhead in both directions" do
    limits = Marmennill::SnapshotLimits.new
    s, m = limits.snapshot_bytes, limits.metadata_bytes
    c = Wire::MAX_CHUNK_BYTES.to_i64
    Wire::VERSION.should eq(4)
    Wire::MsgKind::BeginSnapshot.value.should eq(8)
    Wire.encode(Wire::WorkerReady.new(1_i64, 2_i64)).size.should eq(Wire::READY_BYTES)
    Wire.encode(Wire::AckCredit.new(1_u32, 1_u32)).size.should eq(Wire::ACK_BYTES)
    Wire.stream_budget(limits, true).should eq(25 + 8 + s + 2 * (m + (m + c - 2) // (c - 1)))
    Wire.stream_budget(limits, false).should eq(m + s // c * 17)
  end

  it "reports exact limits and rolls back an oversized external snapshot" do
    with_worker_client("puts 42") do |client, req|
      result = client.run(req.copy_with(max_snapshot_mb: 1, limit_source: "editor"))
      issue = result.issue.not_nil!
      issue.code.should eq("snapshot_too_large")
      issue.allowed_bytes.should eq(1_048_576)
      issue.observed_bytes.not_nil!.should be > 1_048_576
      issue.limit_source.should eq("editor")
      issue.action.not_nil!.should contain("max_snapshot_mb")
      result.snapshot.should be_nil
    end
  end

  it "checks both commit digests and size independently" do
    blob = "hello".to_slice
    reports = Marmennill::Diagnostics.new
    commit = Wire::CommitSnapshot.new(reports.outcome, 5_u64, Digest::SHA256.digest(blob),
      Digest::CRC32.checksum(blob), nil, reports)
    commit.verify(blob)
    expect_raises(ArgumentError, /SHA-256/) { commit.copy_with(blob_sha256: Bytes.new(32)).verify(blob) }
    expect_raises(ArgumentError, /CRC32/) { commit.copy_with(blob_crc32: 0_u32).verify(blob) }
    expect_raises(ArgumentError, /size/) { commit.copy_with(total_blob_bytes: 0_u64).verify(blob) }
  end

  it "rejects oversized string pools and array, hash, and set counts before allocation" do
    io = IO::Memory.new
    io << Codec::MAGIC
    io.write_bytes(UInt32::MAX, Wire::FORMAT)
    io.rewind
    expect_raises(ArgumentError, /pool/) { Codec::Reader.new(io) }
    io.clear
    io << Codec::MAGIC
    io.write_bytes(0_u32, Wire::FORMAT)
    io.write_bytes(UInt32::MAX, Wire::FORMAT)
    {% for type in [Array(String), Hash(String, String), Set(Int32)] %}
      io.rewind
      expect_raises(ArgumentError, /collection/) { Codec::Reader.new(io).read({{type}}) }
    {% end %}
  end

  it "rejects trailing metadata bytes" do
    io = IO::Memory.new
    io.write(Wire.encode(Wire::AckCredit.new(1_u32, 1_u32)))
    io << "!"
    expect_raises(ArgumentError, /Trailing/) { Wire.decode(io.to_slice, Wire::AckCredit) }
  end

  it "chunks provisional and final diagnostics without losing LSP fields" do
    reports = Marmennill::Diagnostics.new
    reports.outcome = Outcome::RecoverableSourceErrors
    related = LSP::DiagnosticRelatedInformation.new(2, 3, 5, "origin", "/origin.cr")
    d = LSP::Diagnostic.new(1, 2, 3, "a" * 600_000, "/main.cr", [related])
    d.tags = [LSP::DiagnosticTag::Deprecated]
    d.severity = 2
    d.code = "CODE"
    reports.append(d)
    io = IO::Memory.new
    tx = Wire::Stream.new(io, 123_u64, true)
    tx.write_message(:provisional_diagnostics_chunk, reports)
    tx.write_message(:commit_snapshot, Wire::CommitSnapshot.new(reports.outcome, 0_u64,
      Digest::SHA256.digest(Bytes.empty), 0_u32, nil, reports))
    io.rewind
    rx = Wire::Stream.new(io, 123_u64, true)
    first = rx.message(rx.read, Marmennill::Diagnostics)
    frame = rx.read
    frame.seq.should be >= 3
    last = rx.message(frame, Wire::CommitSnapshot).diagnostics
    {first, last}.each do |copy|
      copy.outcome.should eq(reports.outcome)
      copy.semantic_diagnostics("file:///main.cr").first.to_json.should eq(d.to_json)
    end
  end
end

describe "worker credit barrier" do
  it "rejects a stale ACK before emitting a second chunk" do
    with_worker_client("puts 42") do |_, req|
      cache = File.join(req.project_root, "cache")
      Dir.mkdir(cache)
      worker = Process.new(ENV["MARMENNILL_WORKER_BIN"], ["--analyze", "123", "--max-snapshot-mb", "256"],
        env: {"CRYSTAL_CACHE_DIR" => cache}, input: :pipe, output: :pipe)
      begin
        worker.output.read_timeout = 30.seconds
        rx = Wire::Stream.new(worker.output, 123_u64, true)
        tx = Wire::Stream.new(worker.input, 123_u64, false)
        ready = rx.expect(:worker_ready, Wire::WorkerReady)
        ready.pid.should eq(worker.pid)
        ready.pgid.should eq(ready.pid)
        tx.write(:analyze_request, Wire.encode(req.copy_with(cache_dir: cache, ignore_diagnostics: true)))
        announcement = rx.read
        announcement.kind.begin_snapshot?.should be_true
        announcement.payload.size.should eq(8)
        Wire::FORMAT.decode(UInt64, announcement.payload).should be > Wire::MAX_CHUNK_BYTES
        chunk = rx.read
        chunk.kind.snapshot_chunk?.should be_true
        chunk.payload.size.should eq(Wire::MAX_CHUNK_BYTES)
        tx.write(:ack_credit, Wire.encode(Wire::AckCredit.new(chunk.seq - 1, 1_u32)))
        error = rx.read
        error.kind.worker_error?.should be_true
        rx.message(error, Wire::WorkerError).message.should contain("credit")
      ensure
        worker.close
        worker.wait
      end
    end
  end
end

{% unless flag?(:win32) %}
  describe Marmennill::ProcessTree::Handle do
    it "refuses unverified group targets and reaps a pre-barrier child once" do
      process = Process.new("sleep", ["60"])
      handle = Marmennill::ProcessTree::Handle.new(process)
      begin
        expect_raises(ArgumentError) { handle.set_verified_pgid(0_i64) }
        expect_raises(ArgumentError) { handle.set_verified_pgid(-1_i64) }
        expect_raises(ArgumentError) { handle.set_verified_pgid(Process.pid) }
      ensure
        handle.terminate_tree
        process.close
        handle.reap.should_not be_nil
      end
      handle.reap.should be_nil
      Process.exists?(process.pid).should be_false
    end
  end
{% end %}

class Marmennill::WorkerProtocol::Stream
  def last_sequence_for_spec
    @seq = UInt32::MAX
  end
end

describe Marmennill::WorkerProtocol do
  it "reserves the final sequence number on send and receive" do
    io = IO::Memory.new
    tx = Wire::Stream.new(io, 123_u64, true)
    tx.last_sequence_for_spec
    expect_raises(ArgumentError, /sequence/) { tx.write(:snapshot_chunk, Bytes[1]) }
    tx.write_error(Wire::WorkerError.new(:internal_failure, Marmennill::SnapshotIssue.new("worker_internal_error", "analysis", "Failed.")))
    io.rewind
    rx = Wire::Stream.new(io, 123_u64, true)
    rx.last_sequence_for_spec
    frame = rx.read
    frame.seq.should eq(UInt32::MAX)
    rx.message(frame, Wire::WorkerError).message.should eq("Failed.")
    expect_raises(ArgumentError, /Trailing/) { rx.read }
  end

  it "rejects a request that disagrees with the worker launch policy" do
    with_worker_client("") do |_, req|
      worker = Process.new(ENV["MARMENNILL_WORKER_BIN"], ["--analyze", "123", "--max-snapshot-mb", "20"],
        input: :pipe, output: :pipe)
      begin
        rx = Wire::Stream.new(worker.output, 123_u64, true)
        rx.expect(:worker_ready, Wire::WorkerReady)
        Wire::Stream.new(worker.input, 123_u64, false).write(:analyze_request, Wire.encode(req))
        rx.expect(:worker_error, Wire::WorkerError).message.should contain("--max-snapshot-mb")
      ensure
        worker.close
        worker.wait
      end
    end
  end

  it "fails before buffering a request over the metadata limit" do
    with_worker_client("") do |client, req|
      limits = Marmennill::SnapshotLimits.new(1)
      req = req.copy_with(max_snapshot_mb: 1, file_overrides: {"f" => "x" * limits.metadata_bytes.to_i})
      issue = client.run(req).issue.not_nil!
      issue.code.should eq("request_too_large")
      issue.allowed_bytes.should eq(limits.metadata_bytes)
      issue.observed_bytes.not_nil!.should be > limits.metadata_bytes
      client.pid.should be_nil
    end
  end

  it "rejects impossible counts below the configured ceiling and scales larger counts" do
    budget = Marmennill::SnapshotLimits.new.snapshot_bytes
    Marmennill::SnapshotLimits.count_limit(budget).should eq(8_388_608)
    bytes = Wire.encode(2_u32)
    expect_raises(ArgumentError, /collection/) { Wire.decode(bytes, Array(UInt64)) }
  end

  it "identifies both versions and the selected executable override" do
    io = IO::Memory.new
    worker_client_header(io)
    io.to_slice[4] = 3_u8
    io.rewind
    error = expect_raises(Marmennill::SnapshotError) { Wire::Stream.new(io, 123_u64, true).read }
    error.issue.code.should eq("worker_protocol_mismatch")
    error.issue.message.should contain("expected version #{Wire::VERSION}, observed 3")
    error.message.not_nil!.should contain("MARMENNILL_WORKER_BIN") if ENV.has_key?("MARMENNILL_WORKER_BIN")
  end
end

{% unless flag?(:win32) %}
  describe "worker error fallback" do
    it "reports both failures on one bounded line when the error pipe breaks" do
      with_worker_client("") do |_, req|
        worker = Process.new(ENV["MARMENNILL_WORKER_BIN"], ["--analyze", "123", "--max-snapshot-mb", "1"],
          input: :pipe, output: :pipe, error: :pipe)
        begin
          Wire::Stream.new(worker.output, 123_u64, true).expect(:worker_ready, Wire::WorkerReady)
          worker.output.close
          worker.input << "BAD!"
          worker.input.close
          stderr = worker.error.gets_to_end
          stderr.lines.size.should eq(1)
          stderr.bytesize.should be <= 4096
          stderr.should contain("Bad magic")
          stderr.should contain("Error transfer failed")
          worker.wait.success?.should be_false
        ensure
          worker.close
        end
      end
    end

    it "rejects oversized BeginSnapshot frames before allocating and drains stderr on EOF" do
      with_worker_client("", requires_worker: false) do |client, req|
        stub_src = File.join(req.project_root, "stub.cr")
        stub_bin = File.join(req.project_root, "stub")
        ready = Wire.encode(Wire::WorkerReady.new(0_i64, 0_i64))
        prefix = ready[0, 9].to_a.join(", ")
        File.write(stub_src, <<-CR)
          lib StubC
            fun setpgid(pid : Int32, pgid : Int32) : Int32
          end
          StubC.setpgid(0, 0)
          gen = ARGV[ARGV.index!("--analyze") + 1].to_u64
          mode = ENV["STUB_MODE"]
          fmt = IO::ByteFormat::LittleEndian
          def frame(kind, gen, seq, payload, fmt)
            STDOUT << "MARW"
            STDOUT.write_bytes(#{Wire::VERSION}_u16, fmt)
            STDOUT.write_bytes(kind.to_u16, fmt)
            STDOUT.write_bytes(gen, fmt)
            STDOUT.write_bytes(seq.to_u32, fmt)
            STDOUT.write_bytes(payload.size.to_u32, fmt)
            STDOUT.write(payload)
            STDOUT.flush
          end
          ready_io = IO::Memory.new
          ready_io.write(Bytes[#{prefix}])
          ready_io.write_bytes(Process.pid.to_i64, fmt)
          ready_io.write_bytes(Process.pid.to_i64, fmt)
          frame(1, gen, 0, ready_io.to_slice, fmt)
          hdr = Bytes.new(24)
          STDIN.read_fully(hdr)
          STDIN.skip(fmt.decode(UInt32, hdr[20, 4]))
          case mode
          when "oversize", "u64max"
            declared = mode == "oversize" ? (11_u64 * 1_048_576_u64) : UInt64::MAX
            buf = Bytes.new(8)
            fmt.encode(declared, buf)
            frame(8, gen, 1, buf, fmt)
          when "stderr"
            STDERR.puts("worker_stderr_drain_canary_771")
            STDERR.flush
            STDOUT.close
            exit 1
          end
          CR
        Process.run("crystal", ["build", "--no-debug", "-o", stub_bin, stub_src]).success?.should be_true
        old_bin = ENV["MARMENNILL_WORKER_BIN"]?
        old_mode = ENV["STUB_MODE"]?
        begin
          ENV["MARMENNILL_WORKER_BIN"] = stub_bin
          ENV["STUB_MODE"] = "oversize"
          over = client.run(req.copy_with(max_snapshot_mb: 1, limit_source: "env")).issue.not_nil!
          over.code.should eq("snapshot_too_large")
          over.observed_bytes.should eq(11_i64 * 1_048_576_i64)
          over.allowed_bytes.should eq(1_048_576_i64)

          ENV["STUB_MODE"] = "u64max"
          huge = client.run(req.copy_with(max_snapshot_mb: 1, limit_source: "env")).issue.not_nil!
          huge.code.should eq("snapshot_too_large")
          huge.observed_bytes.should be_nil

          ENV["STUB_MODE"] = "stderr"
          died = client.run(req.copy_with(max_snapshot_mb: 1, limit_source: "env")).issue.not_nil!
          died.code.should eq("worker_exited")
          died.message.should contain("worker_stderr_drain_canary_771")
        ensure
          ENV["MARMENNILL_WORKER_BIN"] = old_bin
          ENV["STUB_MODE"] = old_mode
        end
      end
    end
  end
{% end %}

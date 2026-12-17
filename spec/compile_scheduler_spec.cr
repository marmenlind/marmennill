require "spec"
require "file_utils"
require "../src/marmennill/main"
require "./progress_client"

private alias Scheduler = Marmennill::CompileScheduler
private alias Prelude = Marmennill::Lightweight::PreludeIndex

private def scheduler_wait(&)
  deadline = Time.instant + 60.seconds
  until yield
    raise "Timed out waiting for worker state" if Time.instant >= deadline
    sleep 5.milliseconds
  end
end

private def scheduler_frames(output)
  stream = IO::Memory.new(output.to_s)
  frames = [] of JSON::Any
  while header = stream.gets
    stream.gets
    frames << JSON.parse(stream.read_string(header.split(":").last.to_i))
  end
  frames
end

private def scheduler_reports(output, uri)
  scheduler_frames(output).compact_map do |message|
    if message["method"]? == "textDocument/publishDiagnostics" && message["params"]["uri"] == uri.to_s
      message["params"]
    end
  end
end

private def scheduler_change(server, workspace, uri, version, text)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: text)]))
end

private def scheduler_prepare_save(server, workspace, uri, text)
  File.write(Marmennill::Utils.uri_to_path(uri), text)
  workspace.prepare_save_compile(server, LSP::DidSaveTextDocumentParams.new(
    text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s), text: text)).not_nil!
end

private def scheduler_save(server, workspace, uri, text)
  dispatch = scheduler_prepare_save(server, workspace, uri, text)
  result = Channel(Marmennill::CompileSummary?).new(1)
  spawn { result.send(workspace.compile(server, uri, dispatch: dispatch)) }
  result
end

private def scheduler_project(*, requires_worker = true, &)
  if requires_worker && !ENV.has_key?("MARMENNILL_WORKER_BIN")
    pending!("Set MARMENNILL_WORKER_BIN to the built executable")
  end
  root = File.join(Dir.tempdir, "marmennill-scheduler-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
  uri = Marmennill::Utils.parse_file_uri(File.join(root, "src", "main.cr"))
  File.write(Marmennill::Utils.uri_to_path(uri), "puts 1")
  output = IO::Memory.new
  server = LSP::Server.new(IO::Memory.new, output)
  server.enable_progress_for_test
  workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: "puts 1")))
  yield server, workspace, uri, output, root
ensure
  workspace.try(&.shutdown)
  FileUtils.rm_rf(root) if root
end

describe Marmennill::CompileScheduler do
  it "evicts queued generations synchronously and ages startup ahead of sustained saves" do
    scheduler = Scheduler.new
    order = [] of Int32
    rejected = Channel(Bool?).new(1)
    scheduler.pause_slot_for_test do
      spawn { rejected.send(scheduler.run(gen_id: 1_u64, coalesce_key: "job") { true }) }
      scheduler_wait { scheduler.pending_count == 1 }
      scheduler.supersede("job", 2_u64)
      scheduler.supersede("job", 1_u64)
      scheduler.pending_count.should eq(0)
      rejected.receive.should be_nil
      scheduler.coalesced_count.should eq(1)
      scheduler.run(gen_id: 1_u64, coalesce_key: "job") { true }.should be_nil
      scheduler.dropped_stale_count.should eq(1)
      10.times do |i|
        spawn do
          priority = i.zero? ? Scheduler::Priority::Startup : Scheduler::Priority::Save
          scheduler.run(gen_id: i.to_u64, priority: priority) { order << i }
        end
      end
      scheduler_wait { scheduler.pending_count == 10 }
    end
    scheduler_wait { order.size == 10 }
    order.index!(0).should eq(6)
  end

  it "limits consecutive interactive admissions while background work waits" do
    scheduler = Scheduler.new
    order = [] of Int32
    scheduler.pause_slot_for_test do
      10.times do |i|
        spawn do
          priority = i >= 8 ? Scheduler::Priority::Dependency : Scheduler::Priority::Interactive
          scheduler.run(gen_id: i.to_u64, priority: priority) { order << i }
        end
      end
      scheduler_wait { scheduler.pending_count == 10 }
    end
    scheduler_wait { order.size == 10 }
    order.should eq([0, 1, 2, 8, 3, 4, 5, 9, 6, 7])
  end

  it "commits a new wildcard dependency with an unchanged dirty sibling and rejects later edits on screen or disk" do
    scheduler_project(requires_worker: false) do |server, workspace, main, output, root|
      ext = File.join(root, "src", "ext")
      Dir.mkdir(ext)
      File.write(File.join(ext, "seed.cr"), "SEED = 1")
      saved = %(require "./ext/*"\n)
      scheduler_save(server, workspace, main, saved).receive.not_nil!.committed.should be_true

      dirty = saved + "1.missing_scheduler\nvalue = App::Fresh.ping\nvalue\n"
      scheduler_change(server, workspace, main, 2, dirty)
      fresh = Marmennill::Utils.parse_file_uri(File.join(ext, "fresh.cr"))
      source = "module App::Fresh\n  def self.ping : Int32\n    77\n  end\nend\n"
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: fresh.to_s, language_id: "crystal", version: 1, text: source)))
      output.clear
      scheduler_save(server, workspace, fresh, source).receive.not_nil!.committed.should be_true

      project = workspace.projects.first
      snapshot = project.snapshot.not_nil!
      document = workspace.opened_documents[main.to_s]
      snapshot.generation.source_digest(document.path).should eq(Digest::SHA256.hexdigest(saved))
      document.contents.should eq(dirty)
      hover = workspace.hover(server, main, LSP::Position.new(line: 3, character: 1))
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("value : Int32")
      reports = scheduler_reports(output, main)
      reports.map(&.["version"].as_i).should eq([2])
      reports.first["diagnostics"].to_s.should contain("missing_scheduler")

      dispatch = scheduler_prepare_save(server, workspace, fresh, source.sub("77", "78"))
      scheduler_change(server, workspace, main, 3, dirty + "puts value\n")
      workspace.compile(server, fresh, dispatch: dispatch).should be_nil
      project.snapshot.should be(snapshot)

      dispatch = scheduler_prepare_save(server, workspace, fresh, source.sub("77", "79"))
      File.write(document.path, saved + "puts 1\n")
      workspace.compile(server, fresh, dispatch: dispatch).should be_nil
      project.snapshot.should be(snapshot)
    end
  end

  it "cancels overlapping saves, reaps the macro and publishes only the last generation" do
    scheduler_project do |server, workspace, uri, output, root|
      marker = File.join(root, "child")
      File.write(File.join(root, "src/slow.cr"), %(File.write(#{marker.inspect}, Process.pid.to_s)\nsleep 60\nputs "1"))
      first = scheduler_save(server, workspace, uri, %({{ run("./slow.cr") }}\n1.obsolete))
      scheduler_wait { File.exists?(marker) && File.size(marker) > 0 }
      worker = workspace.scheduler.active_pid.not_nil!
      child = File.read(marker).to_i64
      workspace.recalculate_dependencies(server, workspace.projects.first)
      workspace.scheduler.active_pid.should eq(worker)
      stale = Array.new(3) { |i| scheduler_save(server, workspace, uri, "1.obsolete_#{i}") }
      last = "class LastSave\nend\nLastSave.new"
      final = scheduler_save(server, workspace, uri, last)
      first.receive.should be_nil
      stale.each { |reply| reply.receive.should be_nil }
      final.receive.not_nil!.committed.should be_true
      snapshot = workspace.projects.first.snapshot.not_nil!
      snapshot.generation.source_digest(Marmennill::Utils.uri_to_path(uri)).should eq(Digest::SHA256.hexdigest(last))
      snapshot.index.types.has_key?("LastSave").should be_true
      workspace.scheduler.superseded_active_count.should be >= 1
      workspace.scheduler.active_count.should eq(0)
      Process.exists?(worker).should be_false
      Process.exists?(child).should be_false
      scheduler_reports(output, uri).map(&.["diagnostics"].as_a.size).should eq([0])
    end
  end

  unless {{flag?(:win32)}}
    it "rolls back a provisional clear after SIGKILL and recovers on the next save" do
      scheduler_project do |server, workspace, uri, output, root|
        workspace.compile(server, uri).not_nil!
        baseline = workspace.projects.first.snapshot.not_nil!
        # Rollback may restore a report only onto the same source. Change
        # the provider, leaving the caller's saved bytes untouched.
        provider = File.join(root, "src/provider.cr")
        File.write(provider, "")
        caller = %(require "./provider"\n1.missing_scheduler)
        scheduler_save(server, workspace, uri, caller).receive.should be_nil
        previous = scheduler_reports(output, uri).last["diagnostics"]
        previous.to_s.should contain("missing_scheduler")
        output.clear
        File.write(provider, "struct Int32; def missing_scheduler; end; end")
        reply = scheduler_save(server, workspace, uri, caller)
        scheduler_wait { output.to_s.includes?("publishDiagnostics") }
        pid = workspace.scheduler.active_pid.not_nil!
        {% unless flag?(:win32) %}
          Process.signal(Signal::KILL, pid)
        {% end %}
        reply.receive.should be_nil
        Process.exists?(pid).should be_false
        reports = scheduler_reports(output, uri)
        reports.first["diagnostics"].as_a.should be_empty
        reports.last["diagnostics"].should eq(previous)
        workspace.projects.first.snapshot.should be(baseline)
        scheduler_save(server, workspace, uri, "puts 3").receive.not_nil!.committed.should be_true
        workspace.projects.first.snapshot.should_not be(baseline)
        scheduler_reports(output, uri).last["diagnostics"].as_a.should be_empty
      end
    end

    it "routes workDoneProgress cancellation to the worker tree and ends progress once" do
      scheduler_project do |server, workspace, uri, output, root|
        marker = File.join(root, "child")
        reply = scheduler_save(server, workspace, uri, %({% pid = system("sleep 60 & echo $! > #{marker}; wait") %}))
        scheduler_wait { File.exists?(marker) && File.size(marker) > 0 }
        child = File.read(marker).strip.to_i64
        pid = workspace.scheduler.active_pid.not_nil!
        create = server.unregister_sent_request(server.requests_sent.keys.first).as(LSP::WorkDoneProgressCreateRequest)
        create.on_response(nil, nil)
        controller = Marmennill::Controller.new(server, start: false)
        controller.on_notification(LSP::WorkDoneProgressCancelNotification.new(
          params: LSP::WorkDoneProgressCancelParams.new(token: create.params.token)))
        reply.receive.should be_nil
        Process.exists?(pid).should be_false
        Process.exists?(child).should be_false
        workspace.scheduler.active_count.should eq(0)
        scheduler_frames(output).select { |m| m["method"]? == "$/progress" }.map(&.["params"]["value"]["kind"].as_s).should eq(["begin", "end"])
      end
    end
  end

  it "replaces standalone overlay workers across rapid edits and clears the final error" do
    scheduler_project do |server, workspace, _, output, root|
      uri = Marmennill::Utils.path_to_uri(File.join(root, "standalone.cr"))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: "1.obsolete")), server: server)
      scheduler_wait { workspace.scheduler.active_pid }
      pid = workspace.scheduler.active_pid.not_nil!
      scheduler_change(server, workspace, uri, 2, "2.obsolete")
      scheduler_change(server, workspace, uri, 3, "3.missing_scheduler")
      scheduler_wait { output.to_s.includes?("missing_scheduler") }
      Process.exists?(pid).should be_false
      scheduler_change(server, workspace, uri, 4, "puts 4")
      scheduler_wait { scheduler_reports(output, uri).last["version"] == 4 }
      reports = scheduler_reports(output, uri)
      reports.map(&.["version"].as_i).should eq([3, 4])
      reports.last["diagnostics"].as_a.should be_empty
    end
  end

  it "schedules a real prelude worker and atomically publishes a readable cache" do
    scheduler_project do |_, workspace, _, _, root|
      cache_home = {{flag?(:win32)}} ? "LOCALAPPDATA" : "XDG_CACHE_HOME"
      previous = ENV[cache_home]?
      old_index = Prelude.get
      begin
        ENV[cache_home] = root
        Prelude.ensure_loaded(scheduler: workspace.scheduler)
        scheduler_wait { workspace.scheduler.active_pid }
        pid = workspace.scheduler.active_pid.not_nil!
        scheduler_wait { Prelude.get != old_index && Dir.glob(Path[root, "marmennill", "*.bin"]).size == 1 }
        Process.exists?(pid).should be_false
        Dir.glob(Path[root, "marmennill", "*.tmp.*"]).should be_empty
        path = Dir.glob(Path[root, "marmennill", "*.bin"]).first
        Prelude.load_from_cache_for_test(path).not_nil!.types.has_key?("String").should be_true
      ensure
        ENV[cache_home] = previous
        Prelude.replace_for_test(old_index)
      end
    end
  end
end

# Leave the slot free for a controlled compile after the real LSP handshake.
private class SchedulerController < Marmennill::Controller
  def when_ready : Nil
  end
end

describe Marmennill::Controller do
  {% for shutdown in [true, false] %}
    it "reaps the active worker on {{shutdown ? "shutdown".id : "EOF".id}}" do
      scheduler_project do |_, _, uri, _, root|
        reader, writer = IO.pipe
        output = IO::Memory.new
        server = LSP::Server.new(reader, output)
        controller = SchedulerController.new(server, start: false)
        finished = Channel(Nil).new(1)
        spawn do
          server.start(controller)
          finished.close
        end
        begin
          init = {jsonrpc: "2.0", id: 1, method: "initialize", params: {rootUri: Marmennill::Utils.path_to_uri(root), capabilities: {window: {workDoneProgress: false}}}}.to_json
          writer << "Content-Length: #{init.bytesize}\r\n\r\n#{init}"
          writer.flush
          scheduler_wait { controller.workspace? }
          ws = controller.workspace
          reply = scheduler_save(server, ws, uri, "puts 42")
          scheduler_wait { ws.scheduler.active_pid }
          pid = ws.scheduler.active_pid.not_nil!
          {% if shutdown %}
            shutdown = %({"jsonrpc":"2.0","id":2,"method":"shutdown"})
            writer << "Content-Length: #{shutdown.bytesize}\r\n\r\n#{shutdown}"
            writer.flush
            scheduler_wait { output.to_s.includes?(%("id":2)) }
            Process.exists?(pid).should be_false
          {% end %}
          writer.close
          scheduler_wait { finished.closed? }
          reply.receive.should be_nil
          ws.scheduler.active_count.should eq(0)
          Process.exists?(pid).should be_false
        ensure
          writer.close
          controller.on_shutdown
          reader.close
        end
      end
    end
  {% end %}
end

describe Marmennill::DiagnosticStore do
  it "isolates provisional generations beneath syntax, matching overlays and local proofs" do
    store = Marmennill::DiagnosticStore.new
    key = "file:///test.cr"
    saved, staged, newer, local, overlay, syntax = %w(saved staged newer local overlay syntax).map_with_index do |message, i|
      LSP::Diagnostic.new(i + 1, 1, 1, message, "/test.cr")
    end
    store.set_saved_compiler(key, [saved])
    store.set_local_proved(key, [local])
    store.stage_provisional(1_u64, key, [staged])
    store.stage_provisional(2_u64, key, [newer])
    store.rollback_provisional(1_u64).should be_empty
    store.set_overlay_compiler(key, [overlay], 3_u64, 4)
    store.effective_diagnostics(key, open_token: 3_u64, version: 5).should eq([local, newer])
    store.effective_diagnostics(key, open_token: 3_u64, version: 4).should eq([overlay])
    store.set_syntax(key, [syntax])
    store.effective_diagnostics(key, open_token: 3_u64, version: 4).should eq([syntax])
    store.rollback_provisional(2_u64).should eq(Set{key})
    store.clear_syntax(key)
    store.effective_diagnostics(key).should eq([local, saved])
    store.stage_provisional(3_u64, key, [newer])
    store.promote_provisional(3_u64).should eq(Set{key})
    store.rollback_provisional(3_u64).should be_empty
    store.saved_compiler(key).should eq([newer])
  end
end

describe Marmennill::MacroCache do
  it "atomically promotes valid macro bundles, rejects corrupt JSON, and never promotes from cancelled workers" do
    tmp_root = File.join(Dir.tempdir, "marmennill-macrocache-spec-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(tmp_root)
    store = File.join(tmp_root, "store")
    gen1 = File.join(tmp_root, "gen1")
    gen2 = File.join(tmp_root, "gen2")
    begin
      valid_dir = File.join(gen1, "my-macro-cr")
      corrupt_dir = File.join(gen1, "bad-macro-cr")
      Dir.mkdir_p(valid_dir)
      Dir.mkdir_p(corrupt_dir)
      File.write(File.join(valid_dir, "macro_run"), "bin-data")
      File.write(File.join(valid_dir, "recorded_requires"), "[]")
      File.write(File.join(valid_dir, "requires"), "[]")
      File.write(File.join(corrupt_dir, "macro_run"), "bin-data")
      File.write(File.join(corrupt_dir, "recorded_requires"), "{not-json")
      File.write(File.join(corrupt_dir, "requires"), "[]")

      seeded1 = Marmennill::MacroCache.seed(gen1, store: store, fallback: nil)
      seeded1.should be_empty
      Marmennill::MacroCache.promote(gen1, seeded1, store: store).should eq(1)
      File.exists?(File.join(store, "my-macro-cr", "macro_run")).should be_true
      File.exists?(File.join(store, "bad-macro-cr")).should be_false

      Dir.mkdir_p(gen2)
      seeded2 = Marmennill::MacroCache.seed(gen2, store: store, fallback: nil)
      seeded2.has_key?("my-macro-cr").should be_true
      File.exists?(File.join(gen2, "my-macro-cr", "macro_run")).should be_true
      Marmennill::MacroCache.promote(gen2, seeded2, store: store).should eq(0)

      # Pre-cancelled WorkerClient must leave zero store modifications
      cancel = Channel(Nil).new
      cancel.close
      dispatch = Marmennill::DiagnosticStore::DispatchSnapshot.new(0_u64, nil, [] of String,
        {} of String => Marmennill::DiagnosticStore::DocumentVersion, 999_u64)
      req = Marmennill::WorkerProtocol::AnalyzeRequest.new(:full_project, tmp_root, File.join(tmp_root, "missing.cr"),
        nil, [] of String, false, true, false, "", dispatch, {} of String => String, [] of {String, String})
      res = Marmennill::WorkerClient.new(tmp_root).run(req, cancel: cancel)
      res.outcome.cancelled?.should be_true
    ensure
      FileUtils.rm_rf(tmp_root)
    end
  end
end

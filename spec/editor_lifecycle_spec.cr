require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias LifecycleCache = Marmennill::Lightweight::SnapshotCache

private def lifecycle_binary
  ENV["MARMENNILL_WORKER_BIN"]? || pending!("Set MARMENNILL_WORKER_BIN to the built executable")
end

private def lifecycle_project(source = "puts 42\n", &)
  root = File.join(Dir.tempdir, "marmennill-editor-#{Random::Secure.hex(6)}")
  old = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(root, "snapshots")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n  other:\n    main: src/other.cr\n")
  path = File.join(root, "src", "main.cr")
  File.write(path, source)
  yield root, path
ensure
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = old
  FileUtils.rm_rf(root) if root
end

private def lifecycle_controller(root, options = JSON.parse("{}"))
  output = IO::Memory.new
  server = LSP::Server.new(IO::Memory.new, output)
  controller = Marmennill::Controller.new(server, start: false)
  controller.on_init(LSP::InitializeParams.from_json({
    rootUri: Marmennill::Utils.path_to_uri(root), initializationOptions: options,
    capabilities: {} of String => String,
  }.to_json))
  {controller, server, output}
end

private def lifecycle_frames(output)
  stream = IO::Memory.new(output.to_s)
  frames = [] of JSON::Any
  while header = stream.gets
    header.should start_with("Content-Length: ")
    stream.gets.should eq("")
    frames << JSON.parse(stream.read_string(header.split(":").last.to_i))
    frames.last["jsonrpc"].should eq("2.0")
  end
  frames
end

private def lifecycle_status(output)
  lifecycle_frames(output).select { |msg| msg["method"]? == "marmennill/projectStatus" }.map(&.["params"])
end

private def lifecycle_reports(output, uri)
  lifecycle_frames(output).select do |msg|
    msg["method"]? == "textDocument/publishDiagnostics" && msg["params"]["uri"] == uri
  end.map { |msg| msg["params"]["diagnostics"].as_a }
end

private def lifecycle_notify(controller, method, params)
  controller.on_notification(LSP::NotificationMessage.from_json({jsonrpc: "2.0", method: method, params: params}.to_json))
end

private def lifecycle_open(controller, path, source = File.read(path))
  uri = Marmennill::Utils.path_to_uri(path)
  lifecycle_notify(controller, "textDocument/didOpen", {textDocument: {uri: uri, text: source, version: 4, languageId: "crystal"}})
  uri
end

private def lifecycle_watch(controller, path, type)
  lifecycle_notify(controller, "workspace/didChangeWatchedFiles", {changes: [{uri: Marmennill::Utils.path_to_uri(path), type: type}]})
end

private def lifecycle_wire(message)
  body = message.to_json
  "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def lifecycle_cli(args, input = "", env = nil)
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(lifecycle_binary, args, input: IO::Memory.new(input), output: out_io, error: err_io, env: env)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

class Marmennill::Workspace
  def lifecycle_compiled?(uri)
    request_state(@opened_documents[uri]).compiled
  end
end

class LSP::Server
  def lifecycle_watching(dynamic)
    @client_capabilities = LSP::ClientCapabilities.from_json(
      {workspace: {didChangeWatchedFiles: {dynamicRegistration: dynamic}}}.to_json)
  end
end

describe "editor lifecycle" do
  it "refuses direct compiler, scheduler and cache calls in a restricted workspace" do
    lifecycle_project do |root, path|
      controller, server, _ = lifecycle_controller(root, JSON.parse(%({"compile":false})))
      controller.when_ready
      ws = controller.workspace
      project = ws.projects.first
      ws.compile_enabled?.should be_false
      ws.begin_startup_restore
      ws.restore_cached_snapshot(server, project).should be_nil
      project.snapshot_status.cache_load.should be_nil
      ws.recalculate_dependencies(server, project)
      ws.reanalyze_disk(server, project)
      [path, File.join(root, "independent.cr")].each do |source|
        ws.compile(server, Marmennill::Utils.parse_file_uri(source)).should be_nil
      end
      ws.scheduler.run(gen_id: 1_u64) { fail "admitted restricted worker" }
      ws.analysis_pending?.should be_false
      ws.saves_pending?.should be_false
      project.snapshot.should be_nil
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "applies jumped versions immediately and ignores stale edits through the notification reader" do
    lifecycle_project("🎉a\r\n") do |root, path|
      controller, _, output = lifecycle_controller(root)
      uri = lifecycle_open(controller, path)
      range = {start: {line: 0, character: 2}, end: {line: 0, character: 3}}
      [{6, "b"}, {7, "c"}, {5, "old"}].each do |version, text|
        lifecycle_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: version}, contentChanges: [{range: range, text: text}]})
      end
      doc = controller.workspace.opened_documents[uri]
      doc.contents.should eq("🎉c\r\n")
      doc.version.should eq(7)
      lifecycle_status(output).should be_empty
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "registers file watchers only when the client supports them" do
    lifecycle_project do |root, _|
      {false, true}.each do |dynamic|
        controller, server, output = lifecycle_controller(root)
        server.lifecycle_watching(dynamic)
        lifecycle_notify(controller, "initialized", {} of String => String)
        messages = lifecycle_frames(output).select { |msg| msg["method"]? == "client/registerCapability" }
        messages.size.should eq(dynamic ? 1 : 0)
        if dynamic
          registration = messages.first["params"]["registrations"][0]
          registration["method"].should eq("workspace/didChangeWatchedFiles")
          registration["registerOptions"]["watchers"].as_a.map(&.["globPattern"].as_s)
            .should eq(%w(**/*.cr **/shard.yml **/shard.lock **/.marmennill.yml))
        end
        controller.on_shutdown
      end
    end
  end

  it "defers disk syntax errors until close and tracks later disk revisions without compiling" do
    lifecycle_project do |root, path|
      controller, _, output = lifecycle_controller(root, JSON.parse(%({"compile":false})))
      ws = controller.workspace
      uri = lifecycle_open(controller, path)
      File.write(path, "def broken(")
      lifecycle_watch(controller, path, 2)
      ws.current_diagnostics.should be_empty
      lifecycle_reports(output, uri).should be_empty

      lifecycle_notify(controller, "textDocument/didClose", {textDocument: {uri: uri}})
      ws.current_diagnostics[uri].first.range.start.line.should eq(0)
      lifecycle_reports(output, uri).last.first["range"]["start"]["line"].should eq(0)

      File.write(path, "puts 42\ndef broken(")
      lifecycle_watch(controller, path, 2)
      ws.current_diagnostics[uri].first.range.start.line.should eq(1)
      lifecycle_reports(output, uri).last.first["range"]["start"]["line"].should eq(1)

      File.write(path, "puts 42\n")
      lifecycle_watch(controller, path, 2)
      ws.current_diagnostics.should be_empty
      lifecycle_reports(output, uri).last.should be_empty
      ws.analysis_pending?.should be_false
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "indexes standalone sources, honors open edits, and purges deleted symbols and diagnostics" do
    lifecycle_project do |root, path|
      controller, server, output = lifecycle_controller(root)
      ws = controller.workspace
      project = ws.projects.first
      ws.compile(server, Marmennill::Utils.parse_file_uri(path)).not_nil!.committed.should be_true
      other = File.join(root, "unlinked.cr")
      File.write(other, "class Greenfield\nend\n")
      lifecycle_watch(controller, other, 1)
      ws.workspace_symbols("Greenfield").map(&.name).should eq(["Greenfield"])
      File.write(other, "class Changed\nend\n")
      lifecycle_watch(controller, other, 2)
      ws.workspace_symbols("Greenfield").should be_empty
      ws.workspace_symbols("Changed").size.should eq(1)
      uri = lifecycle_open(controller, other)
      lifecycle_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: 6}, contentChanges: [{text: "class Editor\nend\n"}]})
      File.write(other, "class Disk\nend\n")
      lifecycle_watch(controller, other, 2)
      ws.opened_documents[uri].contents.should contain("Editor")
      ws.workspace_symbols("Disk").should be_empty
      ws.workspace_symbols("Editor").size.should eq(1)
      lifecycle_notify(controller, "textDocument/didClose", {textDocument: {uri: uri}})
      ws.workspace_symbols("Disk").size.should eq(1)
      ws.workspace_symbols("Editor").should be_empty
      File.delete(other)
      lifecycle_watch(controller, other, 3)
      lifecycle_reports(output, uri).last.should be_empty
      ws.workspace_symbols("Disk").should be_empty
      project.reference_index.read_disk_source(other).should be_nil
      epoch = project.epoch
      lifecycle_watch(controller, File.join(root, ".git", "ignored.cr"), 1)
      lifecycle_watch(controller, File.join(root, "ignored.txt"), 1)
      lifecycle_watch(controller, File.join(root, "..", "outside.cr"), 1)
      project.epoch.should eq(epoch)
      lifecycle_watch(controller, File.join(root, "shard.lock"), 2)
      project.epoch.should eq(epoch + 1)
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "refreshes wildcard definitions and references immediately and debounces checkout bursts" do
    lifecycle_project(%(require "./parts/*"\nFresh.new\n)) do |root, path|
      controller, server, output = lifecycle_controller(root, JSON.parse(%({"projectStatus":true})))
      ws = controller.workspace
      main = URI.parse(lifecycle_open(controller, path))
      parts = File.join(root, "src", "parts")
      Dir.mkdir(parts)
      50.times do |i|
        file = File.join(parts, "part#{i}.cr")
        File.write(file, "class Part#{i}\nend\n")
        lifecycle_watch(controller, file, 1)
      end
      provider = File.join(parts, "fresh.cr")
      File.write(provider, "class Fresh\nend\n")
      lifecycle_watch(controller, provider, 1)
      position = LSP::Position.new(line: 1, character: 1)
      definitions = ws.definitions(server, main, position).as(Array(LSP::Location))
      definitions.map(&.uri).should eq([Marmennill::Utils.path_to_uri(provider)])
      ws.references(server, main, position).map(&.uri).should contain(main.to_s)
      deadline = Time.instant + 20.seconds
      until ws.projects.first.snapshot && ws.scheduler.active_count == 0
        raise "Watched-file compile failed" if Time.instant > deadline
        sleep 10.milliseconds
      end
      lifecycle_status(output).count { |tick| tick["activeCompiles"] == 1 }.should eq(1)
      ws.workspace_symbols("Part").size.should eq(50)
      File.write(provider, "class Renamed\nend\n")
      lifecycle_watch(controller, provider, 2)
      ws.workspace_symbols("Fresh").should be_empty
      ws.workspace_symbols("Renamed").size.should eq(1)
      ws.definitions(server, main, position).should be_nil
      File.delete(provider)
      lifecycle_watch(controller, provider, 3)
      ws.workspace_symbols("Renamed").should be_empty
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "discards new and dirty tabs without losing the saved generation" do
    lifecycle_project("class Saved\nend\nSaved.new\n") do |root, path|
      controller, server, output = lifecycle_controller(root)
      ws = controller.workspace
      uri = lifecycle_open(controller, path)
      ws.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      project = ws.projects.first
      original = project.snapshot.not_nil!
      missing = File.join(root, "src", "unsaved.cr")
      fresh = lifecycle_open(controller, missing, "class Unsaved\nend\n")
      ws.workspace_symbols("Unsaved").size.should eq(1)
      ws.references(server, URI.parse(fresh), LSP::Position.new(line: 0, character: 7))
      ws.code_actions(LSP::CodeActionParams.from_json({
        textDocument: {uri: fresh}, range: {start: {line: 0, character: 0}, end: {line: 0, character: 8}},
        context: {diagnostics: [] of String},
      }.to_json))
      {fresh, uri}.each do |key|
        lifecycle_notify(controller, "textDocument/didChange", {textDocument: {uri: key, version: 6}, contentChanges: [{text: "def broken(\n"}]})
        lifecycle_reports(output, key).last.should_not be_empty
        lifecycle_notify(controller, "textDocument/didClose", {textDocument: {uri: key}})
        lifecycle_reports(output, key).last.should be_empty
        ws.opened_documents.has_key?(key).should be_false
        project.overlay_state.file_facts.has_key?(Marmennill::Utils.uri_to_path(key)).should be_false
        project.current_snapshot?(original).should be_true
        lifecycle_open(controller, path) if key == uri
        ws.lifecycle_compiled?(uri).should be_true
      end
      ws.workspace_symbols("Unsaved").should be_empty
      ws.workspace_symbols("Saved").size.should eq(1)
      File.exists?(missing).should be_false
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "sends ordered status only on opt-in, including a no-op save and worker completion" do
    lifecycle_project do |root, path|
      controller, server, output = lifecycle_controller(root, JSON.parse(%({"marmennill":{"projectStatus":true}})))
      ws = controller.workspace
      ws.begin_startup_restore
      ws.restore_cached_snapshot(server, ws.projects.first)
      ws.startup_restored
      uri = lifecycle_open(controller, path)
      ws.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      count = lifecycle_status(output).size
      lifecycle_notify(controller, "textDocument/didSave", {textDocument: {uri: uri}})
      ticks = lifecycle_status(output)
      ticks.size.should eq(count + 1)
      ticks.map(&.["seq"].as_i64).should eq((1_i64..ticks.size.to_i64).to_a)
      ticks.map(&.["activeCompiles"].as_i).should contain(1)
      ticks.last["activeCompiles"].should eq(0)
      ticks.last["state"].should eq("ready")
      ticks.last["root"].should eq(root)
      ticks.last["epoch"].should eq(0)
      lifecycle_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: 6}, contentChanges: [{text: "puts 1"}]})
      lifecycle_status(output).last["dirtyDocs"].should eq(1)
      lifecycle_status(output).last["state"].should eq("modified")
      lifecycle_notify(controller, "textDocument/didClose", {textDocument: {uri: uri}})
      lifecycle_status(output).last["dirtyDocs"].should eq(0)
    ensure
      controller.try(&.on_shutdown)
    end
  end
end

describe "macro inputs" do
  it "keeps transparent macro inputs exact only while their values still match" do
    source = <<-'SOURCE'
      {% if env("MARMENNILL_LIFECYCLE_FLAG") == "one" && !file_exists?(__DIR__ + "/switch") %}
        VALUE = "old"
      {% else %}
        VALUE = 42
      {% end %}
      value = VALUE
      puts value
      SOURCE
    lifecycle_project(source) do |root, path|
      old = ENV["MARMENNILL_LIFECYCLE_FLAG"]?
      ENV["MARMENNILL_LIFECYCLE_FLAG"] = "one"
      first, server, _ = lifecycle_controller(root)
      uri = lifecycle_open(first, path)
      ws = first.workspace
      ws.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      project = ws.projects.first
      saved = project.snapshot.not_nil!
      project.current_snapshot?(saved).should be_true
      project.compile_fingerprint.not_nil!.has_opaque_macros.should be_false
      ws.shutdown
      switch = File.join(root, "src", "switch")
      File.write(switch, "")
      project.current_snapshot?(saved).should be_false
      File.delete(switch)
      ENV["MARMENNILL_LIFECYCLE_FLAG"] = "two"
      project.current_snapshot?(saved).should be_false
      reopened, second, _ = lifecycle_controller(root)
      ws = reopened.workspace
      ws.restore_cached_snapshot(second, ws.projects.first).should eq(LifecycleCache::RestoreKind::WarmStale)
      lifecycle_open(reopened, path)
      ws.lifecycle_compiled?(uri).should be_false
      position = LSP::Position.new(line: source.lines.index!("puts value"), character: 6)
      ws.hover(second, URI.parse(uri), position).try(&.contents.as(LSP::MarkupContent).value).to_s.should_not contain("String")
      ws.compile(second, URI.parse(uri)).not_nil!.committed.should be_true
      ws.hover(second, URI.parse(uri), position).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")
    ensure
      ws.try(&.shutdown)
      ENV["MARMENNILL_LIFECYCLE_FLAG"] = old
    end
  end

  it "rechecks evaluated env, presence and read_file inputs before serving any warm types" do
    source = <<-'SOURCE'
      {% begin %}
        {% key = "MARMENNILL_LIFECYCLE_" + "FLAG" %}
        {% present = file_exists?(__DIR__ + "/switch") %}
        {% data = read_file(__DIR__ + "/data") %}
        {% optional = read_file?(__DIR__ + "/optional") %}
        {% if env(key) == "one" && !present && data == "yes" && !optional %}
          def example
            "one"
          end
        {% else %}
          def example
            42
          end
        {% end %}
      {% end %}
      value = example
      puts value
      SOURCE
    lifecycle_project(source) do |root, path|
      old = ENV["MARMENNILL_LIFECYCLE_FLAG"]?
      ENV["MARMENNILL_LIFECYCLE_FLAG"] = "one"
      switch = File.join(root, "src", "switch")
      data = File.join(root, "src", "data")
      optional = File.join(root, "src", "optional")
      File.write(data, "yes")
      first, server, _ = lifecycle_controller(root)
      uri = lifecycle_open(first, path)
      first.workspace.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      first.on_shutdown
      position = LSP::Position.new(line: source.lines.index!("puts value"), character: 6)
      [:same, :env, :exists, :read, :optional].each do |change|
        ENV["MARMENNILL_LIFECYCLE_FLAG"] = change == :env ? "two" : "one"
        File.delete?(switch)
        File.write(switch, "") if change == :exists
        File.write(data, change == :read ? "no" : "yes")
        File.write(optional, "new") if change == :optional
        controller, server, _ = lifecycle_controller(root)
        ws = controller.workspace
        begin
          project = ws.projects.first
          ws.restore_cached_snapshot(server, project).should eq(LifecycleCache::RestoreKind::WarmStale)
          lifecycle_open(controller, path)
          hover = ws.hover(server, URI.parse(uri), position).try(&.contents.as(LSP::MarkupContent).value)
          if change == :same
            ws.lifecycle_compiled?(uri).should be_true
            hover.not_nil!.should contain("String")
            ENV["MARMENNILL_LIFECYCLE_FLAG"] = "two"
            ws.lifecycle_compiled?(uri).should be_false
            ENV["MARMENNILL_LIFECYCLE_FLAG"] = "one"
            File.write(switch, "")
            ws.lifecycle_compiled?(uri).should be_false
          else
            ws.lifecycle_compiled?(uri).should be_false
            hover.to_s.should_not contain("String")
          end
          if change == :optional
            ws.compile(server, URI.parse(uri), ignore_cached_result: true).not_nil!.committed.should be_true
            ws.hover(server, URI.parse(uri), position).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")
          end
        ensure
          controller.on_shutdown
        end
      end
    ensure
      ENV["MARMENNILL_LIFECYCLE_FLAG"] = old
    end
  end
end

describe "command line" do
  it "reports help, version, invalid options and project diagnostics without creating caches" do
    {"-h", "--help"}.each do |flag|
      code, help, _ = lifecycle_cli([flag])
      code.should eq(0)
      %w(--version --help --log-file --log-level --doctor --no-compile).each { |option| help.should contain(option) }
    end
    lifecycle_cli(["--version"])[1].should eq("#{Marmennill::VERSION} (Crystal #{Crystal::VERSION})\n")
    {["--invalid"], ["--log-level=trace"], ["--log-file"]}.each do |args|
      code, output, error = lifecycle_cli(args)
      code.should eq(2)
      output.should be_empty
      error.should_not be_empty
    end
    lifecycle_project do |root, path|
      cache = LifecycleCache.store_dir.not_nil!
      Dir.mkdir_p(File.join(root, "lib", "dependency"))
      code, report, _ = lifecycle_cli(["--doctor", File.dirname(path)])
      code.should eq(0)
      {"Crystal", "CRYSTAL_PATH", "CRYSTAL_CACHE_DIR", "shard.yml", "example", "src/main.cr", "other", "1 shard", cache}.each do |field|
        report.should contain(field)
      end
      Dir.exists?(cache).should be_false
      {% unless flag?(:win32) %}
        lifecycle_cli(["--doctor", root], env: {"PATH" => root})[1].should contain("MISSING")
        env = {"CRYSTAL_CACHE_DIR" => nil, "XDG_CACHE_HOME" => root}
        lifecycle_cli(["--doctor", root], env: env)[1].should contain(File.join(root, "crystal"))
        Dir.exists?(File.join(root, "crystal")).should be_false
      {% end %}
      project = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(root))
      Dir.mkdir(cache)
      corrupt = LifecycleCache.cache_path(root, project.configuration).not_nil!
      File.write(corrupt, "bad header")
      lifecycle_cli(["--doctor", root])[1].should contain("invalid")
      lifecycle_cli(["--doctor", root, "--no-compile"])[1].should contain("disabled (--no-compile)")
      File.read(corrupt).should eq("bad header")
      Dir.children(cache).should eq([File.basename(corrupt)])
    end
  end

  it "keeps stdout framed with file and environment logging and no custom notifications by default" do
    lifecycle_project do |root, _|
      path = File.join(root, "logs", "marmennill.log")
      initialize = lifecycle_wire({jsonrpc: "2.0", id: 1, method: "initialize", params: {capabilities: {} of String => String}})
      shutdown = lifecycle_wire({jsonrpc: "2.0", id: 2, method: "shutdown"})
      env = {"MARMENNILL_LOG_FILE" => path, "MARMENNILL_LOG_LEVEL" => "debug"}
      {["--log-file", path, "--log-level=debug"], ["--log-file=#{path}", "--log-level", "debug"], ["--stdio", "--log-file", path], [] of String}.each do |args|
        size = File.info?(path).try(&.size) || 0
        code, output, _ = lifecycle_cli(args, initialize + shutdown, args.empty? ? env : nil)
        code.should eq(0)
        frames = lifecycle_frames(output)
        frames.compact_map(&.["id"]?).should eq([1, 2])
        lifecycle_status(output).should be_empty
        File.size(path).should be > size
        File.read(path).should contain("Client -> Server")
      end
    end
  end
end

{% unless flag?(:win32) %}
  private def lifecycle_workers(parent)
    lines = IO::Memory.new
    Process.run("ps", ["-eo", "pid=,ppid=,args="], output: lines)
    lines.to_s.lines.compact_map do |line|
      fields = line.strip.split(/\s+/, 3)
      fields[0].to_i64 if fields.size == 3 && fields[1].to_i64 == parent && fields[2].includes?("--analyze")
    end
  end

  describe "parent death" do
    it "has no surviving analyze worker 300 ms after the language server receives SIGKILL" do
      lifecycle_project do |root, path|
        File.write(path, (1..2000).join("\n") { |i| "class Busy#{i}\nend" })
        # Adopt the killed worker during this test, even in a container
        # whose PID 1 does not reap orphaned zombies.
        {% if flag?(:linux) %}
          LibC.prctl(LibC::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0).should eq(0)
        {% end %}
        process = Process.new(lifecycle_binary, input: :pipe, env: {"TMPDIR" => root})
        begin
          process.input << lifecycle_wire({jsonrpc: "2.0", id: 1, method: "initialize",
                                       params: {rootUri: Marmennill::Utils.path_to_uri(root), capabilities: {} of String => String}})
          process.input.flush
          deadline = Time.instant + 10.seconds
          workers = [] of Int64
          loop do
            workers = lifecycle_workers(process.pid)
            break unless workers.empty?
            raise "No live worker" if Time.instant > deadline
            sleep 10.milliseconds
          end
          process.signal(Signal::KILL)
          process.wait
          reaped = true
          sleep 300.milliseconds
          workers.each do |pid|
            {% if flag?(:linux) %}
              LibC.waitpid(pid.to_i32, out _, LibC::WNOHANG)
            {% end %}
            Process.exists?(pid).should be_false
          end
        ensure
          unless reaped
            process.terminate(graceful: false) unless process.terminated?
            process.wait
          end
          {% if flag?(:linux) %}
            LibC.prctl(LibC::PR_SET_CHILD_SUBREAPER, 0, 0, 0, 0)
          {% end %}
        end
      end
    end
  end
{% end %}

describe Marmennill::SnapshotLimits do
  it "merges policy independently from targets and explicitly empty flags" do
    old = ENV["MARMENNILL_MAX_SNAPSHOT_MB"]?
    ENV.delete("MARMENNILL_MAX_SNAPSHOT_MB")
    lifecycle_project do |root, path|
      project = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(root))
      config = -> { project.read_configuration }
      config.call.max_snapshot_mb.should eq(256)
      manifest = File.join(root, "shard.yml")
      File.open(manifest, "a") { |io| io << "crystalline: {max_snapshot_mb: 12, flags: [old]}\n" }
      config.call.limit_source.should eq("crystalline")
      File.open(manifest, "a") { |io| io << "marmennill: {max_snapshot_mb: 42, flags: [other]}\n" }
      config.call.max_snapshot_mb.should eq(42)
      local = File.join(root, ".marmennill.yml")
      File.write(local, "max_snapshot_mb: 128\n")
      config.call.limit_source.should eq(".marmennill.yml")
      ENV["MARMENNILL_MAX_SNAPSHOT_MB"] = "+512"
      config.call.max_snapshot_mb.should eq(512)
      config.call.limit_source.should eq("env")
      project.settings = Marmennill::Project::Settings.from_lsp(JSON.parse(%({"maxSnapshotMB":8,"marmennill":{"max_snapshot_mb":1,"flags":[]}})))
      config.call.max_snapshot_mb.should eq(1)
      config.call.limit_source.should eq("editor")
      config.call.flags.should be_empty
      project.settings = Marmennill::Project::Settings.from_lsp(JSON.parse(%({"marmennill":{"maxSnapshotMB":null}})))
      config.call.max_snapshot_mb.should eq(512)
      {"0", "-1", "513", "1.5", "true", "1_2", " 12", " ", "99999999999999999999999"}.each do |raw|
        ENV["MARMENNILL_MAX_SNAPSHOT_MB"] = raw
        config.call.max_snapshot_mb.should eq(128)
      end
      File.write(File.join(root, "src", "other.cr"), "puts 5")
      {"0", "-1", "513", "1.5", "true", "bad", "[]", "\"128\""}.each do |raw|
        File.write(local, "target: other\nflags: []\nmax_snapshot_mb: #{raw}\n")
        settings = config.call
        settings.max_snapshot_mb.should eq(42)
        settings.flags.should be_empty
        settings.entry_point.to_s.should end_with("other.cr")
      end
      project.settings = Marmennill::Project::Settings.from_lsp(JSON.parse(%({"marmennill":{"maxSnapshotMB":"128"}})))
      File.write(local, "max_snapshot_mb: 128\n")
      ENV.delete("MARMENNILL_MAX_SNAPSHOT_MB")
      config.call.limit_source.should eq(".marmennill.yml")
      project.settings = Marmennill::Project::Settings.from_lsp(JSON.parse(%({"marmennill":{"maxSnapshotMB":0,"max_snapshot_mb":64}})))
      config.call.max_snapshot_mb.should eq(64)
      config.call.limit_source.should eq("editor")
      project.settings = Marmennill::Project::Settings.new
      Marmennill::SnapshotIssue.clean("abcdefghijklmnopqrstuvwxyz", 5).should eq("...[t")
      Marmennill::SnapshotIssue.clean("abc", 0).should eq("")
      File.write(local, "max_snapshot_mb: 100\nflags: [local_ok]\n")
      File.write(manifest, "bad: [")
      fallback = config.call
      fallback.max_snapshot_mb.should eq(100)
      fallback.flags.should eq(["local_ok"])
      File.write(manifest, "name: example\ntargets:\n  example:\n    main: src/main.cr\n  other:\n    main: src/other.cr\n")
      File.write(local, "bad: [")
      config.call.entry_point.to_s.should eq(Marmennill::Utils.path_to_uri(path))
    end
  ensure
    ENV["MARMENNILL_MAX_SNAPSHOT_MB"] = old
  end

  it "reports full worker failures once, retains them across edits and retries on configuration change" do
    lifecycle_binary
    lifecycle_project do |root, path|
      controller, server, output = lifecycle_controller(root, JSON.parse(%({"projectStatus":true,"maxSnapshotMB":1})))
      ws = controller.workspace
      project = ws.projects.first
      ws.startup_restored
      uri = URI.parse(lifecycle_open(controller, path))
      2.times { ws.compile(server, uri).should be_nil }
      project.compile_fingerprint.should be_nil
      warnings = lifecycle_frames(output).select { |msg| msg["method"]? == "window/showMessage" }
      warnings.size.should eq(1)
      warnings.first["params"]["type"].should eq(2)
      tick = lifecycle_status(output).last
      tick["lastFailure"]["code"].should eq("snapshot_too_large")
      tick["lastFailure"]["allowedBytes"].should eq(1_048_576)
      tick["limitSource"].should eq("editor")
      lifecycle_notify(controller, "textDocument/didChange", {textDocument: {uri: uri.to_s, version: 5}, contentChanges: [{text: "puts 1"}]})
      lifecycle_status(output).last["lastFailure"].should eq(tick["lastFailure"])
      lifecycle_notify(controller, "textDocument/didClose", {textDocument: {uri: uri.to_s}})
      lifecycle_notify(controller, "workspace/didChangeConfiguration", {settings: {marmennill: {maxSnapshotMB: 256}}})
      deadline = Time.instant + 30.seconds
      while ws.analysis_pending? || ws.saves_pending?
        raise "Timed out waiting for recovery" if Time.instant > deadline
        sleep 10.milliseconds
      end
      ready = lifecycle_status(output).last
      ready["lastFailure"].raw.should be_nil
      ready["state"].should eq("ready")
      ready["snapshotBytes"].as_i64.should be > 1_048_576
      ready["bodySeeds"]["records"].as_i.should be > 0
      ready["cacheSave"]["status"].should eq("saved")
      lifecycle_frames(output).any? { |msg| msg["method"]? == "workspace/configuration" }.should be_false

      # Reverting to 1 MiB starts a new warning episode and keeps the valid cache file untouched.
      cached = LifecycleCache.cache_path(root, project.configuration).not_nil!
      saved_bytes = File.read(cached).to_slice
      lifecycle_notify(controller, "workspace/didChangeConfiguration", {settings: {marmennill: {maxSnapshotMB: 1}}})
      deadline = Time.instant + 30.seconds
      while ws.analysis_pending? || ws.saves_pending?
        raise "Timed out waiting for revert" if Time.instant > deadline
        sleep 10.milliseconds
      end
      lifecycle_frames(output).count { |msg| msg["method"]? == "window/showMessage" }.should eq(2)
      File.exists?(cached).should be_true
      File.read(cached).to_slice.should eq(saved_bytes)
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "matches preflight observedBytes exactly and emits disabled cacheSave without flashing pending" do
    lifecycle_binary
    old_seeds = ENV["MARMENNILL_BODY_SEED_WRITER"]?
    old_cache = ENV["MARMENNILL_SNAPSHOT_CACHE"]?
    old_xdg = ENV["XDG_CACHE_HOME"]?
    old_local = ENV["LOCALAPPDATA"]?
    lifecycle_project do |root, path|
      ENV["MARMENNILL_BODY_SEED_WRITER"] = "off"
      ENV["MARMENNILL_SNAPSHOT_CACHE"] = "0"
      ENV["XDG_CACHE_HOME"] = File.join(root, "xdg")
      ENV["LOCALAPPDATA"] = File.join(root, "xdg")
      controller, server, output = lifecycle_controller(root, JSON.parse(%({"projectStatus":true,"maxSnapshotMB":1})))
      begin
        ws = controller.workspace
        ws.startup_restored
        uri = URI.parse(lifecycle_open(controller, path))
        ws.compile(server, uri, wants_doc: true).should be_nil
        observed = lifecycle_status(output).last["lastFailure"]["observedBytes"].as_i64
        Dir.exists?(File.join(root, "snapshots")).should be_false
        Dir.glob(File.join(root, "xdg", "marmennill", "attempt-*.json")).should be_empty

        lifecycle_notify(controller, "workspace/didChangeConfiguration", {settings: {marmennill: {maxSnapshotMB: 64}}})
        deadline = Time.instant + 30.seconds
        while ws.analysis_pending? || ws.saves_pending?
          raise "Timed out waiting for recovery" if Time.instant > deadline
          sleep 10.milliseconds
        end
        statuses = lifecycle_status(output)
        statuses.any? { |s| s["cacheSave"]?.try(&.as_h?).try(&.["status"]?.try(&.as_s?)) == "pending" }.should be_false
        ready = statuses.find! { |s| s["state"]?.try(&.as_s?) == "ready" }
        ready["snapshotBytes"].as_i64.should eq(observed)
        ready["bodySeeds"]["status"].should eq("disabled")
        ready["cacheSave"]["status"].should eq("disabled")
        Dir.exists?(File.join(root, "snapshots")).should be_false
        Dir.glob(File.join(root, "xdg", "marmennill", "attempt-*.json")).should be_empty
      ensure
        controller.on_shutdown
      end
      lifecycle_cli(["--doctor", root], env: {"MARMENNILL_SNAPSHOT_CACHE" => "0"})[1].should contain("Cached snapshot  disabled")
    end
  ensure
    ENV["MARMENNILL_BODY_SEED_WRITER"] = old_seeds
    ENV["MARMENNILL_SNAPSHOT_CACHE"] = old_cache
    ENV["XDG_CACHE_HOME"] = old_xdg
    ENV["LOCALAPPDATA"] = old_local
  end

  it "returns degraded JSON and preserves sanitized read-only history until recovery" do
    canary = "SECRET_SOURCE_CANARY_98127"
    lifecycle_project("# #{canary}\nputs 42\n") do |root, _|
      env = {"MARMENNILL_MAX_SNAPSHOT_MB" => "1", "XDG_CACHE_HOME" => root, "LOCALAPPDATA" => root}
      args = ["query", "status", "--workspace", root, "--wait", "--json"]
      code, text, _ = lifecycle_cli(args, env: env)
      code.should eq(0)
      response = JSON.parse(text)
      response["ok"].should eq(true)
      response["output"].as_s.should contain("Last failure: snapshot_too_large")
      attempts = Dir.glob(File.join(root, "marmennill", "attempt-*.json"))
      attempts.size.should eq(1)
      File.read(attempts.first).should_not contain(canary)
      doctor = lifecycle_cli(["--doctor", root], env: env.merge({"MARMENNILL_MAX_SNAPSHOT_MB" => "128"}))[1]
      doctor.should contain("128.00 MiB")
      doctor.should contain("Last failure: snapshot_too_large")
      doctor.should contain("1,048,576 bytes")
      diagnostics = lifecycle_cli(["query", "diagnostics", "--workspace", root], env: env)[1]
      diagnostics.should contain("Diagnostics may be incomplete")
      env["MARMENNILL_MAX_SNAPSHOT_MB"] = "256"
      lifecycle_cli(args, env: env)[1].should contain("Cache save: saved")
      doctor = lifecycle_cli(["--doctor", root], env: env)[1]
      doctor.should_not contain("Last failure:")
      doctor.should contain("valid (exact)")
    end
  end
end

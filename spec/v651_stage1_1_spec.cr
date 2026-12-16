require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias StageCache = Marmennill::Lightweight::SnapshotCache

private def stage_binary
  ENV["MARMENNILL_WORKER_BIN"]? || pending!("Set MARMENNILL_WORKER_BIN to the built executable")
end

private def stage_project(source = "puts 42\n", &)
  root = File.join(Dir.tempdir, "marmennill-v651-#{Random::Secure.hex(6)}")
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

private def stage_controller(root, options = JSON.parse("{}"))
  output = IO::Memory.new
  server = LSP::Server.new(IO::Memory.new, output)
  controller = Marmennill::Controller.new(server, start: false)
  controller.on_init(LSP::InitializeParams.from_json({
    rootUri: Marmennill::Utils.path_to_uri(root), initializationOptions: options,
    capabilities: {} of String => String,
  }.to_json))
  {controller, server, output}
end

private def stage_frames(output)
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

private def stage_status(output)
  stage_frames(output).select { |msg| msg["method"]? == "marmennill/projectStatus" }.map(&.["params"])
end

private def stage_reports(output, uri)
  stage_frames(output).select do |msg|
    msg["method"]? == "textDocument/publishDiagnostics" && msg["params"]["uri"] == uri
  end.map { |msg| msg["params"]["diagnostics"].as_a }
end

private def stage_notify(controller, method, params)
  controller.on_notification(LSP::NotificationMessage.from_json({jsonrpc: "2.0", method: method, params: params}.to_json))
end

private def stage_open(controller, path, source = File.read(path))
  uri = Marmennill::Utils.path_to_uri(path)
  stage_notify(controller, "textDocument/didOpen", {textDocument: {uri: uri, text: source, version: 4, languageId: "crystal"}})
  uri
end

private def stage_watch(controller, path, type)
  stage_notify(controller, "workspace/didChangeWatchedFiles", {changes: [{uri: Marmennill::Utils.path_to_uri(path), type: type}]})
end

private def stage_wire(message)
  body = message.to_json
  "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def stage_cli(args, input = "", env = nil)
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(stage_binary, args, input: IO::Memory.new(input), output: out_io, error: err_io, env: env)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

class Marmennill::Workspace
  def stage_compiled?(uri)
    request_state(@opened_documents[uri]).compiled
  end
end

class LSP::Server
  def stage_watching(dynamic)
    @client_capabilities = LSP::ClientCapabilities.from_json(
      {workspace: {didChangeWatchedFiles: {dynamicRegistration: dynamic}}}.to_json)
  end
end

describe "v6.5.1 editor lifecycle" do
  it "applies jumped versions immediately and ignores stale edits through the notification reader" do
    stage_project("🎉a\r\n") do |root, path|
      controller, _, output = stage_controller(root)
      uri = stage_open(controller, path)
      range = {start: {line: 0, character: 2}, end: {line: 0, character: 3}}
      [{6, "b"}, {7, "c"}, {5, "old"}].each do |version, text|
        stage_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: version}, contentChanges: [{range: range, text: text}]})
      end
      doc = controller.workspace.opened_documents[uri]
      doc.contents.should eq("🎉c\r\n")
      doc.version.should eq(7)
      stage_status(output).should be_empty
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "registers file watchers only when the client supports them" do
    stage_project do |root, _|
      {false, true}.each do |dynamic|
        controller, server, output = stage_controller(root)
        server.stage_watching(dynamic)
        stage_notify(controller, "initialized", {} of String => String)
        messages = stage_frames(output).select { |msg| msg["method"]? == "client/registerCapability" }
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

  it "indexes standalone sources, honors open edits, and purges deleted symbols and diagnostics" do
    stage_project do |root, path|
      controller, server, output = stage_controller(root)
      ws = controller.workspace
      project = ws.projects.first
      ws.compile(server, Marmennill::Utils.parse_file_uri(path)).not_nil!.committed.should be_true
      other = File.join(root, "unlinked.cr")
      File.write(other, "class Greenfield\nend\n")
      stage_watch(controller, other, 1)
      ws.workspace_symbols("Greenfield").map(&.name).should eq(["Greenfield"])
      File.write(other, "class Changed\nend\n")
      stage_watch(controller, other, 2)
      ws.workspace_symbols("Greenfield").should be_empty
      ws.workspace_symbols("Changed").size.should eq(1)
      uri = stage_open(controller, other)
      stage_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: 6}, contentChanges: [{text: "class Editor\nend\n"}]})
      File.write(other, "class Disk\nend\n")
      stage_watch(controller, other, 2)
      ws.opened_documents[uri].contents.should contain("Editor")
      ws.workspace_symbols("Disk").should be_empty
      ws.workspace_symbols("Editor").size.should eq(1)
      stage_notify(controller, "textDocument/didClose", {textDocument: {uri: uri}})
      ws.workspace_symbols("Disk").size.should eq(1)
      ws.workspace_symbols("Editor").should be_empty
      File.delete(other)
      stage_watch(controller, other, 3)
      stage_reports(output, uri).last.should be_empty
      ws.workspace_symbols("Disk").should be_empty
      project.reference_index.read_disk_source(other).should be_nil
      epoch = project.epoch
      stage_watch(controller, File.join(root, ".git", "ignored.cr"), 1)
      stage_watch(controller, File.join(root, "ignored.txt"), 1)
      stage_watch(controller, File.join(root, "..", "outside.cr"), 1)
      project.epoch.should eq(epoch)
      stage_watch(controller, File.join(root, "shard.lock"), 2)
      project.epoch.should eq(epoch + 1)
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "refreshes wildcard definitions and references immediately and debounces checkout bursts" do
    stage_project(%(require "./parts/*"\nFresh.new\n)) do |root, path|
      controller, server, output = stage_controller(root, JSON.parse(%({"projectStatus":true})))
      ws = controller.workspace
      main = URI.parse(stage_open(controller, path))
      parts = File.join(root, "src", "parts")
      Dir.mkdir(parts)
      50.times do |i|
        file = File.join(parts, "part#{i}.cr")
        File.write(file, "class Part#{i}\nend\n")
        stage_watch(controller, file, 1)
      end
      provider = File.join(parts, "fresh.cr")
      File.write(provider, "class Fresh\nend\n")
      stage_watch(controller, provider, 1)
      position = LSP::Position.new(line: 1, character: 1)
      definitions = ws.definitions(server, main, position).as(Array(LSP::Location))
      definitions.map(&.uri).should eq([Marmennill::Utils.path_to_uri(provider)])
      ws.references(server, main, position).map(&.uri).should contain(main.to_s)
      deadline = Time.instant + 20.seconds
      until ws.projects.first.snapshot && ws.scheduler.active_count == 0
        raise "Watched-file compile failed" if Time.instant > deadline
        sleep 10.milliseconds
      end
      stage_status(output).count { |tick| tick["activeCompiles"] == 1 }.should eq(1)
      ws.workspace_symbols("Part").size.should eq(50)
      File.write(provider, "class Renamed\nend\n")
      stage_watch(controller, provider, 2)
      ws.workspace_symbols("Fresh").should be_empty
      ws.workspace_symbols("Renamed").size.should eq(1)
      ws.definitions(server, main, position).should be_nil
      File.delete(provider)
      stage_watch(controller, provider, 3)
      ws.workspace_symbols("Renamed").should be_empty
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "discards new and dirty tabs without losing the saved generation" do
    stage_project("class Saved\nend\nSaved.new\n") do |root, path|
      controller, server, output = stage_controller(root)
      ws = controller.workspace
      uri = stage_open(controller, path)
      ws.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      project = ws.projects.first
      original = project.snapshot.not_nil!
      missing = File.join(root, "src", "unsaved.cr")
      fresh = stage_open(controller, missing, "class Unsaved\nend\n")
      ws.workspace_symbols("Unsaved").size.should eq(1)
      ws.references(server, URI.parse(fresh), LSP::Position.new(line: 0, character: 7))
      ws.code_actions(LSP::CodeActionParams.from_json({
        textDocument: {uri: fresh}, range: {start: {line: 0, character: 0}, end: {line: 0, character: 8}},
        context: {diagnostics: [] of String},
      }.to_json))
      {fresh, uri}.each do |key|
        stage_notify(controller, "textDocument/didChange", {textDocument: {uri: key, version: 6}, contentChanges: [{text: "def broken(\n"}]})
        stage_reports(output, key).last.should_not be_empty
        stage_notify(controller, "textDocument/didClose", {textDocument: {uri: key}})
        stage_reports(output, key).last.should be_empty
        ws.opened_documents.has_key?(key).should be_false
        project.overlay_state.file_facts.has_key?(Marmennill::Utils.uri_to_path(key)).should be_false
        project.current_snapshot?(original).should be_true
        stage_open(controller, path) if key == uri
        ws.stage_compiled?(uri).should be_true
      end
      ws.workspace_symbols("Unsaved").should be_empty
      ws.workspace_symbols("Saved").size.should eq(1)
      File.exists?(missing).should be_false
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "sends ordered status only on opt-in, including a no-op save and worker completion" do
    stage_project do |root, path|
      controller, server, output = stage_controller(root, JSON.parse(%({"marmennill":{"projectStatus":true}})))
      ws = controller.workspace
      ws.begin_startup_restore
      ws.restore_cached_snapshot(server, ws.projects.first)
      ws.startup_restored
      uri = stage_open(controller, path)
      ws.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      count = stage_status(output).size
      stage_notify(controller, "textDocument/didSave", {textDocument: {uri: uri}})
      ticks = stage_status(output)
      ticks.size.should eq(count + 1)
      ticks.map(&.["seq"].as_i64).should eq((1_i64..ticks.size.to_i64).to_a)
      ticks.map(&.["activeCompiles"].as_i).should contain(1)
      ticks.last["activeCompiles"].should eq(0)
      ticks.last["state"].should eq("ready")
      ticks.last["root"].should eq(root)
      ticks.last["epoch"].should eq(0)
      stage_notify(controller, "textDocument/didChange", {textDocument: {uri: uri, version: 6}, contentChanges: [{text: "puts 1"}]})
      stage_status(output).last["dirtyDocs"].should eq(1)
      stage_status(output).last["state"].should eq("modified")
      stage_notify(controller, "textDocument/didClose", {textDocument: {uri: uri}})
      stage_status(output).last["dirtyDocs"].should eq(0)
    ensure
      controller.try(&.on_shutdown)
    end
  end
end

describe "v6.5.1 macro inputs" do
  it "keeps transparent macro inputs exact only while their values still match" do
    source = <<-'SOURCE'
      {% if env("M651_FLAG") == "one" && !file_exists?(__DIR__ + "/switch") %}
        VALUE = "old"
      {% else %}
        VALUE = 42
      {% end %}
      value = VALUE
      puts value
      SOURCE
    stage_project(source) do |root, path|
      old = ENV["M651_FLAG"]?
      ENV["M651_FLAG"] = "one"
      first, server, _ = stage_controller(root)
      uri = stage_open(first, path)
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
      ENV["M651_FLAG"] = "two"
      project.current_snapshot?(saved).should be_false
      reopened, second, _ = stage_controller(root)
      ws = reopened.workspace
      ws.restore_cached_snapshot(second, ws.projects.first).should eq(StageCache::RestoreKind::WarmStale)
      stage_open(reopened, path)
      ws.stage_compiled?(uri).should be_false
      position = LSP::Position.new(line: source.lines.index!("puts value"), character: 6)
      ws.hover(second, URI.parse(uri), position).try(&.contents.as(LSP::MarkupContent).value).to_s.should_not contain("String")
      ws.compile(second, URI.parse(uri)).not_nil!.committed.should be_true
      ws.hover(second, URI.parse(uri), position).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")
    ensure
      ws.try(&.shutdown)
      ENV["M651_FLAG"] = old
    end
  end

  it "rechecks evaluated env, presence and read_file inputs before serving any warm types" do
    source = <<-'SOURCE'
      {% begin %}
        {% key = "M651_" + "FLAG" %}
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
    stage_project(source) do |root, path|
      old = ENV["M651_FLAG"]?
      ENV["M651_FLAG"] = "one"
      switch = File.join(root, "src", "switch")
      data = File.join(root, "src", "data")
      optional = File.join(root, "src", "optional")
      File.write(data, "yes")
      first, server, _ = stage_controller(root)
      uri = stage_open(first, path)
      first.workspace.compile(server, URI.parse(uri)).not_nil!.committed.should be_true
      first.on_shutdown
      position = LSP::Position.new(line: source.lines.index!("puts value"), character: 6)
      [:same, :env, :exists, :read, :optional].each do |change|
        ENV["M651_FLAG"] = change == :env ? "two" : "one"
        File.delete?(switch)
        File.write(switch, "") if change == :exists
        File.write(data, change == :read ? "no" : "yes")
        File.write(optional, "new") if change == :optional
        controller, server, _ = stage_controller(root)
        ws = controller.workspace
        begin
          project = ws.projects.first
          ws.restore_cached_snapshot(server, project).should eq(StageCache::RestoreKind::WarmStale)
          stage_open(controller, path)
          hover = ws.hover(server, URI.parse(uri), position).try(&.contents.as(LSP::MarkupContent).value)
          if change == :same
            ws.stage_compiled?(uri).should be_true
            hover.not_nil!.should contain("String")
            ENV["M651_FLAG"] = "two"
            ws.stage_compiled?(uri).should be_false
            ENV["M651_FLAG"] = "one"
            File.write(switch, "")
            ws.stage_compiled?(uri).should be_false
          else
            ws.stage_compiled?(uri).should be_false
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
      ENV["M651_FLAG"] = old
    end
  end
end

describe "v6.5.1 command line" do
  it "reports help, version, invalid options and project diagnostics without creating caches" do
    {"-h", "--help"}.each do |flag|
      code, help, _ = stage_cli([flag])
      code.should eq(0)
      %w(--version --help --log-file --log-level --doctor).each { |option| help.should contain(option) }
    end
    stage_cli(["--version"])[1].should eq("#{Marmennill::VERSION} (Crystal #{Crystal::VERSION})\n")
    {["--invalid"], ["--log-level=trace"], ["--log-file"]}.each do |args|
      code, output, error = stage_cli(args)
      code.should eq(2)
      output.should be_empty
      error.should_not be_empty
    end
    stage_project do |root, path|
      cache = StageCache.store_dir.not_nil!
      Dir.mkdir_p(File.join(root, "lib", "dependency"))
      code, report, _ = stage_cli(["--doctor", File.dirname(path)])
      code.should eq(0)
      {"Crystal", "CRYSTAL_PATH", "CRYSTAL_CACHE_DIR", "shard.yml", "example", "src/main.cr", "other", "1 shard", cache}.each do |field|
        report.should contain(field)
      end
      Dir.exists?(cache).should be_false
      {% unless flag?(:win32) %}
        stage_cli(["--doctor", root], env: {"PATH" => root})[1].should contain("MISSING")
        env = {"CRYSTAL_CACHE_DIR" => nil, "XDG_CACHE_HOME" => root}
        stage_cli(["--doctor", root], env: env)[1].should contain(File.join(root, "crystal"))
        Dir.exists?(File.join(root, "crystal")).should be_false
      {% end %}
      project = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(root))
      Dir.mkdir(cache)
      corrupt = StageCache.cache_path(root, project.configuration).not_nil!
      File.write(corrupt, "bad header")
      stage_cli(["--doctor", root])[1].should contain("invalid")
      File.read(corrupt).should eq("bad header")
      Dir.children(cache).should eq([File.basename(corrupt)])
    end
  end

  it "keeps stdout framed with file and environment logging and no custom notifications by default" do
    stage_project do |root, _|
      path = File.join(root, "logs", "marmennill.log")
      initialize = stage_wire({jsonrpc: "2.0", id: 1, method: "initialize", params: {capabilities: {} of String => String}})
      shutdown = stage_wire({jsonrpc: "2.0", id: 2, method: "shutdown"})
      env = {"MARMENNILL_LOG_FILE" => path, "MARMENNILL_LOG_LEVEL" => "debug"}
      {["--log-file", path, "--log-level=debug"], ["--log-file=#{path}", "--log-level", "debug"], ["--stdio", "--log-file", path], [] of String}.each do |args|
        size = File.info?(path).try(&.size) || 0
        code, output, _ = stage_cli(args, initialize + shutdown, args.empty? ? env : nil)
        code.should eq(0)
        frames = stage_frames(output)
        frames.compact_map(&.["id"]?).should eq([1, 2])
        stage_status(output).should be_empty
        File.size(path).should be > size
        File.read(path).should contain("Client -> Server")
      end
    end
  end
end

{% unless flag?(:win32) %}
  private def stage_workers(parent)
    lines = IO::Memory.new
    Process.run("ps", ["-eo", "pid=,ppid=,args="], output: lines)
    lines.to_s.lines.compact_map do |line|
      fields = line.strip.split(/\s+/, 3)
      fields[0].to_i64 if fields.size == 3 && fields[1].to_i64 == parent && fields[2].includes?("--analyze")
    end
  end

  describe "v6.5.1 parent death" do
    it "has no surviving analyze worker 300 ms after the language server receives SIGKILL" do
      stage_project do |root, path|
        File.write(path, (1..2000).join("\n") { |i| "class Busy#{i}\nend" })
        # Adopt the killed worker during this test, even in a container
        # whose PID 1 does not reap orphaned zombies.
        {% if flag?(:linux) %}
          LibC.prctl(LibC::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0).should eq(0)
        {% end %}
        process = Process.new(stage_binary, input: :pipe, env: {"TMPDIR" => root})
        begin
          process.input << stage_wire({jsonrpc: "2.0", id: 1, method: "initialize",
                                       params: {rootUri: Marmennill::Utils.path_to_uri(root), capabilities: {} of String => String}})
          process.input.flush
          deadline = Time.instant + 10.seconds
          workers = [] of Int64
          loop do
            workers = stage_workers(process.pid)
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

require "spec"
require "file_utils"
require "../src/marmennill/main"

private def diagnostics_fixture_worker(source, files = {} of String => String, &)
  root = File.tempname("marmennill-worker-")
  Dir.mkdir(root)
  path = File.join(root, "main.cr")
  File.write(path, source)
  files.each { |name, body| File.write(File.join(root, name), body) }
  dispatch = Marmennill::DiagnosticStore::DispatchSnapshot.new(1_u64, path, [] of String,
    {} of String => Marmennill::DiagnosticStore::DocumentVersion, 123_u64)
  request = Marmennill::WorkerProtocol::AnalyzeRequest.new(:full_project, root, path, nil,
    [] of String, true, false, false, "", dispatch, {} of String => String, [] of {String, String})
  client = Marmennill::WorkerClient.new(root)
  result = client.run(request)
  yield result, Marmennill::Utils.path_to_uri(path)
ensure
  FileUtils.rm_rf(root) if root
end

describe "worker diagnostics" do
  it "analyzes offsetof inside an instantiated method in a full semantic snapshot" do
    diagnostics_fixture_worker("struct CmdHdr; @len = 0_u32; end; module Layout; def self.sizes; {h: sizeof(CmdHdr), o: offsetof(CmdHdr, @len)}; end; end; pp Layout.sizes") do |result|
      result.outcome.should eq(Marmennill::CompileOutcome::CompleteSemantic)
      result.diagnostics.values.flatten.should be_empty
      result.snapshot.should_not be_nil
    end
  end

  it "locates synthetic allocation errors at the user call" do
    diagnostics_fixture_worker("abstract class Plugin; end\nPlugin.new\n") do |result, uri|
      result.diagnostics.has_key?("file://").should be_false
      report = result.diagnostics[uri].first
      report.message.should contain("abstract class Plugin")
      {report.range.start.line, report.range.start.character}.should eq({1, 7})
      report.range.end.character.should eq(10)
    end
  end

  it "reports the typo without leaking expression nesting into later files" do
    files = {"bad.cr" => "puts 1.upcase", "good.cr" => "module Good; end\nalias GoodNum = Int32"}
    diagnostics_fixture_worker(%(require "./bad"\nrequire "./good"\n), files) do |result|
      reports = result.diagnostics.values.flatten
      reports.size.should eq(1)
      reports.first.message.should contain("upcase")
    end
  end

  it "uses a physical macro invocation over an empty class span and normalizes CRLF" do
    path = File.join(Dir.tempdir, "diagnostics_fixture_macro.cr")
    source = "class Foo\r\n  setting ready? : Bool\r\nend\r\n"
    message = "bad option\r\ncheck the setting"
    inner = Crystal::MacroRaiseException.new(message, 1, 7, path, 0)
    outer = Crystal::MacroRaiseException.new(message, 2, 3, path, 7, inner)
    reports = Marmennill::Diagnostics.new({path => source})
    reports.append_from_exception(outer)
    report = reports[Marmennill::Utils.path_to_uri(path)].first
    {report.range.start.line, report.range.start.character, report.range.end.character}.should eq({1, 2, 9})
    report.message.should eq("bad option\ncheck the setting")
    report.related_information.not_nil!.first.message.should eq(report.message)
    reports.append_from_exception(Crystal::TypeException.new("missing location"))
    reports.keys.should eq([Marmennill::Utils.path_to_uri(path)])
  end

  it "maps a literal macro body to its physical line" do
    diagnostics_fixture_worker(%({% unless flag?(:x) %}\n  p "abc".upcasse\n{% end %}\n)) do |result, uri|
      start = result.diagnostics[uri].first.range.start
      {start.line, start.character}.should eq({1, 10})
    end
  end
end

private class DiagnosticsWorkspace
  getter server : LSP::Server
  getter controller : Marmennill::Controller
  getter output = IO::Memory.new
  getter root : String

  def initialize(@root, files, options)
    files.each { |name, contents| write(name, contents) }
    @server = LSP::Server.new(IO::Memory.new, @output)
    @controller = Marmennill::Controller.new(@server, start: false)
    @controller.on_init(LSP::InitializeParams.from_json({
      rootUri: Marmennill::Utils.path_to_uri(@root), initializationOptions: options,
      capabilities: {} of String => String,
    }.to_json))
  end

  delegate workspace, to: @controller

  def path(name)
    File.expand_path(name, root)
  end

  def uri(name)
    Marmennill::Utils.path_to_uri(path(name))
  end

  def write(name, contents)
    Dir.mkdir_p(File.dirname(path(name)))
    File.write(path(name), contents)
  end

  def notify(method, params)
    controller.on_notification(LSP::NotificationMessage.from_json({jsonrpc: "2.0", method: method, params: params}.to_json))
  end

  def open(name, language = "crystal")
    notify("textDocument/didOpen", {textDocument: {uri: uri(name), text: File.read(path(name)), languageId: language, version: 1}})
  end

  def change(name, text, version = 2)
    notify("textDocument/didChange", {textDocument: {uri: uri(name), version: version}, contentChanges: [{text: text}]})
  end

  def close(name)
    notify("textDocument/didClose", {textDocument: {uri: uri(name)}})
  end

  def prepare(name)
    write(name, workspace.opened_documents[uri(name)].contents)
    workspace.prepare_save_compile(server, LSP::DidSaveTextDocumentParams.new(
      text_document: LSP::TextDocumentIdentifier.new(uri: uri(name)))).not_nil!
  end

  def save(name)
    workspace.compile(server, URI.parse(uri(name)), dispatch: prepare(name))
  end

  def compile(name)
    workspace.compile(server, URI.parse(uri(name)))
  end

  def reports(name)
    io = IO::Memory.new(output.to_s)
    messages = [] of Array(JSON::Any)
    while header = io.gets
      io.gets
      message = JSON.parse(io.read_string(header.split(":").last.to_i))
      next unless message["method"]? == "textDocument/publishDiagnostics"
      params = message["params"]
      params["uri"].should_not eq("file://")
      messages << params["diagnostics"].as_a if params["uri"] == uri(name)
    end
    messages
  end

  def wait_until(&)
    deadline = Time.instant + 20.seconds
    until yield
      raise "Timed out waiting for workspace" if Time.instant > deadline
      sleep 10.milliseconds
    end
  end

  def formatted(name, from, to)
    document = workspace.opened_documents[uri(name)]
    params = LSP::DocumentRangeFormattingParams.from_json({
      textDocument: {uri: uri(name)}, options: {tabSize: 2, insertSpaces: true},
      range: {start: {line: from[0], character: from[1]}, end: {line: to[0], character: to[1]}},
    }.to_json)
    request = LSP::DocumentRangeFormattingRequest.new(id: 1, params: params)
    edits = controller.on_request(request).as(Array(LSP::TextEdit))
    edits.size.should eq(1)
    result = Marmennill::TextDocument.new(document.uri, nil, document.contents)
    result.update_contents(edits.map { |edit| {edit.new_text, edit.range} })
    Crystal::Parser.parse(result.contents)
    result.contents
  end
end

private def with_diagnostics_fixture(files, options = JSON.parse("{}"), &)
  root = File.tempname("marmennill-diagnostics_fixture-")
  old = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(root, ".snapshots")
  app = DiagnosticsWorkspace.new(root, files, options)
  yield app
ensure
  app.try(&.controller.on_shutdown)
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = old
  FileUtils.rm_rf(root) if root
end

describe "saved diagnostics" do
  it "accepts a stable dirty sibling, clears a repaired file and publishes a new caller error" do
    main = "src/app.cr"
    other = "src/other.cr"
    api = "src/api.cr"
    clean = %(require "./other"\nrequire "./api"\ngreet(42)\n)
    with_diagnostics_fixture({"shard.yml" => "name: app\n", main => clean + "missing_diagnostics_fixture\n",
                              other => "OTHER = 1\n", api => "def greet(value : Int32); end\n"}) do |app|
      [main, other, api].each { |name| app.open(name) }
      app.workspace.recalculate_dependencies(app.server, app.workspace.projects.first)
      app.compile(main)
      app.reports(main).last.to_s.should contain("missing_diagnostics_fixture")
      app.change(other, "OTHER = 2\n")
      app.change(main, clean)
      app.output.clear
      app.save(main).not_nil!.committed.should be_true
      app.reports(main).last.should be_empty
      app.output.to_s.should_not contain("missing_diagnostics_fixture")
      app.workspace.opened_documents[app.uri(other)].unsaved?.should be_true

      app.change(api, "def greet(value : String); end\n")
      app.save(api)
      app.reports(main).last.to_s.should contain("greet")
      app.change(api, "def greet(value : Int32); end\n", 3)
      app.save(api).not_nil!.committed.should be_true
      app.reports(main).last.should be_empty
    end
  end

  it "never resurrects an error on a fixed line if a sibling edit supersedes the worker" do
    main = "src/app.cr"
    other = "src/other.cr"
    with_diagnostics_fixture({"shard.yml" => "name: app\n", main => %(require "./other"\nunknown_diagnostics_fixture\n), other => "OTHER = 1\n"}) do |app|
      app.open(main)
      app.open(other)
      app.compile(main)
      app.reports(main).last.to_s.should contain("unknown_diagnostics_fixture")
      app.change(other, "OTHER = 2\n")
      app.change(main, %(require "./other"\nputs OTHER\n))
      dispatch = app.prepare(main)
      app.change(other, "OTHER = 3\n", 3)
      app.workspace.compile(app.server, URI.parse(app.uri(main)), dispatch: dispatch).should be_nil
      app.close(main)
      app.reports(main).last.should be_empty
    end
  end

  it "clears a dropped require, retains saved syntax on close and discards dirty syntax" do
    main = "src/app.cr"
    broken = "src/broken.cr"
    with_diagnostics_fixture({"shard.yml" => "name: app\n", main => %(require "./broken"\n), broken => "missing_diagnostics_fixture\n", "README.md" => "# docs\nhello: world\n"}) do |app|
      app.open("shard.yml", "yaml")
      app.open("README.md", "markdown")
      app.workspace.opened_documents.should be_empty
      app.output.size.should eq(0)
      app.open(main)
      app.compile(main)
      app.reports(broken).last.to_s.should contain("missing_diagnostics_fixture")
      app.change(main, "puts 1\n")
      app.save(main).not_nil!.committed.should be_true
      app.reports(broken).last.should be_empty

      app.change(main, "def broken(\n", 3)
      app.close(main)
      app.reports(main).last.should be_empty
      app.open(main)
      app.change(main, "def broken(\n")
      app.save(main)
      app.output.clear
      app.close(main)
      app.reports(main).last.to_s.should contain("EOF")
    end
  end
end

describe "targets and settings" do
  it "selects a differently named executable, analyzes a secondary entry and falls back to standalone sources" do
    manifest = <<-YAML
      name: example
      targets:
        absent:
          main: src/missing.cr
        app:
          main: src/app.cr
        ctl:
          main: src/ctl.cr
      YAML
    main = "src/app.cr"
    command = "src/ctl/command.cr"
    extra = "src/extra.cr"
    with_diagnostics_fixture({"shard.yml" => manifest, main => "class Primary; end\n",
                              "src/ctl.cr" => %(require "./ctl/command"\nrun_command\n),
                              command => "def run_command; missing_secondary; end\n",
                              extra => "missing_standalone\n"}) do |app|
      project = app.workspace.projects.first
      project.entry_point?.to_s.should eq(app.uri(main))
      project.secondary_targets["ctl"].should eq("src/ctl.cr")
      app.compile(main).not_nil!.committed.should be_true
      snapshot = project.snapshot.not_nil!
      app.output.clear
      app.open(command)
      app.wait_until { app.output.to_s.includes?("missing_secondary") }
      app.reports(command).last.to_s.should contain("missing_secondary")
      app.output.clear
      app.save(command)
      app.reports(command).last.to_s.should contain("missing_secondary")
      app.open(extra)
      app.save(extra)
      app.reports(extra).last.to_s.should contain("missing_standalone")
      app.close(extra)
      app.reports(extra).last.to_s.should contain("missing_standalone")
      project.snapshot.should be(snapshot)
      project.current_snapshot?(snapshot).should be_true
      app.change(command, "def run_command; 1; end\n")
      app.save(command).not_nil!.committed.should be_true
      app.reports(command).last.should be_empty
    end
  end

  it "keeps cross-file errors owned by a spec until that spec is fixed" do
    main = "src/app.cr"
    spec = "spec/metrics_spec.cr"
    helper = "src/options.cr"
    with_diagnostics_fixture({"shard.yml" => "name: app\n", main => %(require "./options"\n),
                              helper => "class Options; def collect; missing_collector; end; end\n",
                              spec => %(require "../src/app"\nOptions.new.collect\n)}) do |app|
      app.compile(main).not_nil!.committed.should be_true
      original = app.workspace.projects.first.snapshot.not_nil!
      app.output.clear
      app.open(spec)
      app.wait_until { app.output.to_s.includes?("missing_collector") }
      app.reports(helper).last.to_s.should contain("missing_collector")
      app.output.clear
      app.save(spec)
      app.reports(helper).last.to_s.should contain("missing_collector")
      app.workspace.projects.first.snapshot.should be(original)
      app.workspace.compile(app.server, URI.parse(app.uri(main)), ignore_cached_result: true)
      app.reports(helper).last.to_s.should contain("missing_collector")
      app.change(spec, %(require "../src/app"\n))
      app.save(spec).not_nil!.committed.should be_true
      app.reports(helper).last.should be_empty
    end
  end

  it "layers local and LSP target and flag overrides and rebuilds on configuration changes" do
    manifest = <<-YAML
      name: example
      targets:
        executable:
          main: src/app.cr
        tool:
          main: src/tool.cr
      marmennill:
        flags: [manifest]
      YAML
    body = <<-'CRYSTAL'
      {% if flag?(:custom_m651_flag) %}
        class FlagEnabled; end
      {% else %}
        class FlagDisabled; end
      {% end %}
      CRYSTAL
    files = {"shard.yml" => manifest, "src/app.cr" => body, "src/tool.cr" => body,
             ".marmennill.yml" => "target: tool\nflags: [custom_m651_flag]\n"}
    with_diagnostics_fixture(files) do |app|
      project = app.workspace.projects.first
      project.flags.should eq(["custom_m651_flag"])
      project.entry_point?.to_s.should eq(app.uri("src/tool.cr"))
      if binary = ENV["MARMENNILL_WORKER_BIN"]?
        report = IO::Memory.new
        Process.run(binary, ["--doctor", app.root], output: report).success?.should be_true
        ["executable (src/app.cr)", "tool (src/tool.cr)", "-Dcustom_m651_flag"].each do |field|
          report.to_s.should contain(field)
        end
      end
      app.compile("src/tool.cr").not_nil!.committed.should be_true
      project.snapshot.not_nil!.index.types.has_key?("FlagEnabled").should be_true
      cache = Marmennill::Lightweight::SnapshotCache.cache_path(app.root, project.configuration)
      app.notify("workspace/didChangeConfiguration", {settings: {marmennill: {flags: [] of String}}})
      project.snapshot.should be_nil
      project.flags.should be_empty
      Marmennill::Lightweight::SnapshotCache.cache_path(app.root, project.configuration).should_not eq(cache)
      app.wait_until { project.snapshot.try(&.index.types.has_key?("FlagDisabled")) }
      app.notify("workspace/didChangeConfiguration", {settings: {flags: ["custom_m651_flag"], target: "executable"}})
      project.entry_point?.to_s.should eq(app.uri("src/app.cr"))
      app.wait_until { project.snapshot.try(&.index.types.has_key?("FlagEnabled")) }
      app.notify("workspace/didChangeConfiguration", {settings: {} of String => String})
      app.wait_until { project.snapshot.try(&.index.types.has_key?("FlagEnabled")) }
      app.write(".marmennill.yml", "flags: []\n")
      app.notify("workspace/didChangeWatchedFiles", {changes: [{uri: app.uri(".marmennill.yml"), type: 2}]})
      project.snapshot.should be_nil
      app.wait_until { project.snapshot.try(&.index.types.has_key?("FlagDisabled")) }
      File.read(app.path("shard.yml")).should eq(manifest)
    end
    files[".marmennill.yml"] = "main: src/tool.cr\nflags: [local]\n"
    with_diagnostics_fixture(files, JSON.parse(%({"marmennill":{"flags":["custom_m651_flag"],"main":"src/app.cr"}}))) do |app|
      project = app.workspace.projects.first
      project.entry_point?.to_s.should eq(app.uri("src/app.cr"))
      app.compile("src/app.cr").not_nil!.committed.should be_true
      project.snapshot.not_nil!.index.types.has_key?("FlagEnabled").should be_true
    end
    with_diagnostics_fixture({"shard.yml" => "name: example\ntargets:\n  different:\n    main: src/app.cr\n", "src/app.cr" => body},
      JSON.parse(%({"flags":["custom_m651_flag"]}))) do |app|
      project = app.workspace.projects.first
      project.entry_point?.to_s.should eq(app.uri("src/app.cr"))
      project.flags.should eq(["custom_m651_flag"])
    end
  end
end

describe "project isolation" do
  it "keeps sibling snapshots, definitions, symbols and error publications separate" do
    files = {} of String => String
    %w(alpha beta).each do |name|
      files["apps/#{name}/shard.yml"] = "name: #{name}\n"
      files["apps/#{name}/src/#{name}.cr"] = "class #{name.capitalize}; end\n"
      files["apps/#{name}/spec/#{name}_spec.cr"] = %(require "../src/#{name}"\n#{name.capitalize}.new\n)
    end
    %w(lib .hidden .git vendor node_modules too/deep/for/discovery).each do |dir|
      files["#{dir}/unused/shard.yml"] = "name: unused\n"
    end
    with_diagnostics_fixture(files) do |app|
      projects = app.workspace.projects
      projects.map(&.root_path).sort.should eq([app.path("apps/alpha"), app.path("apps/beta")])
      alpha = "apps/alpha/src/alpha.cr"
      beta = "apps/beta/src/beta.cr"
      [alpha, beta].each do |name|
        app.open(name)
        app.save(name).not_nil!.committed.should be_true
      end
      a = projects[0].snapshot.not_nil!
      b = projects[1].snapshot.not_nil!
      a.index.types.has_key?("Beta").should be_false
      b.index.types.has_key?("Alpha").should be_false
      %w(alpha beta).each do |name|
        spec = "apps/#{name}/spec/#{name}_spec.cr"
        app.open(spec)
        definitions = app.workspace.definitions(app.server, URI.parse(app.uri(spec)), LSP::Position.new(line: 1, character: 2))
        definitions.not_nil!.map { |loc| loc.as(LSP::Location).uri }.should contain(app.uri("apps/#{name}/src/#{name}.cr"))
        app.workspace.workspace_symbols(name.capitalize).map(&.name).count(name.capitalize).should eq(1)
      end
      app.change(alpha, "class Alpha; end\nmissing_alpha\n")
      app.save(alpha)
      app.reports(alpha).last.to_s.should contain("missing_alpha")
      projects[1].snapshot.should be(b)
      app.output.clear
      app.change(beta, "class Beta; end\nmissing_beta\n")
      app.save(beta)
      app.reports(beta).last.to_s.should contain("missing_beta")
      app.reports(alpha).should be_empty
      projects[0].snapshot.should be(a)
    end
  end

  it "selects the nearest child even under a parent manifest and respects explicit project globs" do
    files = {"shard.yml" => "name: root\n", "src/root.cr" => "class Parent; end\n",
             "src/kid/shard.yml" => "name: kid\n", "src/kid/src/kid.cr" => "class Child; end\n"}
    with_diagnostics_fixture(files) do |app|
      child = "src/kid/src/kid.cr"
      app.open(child)
      app.workspace.opened_documents[app.uri(child)].project?.not_nil!.root_path.should eq(app.path("src/kid"))
      parent = app.workspace.projects.find! { |p| p.root_path == app.root }
      parent.source_index.not_nil!.types.has_key?("Child").should be_false
      parent.workspace_source_paths.should_not contain(app.path(child))
      app.write("shard.yml", "name: root\nmarmennill:\n  projects: [src/*]\n")
      app.write("other/shard.yml", "name: other\n")
      roots = Marmennill::Project.find_in_workspace_root(Marmennill::Utils.parse_file_uri(app.root))
      roots.map(&.root_path).sort.should eq([app.root, app.path("src/kid")])
    end
  end
end

describe "half-open formatting" do
  it "formats complete lines in method context and preserves adjacent lines and EOF" do
    source = "def double(n)\n      a=n+n\n      puts a\nend\ndouble(2)\n"
    expected = "def double(n)\n  a = n + n\n  puts a\nend\ndouble(2)\n"
    with_diagnostics_fixture({"shard.yml" => "name: app\n", "src/app.cr" => source}) do |app|
      main = "src/app.cr"
      app.open(main)
      app.formatted(main, {0, 0}, {4, 0}).should eq(expected)
      app.formatted(main, {1, 0}, {3, 0}).should eq(expected)
      app.formatted(main, {1, 0}, {2, 12}).should eq(expected)
      app.formatted(main, {0, 0}, {3, 3}).should eq(expected)
      app.change(main, "x=1\ny=2")
      app.formatted(main, {1, 0}, {1, 3}).should eq("x=1\ny = 2")
      app.change(main, "x=1\ny=2\n", 3)
      app.formatted(main, {1, 0}, {2, 0}).should eq("x=1\ny = 2\n")
    end
  end
end

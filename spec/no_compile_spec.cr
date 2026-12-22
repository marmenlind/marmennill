require "spec"
require "file_utils"
require "json"

private class RestrictedProject
  BINARY = File.expand_path("../bin/marmennill", __DIR__)
  getter root : String = File.tempname("marmennill-restricted-")
  getter source : String
  getter env : Hash(String, String?)
  getter path : String

  def initialize
    Dir.mkdir_p(File.join(root, "src"))
    @path = File.join(root, "src/main.cr")
    @source = <<-CRYSTAL
      {{ `touch '#{root}/macro'` }}
      abstract class Shape
      end
      class Square < Shape
        def area : Int32
          12
        end
      end
      box=Square.new
      puts box.area
      result = box.area
      puts result
      CRYSTAL
    File.write(path, source)
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    wrapper = File.join(root, "worker")
    File.write(wrapper, "#!/bin/sh\necho \"$@\" >> '#{root}/workers'\nexec '#{BINARY}' \"$@\"\n")
    File.chmod(wrapper, 0o755)
    @env = {
      "MARMENNILL_WORKER_BIN"         => wrapper,
      "MARMENNILL_SNAPSHOT_CACHE"     => "1",
      "MARMENNILL_SNAPSHOT_CACHE_DIR" => File.join(root, "snapshots"),
      "MARMENNILL_LOG_FILE"           => nil,
      "XDG_CACHE_HOME"                => File.join(root, "cache"),
    }
  end

  def query(*args : String)
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(BINARY, ["query"] + args.to_a + ["--workspace", root], env: env, output: output, error: error)
    status.success?.should be_true, "#{output} #{error}"
    output.to_s
  end

  def check_restricted
    File.exists?(File.join(root, "workers")).should be_false
    File.exists?(File.join(root, "macro")).should be_false
    Dir.glob(File.join(root, "snapshots", "snap-*.bin")).should be_empty
  end
end

private class RestrictedClient
  @process : Process
  @id = 0
  getter notifications = [] of JSON::Any

  def initialize(project, args)
    @process = Process.new(RestrictedProject::BINARY, args, input: :pipe, output: :pipe, env: project.env)
    @process.output.read_timeout = 20.seconds
  end

  def send_frame(frame)
    body = frame.to_json
    @process.input << "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    @process.input.flush
  end

  def notify(method, params)
    send_frame({jsonrpc: "2.0", method: method, params: params})
  end

  def request(method, params = {} of String => String) : JSON::Any
    @id += 1
    send_frame({jsonrpc: "2.0", id: @id, method: method, params: params})
    input = @process.output
    loop do
      size = input.read_line.split(':').last.strip.to_i
      input.read_line.should eq("")
      frame = JSON.parse(input.read_string(size))
      if frame["id"]? == @id
        frame["error"]?.should be_nil, "#{method}: #{frame}"
        return frame["result"]
      end
      notifications << frame
    end
  end

  def latest_diagnostics(uri)
    request("workspace/symbol", {query: "Square"})
    frame = notifications.reverse_each.find do |message|
      message["method"] == "textDocument/publishDiagnostics" && message["params"]["uri"] == uri
    end
    frame.not_nil!["params"]["diagnostics"].as_a
  end

  def tool(name, arguments)
    result = request("tools/call", {name: name, arguments: arguments})
    result["isError"].should eq(false), result.to_s
    result["content"][0]["text"].as_s
  end

  def close
    return if @process.terminated?
    @process.input.close
    @process.output.gets_to_end
    @process.wait.success?.should be_true
  ensure
    unless @process.terminated?
      @process.terminate(graceful: false)
      @process.wait
    end
  end
end

private def restricted_project(&)
  project = RestrictedProject.new
  yield project
ensure
  FileUtils.rm_rf(project.root) if project
end

{% unless flag?(:win32) %}
  describe "source-only mode" do
    [
      {["--stdio", "--no-compile"], %({"compile":true,"marmennill":{"compile":true}})},
      {[] of String, %({"compile":false,"marmennill":{"compile":true}})},
      {["--stdio"], %({"compile":true,"marmennill":{"compile":false}})},
    ].each do |args, settings|
      it "keeps LSP interactive with #{args} and #{settings}" do
        restricted_project do |project|
          client = RestrictedClient.new(project, args)
          options = JSON.parse(settings).as_h
          options["projectStatus"] = JSON::Any.new(true)
          client.request("initialize", {rootUri: "file://#{project.root}", initializationOptions: options,
                                        capabilities: {textDocument: {publishDiagnostics: {} of String => String}}})
          client.notify("initialized", {} of String => String)
          doc = {uri: "file://#{project.path}"}
          client.notify("textDocument/didOpen", {textDocument: doc.merge({text: project.source, version: 1, languageId: "crystal"})})
          base = {textDocument: doc}
          call = base.merge({position: {line: 9, character: 10}})
          client.request("textDocument/definition", call)[0]["range"]["start"]["line"].should eq(4)
          client.request("textDocument/hover", call)["contents"].to_json.should contain("area")
          client.request("textDocument/references", call.merge({context: {includeDeclaration: true}})).as_a.size.should be >= 2
          client.request("textDocument/typeDefinition", base.merge({position: {line: 9, character: 6}}))[0]["range"]["start"]["line"].should eq(3)
          client.request("textDocument/implementation", base.merge({position: {line: 1, character: 16}}))[0]["range"]["start"]["line"].should eq(3)
          client.request("textDocument/completion", call).to_json.should contain("area")
          client.request("textDocument/inlayHint", base.merge({range: {start: {line: 0, character: 0}, end: {line: 12, character: 0}}})).to_json.should contain("Int32")
          client.request("textDocument/documentSymbol", base).to_json.should contain("Square")
          client.request("workspace/symbol", {query: "Square"})[0]["name"].should eq("Square")
          client.request("textDocument/semanticTokens/full", base)["data"].as_a.should_not be_empty
          client.request("textDocument/foldingRange", base).as_a.should_not be_empty
          formatting = base.merge({options: {tabSize: 2, insertSpaces: true}})
          client.request("textDocument/formatting", formatting)[0]["newText"].as_s.should contain("box = Square.new")
          [project.source + "\ndef broken(", project.source + "\nputs 1"].each_with_index do |text, index|
            client.notify("textDocument/didChange", {textDocument: doc.merge({version: index + 2}), contentChanges: [{text: text}]})
            client.latest_diagnostics(doc[:uri]).empty?.should eq(index == 1)
          end
          File.write(project.path, project.source + "\nputs 1")
          client.notify("textDocument/didSave", base)
          client.request("workspace/symbol", {query: "Square"})
          saved = client.notifications.reverse.find { |frame| frame["method"] == "marmennill/projectStatus" }
          saved.not_nil!["params"]["dirtyDocs"].should eq(0)
          client.notify("workspace/didChangeConfiguration", {settings: {compile: true, flags: ["fresh"]}})
          client.notify("workspace/didChangeWatchedFiles", {changes: [{uri: "file://#{project.root}/shard.yml", type: 2}]})
          other = {uri: "file://#{project.root}/standalone.cr"}
          File.write(File.join(project.root, "standalone.cr"), project.source)
          client.notify("textDocument/didOpen", {textDocument: other.merge({text: project.source, version: 1, languageId: "crystal"})})
          client.notify("textDocument/didSave", {textDocument: other})
          client.request("textDocument/definition", call)[0]["range"]["start"]["line"].should eq(4)
          sleep 250.milliseconds
          client.request("shutdown", nil)
          statuses = client.notifications.select { |frame| frame["method"] == "marmennill/projectStatus" }.map(&.["params"])
          statuses.should_not be_empty
          statuses.each do |status|
            status["state"].should eq("restricted")
            status["activeCompiles"].should eq(0)
            status["cacheLoad"]?.try(&.raw).should be_nil
          end
          client.close
          project.check_restricted
        ensure
          client.try(&.close)
        end
      end
    end

    it "respects omitted diagnostic support across deferred changes and reopen" do
      restricted_project do |project|
        client = RestrictedClient.new(project, ["--stdio", "--no-compile"])
        client.request("initialize", {rootUri: "file://#{project.root}", capabilities: {} of String => String})
        client.notify("initialized", {} of String => String)
        doc = {uri: "file://#{project.path}"}
        open_doc = doc.merge({text: project.source, languageId: "crystal"})
        watch = {changes: [doc.merge({type: 2})]}
        client.notify("textDocument/didOpen", {textDocument: open_doc.merge({version: 1})})
        client.request("workspace/symbol", {query: "Square"})

        File.write(project.path, "def broken(")
        client.notify("workspace/didChangeWatchedFiles", watch)
        client.notify("textDocument/didClose", {textDocument: doc})
        client.request("workspace/symbol", {query: "Square"})

        File.write(project.path, project.source)
        client.notify("workspace/didChangeWatchedFiles", watch)
        client.notify("textDocument/didOpen", {textDocument: open_doc.merge({version: 2})})
        client.notify("textDocument/didClose", {textDocument: doc})
        client.request("shutdown", nil)
        client.notifications.select { |frame| frame["method"] == "textDocument/publishDiagnostics" }.should be_empty
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "only publishes an empty list for an unopened file when clearing an error" do
      restricted_project do |project|
        client = RestrictedClient.new(project, ["--stdio", "--no-compile"])
        client.request("initialize", {rootUri:      "file://#{project.root}",
                                      capabilities: {textDocument: {publishDiagnostics: {} of String => String}}})
        client.notify("initialized", {} of String => String)
        uri = "file://#{project.path}"
        watch = {changes: [{uri: uri, type: 2}]}
        client.notify("workspace/didChangeWatchedFiles", watch)
        client.request("workspace/symbol", {query: "Square"})
        client.notifications.select { |frame| frame["method"] == "textDocument/publishDiagnostics" }.should be_empty

        File.write(project.path, "def broken(")
        client.notify("workspace/didChangeWatchedFiles", watch)
        client.latest_diagnostics(uri).should_not be_empty
        File.write(project.path, project.source)
        client.notify("workspace/didChangeWatchedFiles", watch)
        client.latest_diagnostics(uri).should be_empty
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "clears closed file diagnostics on external repair before and after reopen" do
      restricted_project do |project|
        broken = project.source + "\ndef broken("
        File.write(project.path, broken)
        client = RestrictedClient.new(project, ["--stdio", "--no-compile"])
        client.request("initialize", {rootUri:      "file://#{project.root}",
                                      capabilities: {textDocument: {publishDiagnostics: {} of String => String}}})
        client.notify("initialized", {} of String => String)
        uri = "file://#{project.path}"
        doc = {uri: uri, languageId: "crystal"}
        client.notify("textDocument/didOpen", {textDocument: doc.merge({text: broken, version: 1})})
        client.latest_diagnostics(uri).should_not be_empty
        client.notify("textDocument/didClose", {textDocument: {uri: uri}})
        client.latest_diagnostics(uri).should_not be_empty

        File.write(project.path, project.source)
        client.notify("workspace/didChangeWatchedFiles", {changes: [{uri: uri, type: 2}]})
        before_reopen = client.latest_diagnostics(uri)
        client.notify("textDocument/didOpen", {textDocument: doc.merge({text: project.source, version: 2})})
        after_reopen = client.latest_diagnostics(uri)
        before_reopen.should be_empty
        after_reopen.should be_empty
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "counts syntax errors in unopened files in MCP project status" do
      restricted_project do |project|
        File.write(project.path, project.source + "\ndef broken(")
        client = RestrictedClient.new(project, ["--mcp", "--no-compile", "--workspace", project.root])
        client.request("initialize")
        args = {} of String => String
        client.tool("crystal_project_status", args).should contain("Diagnostics: 1 error, 0 warnings")
        client.tool("crystal_diagnostics", args).should contain("[error]")
        File.write(project.path, project.source)
        client.tool("crystal_project_status", args).should contain("Diagnostics: 0 errors, 0 warnings")
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "counts syntax errors in unopened files in query status" do
      restricted_project do |project|
        File.write(project.path, project.source + "\ndef broken(")
        project.query("status", "--no-compile").should contain("Diagnostics: 1 error, 0 warnings")
        project.check_restricted
      end
    end

    it "reports standalone scripts alongside nested shards in query and MCP diagnostics" do
      restricted_project do |project|
        sub = File.join(project.root, "sub")
        Dir.mkdir(sub)
        %w(shard.yml src).each do |name|
          File.rename(File.join(project.root, name), File.join(sub, name))
        end
        script = File.join(project.root, "script.cr")
        File.write(script, "def broken(")
        [project.root, sub].each do |root|
          %w(lib .git vendor node_modules).each do |dir|
            Dir.mkdir_p(File.join(root, dir))
            File.write(File.join(root, dir, "ignored.cr"), "def ignored(")
          end
        end

        File.symlink(File.join(sub, "lib"), File.join(project.root, "linked"))
        project.query("diagnostics", "--no-compile", "script.cr").should contain("script.cr:1:")
        project.query("diagnostics", "--no-compile").should contain("script.cr:1:")
        project.query("status", "--no-compile").should contain("Diagnostics: 1 error, 0 warnings")

        client = RestrictedClient.new(project, ["--mcp", "--no-compile", "--workspace", project.root])
        client.request("initialize")
        args = {} of String => String
        client.tool("crystal_project_status", args).should contain("Diagnostics: 1 error, 0 warnings")
        client.tool("crystal_diagnostics", args).should contain("script.cr:1:")
        client.tool("crystal_diagnostics", {file: "linked/ignored.cr"}).should contain("[error]")
        File.write(script, "puts 1")
        client.tool("crystal_project_status", args).should contain("Diagnostics: 0 errors, 0 warnings")
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "keeps MCP restricted through disk changes and session recreation" do
      restricted_project do |project|
        client = RestrictedClient.new(project, ["--mcp", "--no-compile", "--workspace", project.root])
        client.request("initialize")
        file = {file: "src/main.cr"}
        pos = file.merge({line: 10, column: 11, wait_for_compile: true})
        client.tool("crystal_project_status", {wait_for_compile: true}).should contain("compilation disabled")
        client.tool("crystal_hover", pos).should contain("Int32")
        client.tool("crystal_definition", pos).should contain("src/main.cr:5:7")
        client.tool("crystal_symbols", {query: "Square"}).should contain("Square")
        File.write(project.path, project.source + "\ndef broken(")
        client.tool("crystal_diagnostics", file).should contain("[error]")
        File.open(File.join(project.root, "shard.yml"), "a") { |io| io.puts "version: 0.1.0" }
        client.tool("crystal_project_status", {wait_for_compile: true}).should contain("(restricted)")
        client.close
        project.check_restricted
      ensure
        client.try(&.close)
      end
    end

    it "supports one-shot source queries and runs the same canary in compiled mode" do
      restricted_project do |project|
        project.query("--no-compile", "status", "--wait").should contain("(restricted)")
        project.query("definition", "src/main.cr:10:11", "--no-compile").should contain("src/main.cr:5:7")
        project.query("hover", "src/main.cr:10:11", "--no-compile").should contain("Int32")
        project.query("symbols", "Square", "--no-compile").should contain("Square")
        File.write(project.path, project.source + "\ndef broken(")
        project.query("diagnostics", "src/main.cr", "--no-compile").should contain("[error]")
        project.query("diagnostics", "--no-compile").should contain("[error]")
        project.check_restricted
        File.write(project.path, project.source)
        project.query("status", "--wait").should contain("(ready)")
        File.read(File.join(project.root, "workers")).should contain("--analyze")
        File.exists?(File.join(project.root, "macro")).should be_true
        Dir.glob(File.join(project.root, "snapshots", "snap-*.bin")).should_not be_empty
        File.delete(File.join(project.root, "macro"))
        File.delete(File.join(project.root, "workers"))
        status = project.query("status", "--wait", "--no-compile")
        status.should contain("Snapshot: none")
        status.should_not contain("Cache load:")
        status.should_not contain("Cache save:")
        File.exists?(File.join(project.root, "macro")).should be_false
        File.exists?(File.join(project.root, "workers")).should be_false
      end
    end
  end
{% end %}

require "spec"
require "json"
require "uri"
require "file_utils"
require "random/secure"

private class McpClient
  BINARY = File.expand_path({% if flag?(:win32) %} "../bin/marmennill.exe" {% else %} "../bin/marmennill" {% end %}, __DIR__)
  MAIN   = <<-'CRYSTAL'
    require "./store"
    store = Store.new
    chosen = store.pick(true)
    puts chosen
    puts "🦦"; n = 7; puts n
    CRYSTAL
  STORE = <<-'CRYSTAL'
    class Queue
    end
    class ChildQueue < Queue
    end

    class Store
      # Chooses a queue.
      def pick(flag)
        flag ? (flag ? Queue.new : ChildQueue.new) : nil
      end
    end
    CRYSTAL

  getter process : Process
  getter root : String
  @id = 0
  @closed = false

  def initialize(@root, explicit = true, log = false)
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    File.write(File.join(root, ".marmennill.yml"), "flags: [demo]\n")
    File.write(File.join(root, "src", "main.cr"), MAIN)
    File.write(File.join(root, "src", "store.cr"), STORE)
    args = ["--mcp"]
    args.concat(["--workspace", root]) if explicit
    args.concat(["--log-file", File.join(root, "server.log"), "--log-level", "debug"]) if log
    env = {"MARMENNILL_WORKER_BIN" => nil, "MARMENNILL_LOG_FILE" => nil,
           "MARMENNILL_SNAPSHOT_CACHE_DIR" => File.join(root, "snapshots")}
    @process = Process.new(BINARY, args, input: :pipe, output: :pipe, error: :pipe, env: env)
    @process.output.read_timeout = 45.seconds
  end

  def close
    return if @closed
    @closed = true
    start = Time.instant
    @process.input.close
    @process.output.read_timeout = 3.seconds
    # Reading to EOF also catches stray frames after the final response.
    @process.output.gets_to_end.should eq("")
    @process.error.gets_to_end.should eq("")
    @process.wait.exit_code.should eq(0)
    (Time.instant - start).should be < 3.seconds
  rescue ex
    unless @process.terminated?
      @process.terminate(graceful: false)
      @process.wait
    end
    raise ex
  end

  def send_body(body, separator = nil)
    if separator
      @process.input << "cOnTeNt-LeNgTh: #{body.bytesize}#{separator}Content-Type: application/json#{separator}#{separator}#{body}"
    else
      @process.input << body << '\n'
    end
    @process.input.flush
  end

  def read(headers = false)
    input = @process.output
    if headers
      header = input.gets(chomp: false).not_nil!
      header.should match(/\AContent-Length: \d+\r\n\z/)
      input.gets(chomp: false).should eq("\r\n")
      body = input.read_string(header.split(':').last.strip.to_i)
    else
      body = input.read_line
    end
    body.should start_with("{")
    body.should_not contain('\n')
    reply = JSON.parse(body)
    reply["jsonrpc"].should eq("2.0")
    reply["method"]?.should be_nil
    reply
  end

  def request(method, params = {} of String => String, *, separator = nil)
    @id += 1
    send_body({jsonrpc: "2.0", id: @id, method: method, params: params}.to_json, separator)
    reply = read(!separator.nil?)
    reply["id"].should eq(@id)
    reply
  end

  def call(name, arguments = {} of String => String, *, failed = false, separator = nil)
    reply = request("tools/call", {name: "crystal_#{name}", arguments: arguments}, separator: separator)
    reply["error"]?.should be_nil
    result = reply["result"]
    result["content"].as_a.size.should eq(1)
    result["content"][0]["type"].should eq("text")
    text = result["content"][0]["text"].as_s
    result["isError"].should eq(failed), text
    text
  end
end

private def with_mcp(*, explicit = true, log = false, &)
  root = File.join(Dir.tempdir, "marmennill mcp #{Random::Secure.hex(6)}")
  begin
    client = McpClient.new(root, explicit, log)
    yield client
  ensure
    begin
      client.try(&.close)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "Marmennill MCP stdio" do
  it "switches framing per message, negotiates versions and keeps notifications off stdout" do
    with_mcp(log: true) do |client|
      client.send_body("")
      init = client.request("initialize", {protocolVersion: "2025-06-18", roots: [{uri: "file:///"}]})["result"]
      init["protocolVersion"].should eq("2025-06-18")
      init["capabilities"]["tools"]["listChanged"].should eq(false)
      init["serverInfo"]["name"].should eq("marmennill")
      init["serverInfo"]["version"].as_s.should start_with("0.")
      init["instructions"].as_s.should contain("1-based")
      client.send_body(%({"jsonrpc":"2.0","method":"notifications/initialized"}), "\r\n")
      client.send_body(%({"jsonrpc":"2.0","method":"notifications/cancelled"}))
      client.send_body(%({"jsonrpc":"2.0","method":"ignored"}))
      client.send_body(%({"jsonrpc":"2.0","id":"🍎","method":"ping"}), "\n")
      ping = client.read(true)
      ping["id"].should eq("🍎")
      ping["result"].as_h.should be_empty
      client.request("prompts/list")["result"]["prompts"].as_a.should be_empty
      client.request("resources/list", separator: "\r\n")["result"]["resources"].as_a.should be_empty
      tools = client.request("tools/list")["result"]["tools"].as_a
      tools.map(&.["name"].as_s).sort.should eq(%w(crystal_project_status crystal_hover crystal_definition crystal_references crystal_symbols crystal_diagnostics crystal_rename_preview).sort)
      tools.each do |tool|
        schema = tool["inputSchema"]
        schema["type"].should eq("object")
        schema["additionalProperties"].should eq(false)
        schema["properties"].as_h.should_not be_empty
        required = schema["required"].as_a.map(&.as_s)
        case tool["name"].as_s
        when "crystal_rename_preview"
          required.should eq(%w(file line column new_name))
        when "crystal_definition", "crystal_references", "crystal_hover"
          required.should eq(%w(file line column))
        else
          required.should be_empty
        end
      end
      client.call("project_status", separator: "\r\n").should contain(client.root)
      client.close
      File.read(File.join(client.root, "server.log")).should contain("[workspace]")
    end
  end

  it "honors valid file roots and workspace folders when no explicit workspace is supplied" do
    with_mcp(explicit: false) do |client|
      path = client.root.gsub('\\', '/')
      path = "/" + path unless path.starts_with?('/')
      uri = "file://#{URI.encode_path(path)}"
      %w(2024-11-05 2025-03-26 unknown).each do |version|
        params = {protocolVersion: version, roots: [{uri: "https://example.org"}, {uri: uri}]}
        result = client.request("initialize", params)["result"]
        result["protocolVersion"].should eq(version == "unknown" ? "2025-03-26" : version)
      end
      client.call("project_status").should contain(client.root)
      client.request("initialize", {workspaceFolders: [{uri: uri}]})
      client.call("project_status").should contain(client.root)
    end
  end

  it "separates protocol errors from actionable tool failures and keeps serving" do
    with_mcp do |client|
      client.request("initialize")
      client.send_body("{broken", "\r\n")
      client.read(true)["error"]["code"].should eq(-32700)
      client.send_body(%({"id":2,"method":"ping"}))
      client.read["error"]["code"].should eq(-32600)
      client.request("unknown")["error"]["code"].should eq(-32601)
      client.request("tools/call", [] of String)["error"]["code"].should eq(-32602)
      [
        %({"name":"unknown"}),
        %({"name":3}),
        %({"name":"crystal_hover","arguments":{"file":"main.cr"}}),
        %({"name":"crystal_symbols","arguments":null}),
        %({"name":"crystal_symbols","arguments":{"limit":3.5}}),
        %({"name":"crystal_symbols","arguments":{"limit":9223372036854775807}}),
        %({"name":"crystal_symbols","arguments":{"other":true}}),
        %({"name":"crystal_project_status","arguments":{"wait_for_compile":"false"}}),
        %({"name":"crystal_definition","arguments":{"file":"main.cr","line":2,"column":3,"kind":"other"}}),
        %({"name":"crystal_hover","arguments":{"file":"main.cr","line":"1","column":3}}),
      ].each do |params|
        client.request("tools/call", JSON.parse(params))["error"]["code"].should eq(-32602)
      end
      client.call("symbols", {file: "not_found.cr"}, failed: true).should contain("not_found.cr")
      client.call("hover", {file: "src/main.cr", line: 0, column: 1}, failed: true).should contain("out of range")
      client.call("hover", {file: "src/main.cr", line: 1, column: 900}, failed: true).should contain("out of range")
      client.request("ping")["result"].as_h.should be_empty
    end
  end

  it "uses compiled types, source snippets, references, outlines and read-only renames at character columns" do
    with_mcp do |client|
      client.request("initialize", {protocolVersion: "2025-03-26"})
      status = client.call("project_status", {wait_for_compile: true, timeout_ms: 40000})
      status.should contain("ready"), status
      status.should contain("shard.yml")
      status.should contain("example (src/main.cr)")
      status.should contain("-Ddemo")
      status.should match(/Snapshot: \d+ \| Epoch: \d+ \| Indexed files: [1-9]/)
      status.should contain("0 errors, 0 warnings")

      main = "src/main.cr"
      store = "src/store.cr"
      chosen = {file: main, line: 4, column: 6}
      pick = {file: main, line: 3, column: 16}
      client.call("hover", chosen).should contain("chosen : Queue+ | Nil")
      hover = client.call("hover", pick)
      hover.should contain("pick")
      hover.should contain("Chooses a queue.")
      definition = client.call("definition", pick)
      definition.should contain("src/store.cr:8:7")
      definition.should contain("8 |   def pick(flag)")
      definition.lines.size.should eq(6)
      type = client.call("definition", {file: main, line: 3, column: 10, kind: "type_definition"})
      type.should contain("src/store.cr:6:7")
      type.should contain("6 | class Store")
      refs = client.call("references", chosen)
      refs.should contain("2 references")
      refs.should contain("src/main.cr:3:1: chosen = store.pick(true)")
      refs.should contain("src/main.cr:4:6: puts chosen")
      client.call("references", chosen.merge(include_declaration: false)).should contain("1 reference")
      client.call("references", chosen.merge(limit: 0)).lines.size.should eq(2)

      column = McpClient::MAIN.lines.last.rindex!('n') + 1
      cursor = {file: main, line: 5, column: column}
      unicode = client.call("hover", cursor, separator: "\r\n")
      unicode.should contain("src/main.cr:5:#{column}:")
      unicode.should contain("n : Int32")
      client.call("references", cursor).should contain("src/main.cr:5:#{column}:")
      client.call("rename_preview", cursor.merge(new_name: "count")).should contain(%(+puts "🦦"; count = 7; puts count))

      outline = client.call("symbols", {file: store})
      outline.should contain("Class Store (6-11)")
      outline.should contain("  Method pick (8-10)")
      client.call("symbols", {file: store, query: "PiC"}).lines.size.should eq(1)
      client.call("symbols", {query: "Store"}).should contain("src/store.cr:6:7 Class Store")
      client.call("symbols", {limit: 1}).lines.size.should eq(1)

      symbol = {file: store, line: 6, column: 7}
      preview = client.call("rename_preview", symbol.merge(new_name: "Depot"))
      preview.should contain("--- src/main.cr")
      preview.should contain("+store = Depot.new")
      preview.should contain("--- src/store.cr")
      preview.should contain("@@ -6 +6 @@")
      preview.should contain("+class Depot")
      collision = client.call("rename_preview", symbol.merge(new_name: "Queue"), failed: true)
      collision.should eq("A declaration named Queue already exists.")
      client.call("rename_preview", chosen.merge(new_name: "store"), failed: true).should contain("already exists")
      File.read(File.join(client.root, main)).should eq(McpClient::MAIN)
      File.read(File.join(client.root, store)).should eq(McpClient::STORE)
    end
  end

  it "rechecks open and unopened sources, even after same-size same-mtime disk edits" do
    with_mcp do |client|
      client.request("initialize")
      clean = "No diagnostics (0 errors, 0 warnings)."
      main = File.join(client.root, "src", "main.cr")
      store = File.join(client.root, "src", "store.cr")
      client.call("diagnostics", {file: main}).should eq(clean)
      original_time = File.info(main).modification_time
      File.write(main, McpClient::MAIN.sub(".pick(", ".oops("))
      File.touch(main, original_time)
      errors = client.call("diagnostics")
      errors.should contain("src/main.cr:3:16 [error]")
      errors.should contain("oops")
      client.call("project_status").should contain("1 error")
      File.write(main, McpClient::MAIN)
      client.call("diagnostics", {file: main}).should eq(clean)
      File.write(store, McpClient::STORE.sub("ChildQueue.new", "ChildQueue.missing"))
      client.call("diagnostics").should contain("src/store.cr:9:")
      client.call("diagnostics", {file: main}).should eq(clean)
      File.write(store, McpClient::STORE)
      client.call("diagnostics").should eq(clean)

      File.write(main, McpClient::MAIN.sub("n = 7", %(n = "hi")))
      cursor = {file: "src/main.cr", line: 5, column: 11}
      client.call("hover", cursor).should contain("n : String")
      File.write(File.join(client.root, ".marmennill.yml"), "flags: [new_flag]\n")
      client.call("project_status").should contain("-Dnew_flag")
      File.delete(main)
      client.call("hover", cursor, failed: true).should contain("File not found")
    end
  end

  it "refuses existing method and field names in a compiled class" do
    with_mcp do |client|
      source = <<-'CRYSTAL'
        class Tray
          @item = 1
          @count = 2
          def pick
            @item
          end
          def size
            @count
          end
        end
        puts Tray.new.pick
        CRYSTAL
      path = File.join(client.root, "src", "main.cr")
      File.write(path, source)
      client.request("initialize")
      client.call("project_status", {wait_for_compile: true}).should contain("ready")
      client.call("rename_preview", {file: path, line: 4, column: 7, new_name: "size"}, failed: true)
        .should eq("A method named size already exists in Tray.")
      client.call("rename_preview", {file: path, line: 2, column: 3, new_name: "count"}, failed: true)
        .should eq("A field named @count already exists.")
      File.read(path).should eq(source)
    end
  end

  it "rejects conflicting modes and invalid roots before starting a server or worker" do
    [
      %w(--mcp --analyze), %w(--analyze --mcp), %w(--doctor --mcp), %w(--mcp --workspace),
      %w(--mcp --workspace=), ["--mcp", "--workspace", __FILE__],
      ["--mcp", "--workspace", File.join(Dir.tempdir, Random::Secure.hex(12))],
    ].each do |args|
      output, error = IO::Memory.new, IO::Memory.new
      status = Process.run(McpClient::BINARY, args, output: output, error: error)
      status.exit_code.should eq(2)
      output.size.should eq(0)
      error.to_s.should contain("marmennill:")
    end
  end

  {% unless flag?(:win32) %}
    it "reaps the active analysis worker on stdin EOF within three seconds" do
      with_mcp do |client|
        client.request("initialize")
        client.call("project_status")
        workers = [] of Int64
        deadline = Time.instant + 10.seconds
        while workers.empty?
          output = IO::Memory.new
          Process.run("ps", ["-eo", "pid=,ppid=,args="], output: output).success?.should be_true
          output.to_s.each_line do |line|
            fields = line.strip.split(/\s+/, 3)
            if fields.size == 3 && fields[1].to_i64 == client.process.pid && fields[2].includes?("--analyze")
              workers << fields[0].to_i64
            end
          end
          raise "No worker started" if Time.instant > deadline
          sleep 10.milliseconds if workers.empty?
        end
        client.close
        workers.each { |pid| Process.exists?(pid).should be_false }
      end
    end
  {% end %}
end

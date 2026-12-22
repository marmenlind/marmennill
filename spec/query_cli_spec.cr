require "spec"
require "json"
require "file_utils"

private class QueryProject
  BINARY = File.expand_path({% if flag?(:win32) %} "../bin/marmennill.exe" {% else %} "../bin/marmennill" {% end %}, __DIR__)
  getter root : String = File.tempname("marmennill-query-")
  getter cache : String

  def initialize
    @cache = File.join(root, "snapshots")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    File.write(File.join(root, "src/main.cr"), <<-'SRC'
      class QueryBox
        def fetch(flag)
          value = flag ? 42 : nil
          value
        end
      end
      box = QueryBox.new
      result = box.fetch(true)
      puts result
      SRC
    )
  end

  def run(*options : String, code = 0, monitor = false, chdir = File.join(root, "src"))
    env = {"MARMENNILL_WORKER_BIN" => nil, "MARMENNILL_SNAPSHOT_CACHE" => "1",
           "MARMENNILL_SNAPSHOT_CACHE_DIR" => cache, "MARMENNILL_LOG_LEVEL" => "debug"}
    output = IO::Memory.new
    error = IO::Memory.new
    process = Process.new(BINARY, ["query"] + options.to_a, chdir: chdir,
      output: output, error: error, env: env)
    {% unless flag?(:win32) %}
      workers = Set(Int64).new
      if monitor
        until process.terminated?
          listing = IO::Memory.new
          Process.run("ps", ["-eo", "pid=,ppid=,args="], output: listing).success?.should be_true
          listing.to_s.each_line do |line|
            fields = line.strip.split(/\s+/, 3)
            workers << fields[0].to_i64 if fields.size == 3 && fields[1].to_i64 == process.pid && fields[2].includes?("--analyze")
          end
          sleep 5.milliseconds
        end
      end
    {% end %}
    process.wait.exit_code.should eq(code), "#{options}: #{output} #{error}"
    {% unless flag?(:win32) %}
      workers.each { |pid| Process.exists?(pid).should be_false }
    {% end %}
    error.to_s.should eq("") unless code == 2
    output.to_s.chomp
  end
end

private def with_query_project(&)
  project = QueryProject.new
  yield project
ensure
  FileUtils.rm_rf(project.root) if project
end

describe "marmennill query" do
  it "rejects a value for --no-compile before or after the command" do
    with_query_project do |project|
      [["status", "--no-compile=true"], ["--no-compile=false", "status"]].each do |args|
        result = JSON.parse(project.run(args[0], args[1], "--json", code: 2))
        result["output"].should eq("--no-compile takes no value")
      end
    end
  end

  it "saves a cold compilation and restores it in separate one-shot commands" do
    with_query_project do |project|
      status = project.run("status", "--wait", "--timeout-ms", "40000", monitor: true)
      status.should contain("ready"), status
      status.should contain(project.root)
      Dir.glob(Path[project.cache, "snap-*.bin"]).size.should eq(1)
      warm = project.run("hover", "main.cr:9", "--symbol", "result", monitor: true)
      warm.should start_with("[source: compiled_snapshot · analysis: up_to_date]"), warm
      warm.should contain("result : Int32 | Nil")
      json = JSON.parse(project.run("definition", "src/main.cr:8:14", "--workspace", project.root, "--json"))
      json["ok"].should eq(true)
      json["output"].as_s.should contain("src/main.cr:2:7")
      project.run("inspect", "main.cr:2-5").should contain("value : Int32 | Nil")
      project.run("inspect", "main.cr", "--symbol", "fetch").should contain("def fetch(flag : Bool)")
      project.run("symbols", "fetch", "--file", "main.cr", "--limit", "1").should contain("Method fetch")
      project.run("references", "main.cr:9", "--symbol", "result", "--no-declaration").should contain("1 reference")
      project.run("rename-preview", "main.cr", "--symbol", "result", "--occurrence", "2", "--to", "total").should contain("+puts total")
      project.run("diagnostics", "--no-wait").should contain("No diagnostics")
      File.write(File.join(project.root, "src/main.cr"), "puts 1.missing_call\n")
      project.run("diagnostics", "main.cr").should contain("missing_call")
    end
  end

  it "distinguishes usage from tool errors and shuts down active cold compiles" do
    with_query_project do |project|
      project.run("hover", "main.cr:2", code: 2).should be_empty
      project.run("hover", "main.cr", "--line", "invalid", "--column", "1", code: 2).should be_empty
      project.run("rename-preview", "main.cr:7:1", code: 2).should be_empty
      project.run("invalid", code: 2).should be_empty
      result = JSON.parse(project.run("hover", "main.cr", "--symbol", "result", "--json", code: 1))
      result["ok"].should eq(false)
      result["output"].as_s.should contain("occurrence 2")
      project.run("definition", "missing.cr:1:1", code: 1).should contain("File not found")
      project.run("status", "--wait", "--timeout-ms", "100", monitor: true).should contain("Workspace")
      project.run("hover", "main.cr:9", "--symbol", "result", monitor: true).should contain("src/main.cr:9:6")
    end
  end

  it "runs analyzer macros from the project root when invoked outside the workspace" do
    with_query_project do |project|
      File.write(File.join(project.root, "marker.txt"), "present\n")
      File.write(File.join(project.root, "src/main.cr"), <<-'SRC')
        {% if file_exists?("marker.txt") %}
          MARKER = "ok"
        {% else %}
          {% raise "marker.txt missing from cwd" %}
        {% end %}
        puts MARKER
        SRC
      status = project.run("status", "--workspace", project.root, "--wait", "--timeout-ms", "40000", chdir: Dir.tempdir)
      status.should contain("ready"), status
      status.should contain("0 errors"), status
    end
  end
end

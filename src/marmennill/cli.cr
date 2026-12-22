require "log"
require "yaml"
require "./version"
require "./mcp/query_cli"
require "./lightweight/snapshot_cache"

module Marmennill::CLI
  USAGE = <<-HELP
    Usage: marmennill [options]
           marmennill query <command> [arguments] [options]

    With no options, run the Crystal language server over standard input and output.

      -h, --help                         Show this help
          --stdio                        Run LSP over stdio (default; editor compatibility)
          --no-compile                   Use source-only analysis without compiler workers or snapshots
          --mcp                          Run Model Context Protocol (MCP) server over stdio
          --workspace <dir>              Project root directory for --mcp (defaults to current working directory)
          --version                      Show Marmennill and Crystal versions
          --log-file <path>              Append logs to a file (MARMENNILL_LOG_FILE)
          --log-level <debug|info|warn|error>
                                         Set verbosity (MARMENNILL_LOG_LEVEL, default info)
          --doctor [dir]                 Check Crystal and project settings

    #{Mcp::QueryCLI::USAGE}
    HELP

  def self.run(args : Array(String)) : Int32
    return Mcp::QueryCLI.run(args.skip(1)) if args.first? == "query"
    compile = true
    mcp = args.includes?("--mcp")
    if mcp && args.includes?("--analyze")
      raise ArgumentError.new("--mcp cannot be combined with --analyze")
    end
    path = ENV["MARMENNILL_LOG_FILE"]?
    level = ENV["MARMENNILL_LOG_LEVEL"]? || "info"
    args = args.dup
    while arg = args.shift?
      name, separator, value = arg.partition('=')
      case name
      when "--mcp"
        raise ArgumentError.new("--mcp takes no value") unless separator.empty?
      when "--no-compile"
        raise ArgumentError.new("--no-compile takes no value") unless separator.empty?
        compile = false
      when "--stdio"
        # Default transport; accepted for Helix / vscode-languageclient / Crystalline compatibility.
      when "-h", "--help"
        puts USAGE
        return 0
      when "--doctor"
        raise ArgumentError.new("--mcp cannot be combined with --doctor") if mcp
        dir = separator.empty? ? Dir.current : value
        dir = args.shift if separator.empty? && args.first?.try { |next_arg| !next_arg.starts_with?('-') }
      when "--log-file", "--log-level", "--workspace"
        if separator.empty?
          raise ArgumentError.new("Missing value for #{name}") if args.empty? || args.first.starts_with?('-')
          value = args.shift
        end
        raise ArgumentError.new("Missing value for #{name}") if value.empty?
        if name == "--workspace"
          raise ArgumentError.new("--workspace requires --mcp") unless mcp
          root = File.expand_path(value)
          raise ArgumentError.new("Not a directory: #{root}") unless Dir.exists?(root)
        elsif name == "--log-file"
          path = value
        else
          level = value
        end
      else
        raise ArgumentError.new("Unknown argument #{arg}. See --help.")
      end
    end
    unless level.in?("debug", "info", "warn", "error")
      raise ArgumentError.new("Invalid --log-level #{level.inspect}. Expected debug, info, warn or error.")
    end
    if dir
      doctor(File.expand_path(dir), compile)
    else
      if path
        Dir.mkdir_p(File.dirname(path))
        file = File.open(path, "a")
      end
      severity = ::Log::Severity.parse(level)
      if mcp
        Mcp::Server.run(root, file, severity, compile: compile)
      else
        Marmennill.init(log_file: file, log_level: severity, compile: compile)
      end
    end
    0
  rescue ex : ArgumentError | IO::Error
    STDERR.puts "marmennill: #{ex.message}"
    2
  ensure
    file.try(&.close)
  end

  private def self.crystal_environment(binary)
    return unless binary
    output = IO::Memory.new
    # Crystal creates CRYSTAL_CACHE_DIR even for "crystal env". Probe
    # using an existing directory if the configured cache is absent.
    configured = ENV["CRYSTAL_CACHE_DIR"]?
    home = nil
    {% if flag?(:win32) %}
      configured ||= ENV["LOCALAPPDATA"]?.try { |dir| File.join(dir, "crystal", "cache") }
      home = ENV["USERPROFILE"]?
    {% else %}
      configured ||= ENV["XDG_CACHE_HOME"]?.try { |dir| File.join(dir, "crystal") }
      home = ENV["HOME"]?
    {% end %}
    configured ||= home.try { |dir| File.join(dir, ".cache", "crystal") }
    configured = File.expand_path(configured || ".crystal")
    override = {"CRYSTAL_CACHE_DIR" => Dir.tempdir} unless Dir.exists?(configured)
    if Process.run(binary, ["env"], env: override, output: output).success?
      values = EnvironmentConfig.parse_crystal_env_output(output.to_s)
      values["CRYSTAL_CACHE_DIR"] = configured if override
      values
    end
  rescue IO::Error | ArgumentError
    nil
  end

  private def self.doctor(dir, compile)
    ::Log.setup(LSP::Log.source, :warn, ::Log::IOBackend.new(STDERR, dispatcher: :sync))
    binary = EnvironmentConfig.crystal_executable
    env = crystal_environment(binary)
    ENV["CRYSTAL_PATH"] ||= env.try(&.["CRYSTAL_PATH"]?)
    root = dir
    until File.file?(File.join(root, "shard.yml"))
      parent = File.dirname(root)
      break if root == parent
      root = parent
    end
    manifest = File.join(root, "shard.yml")
    if File.file?(manifest)
      yaml = begin
        YAML.parse(File.read(manifest)).as_h?
      rescue YAML::Error | IO::Error
        nil
      end
      targets = yaml.try(&.["targets"]?).try(&.as_h?).try &.map do |name, target|
        "#{name} (#{target.as_h?.try(&.["main"]?) || "missing main"})"
      end
    else
      root = dir
    end
    project = Project.new(Utils.parse_file_uri(root))
    config = project.configuration
    entry = config.entry_point.try { |uri| Utils.uri_to_path(uri) }
    lib_dir = project.default_lib_path
    count = Dir.children(lib_dir).count { |child| Dir.exists?(File.join(lib_dir, child)) } if Dir.exists?(lib_dir)
    cache = Lightweight::SnapshotCache
    path = cache.cache_path(root, config)
    puts "Marmennill #{Marmennill::VERSION} (built with Crystal #{Crystal::VERSION})"
    puts "crystal          #{binary || "MISSING — install Crystal or launch editor inside devbox/nix shell"}"
    puts "CRYSTAL_PATH     #{env.try(&.["CRYSTAL_PATH"]?) || ENV["CRYSTAL_PATH"]? || "unknown"}"
    puts "CRYSTAL_CACHE_DIR #{env.try(&.["CRYSTAL_CACHE_DIR"]?) || ENV["CRYSTAL_CACHE_DIR"]? || "unknown"}"
    puts "Directory        #{dir}"
    puts "shard.yml        #{File.file?(manifest) ? manifest : "missing"}"
    puts "Project name     #{yaml.try(&.["name"]?) || "unknown"}"
    puts "Primary main     #{entry || "none"}"
    puts "Targets          #{targets.try(&.join(", ").presence) || "none"}"
    puts "Active flags     #{config.flags.map { |flag| "-D#{flag}" }.join(" ").presence || "none"}"
    puts "lib/             #{count ? "present (#{count} #{count == 1 ? "shard" : "shards"})" : "missing"}"
    puts "Snapshot cache   #{path || cache.store_dir || "unavailable"}"
    puts "Snapshot limit: #{config.limits.description}"
    unless compile
      puts "Cached snapshot  disabled (--no-compile)"
      return
    end
    report = cache.load(root, config, epoch: 0_u64, read_only: true)
    restored = report.restored
    label = case report.status
            when "exact", "warm_stale" then "valid (#{report.status})"
            when "miss"                then "missing"
            when "disabled"            then "disabled"
            else                            "#{report.status} (#{report.message})"
            end
    puts "Cached snapshot  #{label}"
    puts "Body seeds: #{restored.try(&.body_seeds.description) || "unavailable"}"
    if failure = SnapshotHistory.failure(root, config)
      puts failure
    end
  end
end

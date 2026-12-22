require "./server"

module Marmennill::Mcp::QueryCLI
  USAGE = <<-HELP
    One-shot queries
      marmennill query status
      marmennill query hover <file[:line[:col]]> [position]
      marmennill query definition <file[:line[:col]]> [position] [--type]
      marmennill query references <file[:line[:col]]> [position] [--no-declaration] [--limit N]
      marmennill query symbols [query] [--file FILE] [--limit N]
      marmennill query diagnostics [file] [--no-wait]
      marmennill query rename-preview <file[:line[:col]]> --to NAME [position]
      marmennill query inspect <file[:start[-end]]> [--start-line S --end-line E | --symbol NAME [--line L] [--occurrence N]]

    Positions use --symbol NAME [--line L] [--occurrence N] or --line L --column C (1-based).
    All commands accept --no-compile, --workspace DIR, --wait, --timeout-ms MS and --json.
    The nearest shard.yml or .marmennill.yml selects the workspace. Diagnostics wait by default.
    HELP

  COMMANDS = {
    "status" => "crystal_project_status", "hover" => "crystal_hover",
    "definition" => "crystal_definition", "references" => "crystal_references",
    "symbols" => "crystal_symbols", "diagnostics" => "crystal_diagnostics",
    "rename-preview" => "crystal_rename_preview", "inspect" => "crystal_inspect_range",
  }

  def self.run(argv : Array(String)) : Int32
    if argv.any?(&.in?("-h", "--help"))
      puts USAGE
      return 0
    end
    json = argv.includes?("--json")
    if argv.any?(&.starts_with?("--no-compile="))
      raise InvalidParams.new("--no-compile takes no value")
    end
    compile = !argv.delete("--no-compile")
    command = argv.shift? || raise InvalidParams.new("Expected a query command. See query --help.")
    name = COMMANDS[command]? || raise InvalidParams.new("Unknown query '#{command}'. See query --help.")
    args, root = parse(command, argv)
    Schema::TOOLS.find(&.name.==(name)).not_nil!.validate(args)
    output = ProcessStreams.isolate_stdout
    session = Session.new(root, Server.silent_lsp, compile: compile)
    result = Tools.new(session).call(name, args) { false }
    ok = !result[:isError]
    text = result[:content].first[:text]
    output.puts(json ? {ok: ok, output: text}.to_json : text)
    ok ? 0 : 1
  rescue ex : InvalidParams | ArgumentError
    if json
      (output || STDOUT).puts({ok: false, output: ex.message}.to_json)
    else
      STDERR.puts "marmennill query: #{ex.message}"
    end
    2
  ensure
    session.try(&.shutdown)
    output.try(&.close)
  end

  private def self.parse(command, argv)
    args = Params.new
    positional = [] of String
    while option = argv.shift?
      unless option.starts_with?('-')
        positional << option
        next
      end
      flag, separator, value = option.partition('=')
      if flag.in?("--wait", "--no-wait", "--type", "--no-declaration", "--json")
        raise InvalidParams.new("#{flag} takes no value") unless separator.empty?
        case flag
        when "--wait", "--no-wait"
          args["wait_for_compile"] = JSON::Any.new(flag == "--wait")
        when "--type"
          args["kind"] = JSON::Any.new("type_definition")
        when "--no-declaration"
          args["include_declaration"] = JSON::Any.new(false)
        end
        next
      end
      if separator.empty?
        raise InvalidParams.new("Missing value for #{flag}") if argv.empty? || argv.first.starts_with?("--")
        value = argv.shift
      end
      raise InvalidParams.new("Missing value for #{flag}") if value.empty?
      case flag
      when "--workspace"
        root = File.expand_path(value)
        raise InvalidParams.new("Not a directory: #{root}") unless Dir.exists?(root)
      when "--to"
        args["new_name"] = JSON::Any.new(value)
      when "--symbol", "--file"
        args[flag[2..]] = JSON::Any.new(value)
      when "--line", "--column", "--occurrence", "--limit", "--timeout-ms", "--start-line", "--end-line"
        args[flag[2..].tr("-", "_")] = integer(value, flag)
      else
        raise InvalidParams.new("Unknown option #{flag}")
      end
    end
    if positional.size > 1 || (command == "status" && !positional.empty?)
      raise InvalidParams.new("Unexpected argument #{positional.last}")
    end
    if arg = positional.first?
      if command == "symbols"
        args["query"] = JSON::Any.new(arg)
      else
        raise InvalidParams.new("File given twice") if args.has_key?("file")
        args["file"] = JSON::Any.new(file_argument(arg, command, args))
      end
    end
    unless root
      if file = args["file"]?.try(&.as_s)
        absolute = File.expand_path(file)
        args["file"] = JSON::Any.new(absolute)
      end
      root = discover(absolute ? File.dirname(absolute) : Dir.current)
    end
    {args, root}
  end

  private def self.integer(value, flag)
    number = value.to_i? || raise InvalidParams.new("Expected an integer for #{flag}")
    JSON::Any.new(number.to_i64)
  end

  private def self.file_argument(arg, command, args)
    if command == "inspect"
      if match = arg.match(/:(\d+)(?:-(\d+))?\z/)
        if args["symbol"]? && !match[2]?
          args["line"] ||= integer(match[1], "line")
        else
          args["start_line"] ||= integer(match[1], "start line")
          args["end_line"] ||= integer(match[2]? || match[1], "end line")
        end
        return arg[...match.begin]
      end
    elsif command != "diagnostics" && (match = arg.match(/:(\d+)(?::(\d+))?\z/))
      args["line"] ||= integer(match[1], "line")
      args["column"] ||= integer(match[2], "column") if match[2]?
      return arg[...match.begin]
    end
    arg
  end

  private def self.discover(dir)
    loop do
      return dir if File.file?(File.join(dir, "shard.yml")) || File.file?(File.join(dir, ".marmennill.yml"))
      parent = File.dirname(dir)
      return Dir.current if parent == dir
      dir = parent
    end
  end
end

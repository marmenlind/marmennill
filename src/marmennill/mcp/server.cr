require "./schema"
require "./tools"

module Marmennill::Mcp
  class Server
    VERSIONS = %w(2024-11-05 2025-03-26 2025-06-18)

    # LSP flushes each message under its output lock, including notifications
    # from background compiles between tool calls. Clear also resets the cursor.
    private class SilentOutput < IO::Memory
      def flush : Nil
        clear
      end
    end

    private record Frame, body : String, headers : Bool
    @frames = Channel(Frame).new
    @session : Session?
    @root : String

    def self.run(root, log_file, log_level, *, compile : Bool = true)
      output = ProcessStreams.isolate_stdout
      input : IO
      {% if flag?(:win32) %}
        input = Win32NonBlockingStdin.new
      {% else %}
        input = STDIN
        IO::FileDescriptor.set_blocking(input.fd, false)
      {% end %}
      new(input, output, root, log_file, log_level, compile: compile).run
    ensure
      output.try(&.close)
    end

    def initialize(@input : IO, @output : IO, @explicit_root : String? = nil,
                   log_file : IO? = nil, log_level : ::Log::Severity = :info, *, @compile : Bool = true)
      @root = @explicit_root || Dir.current
      @lsp = Server.silent_lsp(log_file, log_level)
    end

    def self.silent_lsp(log_file : IO? = nil, log_level : ::Log::Severity = :info) : LSP::Server
      lsp = LSP::Server.new(IO::Memory.new, SilentOutput.new)
      ::Log.setup do |config|
        if log_file
          config.bind("*", log_level, ::Log::IOBackend.new(log_file, dispatcher: :sync))
        else
          config.bind(LSP::Log.source, :warn, ::Log::IOBackend.new(STDERR, dispatcher: :sync))
        end
      end
      EnvironmentConfig.run
      Marmennill.default_crystal_flags
      lsp
    end

    def run
      # Keep reading while a tool waits for compilation so EOF interrupts the wait.
      spawn do
        while frame = read_frame
          @frames.send(frame)
        end
      rescue IO::Error
        # A host may disconnect partway through a frame.
      ensure
        @frames.close
      end
      while frame = @frames.receive?
        next unless reply = respond(frame.body)
        @output << "Content-Length: #{reply.bytesize}\r\n\r\n" if frame.headers
        @output << reply
        @output << '\n' unless frame.headers
        @output.flush
      end
    rescue IO::Error
      # The host closed its response pipe.
    ensure
      @session.try(&.shutdown)
    end

    private def read_frame : Frame?
      while line = @input.gets
        next if line.blank?
        unless line.matches?(/\AContent-Length:/i)
          return Frame.new(line, false)
        end
        length = line.partition(':')[2].strip.to_i?
        loop do
          header = @input.gets || return
          break if header.empty?
        end
        return Frame.new("", true) unless length && length > 0
        body = IO::Memory.new
        return unless IO.copy(@input, body, length) == length
        return Frame.new(body.to_s, true)
      end
    end

    private def error(id, code, message)
      {jsonrpc: "2.0", id: id, error: {code: code, message: message}}.to_json
    end

    private def respond(body : String) : String?
      return error(nil, -32700, "Parse error") unless body.valid_encoding?
      request = JSON.parse(body).as_h?
      unless request && request["jsonrpc"]? == "2.0" && (method = request["method"]?.try(&.as_s?))
        return error(nil, -32600, "Invalid Request")
      end
      return unless id = request["id"]?
      return if method.starts_with?("notifications/")
      unless id.raw.is_a?(String | Int64 | Float64 | Nil)
        return error(nil, -32600, "Invalid Request")
      end
      params = if raw = request["params"]?
                 raw.as_h? || raise InvalidParams.new("Expected a params object")
               else
                 Params.new
               end
      result = case method
               when "initialize"
                 initialize_result(params)
               when "ping"
                 {} of String => String
               when "resources/list"
                 {resources: [] of String}
               when "prompts/list"
                 {prompts: [] of String}
               when "tools/list"
                 {tools: Schema::TOOLS.map(&.schema)}
               when "tools/call"
                 name, args = Schema.call(params)
                 session = @session ||= Session.new(@root, @lsp, compile: @compile)
                 Tools.new(session).call(name, args) { @frames.closed? }
               else
                 return error(id, -32601, "Method not found")
               end
      {jsonrpc: "2.0", id: id, result: result}.to_json
    rescue JSON::ParseException
      error(nil, -32700, "Parse error")
    rescue ex : InvalidParams
      error(id, -32602, ex.message || "Invalid params")
    rescue ex
      LSP::Log.error(exception: ex) { "MCP request failed" }
      error(id, -32603, "Internal error")
    end

    private def initialize_result(params)
      unless @explicit_root
        root = client_root(params) || Dir.current
        if root != @root
          @session.try(&.shutdown)
          @session = nil
          @root = root
        end
      end
      version = params["protocolVersion"]?.try(&.as_s?)
      {
        protocolVersion: VERSIONS.includes?(version) ? version : "2025-03-26",
        capabilities:    {tools: {listChanged: false}},
        serverInfo:      {name: "marmennill", version: Marmennill::VERSION},
        instructions:    "Crystal code intelligence by symbol or 1-based line and character column. Check the source and analysis header for freshness.",
      }
    end

    private def client_root(params)
      %w(roots workspaceFolders).each do |key|
        params[key]?.try(&.as_a?).try &.each do |item|
          raw = item.as_s? || item.as_h?.try(&.["uri"]?).try(&.as_s?)
          next unless raw && raw.starts_with?("file://")
          uri = URI.parse(raw)
          next unless uri.host.to_s.in?("", "localhost")
          path = Utils.uri_to_path(uri)
          return File.expand_path(path) if Path[path].absolute? && Dir.exists?(path)
        rescue URI::Error | ArgumentError
          next
        end
      end
      nil
    end
  end
end

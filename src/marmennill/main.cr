require "log"
require "lsp/server"
require "./version"
# Load the compiler modules before the ext extensions: ext/compiler.cr
# reopens Crystal compiler classes (Program, Compiler, ...) whose base
# types live in those modules, and a consumer requiring main.cr without
# requires.cr first (e.g. a spec) would otherwise compile the extensions
# against an empty compiler namespace.
require "./requires"
require "./ext/*"
require "./lightweight/*"
require "./mcp/server"
require "./*"

module Marmennill
  # Supported server capabilities.
  SERVER_CAPABILITIES = LSP::ServerCapabilities.new(
    text_document_sync: LSP::TextDocumentSyncKind::Incremental,
    document_formatting_provider: true,
    document_range_formatting_provider: true,
    completion_provider: LSP::CompletionOptions.new(
      trigger_characters: [".", ":", "@", "/", "\""],
    ),
    hover_provider: true,
    definition_provider: true,
    type_definition_provider: true,
    implementation_provider: true,
    references_provider: true,
    rename_provider: LSP::RenameOptions.new(prepare_provider: true),
    document_symbol_provider: true,
    workspace_symbol_provider: true,
    document_highlight_provider: true,
    folding_range_provider: true,
    selection_range_provider: true,
    code_action_provider: LSP::CodeActionOptions.new(code_action_kinds: [LSP::CodeActionKind::QuickFix]),
    inlay_hint_provider: true,
    signature_help_provider: LSP::SignatureHelpOptions.new(
      trigger_characters: ["(", ","],
      retrigger_characters: [","],
    ),
    semantic_tokens_provider: LSP::SemanticTokensOptions.new(
      legend: Marmennill::Lightweight::SemanticTokens.legend,
      full: true,
    ),
  )

  class_property? binary_entrypoint = false

  @@flags_mutex = Mutex.new
  @@default_flags : Array(String)?
  class_getter builtin_types = {} of String => {String?, Bool}

  # Detach the small amount of host metadata needed by source-only queries.
  def self.default_crystal_flags : Array(String)
    @@flags_mutex.synchronize do
      @@default_flags ||= begin
        program = Crystal::Program.new
        program.types.each do |name, builtin|
          builtin_types[name] = {builtin.superclass.try(&.to_s), builtin.is_a?(Crystal::ClassType) && builtin.abstract?}
        end
        program.flags.to_a
      end
    end
  end

  module EnvironmentConfig
    @@path_mutex = Mutex.new
    @@discovered_env : Hash(String, String)?

    # Populate CRYSTAL_PATH and CRYSTAL_LIBRARY_PATH from `crystal env` once
    # whenever unset so portable Crystal distributions ($ORIGIN\src and
    # $ORIGIN\lib on Windows, plus relocatable tarballs) resolve stdlib and
    # native link libraries relative to crystal(.exe) rather than
    # marmennill(.exe) or a standalone spec runner binary.
    def self.ensure_crystal_path! : Nil
      need_path = !ENV["CRYSTAL_PATH"]?.try { |v| !v.empty? }
      need_lib = !ENV["CRYSTAL_LIBRARY_PATH"]?.try { |v| !v.empty? }
      return unless need_path || need_lib

      discovered = @@path_mutex.synchronize do
        @@discovered_env ||= parse_crystal_env_output(crystal_env(defaults: true))
      end
      if need_path && (path = discovered["CRYSTAL_PATH"]?) && !path.empty?
        ENV["CRYSTAL_PATH"] = path unless ENV["CRYSTAL_PATH"]?.try { |v| !v.empty? }
      end
      if need_lib && (lib_path = discovered["CRYSTAL_LIBRARY_PATH"]?) && !lib_path.empty?
        ENV["CRYSTAL_LIBRARY_PATH"] = lib_path unless ENV["CRYSTAL_LIBRARY_PATH"]?.try { |v| !v.empty? }
      end
    end

    # Add the `crystal env` environment variables to the current env.
    def self.run(*, preserve_cache_dir : Bool = false)
      parse_crystal_env_output(crystal_env).each do |k, v|
        next if preserve_cache_dir && k == "CRYSTAL_CACHE_DIR"
        ENV[k] = v
      end
      ENV["CRYSTAL_PATH"] = Crystal::CrystalPath.normalized_path
    end

    # Parses `crystal env` output (bare `KEY=value` lines, values shell-
    # quoted) into an env map. Split on the first `=` only: a value may
    # contain `=` itself (`CRYSTAL_OPTS='-Dfoo=1'`), and a full split would
    # truncate it and leak the opening quote into the imported env — which
    # the next `crystal env` run re-escapes, growing the variable
    # exponentially until subprocess spawning fails with E2BIG.
    def self.parse_crystal_env_output(output : String) : Hash(String, String)
      env = {} of String => String
      output.each_line do |line|
        key, sep, value = line.partition('=')
        next if sep.empty? || key.empty?
        value = unquote_env_value(value)
        if key == "CRYSTAL_PATH" || key == "CRYSTAL_LIBRARY_PATH"
          entries = value.split(Process::PATH_DELIMITER, remove_empty: true)
          entries.uniq! do |entry|
            Path[entry].normalize unless key == "CRYSTAL_PATH" && entry == "lib"
          end
          value = entries.join(Process::PATH_DELIMITER)
        end
        env[key] = value
      end
      env
    end

    # Accept a single value as emitted by Process.quote_posix or
    # Process.quote_windows. Preserve malformed and multi-argument input.
    def self.unquote_env_value(value : String) : String
      if value.starts_with?('\'') && value.ends_with?('\'') && value.bytesize >= 2
        return value.byte_slice(1, value.bytesize - 2).gsub(%q('"'"'), "'")
      end
      return value unless value.includes?('"')

      args = Process.parse_arguments_windows(value)
      return value unless args.size == 1
      decoded = args.first
      encoded = Process.quote_windows(decoded)
      encoded == value || %("#{encoded}") == value ? decoded : value
    rescue ArgumentError
      value
    end

    def self.crystal_executable : String?
      ENV["PATH"]?.try &.split(Process::PATH_DELIMITER).each do |dir|
        next unless Path[dir].absolute?
        if binary = Process.find_executable(File.join(dir, "crystal"))
          return binary
        end
      end
      nil
    end

    private def self.crystal_env(*, defaults : Bool = false)
      return "" unless binary = crystal_executable
      override = {} of String => String?
      if defaults
        override["CRYSTAL_PATH"] = nil
        override["CRYSTAL_LIBRARY_PATH"] = nil
      end
      override["CRYSTAL_CACHE_DIR"] = Dir.tempdir unless ENV["CRYSTAL_CACHE_DIR"]?.try { |dir| Dir.exists?(dir) }
      String.build do |io|
        Process.run(binary, ["env"], env: override, output: io, error: Process::Redirect::Close)
      end
    rescue IO::Error
      ""
    end
  end

  def self.init(*, input : IO = STDIN, output : IO = STDOUT, log_file : IO? = nil, log_level : ::Log::Severity = :info, compile : Bool = true)
    {% if flag?(:win32) %}
      input = Win32NonBlockingStdin.new if input.same?(STDIN)
    {% end %}
    server = LSP::Server.new(input, output, SERVER_CAPABILITIES)
    backend = LSP::Log.backend.not_nil!
    ::Log.setup do |config|
      config.bind(LSP::Log.source, log_level, backend)
      config.bind("*", log_level, ::Log::IOBackend.new(log_file, dispatcher: :sync)) if log_file
    end
    EnvironmentConfig.run
    default_crystal_flags
    Controller.new(server, compile: compile)
  rescue ex
    LSP::Log.error(exception: ex) { %(#{ex.message || "Unknown error during init."}\n#{ex.backtrace.join('\n')}) }
  end
end

require "lsp/base/diagnostic"
require "./utils"

enum Marmennill::CompileOutcome
  CompleteSemantic
  RecoverableSourceErrors
  IncompleteAnalysis
  InternalFailure
  Cancelled
  TimedOut
end

class Marmennill::Diagnostics
  alias DiagnosticsHash = Hash(String, Array(LSP::Diagnostic))

  @diagnostics : DiagnosticsHash = {} of String => Array(LSP::Diagnostic)
  @syntax_diagnostics = Set(LSP::Diagnostic).new
  property outcome : CompileOutcome = CompileOutcome::IncompleteAnalysis

  # Both clean and source-error runs can publish diagnostics.
  def completed? : Bool
    outcome.complete_semantic? || outcome.recoverable_source_errors?
  end

  forward_missing_to(@diagnostics)

  def initialize(@sources : Hash(String, String)? = nil, @clamp_disk : Bool = true)
  end

  def append(diagnostic : LSP::Diagnostic)
    key = Utils.path_to_uri(diagnostic.source.to_s)
    self.init_value(key)
    @diagnostics[key] << diagnostic
  end

  def init_value(key : String) : self
    unless @diagnostics.has_key?(key)
      @diagnostics[key] = [] of LSP::Diagnostic
    end
    self
  end

  def append_from_exception(error : Crystal::ErrorFormat)
    error_stack = Deque(Crystal::ErrorFormat).new

    loop do
      error_stack << error if error.is_a? Crystal::ErrorFormat
      if error.responds_to? :inner
        break unless (error = error.inner)
      else
        break
      end
    end

    related_information = [] of LSP::DiagnosticRelatedInformation

    file_sources = {} of String => {String, Array(String)}?

    error_stack.each_with_index { |err, i|
      bottom_error = i == error_stack.size - 1
      raw_loc = Crystal::Location.new(err.filename, err.line_number || 1, err.column_number)
      origin = Utils.definition_origin(raw_loc)
      orig_name = origin.try(&.filename)
      source_file = orig_name.is_a?(String) ? orig_name : err.true_filename
      raw_line = origin ? origin.line_number : (err.line_number || 1)
      raw_col = origin ? origin.column_number : err.column_number
      line, column, size = clamp_diagnostic_range(source_file, raw_line, raw_col, err.size || 0, file_sources)

      if bottom_error
        diagnostic = LSP::Diagnostic.new(
          line: line,
          column: column,
          size: size,
          message: err.message || "Unknown error.",
          source: source_file,
          related_information: related_information.reverse
        )
        self.append(diagnostic)
        @syntax_diagnostics.add(diagnostic) if err.is_a?(Crystal::SyntaxException)
      else
        range = LSP::Range.new(
          start: LSP::Position.new(line: line - 1, character: column - 1),
          end: LSP::Position.new(line: line - 1, character: column + size - 1),
        )
        related_information << LSP::DiagnosticRelatedInformation.new(
          message: err.message || "Unknown error.",
          location: LSP::Location.new(uri: Utils.path_to_uri(source_file), range: range),
        )
      end
    }
  end

  private def clamp_diagnostic_range(
    file : String,
    line1 : Int32,
    col1 : Int32,
    size : Int32,
    cache : Hash(String, {String, Array(String)}?),
  ) : {Int32, Int32, Int32}
    safe_size = Math.max(0, size)
    cached = if cache.has_key?(file)
               cache[file]
             else
               cache[file] = if src = @sources.try(&.[file]?)
                               {src, src.lines(chomp: false)}
                             elsif @clamp_disk && !file.empty? && !file.includes?('\0') && File.file?(file)
                               begin
                                 content = File.read(file)
                                 {content, content.lines(chomp: false)}
                               rescue File::Error
                                 nil
                               end
                             end
             end
    return {Math.max(1, line1), Math.max(1, col1), safe_size} unless cached

    content, lines = cached
    return {1, 1, 0} if lines.empty?

    line0 = line1 - 1
    if line0 == lines.size && content.ends_with?("\n")
      return {lines.size + 1, 1, 0}
    end

    clamped_line0 = line0.clamp(0, lines.size - 1)
    raw_line = lines[clamped_line0].chomp
    line_len = raw_line.size
    start_char0 = (col1 - 1).clamp(0, line_len)
    end_char0 = (start_char0 + safe_size).clamp(start_char0, line_len)
    start_utf16 = PositionUtils.char_to_utf16_index(raw_line, start_char0)
    end_utf16 = PositionUtils.char_to_utf16_index(raw_line, end_char0)
    {clamped_line0 + 1, start_utf16 + 1, Math.max(0, end_utf16 - start_utf16)}
  end

  def semantic_diagnostics(uri : String) : Array(LSP::Diagnostic)
    @diagnostics[uri].reject { |diagnostic| @syntax_diagnostics.includes?(diagnostic) }
  end

  def publish(server : LSP::Server)
    @diagnostics.each { |uri, diagnostics| self.class.publish(server, uri, diagnostics) }
  end

  def self.publish(server : LSP::Server, uri : String, diagnostics : Array(LSP::Diagnostic), *, version : Int32? = nil)
    server.send(LSP::PublishDiagnosticsNotification.new(
      params: LSP::PublishDiagnosticsParams.new(uri: uri, version: version, diagnostics: diagnostics),
    ))
  end
end

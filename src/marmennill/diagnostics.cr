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
    return unless Utils.diagnostic_path?(diagnostic.source.to_s)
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

  private record Frame, error : Crystal::ErrorFormat, path : String, line : Int32, column : Int32, size : Int32, physical : Bool

  def append_from_exception(error : Crystal::ErrorFormat)
    frames = [] of Frame
    file_sources = {} of String => {String, Array(String)}?
    stack = [] of Crystal::ErrorFormat
    current = error
    while current.is_a?(Crystal::ErrorFormat)
      stack << current
      break unless current.responds_to?(:inner)
      current = current.inner
    end
    stack.each do |error|
      loc = Crystal::Location.new(error.filename, error.line_number || 1, error.column_number)
      if (origin = Utils.definition_origin(loc)) && (path = origin.filename.as?(String)) && Utils.diagnostic_path?(path)
        physical = loc.filename.is_a?(String)
        if (virtual = loc.filename.as?(Crystal::VirtualFile)) && (mapped = literal_location(path, origin, virtual, loc, file_sources))
          origin = mapped
          physical = true
        end
        line, column, size = clamp_diagnostic_range(path, origin.line_number, origin.column_number, error.size || 0, file_sources)
        frames << Frame.new(error, path, line, column, size, physical)
      end
    end

    error = stack.last
    return unless primary = frames.last?
    # Keep the actual cause as the message. An allocation primitive has no
    # location, and a macro can end at a generated, zero-width class frame.
    if primary.error != error || !primary.physical || (error.is_a?(Crystal::MacroRaiseException) && primary.size == 0)
      candidates = frames.select { |f| f.physical && f.size > 0 }
      primary = candidates.reverse_each.find { |f| user_frame?(f.path) } || candidates.first? || primary
    end
    related = frames.reverse_each.compact_map do |frame|
      next if frame == primary
      range = LSP::Range.new(
        start: LSP::Position.new(line: frame.line - 1, character: frame.column - 1),
        end: LSP::Position.new(line: frame.line - 1, character: frame.column + frame.size - 1),
      )
      LSP::DiagnosticRelatedInformation.new(
        message: diagnostic_message(frame.error),
        location: LSP::Location.new(uri: Utils.path_to_uri(frame.path), range: range),
      )
    end.to_a
    diagnostic = LSP::Diagnostic.new(line: primary.line, column: primary.column, size: primary.size,
      message: diagnostic_message(error), source: primary.path, related_information: related)
    append(diagnostic)
    @syntax_diagnostics.add(diagnostic) if error.is_a?(Crystal::SyntaxException)
  end

  private def diagnostic_message(error)
    (error.message || "Unknown error.").delete('\r')
  end

  private def user_frame?(path)
    !Crystal::CrystalPath.expanded_paths(include_lib: false).any? { |dir| path.starts_with?(Utils.directory_prefix(dir)) } &&
      !Path[path].parts.includes?("lib")
  end

  # A literal compile-time branch retains its original line breaks. Only
  # transfer a virtual column if the corresponding physical line agrees.
  private def literal_location(path, origin, virtual, loc, cache)
    return unless virtual.expanded_location.try(&.filename).is_a?(String)
    return unless cached = file_source(path, cache)
    lines = cached[1]
    return unless header = lines[origin.line_number - 1]?
    return unless header.lstrip.starts_with?("{%")
    return unless expanded = virtual.source.lines[loc.line_number - 1]?
    line = origin.line_number + loc.line_number - 1
    return unless lines[line - 1]?.try(&.chomp) == expanded
    Crystal::Location.new(path, line, loc.column_number)
  end

  private def file_source(file, cache)
    return cache[file] if cache.has_key?(file)
    content = @sources.try(&.[file]?)
    content ||= File.read(file) if @clamp_disk && File.file?(file)
    cache[file] = {content, content.lines(chomp: false)} if content
  rescue File::Error
    cache[file] = nil
  end

  private def clamp_diagnostic_range(
    file : String,
    line1 : Int32,
    col1 : Int32,
    size : Int32,
    cache : Hash(String, {String, Array(String)}?),
  ) : {Int32, Int32, Int32}
    safe_size = Math.max(0, size)
    cached = file_source(file, cache)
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
    return if uri.empty? || uri == "file://"
    server.send(LSP::PublishDiagnosticsNotification.new(
      params: LSP::PublishDiagnosticsParams.new(uri: uri, version: version, diagnostics: diagnostics),
    ))
  end
end

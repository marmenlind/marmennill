require "lsp/server"
require "./occurrences"
require "./references"

module Marmennill::Lightweight
  class DocumentHighlight
    def self.highlights(source : String, line_number : Int32, column_number : Int32) : Array(LSP::DocumentHighlight)?
      if found = locals(source, line_number, column_number)
        return found
      end
      uri = Utils.parse_file_uri(File.join(Dir.tempdir, "document.cr"))
      resolved(source, line_number, column_number, uri, nil)
    end

    # Keep lexical requests independent of project loading.
    def self.locals(source : String, line_number : Int32, column_number : Int32)
      Occurrences.at(source, line_number, column_number).try &.occurrences.map do |occurrence|
        highlight(occurrence.range, occurrence.write)
      end
    end

    def self.resolved(source : String, row : Int32, column : Int32, uri : URI, query : Query?) : Array(LSP::DocumentHighlight)?
      lines = source.lines
      line = lines[row]? || return
      span = DocumentFacts.token_span(line, column) || return
      start, finish = span
      return if SourceMask.new(source).comment_or_string?(row, start)
      name = line[start...finish]
      file = Utils.uri_to_path(uri)
      query ||= Index.from_source(source, file).try { |index| Query.new(index) }
      return unless query

      if Resolver.instance_var_name?(name) || Resolver.class_var_name?(name)
        inference = Inference.for(source, row + 1, start + 1, query, filename: file) || return
        owner = inference.current_type_name.try(&.partition('(').first) || return
        collector = References::VarRefCollector.new(file, name, Resolver.class_var_name?(name), Set{owner}, lines)
        inference.ast.try(&.accept(collector))
        writes = (collector.decls + collector.assigns).to_set
        cache = {file => lines}
        items = (collector.uses.to_set | writes).map do |location|
          highlight(location.to_lsp_location(cache).range, writes.includes?(location))
        end.sort_by { |item| {item.range.start.line, item.range.start.character} }
      else
        locations = References.references(source, uri, row, column, query, nil, fallback_files: {file => source}, filename: file)
        items = locations.compact_map do |location|
          highlight(location.range, false) if Utils.uri_to_path(location.uri) == file
        end
      end
      items unless items.empty?
    end

    private def self.highlight(range, write)
      LSP::DocumentHighlight.new(range: range, kind: write ? LSP::DocumentHighlightKind::Write : LSP::DocumentHighlightKind::Read)
    end
  end
end

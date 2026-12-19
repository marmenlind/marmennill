require "uri"
require "./ext/uri"
require "./position_utils"

module Marmennill::Utils
  # Synthesized compiler frames can have no filename. A new editor buffer
  # may not exist on disk yet, so only reject unusable paths.
  def self.diagnostic_path?(path : String) : Bool
    !path.blank? && !path.includes?('\0') && !path.starts_with?("expanded macro: ") && !path.starts_with?('<') && !Dir.exists?(path)
  end

  # A drive is the first path segment, never the URI authority. Keep its
  # colon literal while escaping reserved characters in the rest of the path.
  def self.path_to_uri(path : String) : String
    path = path.gsub('\\', '/')
    if path.matches?(/\A[A-Za-z]:\//)
      "file:///#{path[0, 2]}#{URI.encode_path(path[2..])}"
    else
      "file://#{URI.encode_path(path)}"
    end
  end

  def self.parse_file_uri(path : String) : URI
    URI.parse(path_to_uri(path))
  end

  def self.uri_to_path(uri : URI | String) : String
    uri = URI.parse(uri) if uri.is_a?(String)
    path = uri.decoded_path
    # VS Code can send an escaped colon, so recognize drives after decoding.
    if path.matches?(/\A\/[A-Za-z]:\//)
      path[1..].gsub('/', Path::SEPARATORS.first)
    else
      path
    end
  end

  def self.directory_prefix(path : String) : String
    File.join(path, "")
  end

  def self.path_prefix_at(path : Crystal::Path, cursor_column : Int32?) : Crystal::Path
    return path unless cursor_column && path.names.size > 1
    loc = path.location
    return path unless loc

    col = loc.column_number + (path.global? ? 2 : 0)
    path.names.each_with_index do |seg, idx|
      seg_end = col + seg.size
      if cursor_column < seg_end || cursor_column < seg_end + 2
        return path if idx == path.names.size - 1
        prefix = Crystal::Path.new(path.names[0..idx], global: path.global?)
        prefix.location = loc
        prefix.end_location = Crystal::Location.new(loc.filename, loc.line_number, seg_end - 1)
        return prefix
      end
      col = seg_end + 2
    end
    path
  end

  def self.locations_from_path(path : Crystal::Path, nodes : Array(Crystal::ASTNode), *, cursor_column : Int32? = nil, program : Crystal::Program? = nil) : Array({Crystal::Location, Crystal::Location})?
    target_path = path_prefix_at(path, cursor_column)
    target = self.resolve_path(target_path, nodes, program)
    target.as?(Crystal::Const | Crystal::Type).try &.locations.try &.map do |location|
      end_location = Crystal::Location.new(
        location.filename,
        line_number: location.line_number + 1,
        column_number: 0
      )
      {location, end_location}
    end
  end

  def self.locations_from_union(union : Crystal::Union, nodes : Array(Crystal::ASTNode), *, locations = [] of {Crystal::Location, Crystal::Location}) : Array({Crystal::Location, Crystal::Location})
    union.types.each { |type|
      if type.is_a? Crystal::Path
        locations_from_path(type, nodes).try { |locs|
          locations.concat locs
        }
      elsif type.is_a? Crystal::Union
        self.locations_from_union(type, nodes, locations: locations)
      elsif (location = type.location)
        end_location = type.end_location || location
        locations << {location, end_location}
      end
    }
    locations
  end

  def self.resolve_path(path : Crystal::Path, ast_nodes : Array(Crystal::ASTNode), program : Crystal::Program? = nil)
    resolved_path = path.type? || path.target_const || path.target_type || ast_nodes[..-2]?.try &.reverse_each.reduce(nil) do |_, elt|
      if elt.responds_to?(:resolved_type?)
        typ = elt.resolved_type?
      end

      typ ||= elt.type?

      if (p = (typ.try &.lookup_path(path)))
        break p
      end
    end
    resolved_path ||= program.try(&.lookup_path(path))

    if resolved_path.is_a? Crystal::Type
      resolved_path.instance_type
    else
      resolved_path
    end
  end

  def self.definition_location(start_location : Crystal::Location, end_location : Crystal::Location, lines : Array(String)? = nil) : LSP::Location?
    finish = definition_origin(end_location)
    return unless start = definition_origin(start_location) || finish
    finish = start unless finish && finish.filename == start.filename && finish >= start
    path = File.expand_path(start.filename.as(String))
    lines ||= File.read_lines(path) rescue nil
    first = start.line_number - 1
    last = finish.line_number - 1
    from = start.column_number - 1
    to = finish.column_number
    if lines
      from = PositionUtils.char_to_utf16_index(lines[first]? || "", from)
      to = PositionUtils.char_to_utf16_index(lines[last]? || "", to)
    end
    LSP::Location.new(
      uri: path_to_uri(path),
      range: LSP::Range.new(
        start: LSP::Position.new(line: first, character: from),
        end: LSP::Position.new(line: last, character: to),
      ),
    )
  end

  def self.definition_origin(location : Crystal::Location?) : Crystal::Location?
    case filename = location.try(&.filename)
    when String
      location unless filename.empty?
    when Crystal::VirtualFile
      definition_origin(filename.expanded_location) || definition_origin(filename.macro.location)
    end
  end

  def self.lsp_range_from_node(node : Crystal::ASTNode)
    start_location = node.location
    end_location = node.end_location || start_location
    LSP::Range.new(
      start: LSP::Position.new(
        line: start_location.try(&.line_number.- 1) || 0,
        character: start_location.try(&.column_number.- 1) || 0,
      ),
      end: LSP::Position.new(
        line: end_location.try(&.line_number.- 1) || 0,
        character: end_location.try(&.column_number.- 1) || 0,
      ),
    )
  end

  # Maps a Crystal source location to an LSP position.
  #
  # LSP columns are UTF-16 code units while Crystal columns count characters:
  # they differ on lines holding astral plane characters (emoji, U+10000+).
  # *lines* are the document lines, so callers converting many positions
  # (`semantic tokens`, folding ranges) split the source only once.
  def self.lsp_position(lines : Array(String), location : Crystal::Location) : LSP::Position
    line_index = location.line_number - 1
    LSP::Position.new(
      line: line_index,
      character: PositionUtils.char_to_utf16_index(lines[line_index]? || "", location.column_number - 1),
    )
  end

  # Range spanning from *start_location* to *end_location*.
  def self.lsp_range(lines : Array(String), start_location : Crystal::Location, end_location : Crystal::Location) : LSP::Range
    LSP::Range.new(
      start: lsp_position(lines, start_location),
      end: lsp_position(lines, end_location),
    )
  end

  # Range covering the *size* characters starting at *location* (a name span).
  def self.lsp_range(lines : Array(String), location : Crystal::Location, size : Int32) : LSP::Range
    line_index = location.line_number - 1
    line = lines[line_index]? || ""
    start_column = location.column_number - 1
    LSP::Range.new(
      start: LSP::Position.new(line: line_index, character: PositionUtils.char_to_utf16_index(line, start_column)),
      end: LSP::Position.new(line: line_index, character: PositionUtils.char_to_utf16_index(line, start_column + size)),
    )
  end

  def self.format_parameters(definition)
    String.build { |str| append_parameters(str, definition) }
  end

  private def self.append_parameters(str, d)
    if d.is_a?(Crystal::External) && (fun_def = d.fun_def?)
      str << '(' << Lightweight::Index.foreign_arguments(fun_def).join(", ", &.label) << ')'
      return
    end
    str << '('
    printed_arg = false
    d.args.each_with_index do |arg, i|
      str << ", " if printed_arg
      str << '*' if d.splat_index == i
      str << arg.to_s
      printed_arg = true
    end
    if (double_splat = d.double_splat)
      str << ", " if printed_arg
      str << "**"
      str << double_splat
      printed_arg = true
    end
    if block = d.block_arg
      str << ", " if printed_arg
      str << '&' << block.name
      if restriction = block.restriction
        str << " : " << Lightweight::TypeUtils.unwrap_outer_parens(restriction.to_s)
      end
    end
    str << ')'
  end

  # Format a method definition or macro as valid Crystal declaration syntax.
  def self.format_def(d : Crystal::Def | Crystal::Macro)
    String.build { |str|
      case d.visibility
      when .private?
        str << "private "
      when .protected?
        str << "protected "
      end
      if d.is_a?(Crystal::Def)
        str << "abstract " if d.abstract?
        str << "def "
        str << "self." if d.receiver || d.owner?.try(&.metaclass?)
      else
        str << "macro "
      end
      str << d.name

      if d.args.size > 0 || d.block_arg || d.double_splat
        append_parameters(str, d)
      end
      if d.responds_to?(:return_type) && (return_type = d.return_type)
        str << " : #{return_type}"
      end

      if d.responds_to?(:free_vars) && (free_vars = d.free_vars)
        str << " forall "
        free_vars.join(str, ", ")
      end
    }
  rescue e
    # LSP::Log.error(exception: e) { e.to_s }
    d.to_s
  end
end

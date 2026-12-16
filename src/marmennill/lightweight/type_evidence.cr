require "compiler/crystal/syntax"
require "../utils"
require "./document_facts"
require "./type_utils"

module Marmennill::Lightweight
  # Physical source span containing zero compiler AST / VirtualFile pointers.
  record DetachedSpan,
    file : String,
    start_line : Int32,
    start_col : Int32,
    end_line : Int32,
    end_col : Int32 do
    def self.from_location(location : Crystal::Location?, length : Int32 = 1) : DetachedSpan?
      origin = Utils.definition_origin(location)
      return nil unless origin
      file = origin.filename.as?(String)
      return nil unless file && !file.empty?

      line = origin.line_number - 1
      col = origin.column_number - 1
      span_len = length > 0 ? length : 1
      new(file: file, start_line: line, start_col: col, end_line: line, end_col: col + span_len)
    end

    def self.from_locations(start_loc : Crystal::Location?, end_loc : Crystal::Location? = nil, length : Int32 = 1) : DetachedSpan?
      start_origin = Utils.definition_origin(start_loc)
      end_origin = Utils.definition_origin(end_loc)
      anchor = start_origin || end_origin
      return nil unless anchor
      file = anchor.filename.as?(String)
      return nil unless file && !file.empty?

      if end_origin && end_origin.filename == file && end_origin >= anchor
        new(
          file: file,
          start_line: anchor.line_number - 1,
          start_col: anchor.column_number - 1,
          end_line: end_origin.line_number - 1,
          end_col: end_origin.column_number,
        )
      else
        from_location(anchor, length)
      end
    end

    def to_lsp_location(lines_cache : Hash(String, Array(String))? = nil) : LSP::Location
      lines = lines_cache.try(&.[file]?)
      if lines.nil? && File.file?(file)
        lines = File.read_lines(file, chomp: false) rescue nil
        lines_cache[file] = lines if lines && lines_cache
      end

      s_col = start_col
      e_col = end_col
      if lines
        if s_line = lines[start_line]?
          s_col = PositionUtils.char_to_utf16_index(s_line, start_col)
        end
        if e_line = lines[end_line]?
          e_col = PositionUtils.char_to_utf16_index(e_line, end_col)
        end
      end

      LSP::Location.new(
        uri: Utils.path_to_uri(File.expand_path(file)),
        range: LSP::Range.new(
          start: LSP::Position.new(line: start_line, character: s_col),
          end: LSP::Position.new(line: end_line, character: e_col),
        ),
      )
    end
  end

  enum EvidenceProvenance
    CompiledBody
    DeclarationContract
    CallerWitness
    LocalFlow
    Unknown
  end

  enum SymbolKind
    Type
    Module
    Alias
    Constant
    Method
    Macro
    InstanceVar
    ClassVar
    Local
    Parameter
    Require
  end

  # Serializable, pointer-free canonical identifier for an indexed or lexical symbol.
  record DetachedSymbolId,
    kind : SymbolKind,
    canonical_owner : String,
    name : String,
    name_span : DetachedSpan,
    class_method : Bool = false,
    signature : String = "",
    macro_origin : DetachedSpan? = nil do
    def file
      name_span.file
    end

    def line
      name_span.start_line
    end

    def owner
      canonical_owner
    end

    # Use declaration restrictions, never the inferred argument types of a
    # particular invocation. Return types do not participate in dispatch.
    def self.signature_for(args, double_splat, block_restriction, yields)
      String.build do |io|
        io << '('
        args.each_with_index do |arg, i|
          io << ", " unless i.zero?
          io << '*' if arg.splat
          io << arg.keyword
          io << " : " << arg.restriction if arg.restriction
          io << '=' if arg.optional
        end
        io << ";**" << double_splat.restriction if double_splat
        io << ";&" << block_restriction if yields || block_restriction
        io << ')'
      end
    end

    def self.for_method(method : MethodInfo) : self?
      return id if id = method.declaration_id
      length = method.name_size > 0 ? method.name_size : method.name.size
      span = DetachedSpan.from_locations(method.name_location || method.location, method.name_end_location, length)
      return unless span
      signature = signature_for(method.args, method.double_splat, method.block_restriction, method.yields)
      new(method.macro ? SymbolKind::Macro : SymbolKind::Method, method.original_owner || method.owner,
        method.name, span, method.class_method, signature, method.macro_origin)
    end

    def self.for_def(definition : Crystal::Def, owner : String, class_method : Bool, extraction : SnapshotExtraction? = nil) : self?
      location, length = Lightweight.method_name_origin(definition, extraction)
      return unless span = DetachedSpan.from_location(location || definition.location, length)
      signature = signature_for(Index.arguments_for(definition), definition.double_splat,
        definition.block_arg.try(&.restriction.try(&.to_s)), !!definition.block_arity)
      new(SymbolKind::Method, owner, definition.name, span, class_method, signature, macro_span(definition))
    end

    def self.macro_span(definition) : DetachedSpan?
      if file = definition.location.try(&.filename).as?(Crystal::VirtualFile)
        DetachedSpan.from_location(definition.location, file.macro.name.size)
      end
    end
  end
end

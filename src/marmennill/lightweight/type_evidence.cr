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
        uri: "file://#{URI.encode_path(File.expand_path(file))}",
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
    owner : String,
    name : String,
    class_method : Bool = false,
    signature : String = "",
    file : String = "",
    line : Int32 = 0

  # Structured semantic type representation shared across Hover, Definitions,
  # TypeDefinition, and Reference dispatch.
  record TypeEvidence,
    canonical : String,
    arms : Array(String),
    exact : Bool = true,
    virtual : Bool = false,
    metaclass : Bool = false,
    module_type : Bool = false,
    nilable : Bool = false,
    alias_name : String? = nil,
    provenance : EvidenceProvenance = EvidenceProvenance::Unknown do
    def self.from_type_names(
      raw_types : Array(String),
      *,
      exact_types : Set(String)? = nil,
      provenance : EvidenceProvenance = EvidenceProvenance::LocalFlow,
      alias_name : String? = nil,
      module_type : Bool = false,
    ) : TypeEvidence
      arms = [] of String
      nilable = false
      virtual = false
      metaclass = false
      is_module = module_type

      raw_types.each do |raw|
        TypeUtils.split_top_level(raw.strip, '|').each do |part|
          item = part.strip
          next if item.empty?
          if item.ends_with?('?') && !item.starts_with?("?")
            nilable = true
            item = item.rchop('?')
          end
          if item.ends_with?('+')
            virtual = true
            item = item.rchop('+')
          end
          if item.ends_with?(".class")
            metaclass = true
          elsif item.ends_with?(":Module")
            is_module = true
          end
          nilable = true if item == "Nil" || item == "::Nil"
          arms << item unless arms.includes?(item)
        end
      end

      return unknown if arms.empty?

      exact = if exact_types
                arms.all? { |arm| exact_types.includes?(TypeUtils.lookup_name(arm.rchop(".class").rchop(":Module"))) }
              else
                !virtual
              end

      canonical = arms.join(" | ")
      new(
        canonical: canonical,
        arms: arms,
        exact: exact,
        virtual: virtual,
        metaclass: metaclass,
        module_type: is_module,
        nilable: nilable,
        alias_name: alias_name,
        provenance: provenance,
      )
    end

    def self.unknown : TypeEvidence
      new(
        canonical: "",
        arms: [] of String,
        exact: false,
        provenance: EvidenceProvenance::Unknown,
      )
    end

    def known? : Bool
      !arms.empty? && provenance != EvidenceProvenance::Unknown
    end
  end

  # Unified immutable result of resolving a cursor position.
  #
  # Explicitly distinguishes `selected_declaration: true, value_type: nil`
  # ("selected a real declaration whose value/return type is unknown") from
  # `selected_declaration: false` ("unresolved symbol").
  record ResolvedSymbol,
    symbol_id : DetachedSymbolId,
    role : CursorRole,
    targets : Array(DetachedSpan),
    value_type : TypeEvidence?,
    selected_declaration : Bool,
    provenance : EvidenceProvenance,
    receiver_exact : Bool = true,
    doc : String? = nil
end

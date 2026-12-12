require "compiler/crystal/syntax"
require "digest/sha256"
require "./type_evidence"
require "./index"

module Marmennill::Lightweight
  # Immutable identity of the analysis environment producing resolved edges.
  # Any change to target, flags, require closure, dependency versions,
  # compiler version, or workspace epoch invalidates resolved cross-file edges.
  record AnalysisGeneration,
    target : String,
    flags : Array(String),
    require_closure_hash : String,
    dependency_versions : Hash(String, Int32),
    compiler_version : String,
    epoch : UInt64 do
    def fingerprint : String
      Digest::SHA256.hexdigest do |digest|
        digest.update(target)
        digest.update("\0")
        flags.each do |flag|
          digest.update(flag)
          digest.update("\0")
        end
        digest.update(require_closure_hash)
        digest.update("\0")
        dependency_versions.keys.sort.each do |path|
          digest.update(path)
          digest.update("=")
          digest.update(dependency_versions[path].to_s)
          digest.update("\0")
        end
        digest.update(compiler_version)
        digest.update("\0")
        digest.update(epoch.to_s)
      end
    end
  end

  record LexicalCandidate,
    name : String,
    kind : SymbolKind,
    span : DetachedSpan,
    owner_hint : String? = nil

  # Syntax-derived per-file facts keyed by content hash. Completely independent
  # of any Crystal::Program or cross-file resolution state.
  record FileLexicalFacts,
    file : String,
    content_hash : String,
    declarations : Array(DetachedSymbolId),
    declaration_spans : Array(DetachedSpan),
    candidates : Array(LexicalCandidate) do
    def self.from_source(file : String, source : String, *, ast : Crystal::ASTNode? = nil, syntax_error : Bool = false) : FileLexicalFacts
      content_hash = Digest::SHA256.hexdigest(source)
      declarations = [] of DetachedSymbolId
      declaration_spans = [] of DetachedSpan
      candidates = [] of LexicalCandidate

      unless syntax_error
        begin
          parsed = ast || begin
            parser = Crystal::Parser.new(source)
            parser.filename = file
            parser.wants_doc = false
            parser.parse
          end
          collector = LexicalCollector.new(file, declarations, declaration_spans, candidates)
          parsed.accept(collector)
        rescue Crystal::SyntaxException
        end
      end

      new(
        file: file,
        content_hash: content_hash,
        declarations: declarations,
        declaration_spans: declaration_spans,
        candidates: candidates,
      )
    end

    private class LexicalCollector < Crystal::Visitor
      @namespace_stack = [] of String

      def initialize(
        @file : String,
        @declarations : Array(DetachedSymbolId),
        @declaration_spans : Array(DetachedSpan),
        @candidates : Array(LexicalCandidate),
      )
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::ClassDef
          qualified = qualify(node.name.to_s, node.name.global?)
          kind = node.struct? ? SymbolKind::Type : SymbolKind::Type
          add_decl(DetachedSymbolId.new(kind: kind, owner: parent_owner, name: short_name(qualified), file: @file, line: line_of(node.name_location || node.location)), node.name_location || node.location, node.name.to_s.size)
          @namespace_stack.push(qualified)
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::ModuleDef
          qualified = qualify(node.name.to_s, node.name.global?)
          add_decl(DetachedSymbolId.new(kind: SymbolKind::Module, owner: parent_owner, name: short_name(qualified), file: @file, line: line_of(node.name_location || node.location)), node.name_location || node.location, node.name.to_s.size)
          @namespace_stack.push(qualified)
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::Alias
          qualified = qualify(node.name.to_s, node.name.global?)
          loc = node.name_location || node.name.location || node.location
          add_decl(DetachedSymbolId.new(kind: SymbolKind::Alias, owner: parent_owner, name: short_name(qualified), file: @file, line: line_of(loc)), loc, node.name.to_s.size)
        when Crystal::Def
          owner = @namespace_stack.last? || "::"
          loc = node.name_location || node.location
          add_decl(
            DetachedSymbolId.new(kind: SymbolKind::Method, owner: owner, name: node.name, class_method: !node.receiver.nil?, file: @file, line: line_of(loc)),
            loc,
            node.name.size,
          )
        when Crystal::Assign
          if (target = node.target).is_a?(Crystal::Path)
            qualified = qualify(target.to_s, target.global?)
            add_decl(DetachedSymbolId.new(kind: SymbolKind::Constant, owner: parent_owner, name: short_name(qualified), file: @file, line: line_of(target.location)), target.location, target.to_s.size)
          elsif target.is_a?(Crystal::InstanceVar)
            add_candidate(target.name, SymbolKind::InstanceVar, target.location, target.name.size)
          elsif target.is_a?(Crystal::ClassVar)
            add_candidate(target.name, SymbolKind::ClassVar, target.location, target.name.size)
          end
        when Crystal::TypeDeclaration
          if (var = node.var).is_a?(Crystal::InstanceVar)
            add_decl(DetachedSymbolId.new(kind: SymbolKind::InstanceVar, owner: @namespace_stack.last? || "::", name: var.name, file: @file, line: line_of(var.location)), var.location, var.name.size)
          elsif var.is_a?(Crystal::ClassVar)
            add_decl(DetachedSymbolId.new(kind: SymbolKind::ClassVar, owner: @namespace_stack.last? || "::", name: var.name, file: @file, line: line_of(var.location)), var.location, var.name.size)
          end
        when Crystal::Call
          add_candidate(node.name, SymbolKind::Method, node.name_location || node.location, node.name.size)
        when Crystal::Path
          add_candidate(node.to_s, SymbolKind::Type, node.location, node.to_s.size)
        when Crystal::InstanceVar
          add_candidate(node.name, SymbolKind::InstanceVar, node.location, node.name.size)
        when Crystal::ClassVar
          add_candidate(node.name, SymbolKind::ClassVar, node.location, node.name.size)
        end
        true
      end

      private def add_decl(sym : DetachedSymbolId, loc : Crystal::Location?, length : Int32)
        return unless span = span_for(loc, length)
        @declarations << sym
        @declaration_spans << span
      end

      private def add_candidate(name : String, kind : SymbolKind, loc : Crystal::Location?, length : Int32)
        return unless span = span_for(loc, length)
        @candidates << LexicalCandidate.new(name: name, kind: kind, span: span, owner_hint: @namespace_stack.last?)
      end

      private def span_for(loc : Crystal::Location?, length : Int32) : DetachedSpan?
        return nil unless loc
        DetachedSpan.new(
          file: @file,
          start_line: loc.line_number - 1,
          start_col: loc.column_number - 1,
          end_line: loc.line_number - 1,
          end_col: loc.column_number - 1 + (length > 0 ? length : 1),
        )
      end

      private def line_of(loc : Crystal::Location?) : Int32
        loc ? loc.line_number - 1 : 0
      end

      private def parent_owner : String
        @namespace_stack.last? || "::"
      end

      private def short_name(full : String) : String
        full.rpartition("::").last
      end

      private def qualify(name : String, global : Bool) : String
        return name.lchop("::") if global
        if parent = @namespace_stack.last?
          "#{parent}::#{name}"
        else
          name
        end
      end
    end
  end

  record ResolvedEdge,
    from_file : String,
    from_span : DetachedSpan,
    target : DetachedSymbolId,
    receiver_exact : Bool = true

  # Pointer-free snapshot bridging compiler/index snapshots, per-file lexical
  # edits, and generation-scoped resolved cross-file edges. Supports deterministic
  # binary serialization so Gate 4/5 and out-of-process workers share one contract.
  class DetachedSnapshot
    MAGIC = "MSNP\x01".to_slice

    getter generation : AnalysisGeneration
    getter symbols : Hash(DetachedSymbolId, Array(DetachedSpan))
    getter file_facts : Hash(String, FileLexicalFacts)
    getter resolved_edges : Array(ResolvedEdge)

    def initialize(
      @generation : AnalysisGeneration,
      @symbols : Hash(DetachedSymbolId, Array(DetachedSpan)) = {} of DetachedSymbolId => Array(DetachedSpan),
      @file_facts : Hash(String, FileLexicalFacts) = {} of String => FileLexicalFacts,
      @resolved_edges : Array(ResolvedEdge) = [] of ResolvedEdge,
    )
    end

    def self.from_index(
      generation : AnalysisGeneration,
      index : Index,
      existing_file_facts : Hash(String, FileLexicalFacts)? = nil,
    ) : DetachedSnapshot
      symbols = {} of DetachedSymbolId => Array(DetachedSpan)

      index.types.each do |full_name, type_info|
        kind = case type_info.kind
               when TypeKind::Module   then SymbolKind::Module
               when TypeKind::Alias    then SymbolKind::Alias
               when TypeKind::Constant then SymbolKind::Constant
               else                         SymbolKind::Type
               end
        owner = full_name.includes?("::") ? full_name.rpartition("::").first : "::"
        short = full_name.partition('(').first.rpartition("::").last
        name_size = short.size

        type_spans = type_info.declaration_locations.compact_map do |entry|
          DetachedSpan.from_locations(entry.name_location || entry.location, entry.name_end_location, name_size)
        end
        if type_spans.empty?
          if fallback = DetachedSpan.from_location(type_info.name_location || type_info.location, name_size)
            type_spans << fallback
          end
        end
        unless type_spans.empty?
          sym_id = DetachedSymbolId.new(kind: kind, owner: owner, name: short, file: type_spans.first.file, line: type_spans.first.start_line)
          symbols[sym_id] = type_spans
        end

        type_info.methods.each do |method|
          loc = method.name_location || method.location
          len = method.name_size > 0 ? method.name_size : method.name.size
          next unless span = DetachedSpan.from_location(loc, len)
          m_id = DetachedSymbolId.new(
            kind: method.macro ? SymbolKind::Macro : SymbolKind::Method,
            owner: method.owner,
            name: method.name,
            class_method: method.class_method,
            file: span.file,
            line: span.start_line,
          )
          (symbols[m_id] ||= [] of DetachedSpan) << span
        end
      end

      index.top_level_methods.each do |method|
        loc = method.name_location || method.location
        len = method.name_size > 0 ? method.name_size : method.name.size
        next unless span = DetachedSpan.from_location(loc, len)
        m_id = DetachedSymbolId.new(
          kind: method.macro ? SymbolKind::Macro : SymbolKind::Method,
          owner: "::",
          name: method.name,
          class_method: method.class_method,
          file: span.file,
          line: span.start_line,
        )
        (symbols[m_id] ||= [] of DetachedSpan) << span
      end

      facts = existing_file_facts ? existing_file_facts.dup : {} of String => FileLexicalFacts
      new(generation: generation, symbols: symbols, file_facts: facts)
    end

    def replace_file_facts(file : String, source : String, *, ast : Crystal::ASTNode? = nil, syntax_error : Bool = false) : Bool
      new_hash = Digest::SHA256.hexdigest(source)
      if existing = @file_facts[file]?
        return false if existing.content_hash == new_hash
      end
      @file_facts[file] = FileLexicalFacts.from_source(file, source, ast: ast, syntax_error: syntax_error)
      true
    end

    def remove_file_facts(file : String) : Bool
      !@file_facts.delete(file).nil?
    end

    def invalidate_resolved_edges_if_stale(current : AnalysisGeneration) : Bool
      return false if @generation == current
      had_edges = !@resolved_edges.empty?
      @resolved_edges.clear
      @generation = current
      had_edges
    end

    def serialized_byte_size : Int32
      io = IO::Memory.new
      serialize(io)
      io.size
    end

    def serialize(io : IO) : Nil
      io.write(MAGIC)
      write_string(io, @generation.target)
      write_string_array(io, @generation.flags)
      write_string(io, @generation.require_closure_hash)
      write_int32(io, @generation.dependency_versions.size)
      @generation.dependency_versions.each do |k, v|
        write_string(io, k)
        write_int32(io, v)
      end
      write_string(io, @generation.compiler_version)
      write_uint64(io, @generation.epoch)

      write_int32(io, @symbols.size)
      @symbols.each do |sym, spans|
        write_symbol_id(io, sym)
        write_int32(io, spans.size)
        spans.each { |span| write_span(io, span) }
      end

      write_int32(io, @file_facts.size)
      @file_facts.each do |file, fact|
        write_string(io, file)
        write_string(io, fact.content_hash)
        write_int32(io, fact.declarations.size)
        fact.declarations.each { |sym| write_symbol_id(io, sym) }
        write_int32(io, fact.declaration_spans.size)
        fact.declaration_spans.each { |span| write_span(io, span) }
        write_int32(io, fact.candidates.size)
        fact.candidates.each do |cand|
          write_string(io, cand.name)
          io.write_byte(cand.kind.value.to_u8)
          write_span(io, cand.span)
          write_opt_string(io, cand.owner_hint)
        end
      end

      write_int32(io, @resolved_edges.size)
      @resolved_edges.each do |edge|
        write_string(io, edge.from_file)
        write_span(io, edge.from_span)
        write_symbol_id(io, edge.target)
        io.write_byte(edge.receiver_exact ? 1_u8 : 0_u8)
      end
    end

    def self.deserialize(io : IO) : DetachedSnapshot
      header = Bytes.new(MAGIC.size)
      read = io.read_fully?(header)
      raise ArgumentError.new("Invalid detached snapshot header") unless read == MAGIC.size && header == MAGIC

      target = read_string(io)
      flags = read_string_array(io)
      closure_hash = read_string(io)
      dep_count = read_int32(io)
      dep_versions = {} of String => Int32
      dep_count.times do
        k = read_string(io)
        v = read_int32(io)
        dep_versions[k] = v
      end
      compiler_version = read_string(io)
      epoch = read_uint64(io)
      generation = AnalysisGeneration.new(target, flags, closure_hash, dep_versions, compiler_version, epoch)

      sym_count = read_int32(io)
      symbols = {} of DetachedSymbolId => Array(DetachedSpan)
      sym_count.times do
        sym = read_symbol_id(io)
        span_count = read_int32(io)
        spans = Array(DetachedSpan).new(span_count) { read_span(io) }
        symbols[sym] = spans
      end

      fact_count = read_int32(io)
      file_facts = {} of String => FileLexicalFacts
      fact_count.times do
        file = read_string(io)
        content_hash = read_string(io)
        decl_count = read_int32(io)
        declarations = Array(DetachedSymbolId).new(decl_count) { read_symbol_id(io) }
        decl_span_count = read_int32(io)
        decl_spans = Array(DetachedSpan).new(decl_span_count) { read_span(io) }
        cand_count = read_int32(io)
        candidates = Array(LexicalCandidate).new(cand_count) do
          cname = read_string(io)
          ckind = SymbolKind.from_value(read_u8(io).to_i32)
          cspan = read_span(io)
          chint = read_opt_string(io)
          LexicalCandidate.new(cname, ckind, cspan, chint)
        end
        file_facts[file] = FileLexicalFacts.new(file, content_hash, declarations, decl_spans, candidates)
      end

      edge_count = read_int32(io)
      resolved_edges = Array(ResolvedEdge).new(edge_count) do
        from_file = read_string(io)
        from_span = read_span(io)
        t_sym = read_symbol_id(io)
        exact = read_u8(io) != 0_u8
        ResolvedEdge.new(from_file, from_span, t_sym, exact)
      end

      new(generation, symbols, file_facts, resolved_edges)
    end

    private def write_int32(io : IO, value : Int32) : Nil
      io.write_bytes(value, IO::ByteFormat::LittleEndian)
    end

    private def write_uint64(io : IO, value : UInt64) : Nil
      io.write_bytes(value, IO::ByteFormat::LittleEndian)
    end

    private def write_string(io : IO, value : String) : Nil
      bytes = value.to_slice
      write_int32(io, bytes.size)
      io.write(bytes)
    end

    private def write_opt_string(io : IO, value : String?) : Nil
      if value
        io.write_byte(1_u8)
        write_string(io, value)
      else
        io.write_byte(0_u8)
      end
    end

    private def write_string_array(io : IO, values : Array(String)) : Nil
      write_int32(io, values.size)
      values.each { |v| write_string(io, v) }
    end

    private def write_span(io : IO, span : DetachedSpan) : Nil
      write_string(io, span.file)
      write_int32(io, span.start_line)
      write_int32(io, span.start_col)
      write_int32(io, span.end_line)
      write_int32(io, span.end_col)
    end

    private def write_symbol_id(io : IO, sym : DetachedSymbolId) : Nil
      io.write_byte(sym.kind.value.to_u8)
      write_string(io, sym.owner)
      write_string(io, sym.name)
      io.write_byte(sym.class_method ? 1_u8 : 0_u8)
      write_string(io, sym.signature)
      write_string(io, sym.file)
      write_int32(io, sym.line)
    end

    private def self.read_u8(io : IO) : UInt8
      io.read_byte || raise ArgumentError.new("Unexpected EOF in detached snapshot")
    end

    private def self.read_int32(io : IO) : Int32
      io.read_bytes(Int32, IO::ByteFormat::LittleEndian)
    end

    private def self.read_uint64(io : IO) : UInt64
      io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
    end

    private def self.read_string(io : IO) : String
      size = read_int32(io)
      raise ArgumentError.new("Negative string length in detached snapshot") if size < 0
      bytes = Bytes.new(size)
      io.read_fully(bytes)
      String.new(bytes)
    end

    private def self.read_opt_string(io : IO) : String?
      read_u8(io) == 0_u8 ? nil : read_string(io)
    end

    private def self.read_string_array(io : IO) : Array(String)
      count = read_int32(io)
      Array(String).new(count) { read_string(io) }
    end

    private def self.read_span(io : IO) : DetachedSpan
      DetachedSpan.new(
        file: read_string(io),
        start_line: read_int32(io),
        start_col: read_int32(io),
        end_line: read_int32(io),
        end_col: read_int32(io),
      )
    end

    private def self.read_symbol_id(io : IO) : DetachedSymbolId
      DetachedSymbolId.new(
        kind: SymbolKind.from_value(read_u8(io).to_i32),
        owner: read_string(io),
        name: read_string(io),
        class_method: read_u8(io) != 0_u8,
        signature: read_string(io),
        file: read_string(io),
        line: read_int32(io),
      )
    end
  end
end

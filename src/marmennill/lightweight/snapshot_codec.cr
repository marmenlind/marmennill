require "./project_snapshot"

module Marmennill::Lightweight::SnapshotCodec
  class CancelledError < Exception
  end

  # Versioned, little-endian binary format. Collection counts, byte lengths
  # and references into the shared UTF-8 pool are all UInt32. Derived lookup
  # caches are rebuilt, never serialized. Changes to field order or types
  # require a schema bump.
  MAGIC  = "MPRJ\x01"
  FORMAT = IO::ByteFormat::LittleEndian
  record Table, count : Int32, bytes : Int64
  record Stats, tables : Hash(String, Table) do
    def total_bytes
      tables.values.sum(&.bytes)
    end
  end

  class Writer
    @pool : IO::Memory
    @offsets : Hash(String, UInt32)
    @data : IO::Memory
    @tables = {} of String => Table

    def initialize(pool_capacity : Int32 = 1024, data_capacity : Int32 = 4096, string_capacity : Int32 = 64)
      @pool = IO::Memory.new(pool_capacity)
      @offsets = Hash(String, UInt32).new(initial_capacity: string_capacity)
      @data = IO::Memory.new(data_capacity)
    end

    def table(name, count, &)
      start = @data.pos
      yield
      @tables[name] = Table.new(count, @data.pos - start)
    end

    def finish(io : IO?) : Stats
      io.try do |output|
        output << MAGIC
        output.write_bytes(@pool.size.to_u32, FORMAT)
        output.write(@pool.to_slice)
        output.write(@data.to_slice)
      end
      @tables["header"] = Table.new(1, MAGIC.bytesize.to_i64 + 4)
      @tables["strings"] = Table.new(@offsets.size, @pool.size.to_i64)
      Stats.new(@tables)
    end

    def write(value : T, type : T.class) : Nil forall T
      {% if T.nilable? %}
        write(!value.nil?, Bool)
        write(value.not_nil!, {{T.union_types.reject { |t| t == Nil }.first}}) unless value.nil?
      {% elsif T == Bytes %}
        raise ArgumentError.new("Expected SHA-256") unless value.size == 32
        @data.write(value)
      {% elsif T == Bool %}
        @data.write_byte(value ? 1_u8 : 0_u8)
      {% elsif T == String %}
        idx = @offsets[value] ||= begin
          id = @offsets.size.to_u32
          @pool.write_bytes(value.bytesize.to_u32, FORMAT)
          @pool << value
          id
        end
        write(idx, UInt32)
      {% elsif T <= Int %}
        @data.write_bytes(value, FORMAT)
      {% elsif T < Enum %}
        write(value.value.to_u8, UInt8)
      {% elsif T == Crystal::Location %}
        write(value.filename.as(String?), String?)
        write(value.line_number, Int32)
        write(value.column_number, Int32)
      {% elsif T < Array || T < Set %}
        write(value.size.to_u32, UInt32)
        value.each { |item| write(item, {{T.type_vars[0]}}) }
      {% elsif T < Hash %}
        write(value.size.to_u32, UInt32)
        value.each do |key, item|
          write(key, {{T.type_vars[0]}})
          write(item, {{T.type_vars[1]}})
        end
      {% elsif T < Tuple %}
        {% for member, i in T.type_vars %}
          write(value[{{i}}], {{member}})
        {% end %}
      {% else %}
        value.write_snapshot(self)
      {% end %}
    end
  end

  class Reader
    MAX_STRING_POOL_BYTES = 32_u32 * 1024 * 1024
    MAX_STRING_COUNT      = 2_000_000_u32
    MAX_COLLECTION_ITEMS  = 2_000_000_u32

    private def count
      n = read(UInt32)
      raise ArgumentError.new("Snapshot collection too large") if n > MAX_COLLECTION_ITEMS
      n.to_i
    end

    @strings = [] of String
    @yield_countdown = 1024_i32

    private def cooperative_tick : Nil
      @yield_countdown -= 1
      return if @yield_countdown > 0
      @yield_countdown = 1024_i32
      raise CancelledError.new if @cancel.try(&.closed?)
      Fiber.yield
    end

    def initialize(@io : IO, @cancel : Channel(Nil)? = nil)
      raise ArgumentError.new("Invalid project snapshot header") unless @io.read_string(MAGIC.bytesize) == MAGIC
      size = read(UInt32)
      raise ArgumentError.new("Snapshot pool too large") if size > MAX_STRING_POOL_BYTES
      offset = 0_u32
      while offset < size
        raise ArgumentError.new("Invalid snapshot pool") if @strings.size >= MAX_STRING_COUNT || size - offset < 4
        length = read(UInt32)
        raise ArgumentError.new("Invalid string pool length") if length > size - offset - 4
        @strings << @io.read_string(length.to_i)
        offset += 4_u32 + length
        cooperative_tick
      end
    end

    def read(type : T.class) : T forall T
      {% if T.nilable? %}
        read({{T.union_types.reject { |t| t == Nil }.first}}) if read(Bool)
      {% elsif T == Bytes %}
        Bytes.new(32).tap { |digest| @io.read_fully(digest) }
      {% elsif T == Bool %}
        case read(UInt8)
        when 0 then false
        when 1 then true
        else        raise ArgumentError.new("Invalid snapshot flag")
        end
      {% elsif T == String %}
        idx = read(UInt32)
        raise ArgumentError.new("Invalid string index") if idx >= @strings.size
        @strings[idx]
      {% elsif T <= Int %}
        @io.read_bytes(T, FORMAT)
      {% elsif T < Enum %}
        T.from_value(read(UInt8).to_i)
      {% elsif T == Crystal::Location %}
        Crystal::Location.new(read(String?), read(Int32), read(Int32))
      {% elsif T < Array %}
        T.new(count) do
          cooperative_tick
          read({{T.type_vars[0]}})
        end
      {% elsif T < Set %}
        n = count
        T.new(initial_capacity: Math.min(n, 65_536)).tap do |set|
          n.times do
            cooperative_tick
            set << read({{T.type_vars[0]}})
          end
        end
      {% elsif T < Hash %}
        n = count
        T.new(initial_capacity: Math.min(n, 65_536)).tap do |map|
          n.times do
            cooperative_tick
            key = read({{T.type_vars[0]}})
            map[key] = read({{T.type_vars[1]}})
          end
        end
      {% elsif T < Tuple %}
        { {% for member in T.type_vars %} read({{member}}), {% end %} }
      {% else %}
        T.read_snapshot(self)
      {% end %}
    end
  end

  # Use the same typed field sequence in both directions. In particular,
  # MethodInfo has a different constructor order from its getter order.
  module Value
    def write_snapshot(writer)
      {% for field in @type.instance_vars %}
        writer.write(@{{field.name}}, {{field.type}})
      {% end %}
    end

    macro included
      {% verbatim do %}
    def self.read_snapshot(reader)
      new(**{{ ("{" + @type.instance_vars.map { |field| "#{field.name}: reader.read(#{field.type})" }.join(", ") + "}").id }})
    end
      {% end %}
    end
  end

  # Stateful tables also contain caches and compiler-only builder scratch.
  # Explicitly enumerate just their published data.
  macro fields(*fields)
    def write_snapshot(writer)
      {% for field in fields %}
        writer.write(@{{field.id}}, typeof(@{{field.id}}))
      {% end %}
    end

    def initialize(reader : Marmennill::Lightweight::SnapshotCodec::Reader)
      {% for field in fields %}
        @{{field.id}} = reader.read(typeof(@{{field.id}}))
      {% end %}
    end

    def self.read_snapshot(reader)
      new(reader)
    end
  end
end

module Marmennill::Lightweight
  {% for name in [AnalysisGeneration, ArgInfo, TypeLocation, IvarInitializer, DetachedSymbolId,
                  DetachedSpan, FileLexicalFacts, LexicalCandidate, ResolvedEdge, MethodSite, MethodContract,
                  CompiledSiteIndex::Span, CompiledSiteIndex::Site, CompiledSiteIndex::Variant,
                  CompiledSiteIndex::TypeFact, CompiledSiteIndex::Binding, CompiledSiteIndex::Scope,
                  Marmennill::DiagnosticStore::DocumentVersion] %}
    struct ::{{name}}
      include Marmennill::Lightweight::SnapshotCodec::Value
    end
  {% end %}

  class MethodInfo
    include SnapshotCodec::Value
  end

  class TypeInfo
    SnapshotCodec.fields(name, kind, doc, location, name_location, methods, subtypes, superclass,
      parent_types, extended_modules, declaration_locations, ivars, class_vars, declared_ivars,
      shorthand_ivars, ivar_initializers, unverified_ivars, constant_factory, abstract_type,
      delegates, forward_missing_to)
  end

  class Index
    def initialize
    end

    SnapshotCodec.fields(source_files, compiled_files, imports, types, top_level_methods, macro_sources)
  end

  class SummaryType
    SnapshotCodec.fields(name, methods, method_contracts, instance_vars, class_vars)
  end

  class Summary::MethodBody
    def initialize
    end

    SnapshotCodec.fields(arguments, virtual_arguments, fields, bindings)
  end

  class Summary
    def initialize
    end

    SnapshotCodec.fields(types, method_bodies)
  end

  class CompiledSiteIndex
    SnapshotCodec.fields(strings, files, types, sites, variants, scopes)
  end

  class ProjectSnapshot
    def serialize(io : IO) : Nil
      encode(io)
    end

    def serialized_stats : SnapshotCodec::Stats
      encode(nil)
    end

    private def encode(io)
      writer = if @generation.mode.full_semantic?
                 SnapshotCodec::Writer.new(pool_capacity: 2 * 1024 * 1024, data_capacity: 12 * 1024 * 1024, string_capacity: 32_768)
               else
                 SnapshotCodec::Writer.new(pool_capacity: 512 * 1024, data_capacity: 2 * 1024 * 1024, string_capacity: 8_192)
               end
      writer.table("generation", 1) do
        writer.write(@id, UInt64)
        writer.write(@generation, AnalysisGeneration)
        writer.write(@search_paths, typeof(@search_paths))
        writer.write(@doc_versions, typeof(@doc_versions))
      end
      writer.table("dependencies", @dependencies.size) do
        writer.write(@dependencies, typeof(@dependencies))
        writer.write(@compiled_requires, typeof(@compiled_requires))
        writer.write(@resolutions, Resolutions)
      end
      writer.table("index", @index.types.size) { writer.write(@index, Index) }
      writer.table("summary", @summary.types.size) { writer.write(@summary, Summary) }
      writer.table("compiled_sites", @compiled_sites.size) { writer.write(@compiled_sites, CompiledSiteIndex) }
      writer.table("call_diagnostics", 1) { writer.write(@call_diagnostics, ProjectCallDiagnostics) }
      symbols = @detached_snapshot.symbols
      facts = @detached_snapshot.file_facts
      edges = @detached_snapshot.resolved_edges
      writer.table("symbols", symbols.size) { writer.write(symbols, typeof(symbols)) }
      writer.table("file_facts", facts.size) { writer.write(facts, typeof(facts)) }
      writer.table("resolved_edges", edges.size) { writer.write(edges, typeof(edges)) }
      compiled = @compiled_edges
      writer.table("compiled_edges", compiled.try(&.edges.size) || 0) do
        writer.write(!compiled.nil?, Bool)
        if compiled
          writer.write(compiled.source_digests, Hash(String, String))
          # Both views normally use one set of resolved edges.
          different = compiled.edges != edges
          writer.write(different, Bool)
          writer.write(compiled.edges, typeof(edges)) if different
        end
      end
      writer.finish(io)
    end

    def self.deserialize(
      io : IO,
      *,
      cancel : Channel(Nil)? = nil,
      override_id : UInt64? = nil,
      override_epoch : UInt64? = nil,
      clear_doc_versions : Bool = false,
    ) : self
      reader = SnapshotCodec::Reader.new(io, cancel)
      stored_id = reader.read(UInt64)
      id = override_id || stored_id
      generation = reader.read(AnalysisGeneration)
      generation = generation.copy_with(epoch: override_epoch) if override_epoch
      paths = reader.read(Array(String))
      docs = reader.read(Hash(String, DiagnosticStore::DocumentVersion))
      if clear_doc_versions
        docs.clear
        generation = generation.copy_with(dependency_versions: {} of String => Int32)
      end
      dependencies = reader.read(Set(String))
      imports = reader.read(Hash(String, Array(String)))
      resolutions = reader.read(Resolutions)
      index = reader.read(Index)
      index.prepare_lookup_tables
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      index.prepare_method_lookup
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      summary = reader.read(Summary)
      summary.prepare_lookup_tables
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      summary.types.each_value.with_index do |t, i|
        t.prepare_method_lookup
        if (i & 255) == 255
          raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
          Fiber.yield
        end
      end
      sites = reader.read(CompiledSiteIndex)
      calls = reader.read(ProjectCallDiagnostics)
      symbols = reader.read(Hash(DetachedSymbolId, Array(DetachedSpan)))
      facts = reader.read(Hash(String, FileLexicalFacts))
      edges = reader.read(Array(ResolvedEdge))
      detached = DetachedSnapshot.new(generation, symbols, facts, edges)
      if reader.read(Bool)
        sources = reader.read(Hash(String, String))
        compiled = ReferenceIndex::CompiledEdges.new(reader.read(Bool) ? reader.read(Array(ResolvedEdge)) : edges, sources)
      end
      raise ArgumentError.new("Trailing snapshot data") if io.is_a?(IO::Memory) && io.pos != io.size
      new(generation, dependencies, imports, index, summary, calls, detached, compiled, id, sites, paths, docs, resolutions)
    end
  end
end

class Marmennill::ProjectCallDiagnostics
  struct Declaration
    include Marmennill::Lightweight::SnapshotCodec::Value
  end

  Marmennill::Lightweight::SnapshotCodec.fields(methods, global_defs, inherited_defs, private_defs,
    macros, private_types, no_number_autocast, top_level_hooks)
end

require "../snapshot_issue"
require "./project_snapshot"

module Marmennill::Lightweight::SnapshotCodec
  class CancelledError < Exception
  end

  # Versioned, little-endian binary format. Collection counts, byte lengths
  # and references into the shared UTF-8 pool are all UInt32. Derived lookup
  # caches are rebuilt, never serialized. Changes to field order or types
  # require a schema bump.
  VERSION        = 6_u8
  MAGIC          = "MPRJ#{VERSION.chr}"
  DEFAULT_BUDGET = SnapshotLimits::DEFAULT_MB.to_i64 * SnapshotLimits::MIB
  FORMAT         = IO::ByteFormat::LittleEndian
  record Table, count : Int32, bytes : Int64
  record Stats, tables : Hash(String, Table), body_seeds : BodySeeds? do
    def total_bytes
      tables.values.sum(&.bytes)
    end
  end

  class Writer
    @offsets : Hash(String, UInt32)
    @data : IO::Memory
    @tables = {} of String => Table
    @pool_size = 0_i64
    @data_size = 0_i64
    @seed_info : BodySeeds?
    @pool_count : Int32?
    @count_limit : Int64

    def initialize(data_capacity : Int32 = 4096, string_capacity : Int32 = 64, *,
                   @budget : Int64 = DEFAULT_BUDGET, @code = "snapshot_too_large", @stage = "worker_encode")
      @offsets = Hash(String, UInt32).new(initial_capacity: string_capacity)
      @data = IO::Memory.new(Math.min(data_capacity, @budget).to_i)
      @count_limit = SnapshotLimits.count_limit(@budget)
    end

    def table(name, count, &)
      start = @data_size
      yield
      @tables[name] = Table.new(count, @data_size - start)
    end

    def size
      9_i64 + @pool_size + @data_size
    end

    private def check_size(bytes)
      raise SnapshotError.new(SnapshotIssue.size(@code, @stage, bytes, @budget)) if bytes > @budget
    end

    # Continue counting past the budget without growing the output buffer.
    # Pool strings are already owned by the index and emitted only at finish.
    @[AlwaysInline]
    private def reserve(n)
      @data_size += n
      size <= @budget
    end

    def write_count(n)
      check_count(n)
      write(n.to_u32, UInt32)
    end

    private def check_count(n)
      if n > @count_limit
        raise SnapshotError.new(SnapshotIssue.new("collection_too_large", @stage,
          "Snapshot collection has #{n} items, limit #{@count_limit}."))
      end
    end

    # Last table only. Roll back both the data cursor and the visible prefix
    # of the ordered pool, so omitted spellings cost no space on the wire.
    def seeds(families, capped, disabled)
      base = size + 4
      check_size(base)
      pool_size, pool_count, start = @pool_size, @offsets.size, @data_size
      n = families.size
      table("body_seeds", n) { write(families, typeof(families)) }
      extra = size - base
      omitted = size > @budget
      if omitted
        @pool_size, @pool_count, @data_size = pool_size, pool_count, start
        @data.pos = start
        table("body_seeds", 0) { write_count(0) }
      end
      status = if disabled
                 "disabled"
               elsif omitted
                 "omitted_size_limit"
               elsif capped > 0
                 "capped"
               elsif n == 0
                 "empty"
               else
                 "included"
               end
      @seed_info = BodySeeds.new(status, n, omitted ? 0 : n, capped, omitted ? n : 0,
        omitted ? 0 : families.sum { |_, family| family.size }, extra)
    end

    def finish(io : IO?) : Stats
      check_size(size)
      count = @pool_count || @offsets.size
      check_count(count)
      io.try do |output|
        output << MAGIC
        output.write_bytes(@pool_size.to_u32, FORMAT)
        @offsets.each do |string, id|
          break if id >= count
          output.write_bytes(string.bytesize.to_u32, FORMAT)
          output << string
        end
        output.write(@data.to_slice[0, @data_size.to_i])
      end
      @tables["header"] = Table.new(1, 9_i64)
      @tables["strings"] = Table.new(count, @pool_size)
      Stats.new(@tables, @seed_info)
    end

    def write(value : T, type : T.class) : Nil forall T
      {% if T.nilable? %}
        write(!value.nil?, Bool)
        write(value.not_nil!, {{T.union_types.reject { |t| t == Nil }.first}}) unless value.nil?
      {% elsif T == Bytes %}
        raise ArgumentError.new("Expected SHA-256") unless value.size == 32
        @data.write(value) if reserve(32)
      {% elsif T == Bool %}
        @data.write_byte(value ? 1_u8 : 0_u8) if reserve(1)
      {% elsif T == String %}
        idx = @offsets[value] ||= begin
          id = @offsets.size.to_u32
          @pool_size += 4_i64 + value.bytesize
          id
        end
        write(idx, UInt32)
      {% elsif T <= Int %}
        @data.write_bytes(value, FORMAT) if reserve(sizeof(T))
      {% elsif T < Enum %}
        write(value.value.to_u8, UInt8)
      {% elsif T == Crystal::Location %}
        write(value.filename.as(String?), String?)
        write(value.line_number, Int32)
        write(value.column_number, Int32)
      {% elsif T < Array || T < Set %}
        write_count(value.size)
        value.each { |item| write(item, {{T.type_vars[0]}}) }
      {% elsif T < Hash %}
        write_count(value.size)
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

  # A disk entry owns its buffer and string pool. Keep validated portions
  # of that buffer for infrequently used tables. Never share a cursor or
  # carry the startup cancellation token into subsequent requests.
  private class TableSlice(T) < Deferred(T)
    def initialize(@bytes : Bytes, @strings : Array(String), @version : UInt8, @budget : Int64)
    end

    protected def decode : T
      reader = Reader.new(@bytes, @strings, @version, @budget)
      value = reader.read(T)
      reader.finish("Trailing snapshot table data")
      value.prepare_method_lookup if value.responds_to?(:prepare_method_lookup)
      value
    end
  end

  class Reader
    def self.width(type : T.class) : Int32 forall T
      {% if T.nilable? || T == Bool || T < Enum %}
        1
      {% elsif T == Bytes %}
        32
      {% elsif T <= Int %}
        sizeof(T)
      {% elsif T == String || T < Array || T < Hash || T < Set %}
        4
      {% elsif T == Crystal::Location %}
        9
      {% elsif T < Tuple %}
        width_sum = 0
        {% for member in T.type_vars %}
          width_sum += width({{member}})
        {% end %}
        width_sum
      {% else %}
        T.snapshot_width
      {% end %}
    end

    def count(min_width : Int32)
      n = read(UInt32)
      raise ArgumentError.new("Impossible collection count") if n > (@buffer.size - @pos) // min_width
      if n > SnapshotLimits.count_limit(@budget)
        raise SnapshotError.new(SnapshotIssue.new("collection_too_large", "worker_decode", "Snapshot collection too large (#{n} items)."))
      end
      n.to_i
    end

    def each_item(type : T.class, &) : Int32 forall T
      n = count(Reader.width(T))
      n.times do
        cooperative_tick
        yield
      end
      n
    end

    @strings = [] of String
    @yield_countdown = 1024_i32

    private def cooperative_tick : Nil
      @yield_countdown -= 1
      return if @yield_countdown > 0
      @yield_countdown = 1024_i32
      raise CancelledError.new if @cancel.try(&.closed?)
      Fiber.yield if @io
    end

    # All disk and worker snapshots are already buffered. Decode primitives
    # directly from the slice instead of making an IO call for every byte.
    @buffer = Bytes.empty
    @pos = 0
    @io : IO?
    getter? deferred = false
    getter version : UInt8

    def initialize(@buffer : Bytes, @strings : Array(String), @version : UInt8, @budget : Int64)
    end

    def initialize(@io : IO, @cancel : Channel(Nil)? = nil, *, @deferred : Bool = false, @budget : Int64 = DEFAULT_BUDGET, current : Bool = false)
      if memory = @io.as?(IO::Memory)
        @buffer = memory.peek
      else
        raise ArgumentError.new("Deferred tables require a memory buffer") if @deferred
        buffer = IO::Memory.new
        IO.copy(@io.not_nil!, buffer, @budget + 1)
        @buffer = buffer.to_slice
        @io = nil
      end
      raise ArgumentError.new("Snapshot exceeds enclosing budget") if @buffer.size > @budget
      header = read_string(MAGIC.bytesize)
      @version = header.byte_at(4)
      unless header.starts_with?("MPRJ") && (current ? @version == VERSION : (1..VERSION).includes?(@version))
        raise ArgumentError.new("Invalid project snapshot header")
      end
      size = read(UInt32)
      if size > @budget - 9
        raise SnapshotError.new(SnapshotIssue.size("pool_too_large", "worker_decode", size, @budget - 9))
      end
      raise ArgumentError.new("Truncated snapshot pool") if size > @buffer.size - @pos
      offset = 0_u32
      while offset < size
        raise ArgumentError.new("Invalid snapshot pool") if size - offset < 4
        if @strings.size >= SnapshotLimits.count_limit(@budget)
          raise SnapshotError.new(SnapshotIssue.new("collection_too_large", "worker_decode", "Too many snapshot pool strings."))
        end
        length = read(UInt32)
        raise ArgumentError.new("Invalid string pool length") if length > size - offset - 4
        @strings << read_string(length.to_i)
        offset += 4_u32 + length
        cooperative_tick
      end
    end

    @[AlwaysInline]
    private def take(size)
      pos = @pos
      raise IO::EOFError.new if size > @buffer.size - pos
      @pos = pos + size
      @buffer.to_unsafe + pos.to_i64
    end

    private def read_string(size)
      String.new(take(size), size)
    end

    def finish(message : String)
      raise ArgumentError.new(message) unless @pos == @buffer.size
      @io.try(&.skip(@pos))
    end

    def defer(type : T.class) : Deferred(T) forall T
      start = @pos
      validate(type)
      TableSlice(T).new(@buffer[start, @pos - start], @strings, @version, @budget)
    end

    # Traverse the same field schema as read, checking every flag, enum,
    # string reference, length and collection limit before publication.
    def validate(type : T.class) : Nil forall T
      {% if T.nilable? %}
        validate({{T.union_types.reject { |t| t == Nil }.first}}) if read(Bool)
      {% elsif T == Bool || T < Enum || T == String %}
        read(T)
      {% elsif T <= Int %}
        take(sizeof(T))
      {% elsif T == Crystal::Location %}
        validate(String?)
        validate(Int32)
        validate(Int32)
      {% elsif T < Array || T < Set || T < Hash %}
        each_item(Tuple({{T.type_vars.splat}})) do
          {% for member in T.type_vars %}
            validate({{member}})
          {% end %}
        end
      {% elsif T < Tuple %}
        {% for member in T.type_vars %}
          validate({{member}})
        {% end %}
      {% else %}
        T.validate_snapshot(self)
      {% end %}
    end

    def read(type : T.class) : T forall T
      {% if T.nilable? %}
        read({{T.union_types.reject { |t| t == Nil }.first}}) if read(Bool)
      {% elsif T == Bytes %}
        Bytes.new(take(32), 32).dup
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
        # The format is packed. Copy into an aligned local before loading.
        value = uninitialized T
        Intrinsics.memcpy(pointerof(value).as(Void*), take(sizeof(T)).as(Void*), LibC::SizeT.new(sizeof(T)), false)
        FORMAT == IO::ByteFormat::SystemEndian ? value : value.byte_swap
      {% elsif T < Enum %}
        T.from_value(read(UInt8).to_i)
      {% elsif T == Crystal::Location %}
        Crystal::Location.new(read(String?), read(Int32), read(Int32))
      {% elsif T < Array %}
        n = count(Reader.width({{T.type_vars[0]}}))
        T.new(Math.min(n, 65_536)).tap do |items|
          n.times do
            cooperative_tick
            items << read({{T.type_vars[0]}})
          end
        end
      {% elsif T < Set %}
        n = count(Reader.width(Tuple({{T.type_vars.splat}})))
        T.new(initial_capacity: Math.min(n, 65_536)).tap do |set|
          n.times do
            cooperative_tick
            set << read({{T.type_vars[0]}})
          end
        end
      {% elsif T < Hash %}
        n = count(Reader.width(Tuple({{T.type_vars.splat}})))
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
    def self.snapshot_width
      width_sum = 0
      {% for field in @type.instance_vars %}
        width_sum += Marmennill::Lightweight::SnapshotCodec::Reader.width({{field.type}})
      {% end %}
      width_sum
    end

    def self.validate_snapshot(reader)
      {% for field in @type.instance_vars %}
        {% if (@type.name.ends_with?("::MethodInfo") && ["visibility", "instantiated"].includes?(field.name.stringify)) || (@type.name.ends_with?("::ArgInfo") && field.name.stringify == "default_value") %}
          reader.validate({{field.type}}) if reader.version >= 4
        {% else %}
          reader.validate({{field.type}})
        {% end %}
      {% end %}
    end

    def self.read_snapshot(reader)
      {% if @type.name.ends_with?("::MethodInfo") || @type.name.ends_with?("::ArgInfo") %}
        if reader.version < 4
          {% legacy = @type.instance_vars.reject { |f| ["visibility", "instantiated", "default_value"].includes?(f.name.stringify) } %}
          return new(**{{ ("{" + legacy.map { |field| "#{field.name}: reader.read(#{field.type})" }.join(", ") + "}").id }})
        end
      {% end %}
      new(**{{ ("{" + @type.instance_vars.map { |field| "#{field.name}: reader.read(#{field.type})" }.join(", ") + "}").id }})
    end
      {% end %}
    end
  end

  # Stateful tables also contain caches and compiler-only builder scratch.
  # Explicitly enumerate just their published data.
  macro fields(*fields, deferred = nil, since_v3 = nil, since_v4 = nil)
    def write_snapshot(writer)
      {% for field in fields %}
        {% if field == deferred %}
          writer.write({{field.id}}, typeof(@{{field.id}}))
        {% else %}
          writer.write(@{{field.id}}, typeof(@{{field.id}}))
        {% end %}
      {% end %}
    end

    def initialize(reader : Marmennill::Lightweight::SnapshotCodec::Reader)
      {% for field in fields %}
        {% if field == deferred %}
          if reader.deferred?
            @deferred_{{field.id}} = reader.defer(typeof(@{{field.id}}))
          else
            @{{field.id}} = reader.read(typeof(@{{field.id}}))
          end
        {% elsif field == since_v3 %}
          @{{field.id}} = reader.read(typeof(@{{field.id}})) if reader.version >= 3
        {% elsif field == since_v4 %}
          @{{field.id}} = reader.read(typeof(@{{field.id}})) if reader.version >= 4
        {% else %}
          @{{field.id}} = reader.read(typeof(@{{field.id}}))
        {% end %}
      {% end %}
    end

    def self.snapshot_width
      width_sum = 0
      {% for field in fields %}
        width_sum += Marmennill::Lightweight::SnapshotCodec::Reader.width(typeof(allocate.@{{field.id}}))
      {% end %}
      width_sum
    end

    def self.validate_snapshot(reader)
      {% for field in fields %}
        {% if field == since_v3 %}
          reader.validate(typeof(allocate.@{{field.id}})) if reader.version >= 3
        {% elsif field == since_v4 %}
          reader.validate(typeof(allocate.@{{field.id}})) if reader.version >= 4
        {% else %}
          reader.validate(typeof(allocate.@{{field.id}}))
        {% end %}
      {% end %}
    end

    def self.read_snapshot(reader)
      new(reader)
    end
  end
end

module Marmennill::Lightweight
  {% for name in [Marmennill::SnapshotIssue, Marmennill::BodySeeds, AnalysisGeneration, ArgInfo, TypeLocation, IvarInitializer, DetachedSymbolId,
                  DetachedSpan, FileLexicalFacts, LexicalCandidate, ResolvedEdge, MethodSite, MethodContract, CompilerBodySeed,
                  CompiledSiteIndex::Span, CompiledSiteIndex::Site,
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
      delegates, forward_missing_to, initializer_readers, private_type, deferred: methods,
      since_v3: initializer_readers, since_v4: private_type)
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

    def initialize(reader : SnapshotCodec::Reader)
      if reader.deferred?
        @cached_types = reader.read(CachedTypes)
        @cached_bodies = reader.read(CachedBodies)
      else
        @types = reader.read(typeof(@types))
        @method_bodies = reader.read(typeof(@method_bodies))
      end
    end

    def write_snapshot(writer)
      writer.write(types, typeof(@types))
      writer.write(method_bodies, typeof(@method_bodies))
    end

    def self.read_snapshot(reader)
      new(reader)
    end
  end

  class ProjectSnapshot
    def serialize(io : IO, budget = SnapshotCodec::DEFAULT_BUDGET)
      encode(io, budget)
    end

    def serialized_stats(budget = SnapshotCodec::DEFAULT_BUDGET) : SnapshotCodec::Stats
      encode(nil, budget)
    end

    private def encode(io, budget)
      writer = if @generation.mode.full_semantic?
                 SnapshotCodec::Writer.new(budget: budget, data_capacity: 12 * 1024 * 1024, string_capacity: 32_768)
               else
                 SnapshotCodec::Writer.new(budget: budget, data_capacity: 2 * 1024 * 1024, string_capacity: 8_192)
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
      writer.table("summary", @summary.type_count) { writer.write(@summary, Summary) }
      writer.table("compiled_sites", compiled_sites.size) { writer.write(compiled_sites, CompiledSiteIndex) }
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
      @summary.write_body_seeds(writer)
      writer.finish(io)
    end

    def self.deserialize(
      io : IO,
      *,
      cancel : Channel(Nil)? = nil,
      override_id : UInt64? = nil,
      override_epoch : UInt64? = nil,
      clear_doc_versions : Bool = false,
      defer_tables : Bool = false,
      budget : Int64 = SnapshotCodec::DEFAULT_BUDGET,
    ) : self
      reader = SnapshotCodec::Reader.new(io, cancel, deferred: defer_tables, budget: budget, current: true)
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
      index.prepare_lookup_tables unless defer_tables
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      index.prepare_method_lookup unless defer_tables
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      summary = reader.read(Summary)
      summary.prepare_lookup_tables unless defer_tables
      raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
      Fiber.yield
      unless defer_tables
        summary.types.each_value.with_index do |t, i|
          t.prepare_method_lookup
          if (i & 255) == 255
            raise SnapshotCodec::CancelledError.new if cancel.try(&.closed?)
            Fiber.yield
          end
        end
      end
      sites = defer_tables ? reader.defer(CompiledSiteIndex) : reader.read(CompiledSiteIndex)
      calls = reader.read(ProjectCallDiagnostics)
      symbols = defer_tables ? reader.defer(DetachedSnapshot::Symbols) : reader.read(DetachedSnapshot::Symbols)
      facts = reader.read(Hash(String, FileLexicalFacts))
      edges = reader.read(Array(ResolvedEdge))
      detached = DetachedSnapshot.new(generation, symbols, facts, edges)
      if reader.read(Bool)
        sources = reader.read(Hash(String, String))
        compiled = ReferenceIndex::CompiledEdges.new(reader.read(Bool) ? reader.read(Array(ResolvedEdge)) : edges, sources)
      end
      summary.read_body_seeds(reader)
      reader.finish("Trailing snapshot data")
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

require "./compiled_site_codec"

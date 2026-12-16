require "./index"
require "../cache_paths"

module Marmennill::Lightweight
  # A disk-cached index of the standard library prelude, so that lightweight
  # queries over a single file (before the project's top-level pass finishes)
  # can still resolve stdlib receivers like `String` or `Array`.
  #
  # The index is generated once per Crystal version by compiling a trivial
  # program with top-level semantics, and cached under the user's cache
  # directory in a compact binary format. Loading the cache takes a few
  # milliseconds; generating it takes a few seconds and happens in the
  # background.
  module PreludeIndex
    @@mutex = Mutex.new
    @@early_mutex = Mutex.new
    @@index : Index? = nil
    @@loading : Channel(Nil)?
    @@generation = 0_u64

    MAGIC          = "CPLI"
    FORMAT_VERSION = 31_u8

    EARLY_SOURCE_FILES = %w(array.cr atomic.cr bool.cr channel.cr concurrent.cr crystal/pointer_linked_list.cr deque.cr dir.cr enumerable.cr exception.cr fiber.cr file.cr file_utils.cr hash.cr http.cr http/cookie.cr http/headers.cr http/params.cr http/request.cr http/server/context.cr http/server/handler.cr fiber/execution_context.cr indexable.cr indexable/mutable.cr mutex.cr sync/mutex.cr int.cr io.cr io/error.cr io/memory.cr iterator.cr named_tuple.cr json.cr kernel.cr log.cr nil.cr number.cr object.cr openssl.cr openssl/error.cr openssl/lib_ssl.cr openssl/lib_crypto.cr pointer.cr primitives.cr proc.cr raise.cr reference.cr set.cr slice.cr socket.cr static_array.cr string.cr time.cr tuple.cr uri.cr value.cr)

    def self.get : Index?
      snapshot[0]
    end

    def self.snapshot : {Index?, UInt64}
      @@mutex.synchronize { {@@index, @@generation} }
    end

    def self.available : {Index?, UInt64}
      current = snapshot
      return current if current[0]

      @@early_mutex.synchronize do
        current = snapshot
        return current if current[0]

        if index = generate_early_source_index
          publish(index, only_if_empty: true)
        else
          snapshot
        end
      end
    end

    private def self.publish(index : Index?, *, only_if_empty : Bool = false) : {Index?, UInt64}
      @@mutex.synchronize do
        if !only_if_empty || @@index.nil?
          @@index = index
          @@generation += 1
        end
        {@@index, @@generation}
      end
    end

    # Loads the cached index, or generates it in the background. Safe to call
    # from the startup path. Background consumers can wait for the disk
    # result or the early fallback without racing to generate a second one.
    def self.ensure_loaded(*, scheduler : CompileScheduler? = nil) : Channel(Nil)
      ready = @@mutex.synchronize do
        if loading = @@loading
          return loading
        end
        @@loading = Channel(Nil).new
      end

      Marmennill::Analysis.run_background do
        begin
          path = cache_path
          if index = load_from_cache(path)
            publish(index)
            LSP::Log.info { "[prelude] loaded #{index.types.size} types from cache" }
          else
            available
            ready.close
            LSP::Log.info { "[prelude] generating prelude index (first run)..." }
            dispatch = DiagnosticStore::DispatchSnapshot.new(0_u64, nil, [] of String,
              {} of String => DiagnosticStore::DocumentVersion, ProjectSnapshot.next_id)
            request = WorkerProtocol::AnalyzeRequest.new(:prelude, "", "", nil, dispatch.flags, false, true,
              false, "", dispatch, {} of String => String, [] of {String, String})
            result = if scheduler
                       scheduler.supersede("prelude", dispatch.id)
                       scheduler.run(gen_id: dispatch.id, priority: :interactive, coalesce_key: "prelude") do |cancel, client|
                         client.run(request, cancel: cancel)
                       end
                     else
                       WorkerClient.new.run(request)
                     end
            if bytes = result.try(&.prelude_bytes)
              CachePaths.write_atomic(path, bytes)
              next unless index = load_from_cache(path)
              publish(index)
              LSP::Log.info { "[prelude] generated and cached #{index.types.size} types" }
            end
          end
        rescue ex
          LSP::Log.warn(exception: ex) { "[prelude] failed: #{ex.message}" }
        ensure
          ready.close
          @@mutex.synchronize { @@loading = nil }
        end
      end
      ready
    end

    private def self.cache_path : String
      dir = CachePaths.root_dir || File.join(Dir.tempdir, "marmennill")
      Dir.mkdir_p(dir)
      # The prelude content depends on the indexer itself, not just the
      # Crystal version: key the cache by the LSP's own version so an
      # upgraded build regenerates instead of reusing a stale prelude.
      key = {% if Marmennill.has_constant?(:VERSION) %}
              "#{Crystal::VERSION}-#{Marmennill::VERSION}"
            {% else %}
              Crystal::VERSION
            {% end %}
      File.join(dir, "prelude_index-#{key}-#{FORMAT_VERSION}.bin")
    end

    private def self.load_from_cache(path : String = cache_path) : Index?
      return unless File.exists?(path)

      io = IO::Memory.new(File.read(path))
      return unless io.read_string(4) == MAGIC
      version = io.read_bytes(UInt8)
      return unless version == FORMAT_VERSION

      index = Index.new
      type_count = io.read_bytes(UInt32)
      type_count.times do
        name = read_string(io)
        kind = TypeKind.from_value(io.read_bytes(UInt8))
        # Type locations let go-to-definition jump into the stdlib.
        location = read_optional_location(io)
        name_location = read_optional_location(io)
        type = TypeInfo.new(name, kind, nil, location, name_location)
        type.declaration_locations.clear
        io.read_bytes(UInt32).times do
          type.add_declaration(read_optional_location(io), read_optional_location(io), read_optional_location(io))
        end
        io.read_bytes(UInt32).times do
          type.methods << read_method(io, name, has_macro: true, version: version)
        end
        if receiver = read_optional_string(io)
          type.constant_factory = {receiver, read_string(io)}
        end
        type.superclass = read_optional_string(io)
        type.abstract_type = io.read_bytes(UInt8) == 1
        type.private_type = io.read_bytes(UInt8) == 1
        io.read_bytes(UInt32).times { type.parent_types << read_string(io) }
        io.read_bytes(UInt32).times { type.extended_modules << read_string(io) }
        io.read_bytes(UInt32).times do
          delegate_name = read_string(io)
          type.delegates[delegate_name] = read_string(io)
        end
        if target = read_optional_string(io)
          type.forward_missing_to = target
        end
        read_generic_fields(io, type) if version >= 29 && name.includes?('(')
        index.types[name] = type
      end

      io.read_bytes(UInt32).times do
        index.top_level_methods << read_method(io, "::", has_macro: version >= 30, version: version)
      end

      io.read_bytes(UInt32).times do
        name = read_string(io)
        io.read_bytes(UInt32).times { index.add_macro_source(name, read_optional_string(io)) }
      end

      imports = {} of String => Array(String)
      io.read_bytes(UInt32).times do
        file = read_string(io)
        imports[file] = Array.new(io.read_bytes(UInt32)) { read_string(io) }
      end
      index.imports = imports
      index.prepare_lookup_tables
      index.prepare_method_lookup
      index
    rescue ex
      LSP::Log.warn(exception: ex) { "[prelude] cache load failed: #{ex.message}" }
      nil
    end

    def self.write_cache_bytes(index : Index) : Bytes
      io = IO::Memory.new
      io << MAGIC
      io.write_bytes(FORMAT_VERSION)
      io.write_bytes(index.types.size.to_u32)

      index.types.each_value do |type|
        write_string(io, type.name)
        io.write_bytes(type.kind.value.to_u8)
        write_optional_location(io, type.location)
        write_optional_location(io, type.name_location)
        io.write_bytes(type.declaration_locations.size.to_u32)
        type.declaration_locations.each do |declaration|
          write_optional_location(io, declaration.location)
          write_optional_location(io, declaration.name_location)
          write_optional_location(io, declaration.name_end_location)
        end
        io.write_bytes(type.methods.size.to_u32)
        type.methods.each { |method| write_method(io, method, include_macro: true) }
        factory = type.constant_factory
        write_optional_string(io, factory.try(&.[0]))
        write_string(io, factory[1]) if factory
        write_optional_string(io, type.superclass)
        io.write_bytes(type.abstract_type ? 1_u8 : 0_u8)
        io.write_bytes(type.private_type ? 1_u8 : 0_u8)
        io.write_bytes(type.parent_types.size.to_u32)
        type.parent_types.each { |parent_name| write_string(io, parent_name) }
        io.write_bytes(type.extended_modules.size.to_u32)
        type.extended_modules.each { |name| write_string(io, name) }
        io.write_bytes(type.delegates.size.to_u32)
        type.delegates.each do |delegate_name, target|
          write_string(io, delegate_name)
          write_string(io, target)
        end
        write_optional_string(io, type.forward_missing_to)
        write_generic_fields(io, type) if type.name.includes?('(')
      end

      io.write_bytes(index.top_level_methods.size.to_u32)
      index.top_level_methods.each { |method| write_method(io, method, include_macro: true) }

      macros = index.macro_sources
      io.write_bytes((macros.try(&.size) || 0).to_u32)
      macros.try &.each do |name, sources|
        write_string(io, name)
        io.write_bytes(sources.size.to_u32)
        sources.each { |file| write_optional_string(io, file) }
      end

      imports = index.imports
      io.write_bytes((imports.try(&.size) || 0).to_u32)
      imports.try &.each do |file, names|
        write_string(io, file)
        io.write_bytes(names.size.to_u32)
        names.each { |name| write_string(io, name) }
      end

      io.to_slice
    end

    private def self.write_generic_fields(io, type)
      declared = type.declared_ivars
      io.write_bytes((declared.try(&.size) || 0).to_u16)
      declared.try &.each do |name, types|
        write_string(io, name)
        write_string_list(io, types)
      end
      initializers = type.ivar_initializers.try &.reject do |name, _|
        type.unverified_ivars.try(&.includes?(name)) || type.shorthand_ivars.try(&.has_key?(name)) ||
          type.initializer_readers.try(&.has_key?(name))
      end
      io.write_bytes((initializers.try(&.size) || 0).to_u16)
      initializers.try &.each do |name, facts|
        write_string(io, name)
        io.write_bytes(facts.size.to_u16)
        facts.each do |fact|
          write_string(io, fact.type_name)
          io.write_bytes(fact.in_initialize ? 1_u8 : 0_u8)
          io.write_bytes(fact.positional || -1)
          write_string_list(io, fact.keywords || [] of String)
        end
      end
    end

    private def self.read_generic_fields(io, type)
      io.read_bytes(UInt16).times do
        name = read_string(io)
        read_string_list(io).each do |declared|
          type.add_var(name, declared)
          type.add_declared_ivar(name, declared)
        end
      end
      io.read_bytes(UInt16).times do
        name = read_string(io)
        io.read_bytes(UInt16).times do
          value = read_string(io)
          in_initialize = io.read_bytes(UInt8) == 1
          count = io.read_bytes(Int32)
          keywords = read_string_list(io)
          type.add_ivar_initializer(name, IvarInitializer.new(value, in_initialize, count < 0 ? nil : count, keywords.empty? ? nil : keywords))
        end
      end
    end

    private def self.save_to_cache(index : Index, path : String = cache_path)
      CachePaths.write_atomic(path, write_cache_bytes(index))
    end

    private def self.read_method(io : IO::Memory, owner : String, *, has_macro : Bool, version : UInt8) : MethodInfo
      method_name = read_string(io)
      return_type = read_optional_string(io)
      class_method = io.read_bytes(UInt8) == 1
      is_macro = has_macro ? (io.read_bytes(UInt8) == 1) : false
      args = Array.new(io.read_bytes(UInt8)) do
        ArgInfo.new(
          name: read_string(io),
          restriction: read_optional_string(io),
          splat: io.read_bytes(UInt8) == 1,
          optional: io.read_bytes(UInt8) == 1,
          external_name: read_optional_string(io),
          default_value: read_optional_string(io),
        )
      end
      MethodInfo.new(
        name: method_name,
        owner: owner,
        args: args,
        return_type: return_type,
        class_method: class_method,
        macro: is_macro,
        free_vars: read_string_list(io),
        block_restriction: read_optional_string(io),
        location: (location = read_optional_location(io)),
        name_location: location,
        name_size: version >= 30 ? io.read_bytes(UInt32).to_i : 0,
        name_end_location: read_optional_location(io),
        double_splat: read_optional_arg(io),
        block_arg: read_optional_arg(io),
        yields: io.read_bytes(UInt8) == 1,
        block_result: BlockResult.from_value(io.read_bytes(UInt8)),
        origin: MethodOrigin.from_value(io.read_bytes(UInt8)),
        yield_body: (length = io.read_bytes(UInt32)) > 0 ? io.read_string(length) : nil,
        returned_arg: read_optional_string(io),
        abstract_def: io.read_bytes(UInt8) == 1,
        visibility: Crystal::Visibility.from_value(io.read_bytes(Int8)),
      )
    end

    private def self.write_method(io : IO::Memory, method : MethodInfo, *, include_macro : Bool)
      write_string(io, method.name)
      write_optional_string(io, method.return_type)
      io.write_bytes(method.class_method ? 1_u8 : 0_u8)
      io.write_bytes(method.macro ? 1_u8 : 0_u8) if include_macro
      io.write_bytes(method.args.size.to_u8)
      method.args.each do |arg|
        write_string(io, arg.name)
        write_optional_string(io, arg.restriction)
        io.write_bytes(arg.splat ? 1_u8 : 0_u8)
        io.write_bytes(arg.optional ? 1_u8 : 0_u8)
        write_optional_string(io, arg.external_name)
        write_optional_string(io, arg.default_value)
      end
      write_string_list(io, method.free_vars)
      write_optional_string(io, method.block_restriction)
      write_optional_location(io, method.name_location || method.location)
      io.write_bytes(method.name_size.to_u32)
      write_optional_location(io, method.name_end_location)
      write_optional_arg(io, method.double_splat)
      write_optional_arg(io, method.block_arg)
      io.write_bytes(method.yields ? 1_u8 : 0_u8)
      io.write_bytes(method.block_result.value)
      io.write_bytes(method.origin.value)
      body = method.yield_body
      io.write_bytes((body.try(&.bytesize) || 0).to_u32)
      io << body if body
      write_optional_string(io, method.returned_arg)
      io.write_bytes(method.abstract_def ? 1_u8 : 0_u8)
      io.write_bytes(method.visibility.value)
    end

    private def self.read_string(io : IO::Memory) : String
      length = io.read_bytes(UInt16)
      io.read_string(length)
    end

    private def self.read_optional_string(io : IO::Memory) : String?
      present = io.read_bytes(UInt8) == 1
      present ? read_string(io) : nil
    end

    # A source location (filename, line, column), or nothing when the
    # def carries none (macro-generated methods without a source span).
    private def self.read_optional_location(io : IO::Memory) : Crystal::Location?
      present = io.read_bytes(UInt8) == 1
      return unless present
      filename = read_string(io)
      line = io.read_bytes(UInt32).to_i32
      column = io.read_bytes(UInt32).to_i32
      Crystal::Location.new(filename, line, column)
    end

    # `**kwargs` and `&block`, which live outside `Def#args`.
    private def self.read_optional_arg(io : IO::Memory) : ArgInfo?
      present = io.read_bytes(UInt8) == 1
      return unless present

      ArgInfo.new(name: read_string(io), restriction: read_optional_string(io))
    end

    private def self.read_string_list(io : IO::Memory) : Array(String)
      count = io.read_bytes(UInt8)
      Array.new(count) { read_string(io) }
    end

    private def self.write_string(io : IO::Memory, string : String)
      io.write_bytes(string.bytesize.to_u16)
      io << string
    end

    private def self.write_optional_string(io : IO::Memory, string : String?)
      if string
        io.write_bytes(1_u8)
        write_string(io, string)
      else
        io.write_bytes(0_u8)
      end
    end

    private def self.write_optional_location(io : IO::Memory, location : Crystal::Location?)
      if location && (filename = location.original_filename)
        io.write_bytes(1_u8)
        write_string(io, filename)
        io.write_bytes(location.line_number.to_u32)
        io.write_bytes(location.column_number.to_u32)
      else
        io.write_bytes(0_u8)
      end
    end

    private def self.write_optional_arg(io : IO::Memory, arg : ArgInfo?)
      if arg
        io.write_bytes(1_u8)
        write_string(io, arg.name)
        write_optional_string(io, arg.restriction)
      else
        io.write_bytes(0_u8)
      end
    end

    private def self.write_string_list(io : IO::Memory, strings : Array(String))
      io.write_bytes(strings.size.to_u8)
      strings.each { |string| write_string(io, string) }
    end

    # Compiles a trivial program with top-level semantics: the resulting
    # program contains the full stdlib prelude without any project code.
    # The Crystal compiler's own types (`Crystal::ASTNode`,
    # `Crystal::Compiler::Result`, ...) are not part of that prelude, so the
    # distribution's compiler sources are parsed and merged in too: projects
    # built on the compiler (like this LSP itself) would otherwise have no
    # lightweight info for those receivers until the first compile.
    def self.generate : Index?
      path = File.join(Dir.tempdir, "marmennill-prelude-#{Random::Secure.hex(8)}.cr")
      File.write(path, "puts \"hello\"\n")
      Marmennill::EnvironmentConfig.run
      result = Marmennill::Analysis.compile_worker(
        [Crystal::Compiler::Source.new(path, File.read(path))], Diagnostics.new,
        top_level: true,
        ignore_diagnostics: true,
      )
      compiled = result.try { |r| Index.from_program(r.program) }
      return unless compiled

      source_index = generate_source_index
      source_index ? Index.merge([compiled, source_index]).tap { |merged| merged.imports = source_index.imports } : compiled
    ensure
      File.delete(path) if path && File.exists?(path)
    end

    private def self.merge_source_files(files : Enumerable(String), indexes : Array(Index), imports, flags)
      files.each do |file|
        next unless File.file?(file)
        names = [] of String
        if index = Index.from_source(File.read(file), file, names, flags)
          indexes << index
          imports[file] = names
        end
      end
    end

    def self.generate_source_index_for_worker : Index?
      generate_source_index
    end

    private def self.generate_source_index : Index?
      indexes = [] of Index
      imports = {} of String => Array(String)
      flags = Marmennill.default_crystal_flags.to_set
      Crystal::CrystalPath.expanded_paths(include_lib: false).each do |path_entry|
        platform = Crystal::CrystalPath.new([path_entry]).entries[1]?
        compiler_prefix = File.join(path_entry, "compiler", "")
        lib_c_prefix = File.join(path_entry, "lib_c", "")
        platform_prefix = platform.try { |path| Utils.directory_prefix(path) }
        stdlib_files = Dir.glob(Path[path_entry, "**", "*.cr"]).reject do |file|
          file.starts_with?(compiler_prefix) || (file.starts_with?(lib_c_prefix) && !(platform_prefix && file.starts_with?(platform_prefix)))
        end.sort_by do |file|
          rel = file.lchop(path_entry)
          {rel.count(Path::SEPARATORS.first), rel}
        end
        merge_source_files(stdlib_files, indexes, imports, flags)

        compiler_dir = File.join(path_entry, "compiler")
        merge_source_files(Dir.glob(Path[compiler_dir, "**", "*.cr"]).sort, indexes, imports, flags) if Dir.exists?(compiler_dir)
      end
      indexes.empty? ? nil : Index.merge(indexes).tap { |index| index.imports = imports }
    end

    private def self.generate_early_source_index : Index?
      indexes = [] of Index
      imports = {} of String => Array(String)
      flags = Marmennill.default_crystal_flags.to_set
      Crystal::CrystalPath.expanded_paths(include_lib: false).each do |path_entry|
        files = EARLY_SOURCE_FILES.map { |file| File.expand_path(file, path_entry) }
        %w(file json uri channel fiber/execution_context log socket string time).each do |directory|
          files.concat(Dir.glob(Path[path_entry, directory, "**", "*.cr"]).sort)
        end
        if platform = Crystal::CrystalPath.new([path_entry]).entries[1]?
          files.concat(Dir.glob(Path[platform, "c", "*.cr"]).sort)
        end
        merge_source_files(files, indexes, imports, flags)
      end
      return if indexes.empty?
      index = Index.merge(indexes)
      index.imports = imports
      Marmennill.builtin_types.each do |name, (parent, abstract_type)|
        if info = index.types[name]?
          info.superclass ||= parent
          info.abstract_type ||= abstract_type
        end
      end
      index
    end

    def self.early_source_index_for_test : Index?
      generate_early_source_index
    end

    def self.replace_for_test(index : Index?, *, only_if_empty : Bool = false) : {Index?, UInt64}
      publish(index, only_if_empty: only_if_empty)
    end

    # Test hooks: exercise the cache format with an explicit path.
    def self.save_to_cache_for_test(index : Index, path : String)
      save_to_cache(index, path)
    end

    def self.load_from_cache_for_test(path : String) : Index?
      load_from_cache(path)
    end
  end
end

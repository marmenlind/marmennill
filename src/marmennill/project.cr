require "digest/sha256"
require "yaml"
require "uri"
require "./ext/uri"
require "./lightweight/index"
require "./lightweight/summary"
require "./lightweight/member_bindings"
require "./project_call_diagnostics"
require "./lightweight/detached_snapshot"
require "./lightweight/reference_index"

class Marmennill::Project
  # The project root filesystem uri.
  getter root_uri : URI
  # Lightweight top-level semantic index for interactive features.
  property lightweight_index : Marmennill::Lightweight::Index?
  # Compiler-backed semantic summary built from the last successful full compile.
  property semantic_summary : Marmennill::Lightweight::Summary?
  property call_diagnostics : ProjectCallDiagnostics?
  property detached_snapshot : Marmennill::Lightweight::DetachedSnapshot?
  getter reference_index : Marmennill::Lightweight::ReferenceIndex = Marmennill::Lightweight::ReferenceIndex.new
  getter base_hierarchy_cache : Marmennill::Lightweight::Query::BaseHierarchyCache = Marmennill::Lightweight::Query::BaseHierarchyCache.new
  # The dependencies of the project, meaning the list of files required by the compilation target (entry point).
  property dependencies : Set(String) = Set(String).new

  MAX_WITNESS_FILES = 12

  record SourceIndex, index : Lightweight::Index, requires : Hash(String, Array(String)), members : Lightweight::MemberSources

  # Parse-only index of the project's own source files (src/ + lib/), built
  # lazily before the first compile so receivers of project types resolve
  # during the cold-start window. Invalidated when a project file is saved
  # or closed.
  @source_index : SourceIndex?
  @source_index_lock = Mutex.new

  def source_snapshot : SourceIndex?
    @source_index_lock.synchronize { @source_index ||= build_source_index }
  end

  def source_index : Lightweight::Index?
    source_snapshot.try(&.index)
  end

  def clear_source_index
    @source_index_lock.synchronize do
      @startup_members = nil
      @startup_files = nil
      @member_cache = nil
      @source_index = nil
      @require_graph = nil
    end
  end

  getter require_graph : RequireGraph { RequireGraph.new(default_lib_path, entry_point? ? flags : [] of String) }

  def record_dependencies(program : Crystal::Program)
    @source_index_lock.synchronize do
      @dependencies = program.requires.dup
      entry_point?.try { |entry| @dependencies << entry.decoded_path }
      if previous = @startup_files
        root = root_uri.decoded_path + "/"
        if previous != @dependencies.select(&.starts_with?(root)).to_set
          @startup_members = nil
          @startup_files = nil
        end
      end
      require_graph.compiled(program)
    end
  end

  def required_files(document : String, sources : Hash(String, String), prelude_imports : Hash(String, Array(String))? = nil)
    @source_index_lock.synchronize do
      if sources.empty? && @require_graph.try(&.compiled?) && lightweight_index && dependencies.includes?(document)
        return dependencies
      end
      require_graph.reachable(entry_point?.try(&.decoded_path), document, sources, @source_index.try(&.requires), prelude_imports)
    end
  end

  # The manifest and the derived settings must come from the same read.
  record Configuration, entry_point : URI?, kind : Symbol, flags : Array(String),
    lib_path : String, shard_yaml_sha256 : String?, shard_lock_sha256 : String?

  property epoch = 0_u64
  property compile_fingerprint : CompileFingerprint?
  @configuration : Configuration?

  class CompileFingerprint
    getter outcome : CompileOutcome
    getter configuration : Configuration
    delegate entry_point, flags, lib_path, shard_yaml_sha256, shard_lock_sha256, to: @configuration
    getter recorded_requires = [] of {String, String?}
    getter resolved_requires = [] of Array(String)
    getter dependencies = [] of String
    getter digests = {} of String => String
    getter has_opaque_macros = false
    @macro_env = {} of String => String?
    @search_paths = [] of String
    @gc_version_probe : String?

    def initialize(@outcome, @configuration, program : Crystal::Program? = nil)
      return unless program
      @recorded_requires = program.recorded_requires.map { |edge| {edge.filename, edge.relative_to} }
      @resolved_requires = program.resolved_requires.dup
      @dependencies = program.requires.to_a
      @digests = program.source_digests.dup
      @has_opaque_macros = program.has_opaque_macros
      @macro_env = program.macro_env.dup
      @gc_version_probe = program.gc_version_probe
      @search_paths = program.crystal_path.entries.dup
    end

    def matches?(current : Configuration, path : String, contents : String) : Bool
      return false unless outcome.complete_semantic? && !has_opaque_macros
      return false unless shard_yaml_sha256 && configuration == current
      return false unless entry = entry_point
      return false unless digests.has_key?(path) && digests.has_key?(entry.decoded_path)
      return false unless dependencies == digests.keys && recorded_requires.size == resolved_requires.size
      return false unless @macro_env.all? { |key, value| ENV[key]? == value }

      if version = @gc_version_probe
        output = IO::Memory.new
        status = Process.run("pkg-config", ["bdw-gc", "--silence-errors", "--modversion"], output: output)
        return false unless status.success? && output.to_s == version
      end

      resolver = Crystal::CrystalPath.for_project(lib_path)
      return false unless resolver.entries == @search_paths
      recorded_requires.each_with_index do |(name, relative_to), index|
        return false unless resolver.find(name, relative_to) == resolved_requires[index]
      end
      digests.all? do |file, digest|
        bytes = file == path ? contents : File.read(file)
        Digest::SHA256.hexdigest(bytes) == digest
      end
    rescue File::Error | IO::Error | Crystal::CrystalPath::NotFoundError
      false
    end
  end

  def configuration : Configuration
    @configuration || apply_configuration(read_configuration)
  end

  def apply_configuration(config : Configuration) : Configuration
    if entry = config.entry_point
      dependencies << entry.decoded_path
    end
    @configuration = config
  end

  def entry_point? : URI?
    configuration.entry_point
  end

  def entry_point_kind : Symbol
    configuration.kind
  end

  def flags : Array(String)
    configuration.flags
  end

  def library_mode? : Bool
    entry_point_kind == :library_root
  end

  def read_configuration : Configuration
    manifest = File.read(Path[root_uri.decoded_path, "shard.yml"])
    yaml = YAML.parse(manifest)
    entry, kind = resolve_target(yaml)
    flags = (yaml.dig?("marmennill", "flags") || yaml.dig?("crystalline", "flags")).try(&.as_a.map(&.as_s)) || [] of String
    lock_digest = begin
      Digest::SHA256.hexdigest(File.read(Path[root_uri.decoded_path, "shard.lock"]))
    rescue File::NotFoundError
      nil
    end
    Configuration.new(entry, kind, flags, default_lib_path, Digest::SHA256.hexdigest(manifest), lock_digest)
  rescue ex
    LSP::Log.debug(exception: ex) { "Could not read configuration for #{root_uri}" }
    Configuration.new(nil, :none, [] of String, default_lib_path, nil, nil)
  end

  private def resolve_target(yaml)
    name = yaml["name"].as_s
    main = (yaml.dig?("marmennill", "main") || yaml.dig?("crystalline", "main") || yaml.dig?("targets", name, "main")).try(&.as_s)
    if main && File.file?(path = Path[root_uri.decoded_path, main])
      return {URI.parse("file://#{URI.encode_path(path.to_s)}"), :target}
    elsif yaml.dig?("targets", name).nil?
      [name, name.tr("-", "_")].uniq.each do |candidate|
        path = Path[root_uri.decoded_path, "src", "#{candidate}.cr"]
        return {URI.parse("file://#{URI.encode_path(path.to_s)}"), :library_root} if File.file?(path)
      end
    end
    {nil, :none}
  end

  @startup_files : Set(String)?
  @startup_members : Lightweight::MemberBindings::Bodies?
  @member_cache : {Hash(String, String), Lightweight::Index?, Lightweight::MemberBindings?, Lightweight::Index}?

  def prepare_member_bindings
    return if @source_index_lock.synchronize { @startup_members }
    return unless snapshot = source_snapshot
    prelude = Lightweight::PreludeIndex.available[0]
    changes = {} of String => String
    if bindings = member_context(snapshot, changes, prelude)
      snapshot.index.types.each_value do |template|
        next unless template.name.includes?('(') && !template.ivars.empty?
        next if prelude.try(&.types.has_key?(template.name))
        bindings.prepare(template)
      end
      @source_index_lock.synchronize do
        if @source_index == snapshot
          @startup_members = bindings.bodies
          @startup_files = bindings.required.select(&.starts_with?(root_uri.decoded_path + "/")).to_set
        end
      end
    end
  rescue error
    LSP::Log.debug(exception: error) { "Could not index generic member bindings" }
  end

  def member_body(definition, file, owner, changes, prelude)
    return unless site = Lightweight::MethodSite.for(definition, file)
    return @source_index_lock.synchronize { @startup_members.try(&.[site]?) } if changes.empty?
    return unless snapshot = source_snapshot
    return unless snapshot.members.files.has_key?(file) || changes.has_key?(file)
    cached = @member_cache
    unless cached && cached[0] == changes && cached[1].same?(prelude) && cached[3].same?(snapshot.index)
      cached = @member_cache = {changes, prelude, member_context(snapshot, changes, prelude), snapshot.index}
    end
    cached[2].try(&.for(definition, file, owner))
  end

  def sources_calling(file : String, method : String, changes : Hash(String, String), prelude_imports : Hash(String, Array(String))?) : Hash(String, String)
    callers = changes.dup
    if snapshot = source_snapshot
      snapshot.members.files.each do |path, data|
        callers[path] ||= data.source if data.calls.includes?(method)
      end
    end
    callers.delete(file)
    unless callers.empty?
      required = required_files(file, changes, prelude_imports)
      callers.select! { |path, _| required.includes?(path) }
    end
    if callers.size > MAX_WITNESS_FILES
      bounded = {} of String => String
      changes.each_key do |path|
        if source = callers[path]?
          bounded[path] = source
          break if bounded.size >= MAX_WITNESS_FILES
        end
      end
      callers.keys.sort.each do |path|
        break if bounded.size >= MAX_WITNESS_FILES
        bounded[path] ||= callers[path]
      end
      return bounded
    end
    callers
  end

  private def member_context(snapshot, changes, prelude)
    return unless entry = entry_point?
    required = required_files(entry.decoded_path, changes, prelude.try(&.imports))
    changes = changes.select { |file, _| required.includes?(file) } unless changes.empty?
    members = changes.empty? ? snapshot.members : Lightweight::MemberSources.new(snapshot.members.files.dup)
    indexes = changes.map do |file, source|
      Lightweight::Index.from_source(source, file, members: members) || return
    end
    root = root_uri.decoded_path + "/"
    return if required.any? { |file| file.starts_with?(root) && !members.files.has_key?(file) }
    overlay = Lightweight::Index.merge(indexes) unless indexes.empty?
    query = Lightweight::Query.new(snapshot.index, overlay: overlay, secondary: prelude)
    Lightweight::MemberBindings.new(members, required, query)
  end

  def initialize(@root_uri)
  end

  # Finds and returns an array of all projects in the workspace root.
  def self.find_in_workspace_root(workspace_root_uri : URI) : Array(Project)
    root_project = Project.new(workspace_root_uri)
    # First, check for a Marmennill project file.
    begin
      path = Path[workspace_root_uri.decoded_path, "shard.yml"]
      shards_yaml = File.open(path) do |file|
        YAML.parse(file)
      end

      projects = (shards_yaml.dig?("marmennill", "projects") || shards_yaml.dig?("crystalline", "projects")).try do |pjs|
        Dir.glob(pjs.as_a.map(&.as_s)).reduce([] of Project) do |acc, match|
          path = Path.new(match)

          is_directory = File.directory?(path)
          has_shard_yml = is_directory && File.exists?(Path[path, "shard.yml"])
          is_not_lib = has_shard_yml && path.parent != "lib"

          if is_directory && has_shard_yml && is_not_lib
            normalized_path = Path[workspace_root_uri.decoded_path, path].normalize
            acc << Project.new(URI.parse("file://#{normalized_path}"))
          else
            acc
          end
        end
      end || [] of Project

      projects << root_project
    rescue e
      # Failing that, create a project for the workspace root.
      [root_project]
    end
  end

  def distance_to_dependency(file_uri : URI, *, require_dependency = true) : Int32?
    relative = Path[file_uri.decoded_path].relative_to?(root_uri.decoded_path)
    return nil if relative.nil?

    if require_dependency && dependencies.present?
      return nil unless dependencies.includes?(file_uri.decoded_path)
    elsif relative.parts.first? == ".."
      return nil
    end

    relative.parts.size
  end

  # Path to the shards "lib" path for this project.
  def default_lib_path
    Path[@root_uri.decoded_path, "lib"].to_s
  end

  # Parses every project source file (src/ + lib/) into a single index.
  # No semantic pass: type names, method signatures and docs only, which is
  # enough to complete receivers like `workspace` before the first compile.
  private def build_source_index : SourceIndex?
    files = [] of String
    root = @root_uri.decoded_path

    src_dir = Path[root, "src"]
    files.concat(Dir.glob(Path[src_dir, "**", "*.cr"]).sort) if Dir.exists?(src_dir)

    lib_dir = Path[root, "lib"]
    files.concat(Dir.glob(Path[lib_dir, "*", "src", "**", "*.cr"]).sort) if Dir.exists?(lib_dir)

    indexes = [] of Marmennill::Lightweight::Index
    members = Lightweight::MemberSources.new
    imports = {} of String => Array(String)
    files.each do |file|
      next unless File.file?(file)
      requires = [] of String
      if index = Lightweight::Index.from_source(File.read(file), file, requires, require_graph.flags, members)
        indexes << index
        imports[file] = requires
      end
    end

    return if indexes.empty?

    LSP::Log.info { "[project] source index: #{indexes.size} files for #{root}" }
    SourceIndex.new(Lightweight::Index.merge(indexes), imports, members)
  end

  # Finds the best-fitting project to use for the given file. By default only
  # files that are dependencies of a project's entry point match; pass
  # *require_dependency* = false for a pure path-based fit.
  def self.best_fit_for_file(projects : Array(Project), file_uri : URI, *, require_dependency = true) : Project?
    project_distances = projects.compact_map do |p|
      distance = p.distance_to_dependency(file_uri, require_dependency: require_dependency)
      {p, distance} if distance
    end

    project_distances.sort_by(&.[1]).first?.try(&.[0])
  end
end

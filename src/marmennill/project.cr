require "digest/sha256"
require "yaml"
require "uri"
require "./ext/uri"
require "./lightweight/index"
require "./lightweight/summary"
require "./lightweight/member_bindings"
require "./project_call_diagnostics"
require "./lightweight/detached_snapshot"
require "./lightweight/project_snapshot"
require "./lightweight/snapshot_codec"

class Marmennill::Project
  # The project root filesystem uri.
  getter root_uri : URI
  @snapshot : Lightweight::ProjectSnapshot?
  @snapshot_configuration : Configuration?
  @snapshot_macro_env : Hash(String, String?)?
  @warm_stale = false
  @lock = Mutex.new(:reentrant)
  @epoch = 0_u64
  @dependencies = Set(String).new
  getter reference_index = Lightweight::ReferenceIndex.new
  getter overlay_state = OverlayState.new

  class OverlayState
    @lock = Mutex.new
    @file_facts = {} of String => Lightweight::FileLexicalFacts

    def file_facts
      @lock.synchronize { @file_facts.dup }
    end

    def replace_file_facts(file, source, *, ast = nil, syntax_error = false) : Bool
      digest = Digest::SHA256.hexdigest(source)
      return false if @lock.synchronize { @file_facts[file]?.try(&.content_hash) == digest }
      facts = Lightweight::FileLexicalFacts.from_source(file, source, ast: ast, syntax_error: syntax_error)
      @lock.synchronize { @file_facts[file] = facts }
      true
    end

    def remove_file_facts(file) : Bool
      @lock.synchronize { !@file_facts.delete(file).nil? }
    end
  end

  def epoch
    @lock.synchronize { @epoch }
  end

  def epoch=(value : UInt64)
    @lock.synchronize { @epoch = value }
  end

  def dependencies
    @lock.synchronize { @dependencies }
  end

  def snapshot
    @lock.synchronize { @snapshot }
  end

  def lightweight_index
    snapshot.try(&.index)
  end

  def semantic_summary
    snapshot.try(&.summary)
  end

  def detached_snapshot
    snapshot.try(&.detached_snapshot)
  end

  def current_snapshot?(snapshot : Lightweight::ProjectSnapshot) : Bool
    @lock.synchronize { !@warm_stale && installed?(snapshot) }
  end

  private def installed?(snapshot)
    @snapshot.same?(snapshot) && snapshot.generation.epoch == @epoch
  end

  def editor_snapshot?(snapshot : Lightweight::ProjectSnapshot, external : Hash(String, String)? = nil, &) : Bool
    return false if snapshot.changed_inputs(external)
    return false unless yield
    config = configuration
    return false unless config.entry_point && config == read_configuration && snapshot.inputs_match?(config.lib_path)
    @lock.synchronize do
      return false unless env = @snapshot_macro_env
      installed?(snapshot) && @configuration == config && @snapshot_configuration == config &&
        @dependencies == snapshot.dependencies && env.all? { |key, value| ENV[key]? == value }
    end
  end

  def call_diagnostics
    snapshot.try { |snap| snap.call_diagnostics if current_snapshot?(snap) }
  end

  MAX_WITNESS_FILES = 12

  record SourceIndex, index : Lightweight::Index, requires : Hash(String, Array(String)), members : Lightweight::MemberSources

  # Parse-only index of the project's own source files (src/ + lib/), built
  # lazily before the first compile so receivers of project types resolve
  # during the cold-start window. Invalidated when a project file is saved
  # or closed.
  @source_index : SourceIndex?
  @source_index_lock = Mutex.new

  def source_snapshot : SourceIndex?
    if existing = @source_index_lock.synchronize { @source_index }
      return existing
    end
    build_flags = require_graph.flags
    @source_index_lock.synchronize { @source_index ||= build_source_index(build_flags) }
  end

  def source_index : Lightweight::Index?
    source_snapshot.try(&.index)
  end

  def clear_source_index
    @source_index_lock.synchronize { @source_index = nil }
    @lock.synchronize do
      @startup_members = nil
      @startup_files = nil
      @member_cache = nil
      @require_graph = nil
    end
  end

  @require_graph : RequireGraph?

  def require_graph : RequireGraph
    @lock.synchronize do
      @require_graph ||= RequireGraph.new(default_lib_path, flags)
    end
  end

  # Workspace takes the document lock first, then holds this lock across
  # validation, installation and the corresponding saved diagnostics.
  def synchronize(&)
    @lock.synchronize { yield }
  end

  def install_snapshot(snapshot : Lightweight::ProjectSnapshot, expected_epoch : UInt64, *, warm_stale : Bool = false,
                       macro_env : Hash(String, String?)? = {} of String => String?) : Bool
    @lock.synchronize do
      generation = snapshot.generation
      return false unless @epoch == expected_epoch && generation.epoch == expected_epoch
      return false unless generation == snapshot.detached_snapshot.generation
      return false unless generation.compiler_version == Crystal::VERSION
      return false unless generation.flags == flags
      if entry = entry_point?
        return false unless generation.target == Utils.uri_to_path(entry)
      end
      if current = @snapshot
        return false if current.id >= snapshot.id
        return false if current.generation.epoch == expected_epoch && current.generation.mode.full_semantic? && generation.mode.top_level?
      end

      dependencies = snapshot.dependencies
      graph = RequireGraph.new(default_lib_path, flags)
      graph.compiled(snapshot.compiled_requires)
      if previous = @startup_files
        root = Utils.directory_prefix(root_path)
        if previous != dependencies.select(&.starts_with?(root)).to_set
          @startup_members = nil
          @startup_files = nil
        end
      end
      @member_cache = nil
      @dependencies = dependencies
      @require_graph = graph
      @reference_index.load_edges(snapshot.compiled_edges)
      @compile_fingerprint = nil
      @warm_stale = warm_stale
      @snapshot_configuration = configuration
      @snapshot_macro_env = macro_env.try(&.dup)
      @snapshot = snapshot
      true
    end
  end

  def required_files(document : String, sources : Hash(String, String), prelude_imports : Hash(String, Array(String))? = nil, *, snap = snapshot)
    @lock.synchronize do
      # A delayed scope lookup must use the same imports as its query.
      unless snap.same?(@snapshot)
        graph = RequireGraph.new(default_lib_path, snap.try(&.generation.flags) || flags)
        graph.compiled(snap.compiled_requires) if snap
        return graph.reachable(snap.try(&.generation.target) || entry_point?.try { |uri| Utils.uri_to_path(uri) }, document, sources, nil, prelude_imports)
      end
      if sources.empty? && @require_graph.try(&.compiled?) && snap && snap.includes?(document)
        return snap.dependencies
      end
      require_graph.reachable(entry_point?.try { |uri| Utils.uri_to_path(uri) }, document, sources, @source_index.try(&.requires), prelude_imports)
    end
  end

  # The manifest and the derived settings must come from the same read.
  record Configuration, entry_point : URI?, kind : Symbol, flags : Array(String),
    lib_path : String, shard_yaml_sha256 : String?, shard_lock_sha256 : String?

  property compile_fingerprint : CompileFingerprint?
  @configuration : Configuration?

  record CompileFingerprintData,
    recorded_requires : Array({String, String?}),
    resolved_requires : Array(Array(String)),
    dependencies : Array(String),
    digests : Hash(String, String),
    has_opaque_macros : Bool,
    macro_env : Hash(String, String?),
    gc_version_probe : String?,
    search_paths : Array(String) do
    include Marmennill::Lightweight::SnapshotCodec::Value

    def self.from_program(program : Crystal::Program)
      new(program.recorded_requires.map { |edge| {edge.filename, edge.relative_to} },
        program.resolved_requires.dup, program.requires.to_a, program.source_digests.dup,
        program.has_opaque_macros, program.macro_env.dup, program.gc_version_probe,
        program.crystal_path.entries.map { |path| File.expand_path(path) })
    end
  end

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
      load_data(CompileFingerprintData.from_program(program)) if program
    end

    def self.from_data(outcome : CompileOutcome, configuration : Configuration, data : CompileFingerprintData)
      new(outcome, configuration).tap(&.load_data(data))
    end

    protected def load_data(data : CompileFingerprintData)
      @recorded_requires = data.recorded_requires
      @resolved_requires = data.resolved_requires
      @dependencies = data.dependencies
      @digests = data.digests
      @has_opaque_macros = data.has_opaque_macros
      @macro_env = data.macro_env
      @gc_version_probe = data.gc_version_probe
      @search_paths = data.search_paths
    end

    def matches?(current : Configuration, path : String? = nil, contents : String? = nil) : Bool
      return false unless outcome.complete_semantic? && !has_opaque_macros
      return false unless shard_yaml_sha256 && configuration == current
      return false unless entry = entry_point
      return false if path && !digests.has_key?(path)
      return false unless digests.has_key?(Utils.uri_to_path(entry))
      return false unless macro_inputs_match?
      inputs_current?(path, contents)
    end

    def macro_inputs_match? : Bool
      return false unless @macro_env.all? { |key, value| ENV[key]? == value }
      if version = @gc_version_probe
        output = IO::Memory.new
        status = Process.run("pkg-config", ["bdw-gc", "--silence-errors", "--modversion"], output: output)
        # Match the prelude's fallback when bdw-gc.pc is unavailable.
        return false unless (status.success? ? output.to_s : "0.0.0") == version
      end

      true
    rescue IO::Error
      false
    end

    # Publication and unchanged-save checks must agree about the files
    # actually selected, including an added wildcard or shadowing shard.
    def inputs_current?(path : String? = nil, contents : String? = nil) : Bool
      return false unless dependencies.all? { |file| digests.has_key?(file) } && recorded_requires.size == resolved_requires.size
      resolver = Crystal::CrystalPath.for_project(lib_path)
      return false unless resolver.entries == @search_paths
      recorded_requires.each_with_index do |(name, relative_to), index|
        return false unless resolver.find(name, relative_to) == resolved_requires[index]
      end
      hex = Bytes.new(64)
      sha = Digest::SHA256.new
      digests.all? do |file, digest|
        if file == path && contents
          Digest::SHA256.hexdigest(contents) == digest
        else
          sha.reset.file(file).hexfinal(hex)
          hex == digest.to_slice
        end
      end
    rescue File::Error | IO::Error | Crystal::CrystalPath::NotFoundError
      false
    end
  end

  def configuration : Configuration
    @lock.synchronize { @configuration || apply_configuration(read_configuration) }
  end

  def apply_configuration(config : Configuration) : Configuration
    @lock.synchronize do
      if !@snapshot && (entry = config.entry_point)
        @dependencies << Utils.uri_to_path(entry)
      end
      @configuration = config
    end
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
    manifest = File.read(Path[root_path, "shard.yml"])
    yaml = YAML.parse(manifest)
    entry, kind = resolve_target(yaml)
    flags = (yaml.dig?("marmennill", "flags") || yaml.dig?("crystalline", "flags")).try(&.as_a.map(&.as_s)) || [] of String
    lock_digest = begin
      Digest::SHA256.hexdigest(File.read(Path[root_path, "shard.lock"]))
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
    if main && File.file?(path = Path[root_path, main].normalize)
      return {Utils.parse_file_uri(path.to_s), :target}
    elsif yaml.dig?("targets", name).nil?
      [name, name.tr("-", "_")].uniq.each do |candidate|
        path = Path[root_path, "src", "#{candidate}.cr"]
        return {Utils.parse_file_uri(path.to_s), :library_root} if File.file?(path)
      end
    end
    {nil, :none}
  end

  @startup_files : Set(String)?
  @startup_members : Lightweight::MemberBindings::Bodies?
  @member_cache : {Hash(String, String), Lightweight::Index?, Lightweight::MemberBindings?, Lightweight::Index}?

  def prepare_member_bindings
    return if @lock.synchronize { @startup_members }
    return unless snapshot = source_snapshot
    prelude = Lightweight::PreludeIndex.available[0]
    changes = {} of String => String
    if bindings = member_context(snapshot, changes, prelude)
      snapshot.index.types.each_value do |template|
        next unless template.name.includes?('(') && !template.ivars.empty?
        next if prelude.try(&.types.has_key?(template.name))
        bindings.prepare(template)
      end
      if @source_index_lock.synchronize { @source_index == snapshot }
        @lock.synchronize do
          @startup_members = bindings.bodies
          @startup_files = bindings.required.select(&.starts_with?(Utils.directory_prefix(root_path))).to_set
        end
      end
    end
  rescue error
    LSP::Log.debug(exception: error) { "Could not index generic member bindings" }
  end

  def member_body(definition, file, owner, changes, prelude)
    return unless site = Lightweight::MethodSite.for(definition, file)
    if changes.empty? && (prepared = @lock.synchronize { @startup_members })
      return prepared[site]?
    end
    member_bindings(changes, prelude, file).try(&.for(definition, file, owner))
  end

  def member_bindings(changes, prelude, file : String? = nil)
    return unless snapshot = source_snapshot
    return if file && !snapshot.members.files.has_key?(file) && !changes.has_key?(file)
    cached = @member_cache
    unless cached && cached[0] == changes && cached[1].same?(prelude) && cached[3].same?(snapshot.index)
      cached = @member_cache = {changes, prelude, member_context(snapshot, changes, prelude), snapshot.index}
    end
    cached[2]
  end

  def sources_calling(file : String, method : String, changes : Hash(String, String), prelude_imports : Hash(String, Array(String))?, edited : Lightweight::MemberSources? = nil) : Hash(String, String)
    callers = changes.select do |path, source|
      data = edited.try(&.files[path]?)
      !data || data.source != source || data.calls.includes?(method) || (method == "initialize" && data.calls.includes?("new"))
    end
    if snapshot = source_snapshot
      snapshot.members.files.each do |path, data|
        callers[path] = data.source if data.calls.includes?(method) && !changes.has_key?(path)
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
    required = required_files(Utils.uri_to_path(entry), changes, prelude.try(&.imports))
    changes = changes.select { |file, _| required.includes?(file) } unless changes.empty?
    members = changes.empty? ? snapshot.members : Lightweight::MemberSources.new(snapshot.members.files.dup)
    indexes = changes.map do |file, source|
      Lightweight::Index.from_source(source, file, members: members) || return
    end
    root = Utils.directory_prefix(root_path)
    return if required.any? { |file| file.starts_with?(root) && !members.files.has_key?(file) }
    overlay = Lightweight::Index.merge(indexes) unless indexes.empty?
    query = Lightweight::Query.new(snapshot.index, overlay: overlay, secondary: prelude, replaced_files: overlay.try(&.source_files))
    Lightweight::MemberBindings.new(members, required, query)
  end

  getter root_path : String

  def initialize(@root_uri)
    @root_path = Utils.uri_to_path(@root_uri)
  end

  # Finds and returns an array of all projects in the workspace root.
  def self.find_in_workspace_root(workspace_root_uri : URI) : Array(Project)
    root_project = Project.new(workspace_root_uri)
    # First, check for a Marmennill project file.
    begin
      path = Path[root_project.root_path, "shard.yml"]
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
            normalized_path = Path[root_project.root_path, path].normalize
            acc << Project.new(Utils.parse_file_uri(normalized_path.to_s))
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
    path = Utils.uri_to_path(file_uri)
    relative = Path[path].relative_to?(root_path)
    return nil if relative.nil?

    if require_dependency && dependencies.present?
      return nil unless dependencies.includes?(path)
    elsif relative.parts.first? == ".."
      return nil
    end

    relative.parts.size
  end

  # Path to the shards "lib" path for this project.
  def default_lib_path
    Path[root_path, "lib"].to_s
  end

  # Parses every project source file (src/ + lib/) into a single index.
  # No semantic pass: type names, method signatures and docs only, which is
  # enough to complete receivers like `workspace` before the first compile.
  private def build_source_index(build_flags : Set(String)) : SourceIndex?
    files = [] of String
    root = root_path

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
      if index = Lightweight::Index.from_source(File.read(file), file, requires, build_flags, members)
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

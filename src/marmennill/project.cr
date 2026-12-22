require "./snapshot_issue"
require "digest/sha256"
require "yaml"
require "json"
require "uri"
require "./ext/uri"
require "./lightweight/index"
require "./lightweight/workspace_symbol"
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
  @snapshot_macro_file_exists = {} of String => Bool
  @warm_stale = false
  @lock = Mutex.new(:reentrant)
  @epoch = 0_u64
  @dependencies = Set(String).new
  getter symbol_inventory = Lightweight::WorkspaceSymbol::Inventory.new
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
    return false unless @lock.synchronize { !@warm_stale && installed?(snapshot) }
    editor_snapshot?(snapshot) { true }
  end

  def warm_stale? : Bool
    @lock.synchronize { @warm_stale }
  end

  def macro_inputs_match?(snapshot) : Bool
    @lock.synchronize do
      return false unless @snapshot.same?(snapshot) && (env = @snapshot_macro_env)
      env.all? { |key, value| ENV[key]? == value } &&
        @snapshot_macro_file_exists.all? { |path, exists| File.exists?(path) == exists }
    end
  end

  def macro_presence_input?(path : String)
    @lock.synchronize { @snapshot_macro_file_exists.has_key?(path) }
  end

  private def installed?(snapshot)
    @snapshot.same?(snapshot) && snapshot.generation.epoch == @epoch
  end

  def editor_snapshot?(snapshot : Lightweight::ProjectSnapshot, external : Hash(String, String)? = nil, *, overlays : Hash(String, String)? = nil, &) : Bool
    return false if snapshot.changed_inputs(external, overlays: overlays)
    return false unless yield
    config = configuration
    return false unless config.entry_point && config == read_configuration && snapshot.inputs_match?(config.lib_path)
    @lock.synchronize do
      installed?(snapshot) && @configuration == config && @snapshot_configuration == config &&
        snapshot.dependencies_equal?(@dependencies) && macro_inputs_match?(snapshot)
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
  @watched_sources = Set(String).new

  # Keep extra files reported by the editor visible to navigation without
  # implicitly importing every unrelated file in the project root.
  def watched_source(path : String, deleted : Bool)
    return unless workspace_source?(path)
    @source_index_lock.synchronize do
      deleted ? @watched_sources.delete(path) : @watched_sources.add(path)
    end
  end

  def watched_sources_snapshot : Array(String)
    @source_index_lock.synchronize { @watched_sources.to_a }
  end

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

  def workspace_source?(path : String) : Bool
    path.ends_with?(".cr") && owns_path?(path) &&
      !path.starts_with?(Utils.directory_prefix(default_lib_path)) && !Path[path].parts.includes?(".git")
  end

  def self.ignored_source_directory?(name : String, &at_root : -> Bool) : Bool
    name.in?(".git", "node_modules", "vendor") || (name == "lib" && yield)
  end

  def workspace_source_paths : Array(String)
    files = [] of String
    pending = [root_path]
    while dir = pending.pop?
      begin
        Dir.each_child(dir) do |child|
          next if Project.ignored_source_directory?(child) { dir == root_path }
          path = File.join(dir, child)
          if File.directory?(path)
            pending << path unless File.symlink?(path) || @nested_roots.includes?(path)
          elsif path.ends_with?(".cr") && File.file?(path)
            files << path
          end
        end
      rescue File::Error
        # A checkout can move a directory while the inventory is enumerated.
      end
    end
    files.sort!
  end

  # Do not mutate a published generation while requests may still hold it.
  # Fall back to the source index until the debounced compile publishes.
  def disk_changed(config : Configuration)
    clear_source_index
    @lock.synchronize do
      @epoch += 1_u64
      @snapshot = nil
      @warm_stale = false
      @compile_fingerprint = nil
      @dependencies = Set(String).new
      @reference_index.load_edges(nil)
      apply_configuration(config)
    end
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
                       macro_env : Hash(String, String?)? = {} of String => String?,
                       macro_file_exists = {} of String => Bool) : Bool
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
      @snapshot_macro_file_exists = macro_file_exists.dup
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
    lib_path : String, shard_yaml_sha256 : String?, shard_lock_sha256 : String?,
    secondary_targets : Hash(String, String) = {} of String => String,
    limits : SnapshotLimits = SnapshotLimits.new do
    def max_snapshot_mb
      limits.mb
    end

    def limit_source
      limits.source
    end
  end

  # Invalid layers are resolved only once their inherited value is known.
  record Settings, flags : Array(String)? = nil, main : String? = nil, target : String? = nil,
    max_snapshot_mb : Int32? = nil, limit_source : String? = nil,
    invalid_sources : Array(String) = [] of String do
    def self.parse(value, source = "editor")
      return new unless map = value.try(&.as_h?)
      flags = map["flags"]?.try(&.as_a?).try(&.compact_map(&.as_s?))
      settings = new(flags, map["main"]?.try(&.as_s?), map["target"]?.try(&.as_s?))
      keys = source == "editor" ? %w(maxSnapshotMB max_snapshot_mb) : %w(max_snapshot_mb)
      keys.each do |key|
        next unless item = map[key]?
        next if item.raw.nil? && source == "editor"
        if mb = SnapshotLimits.parse(item.raw, allow_string: false)
          return settings.copy_with(max_snapshot_mb: mb, limit_source: source)
        end
        settings.invalid_sources << source
      end
      settings
    end

    def self.environment
      raw = ENV["MARMENNILL_MAX_SNAPSHOT_MB"]?
      return new unless raw && !raw.strip.empty?
      if mb = SnapshotLimits.parse(raw)
        new(max_snapshot_mb: mb, limit_source: "env")
      else
        new(invalid_sources: ["env"])
      end
    end

    def self.from_lsp(value : JSON::Any?)
      parse(value.try(&.as_h?).try(&.["marmennill"]?)).over(parse(value))
    end

    def over(other : Settings)
      chosen = main || target ? self : other
      chosen.copy_with(flags: flags || other.flags,
        max_snapshot_mb: max_snapshot_mb || other.max_snapshot_mb,
        limit_source: limit_source || other.limit_source, invalid_sources: invalid_sources + other.invalid_sources)
    end

    def limits
      policy = SnapshotLimits.new(max_snapshot_mb || SnapshotLimits::DEFAULT_MB, limit_source || "default")
      invalid_sources.each do |layer|
        layer = "env (MARMENNILL_MAX_SNAPSHOT_MB)" if layer == "env"
        SnapshotIssue.new("invalid_setting", "configuration",
          "Invalid max_snapshot_mb in #{layer} (expected 1..512). Using #{policy.mb} MiB from #{policy.source}.",
          limit_source: policy.source).log
      end
      policy
    end
  end

  def settings=(settings : Settings)
    @lock.synchronize { @settings = settings }
  end

  def secondary_targets : Hash(String, String)
    configuration.secondary_targets
  end

  property compile_fingerprint : CompileFingerprint?
  @configuration : Configuration?

  record CompileFingerprintData,
    recorded_requires : Array({String, String?}),
    resolved_requires : Array(Array(String)),
    dependencies : Array(String),
    digests : Hash(String, String),
    has_opaque_macros : Bool,
    macro_env : Hash(String, String?),
    macro_file_exists : Hash(String, Bool),
    gc_version_probe : String?,
    search_paths : Array(String),
    has_run_macros : Bool = false,
    has_reflective_macros : Bool = false,
    macro_read_files : Array(String) = [] of String,
    macro_line_files : Array(String) = [] of String,
    macro_body_files : Array(String) = [] of String,
    macro_doc_files : Array(String) = [] of String do
    include Marmennill::Lightweight::SnapshotCodec::Value

    def self.from_program(program : Crystal::Program)
      new(program.recorded_requires.map { |edge| {edge.filename, edge.relative_to} },
        program.resolved_requires.dup, program.requires.to_a, program.source_digests.dup,
        program.has_opaque_macros, program.macro_env.dup, program.macro_file_exists.dup, program.gc_version_probe,
        program.crystal_path.entries.map { |path| File.expand_path(path) },
        program.has_run_macros, program.has_reflective_macros, program.macro_read_files.to_a, program.macro_line_files.to_a,
        program.macro_body_files.to_a, program.macro_doc_files.to_a)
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
    getter has_run_macros : Bool = false
    getter has_reflective_macros = false
    getter macro_read_files = Set(String).new
    getter macro_line_files = Set(String).new
    getter macro_body_files = Set(String).new
    getter macro_doc_files = Set(String).new
    @macro_env = {} of String => String?
    @macro_file_exists = {} of String => Bool
    @search_paths = [] of String
    @gc_version_probe : String?
    @stdlib_files = {} of String => File::Info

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
      @has_run_macros = data.has_run_macros
      @has_reflective_macros = data.has_reflective_macros
      @macro_read_files = data.macro_read_files.to_set
      @macro_line_files = data.macro_line_files.to_set
      @macro_body_files = data.macro_body_files.to_set
      @macro_doc_files = data.macro_doc_files.to_set
      @macro_env = data.macro_env
      @macro_file_exists = data.macro_file_exists
      @gc_version_probe = data.gc_version_probe
      @search_paths = data.search_paths
    end

    def matches?(current : Configuration, path : String? = nil, contents : String? = nil, *,
                 snapshot : Lightweight::ProjectSnapshot? = nil, allow_opaque_commands : Bool = false) : Bool
      return false unless outcome.complete_semantic?
      return false if has_run_macros
      return false if has_opaque_macros && !allow_opaque_commands
      return false unless shard_yaml_sha256 && configuration == current
      return false unless entry = entry_point
      return false if path && !digests.has_key?(path)
      return false unless digests.has_key?(Utils.uri_to_path(entry))
      # The installed snapshot has already expanded the require search
      # candidates. Reuse them on save instead of resolving every import.
      if snapshot
        return false unless snapshot.generation.source_digests == digests
        return false unless snapshot.inputs_match?(lib_path)
        # Publication and cache restore already verified the toolchain's
        # fixed Boehm probe. Recheck all user macro inputs on every save.
        return tracked_inputs_match? && digests_match?(path, contents, on_save: true)
      end
      macro_inputs_match? && inputs_current?(path, contents)
    end

    private def tracked_inputs_match?
      @macro_env.all? { |key, value| ENV[key]? == value } &&
        @macro_file_exists.all? { |path, exists| File.exists?(path) == exists }
    end

    def macro_inputs_match? : Bool
      return false unless tracked_inputs_match?
      if version = @gc_version_probe
        return version == "0.0.0" unless Process.find_executable("pkg-config")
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
      # Record identities before validating the bytes. A concurrent
      # rewrite during publication must not authorize later reuse.
      roots = @search_paths.skip(1).compact_map do |dir|
        Utils.directory_prefix(dir) if dependencies.includes?(File.join(dir, "prelude.cr"))
      end
      project = Utils.directory_prefix(File.dirname(lib_path))
      stdlib = {} of String => File::Info
      dependencies.each do |file|
        next if file.starts_with?(project) || macro_read_files.includes?(file)
        stdlib[file] = File.info(file) if roots.any? { |dir| file.starts_with?(dir) }
      end
      return false unless digests_match?(path, contents)
      @stdlib_files = stdlib
      true
    rescue IO::Error | Crystal::CrystalPath::NotFoundError
      false
    end

    # Only the no-op save path may reuse metadata for the installed
    # standard library. Project files, shards and read_file inputs always
    # receive byte checks, even after a same-size, same-mtime rewrite.
    private def digests_match?(path, contents, *, on_save = false)
      hex = Bytes.new(64)
      sha = Digest::SHA256.new
      digests.each do |file, digest|
        if file == path && contents
          return false unless Digest::SHA256.hexdigest(contents) == digest
          next
        end
        if on_save && (previous = @stdlib_files[file]?) && (info = File.info?(file))
          next if info.same_file?(previous) && info.size == previous.size && info.modification_time == previous.modification_time
        end
        sha.reset.file(file).hexfinal(hex)
        return false unless hex == digest.to_slice
      end
      true
    rescue IO::Error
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
      reset_snapshot_policy(config)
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

  private def local_settings
    path = File.join(root_path, ".marmennill.yml")
    value = YAML.parse(File.read(path))
    raise ArgumentError.new("Expected a mapping") unless value.as_h?
    Settings.parse(value, ".marmennill.yml")
  rescue File::NotFoundError
    Settings.new
  rescue ex : YAML::Error | IO::Error | ArgumentError
    SnapshotIssue.new("invalid_configuration", "configuration", "Cannot read #{path}: #{ex.message}").log
    Settings.new
  end

  def read_configuration : Configuration
    file = File.join(root_path, "shard.yml")
    manifest = File.read(file) if File.file?(file)
    yaml = YAML.parse(manifest || "{}").as_h
    targets = {} of String => String
    yaml["targets"]?.try(&.as_h?).try &.each do |name, spec|
      if main = spec.as_h?.try(&.["main"]?).try(&.as_s?)
        targets[name.to_s] = main
      end
    end
    shard = Settings.parse(yaml["marmennill"]?, "shard.yml").over(Settings.parse(yaml["crystalline"]?, "crystalline"))
    settings = @lock.synchronize { @settings }.over(Settings.environment).over(local_settings).over(shard)
    entry, kind = resolve_target(yaml["name"]?.try(&.as_s?), targets, settings)
    lock_digest = begin
      Digest::SHA256.hexdigest(File.read(Path[root_path, "shard.lock"]))
    rescue File::NotFoundError
      nil
    end
    Configuration.new(entry, kind, settings.flags || [] of String, default_lib_path,
      manifest.try { |bytes| Digest::SHA256.hexdigest(bytes) }, lock_digest, targets, settings.limits)
  rescue ex
    SnapshotIssue.new("invalid_configuration", "configuration", "Could not read configuration for #{root_uri}: #{ex.message}").log
    fallback = @lock.synchronize { @settings }.over(Settings.environment).over(local_settings)
    Configuration.new(nil, :none, fallback.flags || [] of String, default_lib_path, nil, nil, limits: fallback.limits)
  end

  private def resolve_target(name, targets, settings)
    override = settings.main || settings.target.try { |target| targets[target]? || target }
    candidates = [override, name.try { |key| targets[key]? }].compact
    candidates.concat(targets.values)
    candidates.uniq.each do |main|
      path = File.expand_path(main, dir: root_path)
      return {Utils.parse_file_uri(path), :target} if File.file?(path)
    end
    if name && !targets.has_key?(name)
      [name, name.tr("-", "_")].uniq.each do |candidate|
        path = Path[root_path, "src", "#{candidate}.cr"]
        return {Utils.parse_file_uri(path.to_s), :library_root} if File.file?(path)
      end
    end
    {nil, :none}
  end

  # A spec or an independent executable must never replace the primary
  # generation. Check fresh relative imports too (e.g. a new wildcard file).
  def diagnostic_target(path : String) : String
    return path unless entry = entry_point?.try { |uri| Utils.uri_to_path(uri) }
    return entry if path == entry
    return path if path.ends_with?("_spec.cr")
    return entry if dependencies.includes?(path)
    return path unless path.starts_with?(File.join(root_path, "src", "")) || path.starts_with?(Utils.directory_prefix(default_lib_path))

    targets = secondary_targets.values.map { |main| File.expand_path(main, dir: root_path) }
      .reject { |main| main == entry || !File.file?(main) }
    return path if targets.includes?(path)
    if main = targets.select { |candidate| path.starts_with?(Utils.directory_prefix(candidate.chomp(".cr"))) }.max_by?(&.size)
      return main
    end

    @lock.synchronize do
      return entry if require_graph.imports_source?(entry, path)
      targets.find { |main| require_graph.imports_source?(main, path) } || path
    end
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

  @nested_roots = Set(String).new

  def initialize(@root_uri, @settings = Settings.new)
    @root_path = File.expand_path(Utils.uri_to_path(@root_uri))
  end

  protected def exclude_project(path)
    @nested_roots << path if path.starts_with?(Utils.directory_prefix(root_path))
  end

  def owns_path?(path : String) : Bool
    path.starts_with?(Utils.directory_prefix(root_path)) &&
      @nested_roots.none? { |child| path.starts_with?(Utils.directory_prefix(child)) }
  end

  def self.find_in_workspace_root(workspace_root_uri : URI, settings = Settings.new) : Array(Project)
    root = File.expand_path(Utils.uri_to_path(workspace_root_uri))
    manifest = File.join(root, "shard.yml")
    patterns = begin
      if File.file?(manifest)
        yaml = YAML.parse(File.read(manifest))
        (yaml.dig?("marmennill", "projects") || yaml.dig?("crystalline", "projects")).try(&.as_a?).try(&.compact_map(&.as_s?))
      end
    rescue YAML::Error | IO::Error
      nil
    end
    roots = [] of String
    if patterns
      patterns.each do |pattern|
        Dir.glob(Path[File.expand_path(pattern, dir: root)]).sort.each do |dir|
          next if Path[dir].relative_to(root).parts.first? == "lib"
          roots << dir if File.file?(File.join(dir, "shard.yml"))
        end
      end
    else
      discover_children(root, 3, roots)
    end
    roots << root if roots.empty? || File.file?(manifest)
    projects = roots.uniq.map { |dir| Project.new(Utils.parse_file_uri(dir), settings) }
    projects.each { |project| roots.each { |dir| project.exclude_project(dir) } }
    projects
  end

  private def self.discover_children(root, depth, roots) : Nil
    return if depth == 0
    Dir.children(root).sort.each do |name|
      next if name.starts_with?('.') || name.in?("lib", "node_modules", "vendor")
      dir = File.join(root, name)
      next unless File.directory?(dir) && !File.symlink?(dir)
      roots << dir if File.file?(File.join(dir, "shard.yml"))
      discover_children(dir, depth - 1, roots)
    end
  rescue File::Error
    # Ignore inaccessible subtrees without losing the other projects.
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
    files.concat(@watched_sources).uniq!
    files.each do |file|
      next unless owns_path?(file) && File.file?(file)
      requires = [] of String
      source = begin
        File.read(file)
      rescue File::Error
        next
      end
      if index = Lightweight::Index.from_source(source, file, requires, build_flags, members)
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
    path = Utils.uri_to_path(file_uri)
    if owner = projects.select(&.owns_path?(path)).max_by?(&.root_path.size)
      return owner if !require_dependency || owner.dependencies.empty? || owner.dependencies.includes?(path)
      return nil
    end
    # Shared external dependencies (e.g. the stdlib) have no workspace root.
    project_distances = projects.compact_map do |p|
      distance = p.distance_to_dependency(file_uri, require_dependency: require_dependency)
      {p, distance} if distance
    end

    project_distances.sort_by(&.[1]).first?.try(&.[0])
  end
end

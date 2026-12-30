require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias SnapCache = Marmennill::Lightweight::SnapshotCache

# Compute both checksums over the concatenated sections independently of the writer.
private def write_snap_entry(path, meta, blob)
  encoded = Marmennill::WorkerProtocol.encode(meta)
  body = encoded + blob
  File.open(path, "w") do |file|
    file << SnapCache::MAGIC
    file.write_bytes(SnapCache::FORMAT_VERSION, SnapCache::FORMAT)
    file.write_bytes(encoded.size.to_u32, SnapCache::FORMAT)
    file.write_bytes(blob.size.to_u64, SnapCache::FORMAT)
    file.write_bytes(Digest::CRC32.checksum(body), SnapCache::FORMAT)
    file.write(Digest::SHA256.digest(body))
    file.write(body)
  end
end

private def snap_test_server
  LSP::Server.new(IO::Memory.new, IO::Memory.new)
end

private def wait_for_file(path : String, timeout : Time::Span = 5.seconds) : Bool
  deadline = Time.instant + timeout
  until File.file?(path)
    return false if Time.instant >= deadline
    sleep 10.milliseconds
  end
  true
end

private def open_snap_doc(workspace, path : String, text : String? = nil, version : Int32 = 1, *, server : LSP::Server? = nil) : URI
  uri = Marmennill::Utils.parse_file_uri(path)
  body = text || File.read(path)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: version, text: body)), server: server)
  uri
end

private def with_snap_project(files : Hash(String, String), *, shard_yml : String = "name: sample\n", shard_lock : String? = nil, &)
  root = File.join(Dir.tempdir, "marmennill-snapshot-#{Random::Secure.hex(6)}")
  cache_dir = File.join(root, ".snap-cache")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), shard_yml)
  File.write(File.join(root, "shard.lock"), shard_lock) if shard_lock
  files.each do |rel, body|
    full = File.join(root, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, body)
  end
  prev_dir = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  prev_enabled = ENV["MARMENNILL_SNAPSHOT_CACHE"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = cache_dir
  ENV.delete("MARMENNILL_SNAPSHOT_CACHE")
  yield root, cache_dir
ensure
  if prev_dir
    ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = prev_dir
  else
    ENV.delete("MARMENNILL_SNAPSHOT_CACHE_DIR")
  end
  if prev_enabled
    ENV["MARMENNILL_SNAPSHOT_CACHE"] = prev_enabled
  else
    ENV.delete("MARMENNILL_SNAPSHOT_CACHE")
  end
  FileUtils.rm_rf(root) if root
end

class Marmennill::Workspace
  def restored_sites(uri)
    request_state(@opened_documents[uri.to_s]).sites
  end

  def flush_pending_save_for_spec(project)
    job = @pending_saves.delete(project).not_nil!
    @saving.delete(project)
    save_snapshot(project, job)
  end
end

private def edit_snap_doc(workspace, server, uri, text, version)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: text)],
  ))
end

private def last_snap_report(output, uri, version)
  report = LSP::PublishDiagnosticsNotification.from_json(output.to_s.rpartition("\r\n\r\n").last).params
  report.uri.should eq(uri.to_s)
  report.version.should eq(version)
  report.diagnostics
end

private def with_cached_target(files, &)
  manifest = "name: sample\ntargets:\n  sample:\n    main: src/sample.cr\n"
  with_snap_project(files, shard_yml: manifest) do |root, _|
    output = IO::Memory.new
    server = LSP::Server.new(IO::Memory.new, output)
    first = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    first.compile(server, first.projects.first.entry_point?.not_nil!, wants_doc: true).not_nil!.committed.should be_true
    first.shutdown

    ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    begin
      yield root, server, ws, ws.projects.first, output
    ensure
      ws.shutdown
    end
  end
end

describe Marmennill::Lightweight::SnapshotCache do
  it "releases the superseded buffer immediately and the replacement after persisting it" do
    with_snap_project({"src/sample.cr" => "class Original\nend\n"}) do |root, _|
      server = snap_test_server
      ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      project = ws.projects.first
      uri = project.entry_point?.not_nil!
      ws.@saving.add(project)
      ws.compile(server, uri).not_nil!.committed.should be_true
      first = ws.@pending_saves[project].bytes.not_nil!
      first.size.should eq(project.snapshot_status.snapshot_bytes)

      File.write(File.join(root, "src/sample.cr"), "class Replacement\nend\n")
      ws.compile(server, uri, ignore_cached_result: true).not_nil!.committed.should be_true
      expect_raises(IO::Error) { first.to_slice }
      second = ws.@pending_saves[project].bytes.not_nil!
      second.size.should eq(project.snapshot_status.snapshot_bytes)
      ws.flush_pending_save_for_spec(project)
      expect_raises(IO::Error) { second.to_slice }
      project.snapshot_status.cache_save.not_nil!.status.should eq("saved")
      restored = SnapCache.load(root, project.configuration, epoch: project.epoch).restored.not_nil!
      restored.snapshot.index.types.has_key?("Replacement").should be_true
    ensure
      ws.try(&.shutdown)
    end
  end

  it "rechecks the positional rest binding after an exact restore and signature edits" do
    source = <<-'CRYSTAL'
      class Packet
        def pack(*items)
          items
        end
      end
      CRYSTAL
    with_cached_target({"src/sample.cr" => source}) do |root, server, ws, project, _|
      ws.restore_cached_snapshot(server, project).should eq(SnapCache::RestoreKind::ExactHit)
      uri = open_snap_doc(ws, File.expand_path("src/sample.cr", root))
      position = LSP::Position.new(line: 2, character: source.lines[2].index!("items"))
      targets = -> { ws.type_definitions(server, uri, position).map { |loc| File.basename(loc.uri) } }
      targets.call.should eq(["tuple.cr"])
      ws.hover(server, uri, position).should be_nil

      edit_snap_doc(ws, server, uri, source.sub("*items", "items : Packet"), 2)
      targets.call.should eq(["sample.cr"])
      edit_snap_doc(ws, server, uri, source.sub("*items", "**items"), 3)
      targets.call.should be_empty
      edit_snap_doc(ws, server, uri, source + "\nPacket.new.pack(1, true)\n", 4)
      targets.call.should eq(["tuple.cr"])
      ws.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("items : Tuple(Int32, Bool)")
      edit_snap_doc(ws, server, uri, source, 5)
      targets.call.should eq(["tuple.cr"])
      ws.hover(server, uri, position).should be_nil
    end
  end

  it "saves complete semantic snapshots, restores exact hits across restarts, and hits reusable_compile" do
    sample_cr = <<-CR
      require "./helper"

      box = Helper.make_box
      box.value
      CR
    helper_cr = <<-CR
      module Helper
        class Box
          def value : Int32
            42
          end
        end

        def self.make_box : Box
          Box.new
        end
      end
      CR

    with_snap_project({"src/sample.cr" => sample_cr, "src/helper.cr" => helper_cr}) do |root, cache_dir|
      server1 = snap_test_server
      ws1 = Marmennill::Workspace.new(server1, Marmennill::Utils.path_to_uri(root))
      project1 = ws1.projects.first
      project1.epoch = 7_u64
      uri = open_snap_doc(ws1, File.expand_path("src/sample.cr", root), version: 42)
      summary1 = ws1.compile(server1, uri, wants_doc: true)
      summary1.should_not be_nil
      summary1.not_nil!.outcome.should eq(Marmennill::CompileOutcome::CompleteSemantic)
      original = project1.snapshot.not_nil!
      original.doc_versions[uri.to_s].version.should eq(42)
      original.generation.dependency_versions[Marmennill::Utils.uri_to_path(uri)].should eq(42)

      cache_path = SnapCache.cache_path(root, project1.configuration, dir: cache_dir).not_nil!
      wait_for_file(cache_path).should be_true

      server2 = snap_test_server
      ws2 = Marmennill::Workspace.new(server2, Marmennill::Utils.path_to_uri(root))
      project2 = ws2.projects.first
      project2.epoch = 2_u64
      kind = ws2.restore_cached_snapshot(server2, project2)
      kind.should eq(SnapCache::RestoreKind::ExactHit)
      project2.snapshot.should_not be_nil
      project2.compile_fingerprint.should_not be_nil
      restored = project2.snapshot.not_nil!
      restored.id.should be > original.id
      restored.generation.epoch.should eq(2_u64)
      restored.detached_snapshot.generation.should eq(restored.generation)
      restored.doc_versions.should be_empty
      restored.generation.dependency_versions.should be_empty
      restored.dependencies.should eq(original.dependencies)
      restored.compiled_requires.should eq(original.compiled_requires)

      summary2 = ws2.compile(server2, uri, wants_doc: true)
      summary2.should_not be_nil
      summary2.not_nil!.committed.should be_false
      summary2.not_nil!.snapshot_id.should eq(restored.id)

      open_snap_doc(ws2, File.expand_path("src/sample.cr", root))
      hover = ws2.hover(server2, uri, LSP::Position.new(line: 3, character: 4))
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")

      tdef = ws2.type_definitions(server2, uri, LSP::Position.new(line: 2, character: 0))
      tdef.any? { |loc| loc.uri.ends_with?("src/helper.cr") && loc.range.start.line == 1 }.should be_true

      comp = ws2.completion(server2, uri, LSP::Position.new(line: 3, character: 4), ".").not_nil!
      item = comp.items.find(&.insert_text.==("value")).not_nil!
      item.label.should eq("value() : Int32")

      open_snap_doc(ws2, File.expand_path("src/helper.cr", root))
      helper_uri = Marmennill::Utils.parse_file_uri(File.expand_path("src/helper.cr", root))
      refs = ws2.references(server2, helper_uri, LSP::Position.new(line: 2, character: 8), include_declaration: true)
      refs.any? { |loc| loc.uri.ends_with?("src/sample.cr") && loc.range.start.line == 3 }.should be_true
    end
  end

  it "serves an immediate library hover from a restored generation, including uninstantiated fields" do
    source = "struct Pair(K, V)\n  getter left : K\n  def initialize(@left : K, @right : V)\n  end\nend\n"
    with_snap_project({"src/sample.cr" => source}) do |root, _|
      server = snap_test_server
      first = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = first.projects.first.entry_point?.not_nil!
      first.compile(server, uri, wants_doc: true).not_nil!.committed.should be_true
      first.shutdown

      controller = Marmennill::Controller.new(server, start: false)
      controller.on_init(LSP::InitializeParams.from_json({rootUri: Marmennill::Utils.path_to_uri(root), capabilities: {} of String => String}.to_json))
      controller.when_ready
      controller.on_notification(LSP::DidOpenNotification.new(params: LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source))))
      request = LSP::HoverRequest.from_json({jsonrpc: "2.0", method: "textDocument/hover", id: 2,
                                             params: {textDocument: {uri: uri.to_s}, position: {line: 2, character: 19}}}.to_json)
      hover = controller.on_request(request).as(LSP::Hover)
      hover.contents.as(LSP::MarkupContent).value.should contain("@left : K")
      controller.workspace.projects.first.compile_fingerprint.should_not be_nil
    ensure
      controller.try(&.on_shutdown)
    end
  end

  it "boots warm-stale after an external file edit without serving stale sites and refreshes cache on compile" do
    sample_cr = <<-CR
      require "./helper"

      Helper.answer
      CR
    helper_v1 = <<-CR
      module Helper
        def self.answer : Int32
          1
        end
      end
      CR
    helper_v2 = <<-CR
      module Helper
        def self.answer : String
          "two"
        end
      end
      CR

    manifest = "name: sample\ntargets:\n  sample:\n    main: src/sample.cr\n"
    with_snap_project({"src/sample.cr" => sample_cr, "src/helper.cr" => helper_v1}, shard_yml: manifest) do |root, _cache_dir|
      server1 = snap_test_server
      ws1 = Marmennill::Workspace.new(server1, Marmennill::Utils.path_to_uri(root))
      sample_path = File.expand_path("src/sample.cr", root)
      sample_uri = Marmennill::Utils.parse_file_uri(sample_path)
      ws1.compile(server1, sample_uri, wants_doc: true).try(&.outcome).should eq(Marmennill::CompileOutcome::CompleteSemantic)
      cache_path = SnapCache.cache_path(root, ws1.projects.first.configuration).not_nil!
      wait_for_file(cache_path).should be_true

      File.write(File.expand_path("src/helper.cr", root), helper_v2)

      server2 = snap_test_server
      ws2 = Marmennill::Workspace.new(server2, Marmennill::Utils.path_to_uri(root))
      project2 = ws2.projects.first
      ws2.restore_cached_snapshot(server2, project2).should eq(SnapCache::RestoreKind::WarmStale)
      project2.compile_fingerprint.should be_nil
      project2.call_diagnostics.should be_nil

      open_snap_doc(ws2, sample_path)
      ws2.restored_sites(sample_uri).should be_nil
      hover = ws2.hover(server2, sample_uri, LSP::Position.new(line: 2, character: 7))
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("String")

      ws2.compile(server2, sample_uri, wants_doc: true).try(&.committed).should be_true
      ws2.shutdown

      server3 = snap_test_server
      ws3 = Marmennill::Workspace.new(server3, Marmennill::Utils.path_to_uri(root))
      ws3.restore_cached_snapshot(server3, ws3.projects.first).should eq(SnapCache::RestoreKind::ExactHit)
    end
  end

  it "treats backtick and run macros as warm-stale on reopen" do
    ["{{ `shards --version`.stringify }}", %({{ run("./writer.cr") }})].each do |source|
      with_cached_target({"src/sample.cr" => source, "src/writer.cr" => "puts 42\n"}) do |root, server, ws, project, _|
        ws.restore_cached_snapshot(server, project).should eq(SnapCache::RestoreKind::WarmStale)
        project.compile_fingerprint.should be_nil
      end
    end
  end

  it "uses verified sites, references and call diagnostics before opaque macro refresh" do
    source = <<-CR
      require "./helper"
      {{ read_file(__DIR__ + "/fact.txt") }}
      answer = Helper.answer(1)
      case answer
      when 123
        Helper.answer(2)
      end
      Helper.answer("other")

      CR
    helper = <<-CR
      module Helper
        def self.answer(n : Int32 | Float64, flag : Bool = false)
          123
        end
        def self.answer(s : String)
          s
        end
      end

      CR
    invalid = source + %(def accept_int(x : Int32); x; end\naccept_int("wrong")\n)
    with_cached_target({"src/sample.cr" => source, "src/helper.cr" => helper, "src/fact.txt" => "one"}) do |root, server, ws, project, output|
      ws.restore_cached_snapshot(server, project).should eq(SnapCache::RestoreKind::WarmStale)
      snap = project.snapshot.not_nil!
      project.current_snapshot?(snap).should be_false
      project.compile_fingerprint.should be_nil
      uri = open_snap_doc(ws, File.expand_path("src/sample.cr", root))
      ws.restored_sites(uri).should be(snap.compiled_sites)
      call = LSP::Position.new(line: 2, character: 17)
      ws.hover(server, uri, call).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")
      helper_path = File.expand_path("src/helper.cr", root)
      helper_uri = Marmennill::Utils.parse_file_uri(helper_path)
      ws.definitions(server, uri, call).as(Array(LSP::Location)).map(&.uri).should eq([helper_uri.to_s])
      declaration = LSP::Position.new(line: 1, character: 12)
      refs = -> { ws.references(server, helper_uri, declaration, include_declaration: false) }
      query = Marmennill::Lightweight::Query.new(snap.index, snap.summary)
      answers = query.methods_named("Helper", "answer", class_method: true)
      answers.size.should be > 2
      ids = answers.compact_map { |method| query.reference_id(method) }.uniq
      ids.map(&.line).sort.should eq([1, 4])
      snap.compiled_edges.not_nil!.edges.any? { |edge| ids.includes?(edge.target) }.should be_true
      refs.call.map { |loc| {loc.uri, loc.range.start.line} }.should eq([{uri.to_s, 2}, {uri.to_s, 5}])

      fact = File.expand_path("src/fact.txt", root)
      snap.includes?(fact).should be_false
      File.write(fact, "two")
      ws.restored_sites(uri).should be_nil
      File.write(fact, "one")
      open_snap_doc(ws, fact, "two")
      ws.restored_sites(uri).should be_nil
      open_snap_doc(ws, fact)
      ws.restored_sites(uri).should be(snap.compiled_sites)

      edit_snap_doc(ws, server, uri, invalid, 2)
      report = last_snap_report(output, uri, 2)
      report.map(&.range.start.line).should eq([9])
      report.first.message.should contain("accept_int")
      ws.restored_sites(uri).should be_nil
      open_snap_doc(ws, helper_path)
      ws.restored_sites(helper_uri).should be_nil
      edit_snap_doc(ws, server, helper_uri, helper + "def accept_int(x : String); x; end\n", 2)
      last_snap_report(output, uri, 2).should be_empty
      edit_snap_doc(ws, server, helper_uri, helper, 3)
      last_snap_report(output, uri, 2).size.should eq(1)
      edit_snap_doc(ws, server, uri, source, 3)
      last_snap_report(output, uri, 3).should be_empty
      ws.restored_sites(uri).should be(snap.compiled_sites)
      edit_snap_doc(ws, server, uri, source.gsub(/Helper.answer\(\d\)/, "false"), 4)
      refs.call.should be_empty
      edit_snap_doc(ws, server, uri, source, 5)
      project.current_snapshot?(snap).should be_false
      project.compile_fingerprint.should be_nil
      ws.compile(server, uri, wants_doc: true).not_nil!.committed.should be_true
      project.snapshot.not_nil!.id.should be > snap.id
      project.editor_snapshot?(snap) { true }.should be_false
      project.epoch += 1_u64
      ws.restored_sites(uri).should be_nil
    end
  end

  it "checks a buffer opened before restoration against saved inputs and invalidates on disk changes" do
    source = %(require "./mods/*"\nputs ANSWER\n)
    helper = "ANSWER = 123\n"
    invalid = source + %(def check_count(x : Int32); x; end\ncheck_count("wrong")\n)
    with_cached_target({"src/sample.cr" => source, "src/mods/a.cr" => helper}) do |root, server, ws, project, output|
      ws.begin_startup_restore
      restored = Channel(SnapCache::RestoreKind?).new
      spawn { restored.send(ws.restore_cached_snapshot(server, project)) }
      output.clear
      uri = open_snap_doc(ws, File.expand_path("src/sample.cr", root), invalid, version: 7, server: server)
      restored.receive.should eq(SnapCache::RestoreKind::WarmStale)
      output.to_s.scan("textDocument/publishDiagnostics").size.should eq(1)
      project.compile_fingerprint.should be_nil
      last_snap_report(output, uri, 7).map(&.range.start.line).should eq([3])
      edit_snap_doc(ws, server, uri, source, 8)
      last_snap_report(output, uri, 8).should be_empty
      ws.restored_sites(uri).should_not be_nil

      provider = File.expand_path("src/mods/a.cr", root)
      mtime = File.info(provider).modification_time
      File.write(provider, helper.sub("123", "456"))
      File.touch(provider, mtime)
      ws.restored_sites(uri).should be_nil
      output.clear
      edit_snap_doc(ws, server, uri, invalid, 9)
      output.to_s.should_not contain("check_count")
      File.write(provider, helper)
      edit_snap_doc(ws, server, uri, invalid, 10)
      last_snap_report(output, uri, 10).map(&.range.start.line).should eq([3])
      edit_snap_doc(ws, server, uri, source, 11)
      ws.restored_sites(uri).should_not be_nil

      literal = source + "1.provided_by_sibling\n"
      edit_snap_doc(ws, server, uri, literal, 12)
      last_snap_report(output, uri, 12).size.should eq(1)
      File.write(provider, helper + "struct Int32\n  def provided_by_sibling; end\nend\n")
      edit_snap_doc(ws, server, uri, literal, 13)
      last_snap_report(output, uri, 13).should be_empty
      File.write(provider, helper)
      edit_snap_doc(ws, server, uri, source, 14)

      extra = File.expand_path("src/mods/b.cr", root)
      File.write(extra, "MORE = 1\n")
      ws.restored_sites(uri).should be_nil
      File.delete(extra)

      path = Marmennill::Utils.uri_to_path(uri)
      File.write(path, source + "\n")
      open_snap_doc(ws, path, invalid)
      File.write(path, source)
      output.clear
      edit_snap_doc(ws, server, uri, invalid, 2)
      output.to_s.should_not contain("check_count")
      open_snap_doc(ws, path)
      ws.restored_sites(uri).should_not be_nil
      File.write(File.join(root, "shard.lock"), "version: 2.0\n")
      ws.restored_sites(uri).should be_nil
      project.apply_configuration(project.read_configuration)
      ws.restored_sites(uri).should be_nil
      output.clear
      edit_snap_doc(ws, server, uri, invalid, 2)
      output.to_s.should_not contain("check_count")
    end
  end

  it "rechecks globs, manifests, the lockfile and CRYSTAL_PATH" do
    glob_sample = <<-CR
      require "./mods/*"
      puts Mods::A
      CR
    with_snap_project(
      {"src/sample.cr" => glob_sample, "src/mods/a.cr" => "module Mods; A = 1; end\n"},
      shard_lock: "version: 2.0\nshards: {}\n",
    ) do |root, cache_dir|
      server1 = snap_test_server
      ws1 = Marmennill::Workspace.new(server1, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(File.expand_path("src/sample.cr", root))
      ws1.compile(server1, uri, wants_doc: true)
      project1 = ws1.projects.first
      cache_path = SnapCache.cache_path(root, project1.configuration, dir: cache_dir).not_nil!
      wait_for_file(cache_path).should be_true
      saved_bytes = File.read(cache_path).to_slice

      File.write(File.expand_path("src/mods/b.cr", root), "module Mods; B = 2; end\n")
      cfg = project1.read_configuration
      SnapCache.load(root, cfg, epoch: 0_u64, dir: cache_dir).restored.not_nil!.kind
        .should eq(SnapCache::RestoreKind::WarmStale)
      File.delete(File.expand_path("src/mods/b.cr", root))
      SnapCache.load(root, cfg, epoch: 0_u64, dir: cache_dir).restored.not_nil!.kind
        .should eq(SnapCache::RestoreKind::ExactHit)

      File.write(File.join(root, "shard.lock"), "version: 2.0\nshards:\n  foo: {}\n")
      SnapCache.load(root, project1.read_configuration, epoch: 0_u64, dir: cache_dir).restored.should be_nil

      File.write(File.join(root, "shard.lock"), "version: 2.0\nshards: {}\n")
      File.write(File.join(root, "shard.yml"), "name: sample\nversion: 0.1.0\n")
      SnapCache.load(root, project1.read_configuration, epoch: 0_u64, dir: cache_dir).restored.should be_nil
      File.write(File.join(root, "shard.yml"), "name: sample\n")

      prev_cp = ENV["CRYSTAL_PATH"]?
      begin
        # A compiler install may express the same stdlib path via bin/../src.
        ENV["CRYSTAL_PATH"] = Crystal::CrystalPath.normalized_path.split(Process::PATH_DELIMITER, remove_empty: true).map do |path|
          path == "lib" ? path : File.join(path, "..", File.basename(path))
        end.join(Process::PATH_DELIMITER)
        SnapCache.load(root, cfg, epoch: 0_u64, dir: cache_dir).restored.not_nil!.kind
          .should eq(SnapCache::RestoreKind::ExactHit)

        ENV["CRYSTAL_PATH"] = "#{File.join(root, "nonexistent-crystal-path")}#{Process::PATH_DELIMITER}#{prev_cp || Crystal::CrystalPath.normalized_path}"
        SnapCache.load(root, project1.read_configuration, epoch: 0_u64, dir: cache_dir).restored.should be_nil
      ensure
        if prev_cp
          ENV["CRYSTAL_PATH"] = prev_cp
        else
          ENV.delete("CRYSTAL_PATH")
        end
      end

      File.write(cache_path, Bytes.new(saved_bytes.size + 4) { |i| i < saved_bytes.size ? saved_bytes[i] : 0_u8 })
      SnapCache.load(root, project1.read_configuration, epoch: 0_u64, dir: cache_dir).restored.should be_nil
      File.exists?(cache_path).should be_false

      File.write(cache_path, saved_bytes)
      ENV["MARMENNILL_SNAPSHOT_CACHE"] = "0"
      SnapCache.load(root, project1.read_configuration, epoch: 0_u64, dir: cache_dir).restored.should be_nil
    end
  end

  it "validates the metadata independently of the checksum and rejects damaged envelopes" do
    with_snap_project({"src/sample.cr" => "puts 123\n"}) do |root, _|
      server = snap_test_server
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      project = workspace.projects.first
      config = project.configuration
      workspace.compile(server, config.entry_point.not_nil!, wants_doc: true).not_nil!.committed.should be_true
      workspace.shutdown
      path = SnapCache.cache_path(root, config).not_nil!
      saved = File.read(path).to_slice
      input = IO::Memory.new(saved)
      input.skip(SnapCache::MAGIC.bytesize + sizeof(UInt16))
      meta_size = input.read_bytes(UInt32, SnapCache::FORMAT).to_i
      meta = Marmennill::WorkerProtocol.decode(saved[SnapCache::HEADER_SIZE, meta_size], SnapCache::DiskMeta)
      blob = saved[SnapCache::HEADER_SIZE + meta_size..]
      load = -> { SnapCache.load(root, config, epoch: 0_u64) }
      snapshot = project.snapshot.not_nil!
      low = config.copy_with(limits: Marmennill::SnapshotLimits.new(1, "env"))
      SnapCache.cache_path(root, low).should eq(path)
      limited = SnapCache.load(root, low, epoch: 0_u64)
      limited.status.should eq("oversize")
      limited.issue.not_nil!.observed_bytes.should eq(blob.size)
      SnapCache.save(root, low, :complete_semantic, snapshot, meta.fingerprint_data, snapshot_bytes: blob).status.should eq("oversize")
      File.read(path).to_slice.should eq(saved)
      meta.body_seeds.should eq(project.snapshot_status.body_seeds)
      load.call.status.should eq("exact")
      seeds = meta.body_seeds.copy_with(status: "omitted_size_limit", bytes: 42_i64)
      write_snap_entry(path, meta.copy_with(body_seeds: seeds), blob)
      load.call.status.should eq("warm_stale")

      # A deferred decode must reproduce every field, including tables
      # which normal navigation may never touch.
      lazy_copy = Marmennill::Lightweight::ProjectSnapshot.deserialize(IO::Memory.new(blob), defer_tables: true)
      output = IO::Memory.new
      lazy_copy.serialize(output)
      output.to_slice.should eq(blob)

      # Re-sign structurally invalid data to check validation inside the
      # deferred tables before any part of the snapshot can be published.
      tables = snapshot.serialized_stats.tables
      summary_start = %w(header strings generation dependencies index).sum { |name| tables[name].bytes }.to_i
      sites_start = summary_start + tables["summary"].bytes.to_i
      symbols_start = sites_start + tables["compiled_sites"].bytes.to_i + tables["call_diagnostics"].bytes.to_i
      # First summary value's name reference, site table count, symbol kind.
      {summary_start + 8, sites_start, symbols_start + 4}.each do |offset|
        damaged = blob.dup
        damaged[offset, 4].fill(0xff_u8)
        write_snap_entry(path, meta, damaged)
        load.call.restored.should be_nil
        File.exists?(path).should be_false
      end

      {
        meta.copy_with(crystal_version: "other"),
        meta.copy_with(marmennill_version: "other"),
        meta.copy_with(snapshot_magic: "other"),
        meta.copy_with(flags: ["other"]),
        meta.copy_with(outcome: Marmennill::CompileOutcome::IncompleteAnalysis),
        meta.copy_with(fingerprint_data: meta.fingerprint_data.copy_with(digests: {} of String => String)),
      }.each do |incompatible|
        write_snap_entry(path, incompatible, blob)
        load.call.restored.should be_nil
      end

      probe = meta.fingerprint_data.copy_with(gc_version_probe: "other")
      write_snap_entry(path, meta.copy_with(fingerprint_data: probe), blob)
      stale = load.call.restored.not_nil!
      stale.kind.should eq(SnapCache::RestoreKind::WarmStale)
      stale.fingerprint.should be_nil
      reopened = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      reopened.restore_cached_snapshot(server, reopened.projects.first).should eq(SnapCache::RestoreKind::WarmStale)
      restored = reopened.projects.first.snapshot.not_nil!
      reopened.projects.first.editor_snapshot?(restored) { true }.should be_false
      reopened.shutdown

      old = blob.dup
      old[4] = 5_u8
      write_snap_entry(path, meta, old)
      load.call.status.should eq("incompatible")
      File.exists?(path).should be_true
      {true, false}.each do |deferred|
        expect_raises(ArgumentError, /header/) do
          Marmennill::Lightweight::ProjectSnapshot.deserialize(IO::Memory.new(old), defer_tables: deferred)
        end
      end

      # A valid envelope must still contain exactly one complete snapshot.
      write_snap_entry(path, meta, blob + Bytes[0])
      load.call.restored.should be_nil
      File.exists?(path).should be_false

      # Magic, format, length, CRC, SHA-256, metadata and snapshot payload.
      [0, 4, 6, 10, 18, 22, SnapCache::HEADER_SIZE, saved.size - 1].each do |offset|
        File.open(path, "w") do |file|
          file.write(saved)
          file.seek(offset)
          file.write_byte(saved[offset] ^ 1_u8)
        end
        load.call.status.should eq(offset == 4 ? "incompatible" : "corrupt")
        File.exists?(path).should eq(offset == 4)
      end
      File.write(path, saved[0, SnapCache::HEADER_SIZE - 1])
      load.call.restored.should be_nil
      File.exists?(path).should be_false

      # Hostile 54-byte headers declaring huge lengths must fail before allocating,
      # stay untouched under read_only (--doctor), and be removed on normal loads.
      { {64_u32, UInt64::MAX}, {UInt32::MAX, 1024_u64}, {1024_u32, 100_u64 * 1024 * 1024} }.each do |meta_len, snap_len|
        header = IO::Memory.new(SnapCache::HEADER_SIZE)
        header << SnapCache::MAGIC
        header.write_bytes(SnapCache::FORMAT_VERSION, SnapCache::FORMAT)
        header.write_bytes(meta_len, SnapCache::FORMAT)
        header.write_bytes(snap_len, SnapCache::FORMAT)
        header.write(Bytes.new(36, 0_u8))
        raw = header.to_slice
        File.write(path, raw)
        SnapCache.load(root, config, epoch: 0_u64, read_only: true).status.should eq("corrupt")
        File.read(path).to_slice.should eq(raw)
        load.call.status.should eq("corrupt")
        File.exists?(path).should be_false
      end

      SnapCache.save(root, config, :recoverable_source_errors, snapshot, meta.fingerprint_data, snapshot_bytes: blob).status.should eq("skipped")
      SnapCache.save(root, config, :complete_semantic, snapshot, meta.fingerprint_data, snapshot_bytes: blob, current: -> { false }).status.should eq("superseded")
      ENV["MARMENNILL_SNAPSHOT_CACHE"] = "0"
      SnapCache.save(root, config, :complete_semantic, snapshot, meta.fingerprint_data, snapshot_bytes: blob).status.should eq("disabled")
      File.exists?(path).should be_false
    end
  end

  it "prevents stale restore from overwriting an active snapshot and handles monotonic id ordering" do
    sample_cr = "puts 123\n"
    with_snap_project({"src/sample.cr" => sample_cr}) do |root, _cache_dir|
      server1 = snap_test_server
      ws1 = Marmennill::Workspace.new(server1, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(File.expand_path("src/sample.cr", root))
      ws1.compile(server1, uri, wants_doc: true)
      cache_path = SnapCache.cache_path(root, ws1.projects.first.configuration).not_nil!
      wait_for_file(cache_path).should be_true

      server2 = snap_test_server
      ws2 = Marmennill::Workspace.new(server2, Marmennill::Utils.path_to_uri(root))
      ws2.compile(server2, uri, wants_doc: true)
      existing = ws2.projects.first.snapshot.not_nil!
      ws2.restore_cached_snapshot(server2, ws2.projects.first).should be_nil
      ws2.projects.first.snapshot.same?(existing).should be_true
      ws2.shutdown

      ws3 = Marmennill::Workspace.new(server2, Marmennill::Utils.path_to_uri(root))
      open_snap_doc(ws3, Marmennill::Utils.uri_to_path(uri), "puts 456\n")
      ws3.restore_cached_snapshot(server2, ws3.projects.first).should eq(SnapCache::RestoreKind::WarmStale)
      ws3.projects.first.compile_fingerprint.should be_nil
      ws3.projects.first.call_diagnostics.should be_nil
    end
  end

  it "evicts oldest cache files past MAX_CACHED_FILES and checks macro_env USE_PCRE1" do
    sample_cr = "puts 123\n"
    with_snap_project({"src/sample.cr" => sample_cr}) do |root, cache_dir|
      Dir.mkdir_p(cache_dir)
      old_time = Time.utc - 2.hours
      stale_tmp = File.join(cache_dir, "snap-deadbeef.bin.tmp.999")
      File.write(stale_tmp, "stale")
      File.utime(old_time, old_time, stale_tmp)
      (1..20).each do |i|
        dummy = File.join(cache_dir, "snap-dummy-#{i.to_s.rjust(2, '0')}.bin")
        File.write(dummy, "dummy")
        t = old_time + i.minutes
        File.utime(t, t, dummy)
      end

      server = snap_test_server
      ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(File.expand_path("src/sample.cr", root))
      ws.compile(server, uri, wants_doc: true)
      cache_path = SnapCache.cache_path(root, ws.projects.first.configuration, dir: cache_dir).not_nil!
      wait_for_file(cache_path).should be_true
      ws.shutdown

      File.exists?(stale_tmp).should be_false
      bins = Dir.children(cache_dir).select(&.ends_with?(".bin"))
      bins.size.should eq(SnapCache::MAX_CACHED_FILES)
      File.exists?(cache_path).should be_true

      project = ws.projects.first
      snap = project.snapshot.not_nil!
      project.editor_snapshot?(snap) { true }.should be_true
      prev_pcre = ENV["USE_PCRE1"]?
      begin
        ENV["USE_PCRE1"] = prev_pcre ? "#{prev_pcre}_changed" : "1"
        project.editor_snapshot?(snap) { true }.should be_false
        stale = SnapCache.load(root, project.read_configuration, epoch: 0_u64, dir: cache_dir).restored.not_nil!
        stale.kind.should eq(SnapCache::RestoreKind::WarmStale)
        stale.macro_env.should be_nil
      ensure
        if prev_pcre
          ENV["USE_PCRE1"] = prev_pcre
        else
          ENV.delete("USE_PCRE1")
        end
      end
      project.editor_snapshot?(snap) { true }.should be_true
    end
  end

  it "decodes Windows double-quoted crystal env paths containing spaces and trailing backslashes" do
    output = "CRYSTAL_PATH=\"C:\\Program Files\\Crystal\\src\\\\\"\nCRYSTAL_OPTS=\"-Dfoo=bar \\\"baz\\\"\"\n"
    parsed = Marmennill::EnvironmentConfig.parse_crystal_env_output(output)
    parsed["CRYSTAL_PATH"].should eq("C:\\Program Files\\Crystal\\src\\")
    parsed["CRYSTAL_OPTS"].should eq("-Dfoo=bar \"baz\"")
    Marmennill::EnvironmentConfig.unquote_env_value("\"bad\\\"").should eq("\"bad\\\"")
    ["", %q(C:\工具\Crystal), %q(-Dname="hello"), %q(\\server\share folder\path), "x \t\\\\\"end\\\\"].each do |raw|
      Marmennill::EnvironmentConfig.unquote_env_value(Process.quote_windows(raw)).should eq(raw)
    end
    multiple = %q("first" "second")
    Marmennill::EnvironmentConfig.unquote_env_value(multiple).should eq(multiple)
  end
end

describe Marmennill::CachePaths do
  it "selects the platform cache root consistently for snapshots and macros" do
    xdg, local = ENV["XDG_CACHE_HOME"]?, ENV["LOCALAPPDATA"]?
    begin
      ENV["LOCALAPPDATA"] = File.join(Dir.tempdir, "Local AppData")
      ENV["XDG_CACHE_HOME"] = File.join(Dir.tempdir, "xdg")
      base = {% if flag?(:win32) %} ENV["LOCALAPPDATA"] {% else %} ENV["XDG_CACHE_HOME"] {% end %}
      expected = File.expand_path(File.join(base, "marmennill"))
      Marmennill::CachePaths.root_dir.should eq(expected)
      Marmennill::MacroCache.store_dir.should eq(File.join(expected, "macro-cache"))
      SnapCache.store_dir.should eq(File.join(expected, "snapshots")) unless ENV.has_key?("MARMENNILL_SNAPSHOT_CACHE_DIR")
    ensure
      ENV["XDG_CACHE_HOME"] = xdg
      ENV["LOCALAPPDATA"] = local
    end
  end

  it "replaces the destination atomically and cleans up interrupted writes and failed renames" do
    with_snap_project({} of String => String) do |_, dir|
      path = File.join(dir, "cache")
      Marmennill::CachePaths.write_atomic(path, "old".to_slice)
      expect_raises(IO::Error) do
        Marmennill::CachePaths.write_atomic(path) do |io|
          io << "partial"
          raise IO::Error.new("interrupted")
        end
      end
      File.read(path).should eq("old")
      Marmennill::CachePaths.write_atomic(path, "new".to_slice)
      File.read(path).should eq("new")
      Dir.mkdir(File.join(dir, "occupied"))
      expect_raises(File::Error) do
        Marmennill::CachePaths.write_atomic(File.join(dir, "occupied"), Bytes[1])
      end
      Dir.children(dir).sort.should eq(["cache", "occupied"])
    end
  end
end

describe "Restored library calls" do
  it "rechecks nested receivers and nonlocal block returns against live sources" do
    Marmennill::Lightweight::PreludeIndex.ensure_loaded
    prelude_deadline = Time.instant + 60.seconds
    until (prelude = Marmennill::Lightweight::PreludeIndex.get) && prelude.types.has_key?("Crystal::Token")
      raise "Timed out waiting for full PreludeIndex" if Time.instant >= prelude_deadline
      sleep 20.milliseconds
    end
    helper = <<-'CRYSTAL'
      class Receipt
      end

      class Invoice
      end

      class Handler
        def submit : Invoice
          Invoice.new
        end

        def submit(*values, urgent = false) : Receipt
          Receipt.new
        end
      end

      class Attempts
        def perform(&)
          2.times do
            return yield
          end
          raise "failed"
        end

        def run(&)
          perform { yield }
        end
      end

      class Scheduler
        def initialize(@attempts : Attempts)
        end

        def schedule(&)
          @attempts.run do
            return yield Handler.new
          end
        end

        def enabled(input)
          case (original = input).try(&.downcase)
          when nil then false
          when "on" then true
          else raise "invalid"
          end
        end
      end
      CRYSTAL
    source = <<-'CRYSTAL'
      require "./helper"

      def preview(scheduler : Scheduler, text : String?, *items)
        scheduler.schedule &.submit(*items, urgent: true)
        scheduler.enabled(text)
        scheduler.schedule &.submit(*items)
      end
      CRYSTAL
    with_snap_project({"src/sample.cr" => source, "src/helper.cr" => helper}) do |root, _|
      server = snap_test_server
      first = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      entry = first.projects.first.entry_point?.not_nil!
      first.compile(server, entry, wants_doc: true).not_nil!.committed.should be_true
      first.shutdown

      ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      ws.restore_cached_snapshot(server, ws.projects.first).should eq(SnapCache::RestoreKind::ExactHit)
      uri = open_snap_doc(ws, File.expand_path("src/sample.cr", root))
      dep = open_snap_doc(ws, File.expand_path("src/helper.cr", root))
      probe = ->(row : Int32, token : String) {
        pos = LSP::Position.new(line: row, character: source.lines[row].rindex(token).not_nil!)
        signature = ws.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.lines[2]
        targets = ws.type_definitions(server, uri, pos).map { |location| {File.basename(location.uri), location.range.start.line} }
        {signature, targets}
      }
      check_delivery = ->(result : String) {
        {"schedule", "submit"}.each do |token|
          signature, targets = probe.call(3, token)
          signature.should end_with(" : #{result}")
          targets.should eq([{"helper.cr", helper.lines.index!("class #{result}")}])
        end
      }
      check_delivery.call("Receipt")
      signature, targets = probe.call(4, "enabled")
      signature.should end_with(" : Bool")
      targets.map(&.[0]).should contain("bool.cr")
      signature, targets = probe.call(5, "schedule")
      signature.should end_with(")")
      targets.should be_empty

      edit_snap_doc(ws, server, uri, source + "\n", 2)
      check_delivery.call("Receipt")
      replacement = helper.sub(") : Receipt", ") : Invoice").sub("Receipt.new", "Invoice.new").sub(%(else raise "invalid"), "else 42")
      edit_snap_doc(ws, server, dep, replacement, 2)
      check_delivery.call("Invoice")
      signature, targets = probe.call(4, "enabled")
      signature.should end_with(" : Bool | Int32")
      targets.map(&.[0]).should contain("int.cr")
      targets.map(&.[0]).should contain("bool.cr")

      edit_snap_doc(ws, server, dep, replacement.sub(%(raise "failed"), "nil"), 3)
      signature, targets = probe.call(3, "schedule")
      signature.should end_with(")")
      targets.should be_empty
      edit_snap_doc(ws, server, dep, helper, 4)
      check_delivery.call("Receipt")
    ensure
      ws.try(&.shutdown)
    end
  end
end

describe "Library contract dispatch" do
  it "replays a typed block argument through a virtual receiver across provider changes" do
    source = <<-'CRYSTAL'
      class Receipt
      end
      class Invoice
      end
      class Parcel(T)
        def each(& : T -> Nil)
        end
      end
      abstract class Endpoint
        abstract def push(value)
      end
      class Sink < Endpoint
        def push(value)
          value.each do |label|
            label
          end
        end
      end
      class Peer < Endpoint
        def push(value)
        end
      end
      CRYSTAL
    provider = <<-'CRYSTAL'
      abstract class Feed
        abstract def each(& : Parcel(Receipt) -> Nil)
      end
      def forward(feed : Feed, target : Endpoint)
        feed.each do |message|
          target.push(message)
        end
      end
      CRYSTAL
    files = {"src/sample.cr" => "require \"./sink\"\nrequire \"./noise/*\"\nrequire \"./runner\"\n",
             "src/sink.cr" => source, "src/runner.cr" => provider}
    13.times do |i|
      files["src/noise/n#{i}.cr"] = "def append#{i}(list : Array(Int32))\n  list.push(42)\nend"
    end
    with_snap_project(files) do |root, _|
      server = snap_test_server
      first = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = open_snap_doc(first, File.join(root, "src/sink.cr"))
      pos = LSP::Position.new(line: source.lines.index! { |line| line.strip == "label" }, character: 7)
      check = ->(ws : Marmennill::Workspace, type : String) {
        ws.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("label : #{type}")
        ws.type_definitions(server, uri, pos).map(&.range.start.line).should eq([source.lines.index!("class #{type}")])
      }
      check.call(first, "Receipt")
      first.compile(server, first.projects.first.entry_point?.not_nil!, wants_doc: true).not_nil!.committed.should be_true
      check.call(first, "Receipt")
      first.shutdown

      ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      ws.restore_cached_snapshot(server, ws.projects.first).should eq(SnapCache::RestoreKind::ExactHit)
      open_snap_doc(ws, File.join(root, "src/sink.cr"))
      dep = open_snap_doc(ws, File.join(root, "src/runner.cr"))
      check.call(ws, "Receipt")
      edit_snap_doc(ws, server, dep, provider.sub("Receipt", "Invoice"), 2)
      check.call(ws, "Invoice")
      edit_snap_doc(ws, server, dep, provider.sub("target.push(message)", "target.push(message)\n    target.push(Parcel(Invoice).new)"), 3)
      ws.hover(server, uri, pos).should be_nil
      ws.type_definitions(server, uri, pos).should be_empty
      edit_snap_doc(ws, server, dep, provider, 4)
      check.call(ws, "Receipt")
    ensure
      ws.try(&.shutdown)
    end
  end

  it "rechecks module inclusions and nested factories after an exact restore" do
    source = <<-'CRYSTAL'
      module Batch(T)
        abstract def open(key) : T
        def submit(key, *items, label = nil)
          open(key).write(*items, label: label)
        end
      end

      module Session(Owner, Value)
        include Batch(Value)
        abstract def create(key) : Value
        def open(key) : Value
          create(key)
        end
        def cached
          Cached(Owner, Value).new(self)
        end
        struct Cached(S, U)
          include Batch(U)
          def initialize(@session : S)
          end
          def open(key) : U
            @session.create(key)
          end
        end
      end
      CRYSTAL
    types = <<-'CRYSTAL'
      class Paper
        def write(*items, label = nil)
        end
      end
      class Screen
        def write(*items, label = nil)
        end
      end
      class Disk
        def write(*items, label = nil)
        end
      end
      class Unrelated
        def create(key) : Disk
          Disk.new
        end
      end
      CRYSTAL
    provider = <<-'CRYSTAL'
      abstract class Printer
        include Session(Printer, Paper)
        def create(key) : Paper
          Paper.new
        end
      end
      class Display
        include Session(Display, Screen)
        def create(key) : Screen
          Screen.new
        end
      end
      CRYSTAL
    entry = "require \"./types\"\nrequire \"./batch\"\nrequire \"./providers\"\n"
    with_snap_project({"src/sample.cr" => entry, "src/types.cr" => types, "src/batch.cr" => source, "src/providers.cr" => provider}) do |root, _|
      server = snap_test_server
      first = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = open_snap_doc(first, File.join(root, "src/batch.cr"))
      dep = open_snap_doc(first, File.join(root, "src/providers.cr"))
      at = ->(line : Int32, token : String) { LSP::Position.new(line: line, character: source.lines[line].index!(token)) }
      check = ->(ws : Marmennill::Workspace, expected : Int32, offset : Int32) {
        targets = ->(line : Int32, token : String) {
          locations = ws.definitions(server, uri, at.call(line, token)).as(Array(LSP::Location))
          locations.map { |loc| {File.basename(loc.uri), loc.range.start.line} }.sort
        }
        targets.call(3, "open").should eq([{"batch.cr", 10}, {"batch.cr", 20}])
        targets.call(3, "write").should eq([{"types.cr", 1}, {"types.cr", expected}])
        {11, 21}.each do |row|
          targets.call(row, "create").should eq([{"providers.cr", 2 + offset}, {"providers.cr", 8 + offset}])
        end
        ws.hover(server, uri, at.call(3, "key")).should be_nil
        references = ws.references(server, uri, at.call(11, "create"))
        references.select(&.uri.==(dep.to_s)).map(&.range.start.line).sort.should eq([2 + offset, 8 + offset])
        {2, 8}.each do |row|
          refs = ws.references(server, dep, LSP::Position.new(line: row + offset, character: 6), include_declaration: false)
          refs.select(&.uri.==(uri.to_s)).map(&.range.start.line).sort.should eq([11, 21])
        end
      }
      check.call(first, 5, 0)
      first.compile(server, first.projects.first.entry_point?.not_nil!, wants_doc: true).not_nil!.committed.should be_true
      check.call(first, 5, 0)
      first.shutdown

      ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      ws.restore_cached_snapshot(server, ws.projects.first).should eq(SnapCache::RestoreKind::ExactHit)
      open_snap_doc(ws, File.join(root, "src/batch.cr"))
      open_snap_doc(ws, File.join(root, "src/providers.cr"))
      check.call(ws, 5, 0)
      edit_snap_doc(ws, server, dep, "\n" + provider.gsub("Screen", "Disk"), 2)
      check.call(ws, 9, 1)
      conflict = provider.sub("include Session(Display, Screen)", "include Session(Display, Screen)\n  include Session(Display, Disk)")
      edit_snap_doc(ws, server, dep, conflict, 3)
      ws.definitions(server, uri, at.call(3, "write")).should be_nil
      ws.definitions(server, uri, at.call(21, "create")).should be_nil
      edit_snap_doc(ws, server, dep, provider, 4)
      check.call(ws, 5, 0)
    ensure
      ws.try(&.shutdown)
    end
  end
end

require "spec"
require "file_utils"
require "../src/marmennill/main"
require "./progress_client"

private def publication_snapshot(project, mode, epoch = project.epoch)
  target = Marmennill::Utils.uri_to_path(project.entry_point?.not_nil!)
  generation = Marmennill::Lightweight::AnalysisGeneration.new(target, project.flags, "closure",
    Hash(String, Int32).new, Crystal::VERSION, epoch, mode,
    {target => Digest::SHA256.hexdigest(File.read(target))})
  index = Marmennill::Lightweight::Index.new
  calls = Marmennill::ProjectCallDiagnostics.new(project_index: index, prelude_index: index)
  detached = Marmennill::Lightweight::DetachedSnapshot.from_index(generation, index)
  Marmennill::Lightweight::ProjectSnapshot.new(generation, Set{target}, {target => [] of String},
    index, Marmennill::Lightweight::Summary.new, calls, detached,
    search_paths: Crystal::CrystalPath.for_project(project.default_lib_path).entries)
end

private def with_publication_project(source : String, &)
  root = File.join(Dir.tempdir, "marmennill-publication-#{Random::Secure.hex(8)}")
  FileUtils.mkdir_p(File.join(root, "src"))
  begin
    uri = Marmennill::Utils.parse_file_uri(File.join(root, "src", "main.cr"))
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    File.write(Marmennill::Utils.uri_to_path(uri), source)
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    server.enable_progress_for_test
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    workspace.open_document(LSP::DidOpenTextDocumentParams.new(
      text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
    yield server, workspace, workspace.projects.first, uri
  ensure
    FileUtils.rm_rf(root)
  end
end

private def publication_change(workspace, server, uri, source)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: 2),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)]))
end

describe Marmennill::Lightweight::ProjectSnapshot do
  it "publishes one generation and refuses stale epochs, out-of-order results and late top-level passes" do
    with_publication_project("puts 1") do |_, _, project, _|
      full = Marmennill::Lightweight::SnapshotMode::FullSemantic
      top = Marmennill::Lightweight::SnapshotMode::TopLevel
      older = publication_snapshot(project, full)
      snap = publication_snapshot(project, full)
      snap.id.should be > older.id
      project.install_snapshot(snap, 1_u64).should be_false
      project.snapshot.should be_nil
      project.install_snapshot(snap, 0_u64).should be_true
      graph = project.require_graph
      project.install_snapshot(older, 0_u64).should be_false
      project.install_snapshot(publication_snapshot(project, full, 1_u64), 0_u64).should be_false
      project.install_snapshot(publication_snapshot(project, top), 0_u64).should be_false
      project.snapshot.should be(snap)
      project.require_graph.should be(graph)
      project.dependencies.should eq(snap.dependencies)
      project.lightweight_index.should be(snap.index)
      project.semantic_summary.should be(snap.summary)
      project.call_diagnostics.should be(snap.call_diagnostics)
      project.detached_snapshot.should be(snap.detached_snapshot)
      project.epoch += 1_u64
      project.install_snapshot(publication_snapshot(project, top), 1_u64).should be_true
    end
  end

  it "keeps captured compiler facts intact across edits, close and a new publication" do
    source = "class Example\n  def probe; 1; end\nend\nExample.new.probe\n"
    with_publication_project(source) do |server, workspace, project, uri|
      path = Marmennill::Utils.uri_to_path(uri)
      workspace.recalculate_dependencies(server, project)
      top = project.snapshot.not_nil!
      top.generation.mode.top_level?.should be_true
      top.generation.source_digests[path].should eq(Digest::SHA256.hexdigest(source))
      workspace.compile(server, uri).should_not be_nil
      snap = project.snapshot.not_nil!
      snap.generation.mode.full_semantic?.should be_true
      snap.generation.dependency_versions[path].should eq(1)
      snap.generation.source_digests.keys.to_set.should eq(snap.dependencies)
      snap.compiled_requires.has_key?(path).should be_true
      detached = snap.detached_snapshot
      before = IO::Memory.new
      detached.serialize(before)
      detached.resolved_edges.should_not be_empty
      edited = source.gsub("probe", "changed")
      publication_change(workspace, server, uri, edited)
      project.snapshot.should be(snap)
      overlay = project.overlay_state
      detached.effective_file_facts(overlay)[path].declarations.any?(&.name.==("changed")).should be_true
      detached.file_facts.has_key?(path).should be_false
      workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(
        text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s)))
      overlay.file_facts.has_key?(path).should be_false
      detached.effective_file_facts(overlay).should eq(detached.file_facts)
      workspace.recalculate_dependencies(server, project)
      project.snapshot.should be(snap)
      project.current_snapshot?(snap).should be_true
      workspace.compile(server, uri, ignore_cached_result: true).not_nil!.committed.should be_true
      project.snapshot.not_nil!.id.should be > snap.id
      after = IO::Memory.new
      detached.serialize(after)
      after.to_slice.should eq(before.to_slice)
    end
  end

  it "separates same-line overloads and class and instance methods through compiled and live lookups" do
    source = <<-CRYSTAL
      class Example
        def probe(x : Int32); x; end; def probe(x : String); x; end; def self.probe(x : Int32); x; end
      end
      Example.new.probe(1)
      Example.new.probe("two")
      Example.probe(3)
      CRYSTAL
    with_publication_project(source) do |server, workspace, project, uri|
      workspace.compile(server, uri).should_not be_nil
      snap = project.snapshot.not_nil!
      edges = snap.detached_snapshot.resolved_edges.select(&.target.name.==("probe")).sort_by(&.from_span.start_line)
      edges.size.should eq(3)
      ids = edges.map(&.target)
      ids.map(&.class_method).should eq([false, false, true])
      ids.map(&.canonical_owner).uniq.should eq(["Example"])
      ids.map(&.name_span).uniq.size.should eq(3)
      ids[0].signature.should_not eq(ids[1].signature)
      ids.each_with_index do |id, i|
        snap.detached_snapshot.symbols.has_key?(id).should be_true
        project.reference_index.edges_for_targets(Set{id}).should eq([edges[i]])
        project.reference_index.edges_for_targets(Set{id.copy_with(signature: "other")}).should be_empty
      end
      {false, true}.each do |dirty|
        publication_change(workspace, server, uri, source + "\n# edit") if dirty
        ids.each_with_index do |id, i|
          declaration = {1, id.name_span.start_col}
          call = {3 + i, source.lines[3 + i].index!("probe")}
          {declaration, call}.each do |cursor|
            position = LSP::Position.new(line: cursor[0], character: cursor[1])
            {false, true}.each do |include_declaration|
              refs = workspace.references(server, uri, position, include_declaration: include_declaration)
              actual = refs.map { |ref| {ref.range.start.line, ref.range.start.character} }
              actual.should eq(include_declaration ? [declaration, call] : [call]), "cursor #{cursor}, dirty #{dirty}, got #{actual}"
            end
          end
        end
      end
    end
  end

  it "keeps constructor, generated accessor and multi-target edges tied to their physical declarations" do
    source = <<-CRYSTAL
      class Job
        getter token : Int32
        def initialize(@token : Int32); end
        def render; token; end
      end
      class Alternative
        def render; 0; end
      end
      alias Chosen = Job
      job = Chosen.new(1)
      job.token
      (ARGV.empty? ? job : Alternative.new).render
      CRYSTAL
    with_publication_project(source) do |server, workspace, project, uri|
      workspace.compile(server, uri).should_not be_nil
      snap = project.snapshot.not_nil!
      edges = snap.detached_snapshot.resolved_edges
      getter_id = edges.find! { |edge| edge.from_span.start_line == 10 && edge.target.name == "token" }.target
      getter_id.macro_origin.not_nil!.start_line.should eq(1)
      snap.detached_snapshot.symbols.has_key?(getter_id).should be_true
      targets = edges.select(&.target.name.==("render")).map(&.target)
      targets.map(&.canonical_owner).sort.should eq(["Alternative", "Job"])
      targets.each do |id|
        refs = workspace.references(server, uri, LSP::Position.new(line: id.line, character: id.name_span.start_col), include_declaration: false)
        refs.map(&.range.start.line).should eq([11])
      end
      { {2, "initialize"}, {9, "new"} }.each do |line, name|
        refs = workspace.references(server, uri, LSP::Position.new(line: line, character: source.lines[line].index!(name)))
        refs.map(&.range.start.line).should eq([2, 9])
      end
    end
  end
  it "installs a compiled snapshot when a clean dependency is opened mid-compile" do
    source = "class Example\n  def probe; 1; end\nend\nExample.new.probe\n"
    with_publication_project(source) do |server, workspace, project, uri|
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source),
      ), server: server)
      workspace.compile(server, uri, priority: Marmennill::CompilerQueue::Priority::Startup).should_not be_nil
      snap = project.snapshot
      snap.should_not be_nil
      snap.not_nil!.generation.mode.full_semantic?.should be_true
    end
  end
end

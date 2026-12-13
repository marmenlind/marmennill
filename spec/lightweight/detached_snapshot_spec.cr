require "spec"
require "file_utils"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::DetachedSnapshot do
  it "builds pointer-free symbol spans, skips VirtualFile origins, and round-trips binary serialization" do
    src = <<-CRYSTAL
    module MyLib
      class Worker
        def run(x : Int32) : String
          x.to_s
        end
      end
    end
    CRYSTAL

    file = "/tmp/my_lib_worker.cr"
    index = Marmennill::Lightweight::Index.from_source(src, file).not_nil!
    gen = Marmennill::Lightweight::AnalysisGeneration.new(
      target: file,
      flags: ["-Dpreview_mt"],
      require_closure_hash: "abc123",
      dependency_versions: {file => 1},
      compiler_version: Crystal::VERSION,
      epoch: 7_u64,
      mode: Marmennill::Lightweight::SnapshotMode::TopLevel,
      source_digests: {file => Digest::SHA256.hexdigest(src)},
    )

    overlay = Marmennill::Project::OverlayState.new
    overlay.replace_file_facts(file, src).should be_true
    overlay.replace_file_facts(file, src).should be_false

    edge_span = Marmennill::Lightweight::DetachedSpan.new(file, 2, 8, 2, 11)
    edge_sym = Marmennill::Lightweight::DetachedSymbolId.new(
      kind: Marmennill::Lightweight::SymbolKind::Method,
      canonical_owner: "MyLib::Worker",
      name: "run",
      name_span: edge_span,
      macro_origin: edge_span,
      signature: "(x : Int32)",
      class_method: true,
    )
    edge = Marmennill::Lightweight::ResolvedEdge.new(file, edge_span, edge_sym, true)
    snapshot = Marmennill::Lightweight::DetachedSnapshot.from_index(gen, index, overlay.file_facts, [edge])

    io = IO::Memory.new
    snapshot.serialize(io)
    io.size.should be > 5

    io.rewind
    restored = Marmennill::Lightweight::DetachedSnapshot.deserialize(io)
    restored.generation.should eq(gen)
    restored.generation.fingerprint.should eq(gen.fingerprint)
    restored.symbols.should eq(snapshot.symbols)
    restored.file_facts[file].declarations.size.should be >= 2
    restored.resolved_edges.should eq([edge])

    # Reject invalid magic header
    bad_io = IO::Memory.new("NOPE!")
    expect_raises(ArgumentError) do
      Marmennill::Lightweight::DetachedSnapshot.deserialize(bad_io)
    end

    # A new generation owns fresh edges. Older readers retain theirs.
    gen2 = Marmennill::Lightweight::AnalysisGeneration.new(
      target: file,
      flags: [] of String,
      require_closure_hash: "abc123",
      dependency_versions: {file => 2},
      compiler_version: Crystal::VERSION,
      epoch: 8_u64,
    )
    newer = Marmennill::Lightweight::DetachedSnapshot.from_index(gen2, index, restored.file_facts)
    newer.resolved_edges.should be_empty
    restored.resolved_edges.should eq([edge])
    overlay.remove_file_facts(file).should be_true
    overlay.file_facts.has_key?(file).should be_false
    restored.file_facts.has_key?(file).should be_true
  end

  it "unwraps VirtualFile locations to physical origin files" do
    origin = Crystal::Location.new("/tmp/macros_origin.cr", 15, 3)
    macro_node = Crystal::Macro.new("gen", [] of Crystal::Arg, Crystal::Nop.new)
    vfile = Crystal::VirtualFile.new(macro_node, "def foo; end", origin)
    vloc = Crystal::Location.new(vfile, 1, 5)

    span = Marmennill::Lightweight::DetachedSpan.from_location(vloc, 3).not_nil!
    span.file.should eq("/tmp/macros_origin.cr")
    span.start_line.should eq(14)
    span.start_col.should eq(2)
  end
end

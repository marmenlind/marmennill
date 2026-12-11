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
    )

    snapshot = Marmennill::Lightweight::DetachedSnapshot.from_index(gen, index)
    snapshot.replace_file_facts(file, src).should be_true
    # Identical content hash is a no-op
    snapshot.replace_file_facts(file, src).should be_false

    # Attach a resolved edge bound to `gen`
    edge_sym = Marmennill::Lightweight::DetachedSymbolId.new(
      kind: Marmennill::Lightweight::SymbolKind::Method,
      owner: "MyLib::Worker",
      name: "run",
      file: file,
      line: 2,
    )
    edge_span = Marmennill::Lightweight::DetachedSpan.new(file, 2, 10, 2, 13)
    snapshot.resolved_edges << Marmennill::Lightweight::ResolvedEdge.new(file, edge_span, edge_sym, true)

    io = IO::Memory.new
    snapshot.serialize(io)
    io.size.should be > 5

    io.rewind
    restored = Marmennill::Lightweight::DetachedSnapshot.deserialize(io)
    restored.generation.should eq(gen)
    restored.generation.fingerprint.should eq(gen.fingerprint)
    restored.symbols.should eq(snapshot.symbols)
    restored.file_facts[file].declarations.size.should be >= 2
    restored.resolved_edges.size.should eq(1)

    # Reject invalid magic header
    bad_io = IO::Memory.new("NOPE!")
    expect_raises(ArgumentError) do
      Marmennill::Lightweight::DetachedSnapshot.deserialize(bad_io)
    end

    # Generation bump clears stale resolved_edges while leaving file_facts intact
    gen2 = Marmennill::Lightweight::AnalysisGeneration.new(
      target: file,
      flags: [] of String,
      require_closure_hash: "abc123",
      dependency_versions: {file => 2},
      compiler_version: Crystal::VERSION,
      epoch: 8_u64,
    )
    restored.invalidate_resolved_edges_if_stale(gen2).should be_true
    restored.resolved_edges.should be_empty
    restored.file_facts.has_key?(file).should be_true

    # File close/delete cleans file_facts
    restored.remove_file_facts(file).should be_true
    restored.file_facts.has_key?(file).should be_false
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

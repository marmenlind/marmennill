require "./reference_index"
require "./summary"
require "../project_call_diagnostics"
require "../diagnostic_store"

module Marmennill::Lightweight
  # The compiler hands off one complete generation. Index and Summary are
  # prepared privately and thereafter only queried. No live document state
  # or parse caches belong to this object.
  class ProjectSnapshot
    @@sequence = Atomic(UInt64).new(0_u64)

    def self.next_id : UInt64
      @@sequence.add(1_u64) + 1_u64
    end

    getter id : UInt64
    getter generation : AnalysisGeneration
    getter index : Index
    getter summary : Summary
    getter call_diagnostics : ProjectCallDiagnostics
    getter detached_snapshot : DetachedSnapshot
    getter compiled_edges : ReferenceIndex::CompiledEdges?

    def initialize(@generation, @dependencies : Set(String), @compiled_requires : Hash(String, Array(String)),
                   @index, @summary, @call_diagnostics, @detached_snapshot, @compiled_edges = nil,
                   @id = ProjectSnapshot.next_id)
      @generation = @generation.clone
      @dependencies = @dependencies.dup
      @compiled_requires = @compiled_requires.transform_values(&.dup)
    end

    def dependencies
      @dependencies.dup
    end

    def includes?(path : String)
      @dependencies.includes?(path)
    end

    def compiled_requires
      @compiled_requires.transform_values(&.dup)
    end

    def self.build(result : Crystal::Compiler::Result, root : String, dispatch : DiagnosticStore::DispatchSnapshot, mode : SnapshotMode)
      program = result.program
      dependencies = program.requires.dup
      target = program.filename.not_nil!
      dependencies << target
      imports = RequireGraph.compiled_imports(program)
      versions = {} of String => Int32
      closure = Digest::SHA256.hexdigest do |digest|
        dependencies.to_a.sort.each do |path|
          if doc = dispatch.doc_versions["file://#{path}"]?
            versions[path] = doc.version || 0
          end
          digest.update(path)
          digest.update("\0")
        end
      end
      generation = AnalysisGeneration.new(target, dispatch.flags.dup, closure, versions, Crystal::VERSION,
        dispatch.project_epoch, mode, program.source_digests.dup)
      index = Index.from_program(program)
      summary = Summary.from_result(result)
      calls = ProjectCallDiagnostics.new(program)
      edges = ReferenceIndex.extract_compiled_edges(program, root, result.node) if mode.full_semantic?
      detached = DetachedSnapshot.from_index(generation, index, resolved_edges: edges.try(&.edges) || [] of ResolvedEdge)
      new(generation, dependencies, imports, index, summary, calls, detached, edges, dispatch.id)
    end
  end
end

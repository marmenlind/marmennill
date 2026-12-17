require "spec"
require "file_utils"
require "../src/marmennill/main"

module Marmennill::Lightweight
  # Use the compiler and the one-name projection directly for the reference
  # build. No identity or spelling cache participates in the expected bytes.
  private class DirectExtraction < SnapshotExtraction
    def display(type : Crystal::Type) : String
      type.to_s
    end

    def semantic(type : Crystal::Type, *, field : Bool = false) : String
      TypeUtils.semantic_type_name(type, field: field)
    end

    def property_macro?(filename : String?) : Bool
      Lightweight.stdlib_source?(filename, "object/properties.cr")
    end

    def macro_origin(loop : Crystal::MacroFor, name : String) : Crystal::Location?
      MacroSource.method_name_origin(loop, name)
    end
  end

  private module ExtractionFixture
    extend self

    def with_project(&)
      Marmennill::EnvironmentConfig.run(preserve_cache_dir: true)
      root = File.tempname("marmennill-extraction-")
      Dir.mkdir(root)
      yield root, File.join(root, "main.cr")
    ensure
      FileUtils.rm_rf(root) if root
    end

    def compile(path, source, mode)
      File.write(path, source)
      diagnostics = Diagnostics.new
      result = Analysis.compile_worker([Crystal::Compiler::Source.new(path, source)], diagnostics,
        top_level: mode.top_level?, wants_doc: true)
      diagnostics.outcome.should eq(mode.top_level? ? CompileOutcome::IncompleteAnalysis : CompileOutcome::CompleteSemantic)
      result.not_nil!
    end

    def dispatch(path)
      docs = {Utils.path_to_uri(path) => DiagnosticStore::DocumentVersion.new(3_u64, 42, false)}
      DiagnosticStore::DispatchSnapshot.new(17_u64, path, [] of String, docs, 8_u64)
    end

    def reference(result, root, request, mode)
      program = result.program
      target = program.filename.not_nil!
      paths = program.requires.dup << target
      digest = Digest::SHA256.hexdigest(paths.to_a.sort.join('\0') + "\0")
      generation = AnalysisGeneration.new(target, request.flags, digest, {target => 42}, Crystal::VERSION,
        request.project_epoch, mode, program.source_digests)
      direct = DirectExtraction.new
      index = Index.from_program(program, extraction: direct)
      summary = Summary.from_result(result, extraction: direct)
      if mode.full_semantic?
        sites, edges = CompiledSiteIndex.from_result_with_edges(result, root, index, direct)
        detached = DetachedSnapshot.from_index(generation, index, resolved_edges: edges.edges)
      else
        sites = CompiledSiteIndex.new
        detached = DetachedSnapshot.new(generation)
      end
      resolutions = program.recorded_requires.zip(program.resolved_requires).map do |edge, files|
        {edge.filename, edge.filename.starts_with?('.') ? edge.relative_to : nil, files}
      end.uniq
      ProjectSnapshot.new(generation, paths, RequireGraph.compiled_imports(program), index, summary,
        ProjectCallDiagnostics.new(program), detached, edges, request.id, sites, program.crystal_path.entries,
        request.doc_versions, resolutions)
    end

    def bytes(snapshot)
      io = IO::Memory.new
      snapshot.serialize(io)
      io.to_slice
    end

    def build_value(root, path, literal)
      mode = SnapshotMode::FullSemantic
      result = compile(path, <<-SRC, mode)
        class SampleValue
          def value
            #{literal}
          end
        end
        SampleValue.new.value
        SRC
      ProjectSnapshot.build(result, root, dispatch(path), mode, prepare_parent_caches: false)
    end
  end

  describe ProjectSnapshot do
    it "caches display, return and field spellings separately for a virtual generic leaf" do
      program = Crystal::Program.new
      virtual = program.array_of(program.int32).virtual_type!
      extraction = SnapshotExtraction.new
      extraction.semantic(virtual, field: true).should eq("Array(Int32)")
      extraction.semantic(virtual).should eq("Array(Int32)+")
      extraction.display(virtual).should eq(virtual.to_s)
      extraction.semantic(virtual, field: true).should eq("Array(Int32)")
      extraction.semantic(virtual).should be(extraction.semantic(virtual))
    end

    SnapshotMode.each do |mode|
      it "matches direct extraction and round-trips every #{mode} table" do
        ExtractionFixture.with_project do |root, path|
          File.write(File.join(root, "types.cr"), <<-SRC)
            lib LibSample
              type Token = UInt32
              fun sample_read(token : Token) : Int32
            end
            class SampleBase
            end
            class SampleChild < SampleBase
            end
            class SampleBox(T)
              getter value : T
              def initialize(@value : T)
              end
              macro readers
                {% for name in %w(first second) %}
                  def {{name.id}}
                    @value
                  end
                {% end %}
              end
              readers
            end
            alias SampleInt = SampleBox(Int32)
            SRC
          source = <<-SRC
            require "./types"
            SAMPLE_COUNT = 1
            def sample_choose(flag)
              flag ? SampleChild.new : SampleBase.new
            end
            sample_choose(true)
            SampleInt.new(SAMPLE_COUNT).first
            SampleBox(String).new("🍎").second
            SRC
          result = ExtractionFixture.compile(path, source, mode)
          request = ExtractionFixture.dispatch(path)
          actual = ProjectSnapshot.build(result, root, request, mode, prepare_parent_caches: false)
          expected = ExtractionFixture.reference(result, root, request, mode)
          bytes = ExtractionFixture.bytes(actual)
          # Full wire equality covers private fields too, including caller
          # diagnostics, string offsets, scopes, type facts and resolutions.
          bytes.should eq(ExtractionFixture.bytes(expected))
          {false, true}.each do |deferred|
            copy = ProjectSnapshot.deserialize(IO::Memory.new(bytes), defer_tables: deferred)
            ExtractionFixture.bytes(copy).should eq(bytes)
            copy.dependencies.should eq(expected.dependencies)
            copy.compiled_requires.should eq(expected.compiled_requires)
            copy.@resolutions.should eq(expected.@resolutions)
            copy.generation.should eq(expected.generation)
            copy.detached_snapshot.symbols.should eq(expected.detached_snapshot.symbols)
            copy.detached_snapshot.resolved_edges.should eq(expected.detached_snapshot.resolved_edges)
            copy.compiled_edges.try(&.source_digests).should eq(expected.compiled_edges.try(&.source_digests))
            copy.index.types["SampleInt"].kind.alias?.should be_true
            copy.index.types["SAMPLE_COUNT"].kind.constant?.should be_true
            copy.index.types["LibSample"].methods_named("sample_read").should_not be_empty
            copy.index.types["SampleBox(T)"].methods_named("second").first.macro_origin.should_not be_nil
            if mode.full_semantic?
              copy.summary.types["SampleBox(Int32)"].methods_named("first").first.return_type.should eq("Int32")
              copy.summary.types["SampleBox(String)"].methods_named("second").first.return_type.should eq("String")
              copy.compiled_sites.@strings.values.should contain("SampleBase+")
              copy.compiled_sites.@strings.values.should contain("<Program>(flag : Bool)")
              copy.compiled_sites.@types.any?(&.written_alias).should be_true
              copy.compiled_edges.not_nil!.edges.should_not be_empty
            else
              copy.compiled_sites.size.should eq(0)
              copy.compiled_edges.should be_nil
              copy.detached_snapshot.symbols.should be_empty
            end
            live = source + "\n123.__sample_missing\n"
            ast = Crystal::Parser.new(live).tap { |parser| parser.filename = path }.parse
            reports = copy.call_diagnostics.check(path, ast, source, [] of {String, String, String?}, source: live).not_nil!
            reports.diagnostics.map(&.message).any?(&.includes?("__sample_missing")).should be_true
          end
        end
      end
    end

    it "isolates type names across programs after GC while the first snapshot is still live" do
      ExtractionFixture.with_project do |root, path|
        first = ExtractionFixture.build_value(root, path, "42")
        GC.collect
        second = ExtractionFixture.build_value(root, path, %("changed"))
        first.index.types["SampleValue"].name.should_not be(second.index.types["SampleValue"].name)
        { {first, "Int32"}, {second, "String"} }.each do |snapshot, expected|
          snapshot.index.types["SampleValue"].name.should be(snapshot.summary.types["SampleValue"].name)
          snapshot.summary.types["SampleValue"].methods_named("value").first.return_type.should eq(expected)
          snapshot.compiled_sites.lookup(path, 5, "SampleValue.new.".size).not_nil!.type_names.should eq([expected])
        end
      end
    end
  end
end

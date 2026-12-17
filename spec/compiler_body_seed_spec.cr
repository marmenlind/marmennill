require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias SeedAnalysis = Marmennill::Lightweight

class Marmennill::Workspace
  def body_seed_query(uri)
    with_read_view(uri, :hover) { |doc, state, _| request_query(doc, state) }.not_nil!
  end
end

private class SeedProject
  SOURCE = <<-'SRC'
    class Queue
      def dequeue
        42
      end
    end
    class ChildQueue < Queue
    end
    class Frame
    end
    class Client
      def plain
        self
      end

      def queue_for(frame)
        flag = rand(2) == 1
        flag ? (rand(2) == 1 ? Queue.new : ChildQueue.new) : nil
      end
    end
    class Handler(T)
      @@count = 1
      def initialize(flag)
        @queue = flag ? Queue.new : ChildQueue.new
      end

      def handle(client, frame)
        client.queue_for(frame)
      end

      def current
        @queue
      end

      def convert(value : U) forall U
        value
      end

      def self.count
        @@count
      end
    end
    def pair(a, b)
      b
    end
    SRC
  CALLS = <<-'SRC'
    require "./handler"
    handler = Handler(Int32).new(true)
    handler.handle(Client.new, Frame.new)
    handler.current
    Client.new.plain
    handler.convert(:ok)
    Handler(Int32).count
    pair(1, "x")
    pair(:ok, true)
    SRC

  getter workspace : Marmennill::Workspace
  getter server : LSP::Server
  getter uri : URI
  getter path : String
  getter source : String
  @version = 1

  def initialize(root, @source = SOURCE, calls = CALLS, *, library = false)
    Dir.mkdir_p(File.join(root, "src"))
    manifest = "name: handler\n"
    manifest += "targets:\n  handler:\n    main: src/main.cr\n" unless library
    File.write(File.join(root, "shard.yml"), manifest)
    @path = File.expand_path("src/handler.cr", root)
    @uri = Marmennill::Utils.parse_file_uri(@path)
    File.write(@path, @source)
    main = File.expand_path("src/main.cr", root)
    File.write(main, calls) unless library
    @server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    @workspace = Marmennill::Workspace.new(@server, Marmennill::Utils.path_to_uri(root))
    @workspace.open_document(LSP::DidOpenTextDocumentParams.new(text_document: LSP::TextDocumentItem.new(
      uri: @uri.to_s, language_id: "crystal", version: @version, text: @source)))
    target = library ? @uri : Marmennill::Utils.parse_file_uri(main)
    @workspace.compile(@server, target, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
    @workspace.projects.first.library_mode?.should eq(library)
  end

  def snapshot
    @workspace.projects.first.snapshot.not_nil!
  end

  def edit(@source : String)
    @version += 1
    @workspace.update_document(@server, LSP::DidChangeTextDocumentParams.new(
      text_document: LSP::VersionedTextDocumentIdentifier.new(uri: @uri.to_s, version: @version),
      content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: @source)]))
  end

  def position(fragment, token)
    lines = @source.lines
    row = lines.index!(&.includes?(fragment))
    LSP::Position.new(line: row, character: lines[row].index!(token))
  end

  def hover(fragment, token)
    @workspace.hover(@server, @uri, position(fragment, token)).try(&.contents.as(LSP::MarkupContent).value).to_s
  end

  def query
    @workspace.body_seed_query(@uri)
  end

  def infer(fragment, token)
    pos = position(fragment, token)
    q = query
    q.source_callers = ->(_file : String, _name : String) do
      fail "unexpected caller walk"
      {} of String => String
    end
    SeedAnalysis::Inference.for(@source, pos.line + 1, pos.character + 1, q, filename: @path).not_nil!
  end
end

private def with_seed_project(source = SeedProject::SOURCE, calls = SeedProject::CALLS, *, library = false, &)
  Marmennill::EnvironmentConfig.run(preserve_cache_dir: true)
  dir = File.tempname("marmennill-body_seed-")
  old = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(dir, "cache")
  app = SeedProject.new(File.join(dir, "project"), source, calls, library: library)
  yield app
ensure
  app.try(&.workspace.shutdown)
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = old
  FileUtils.rm_rf(dir) if dir
end

describe SeedAnalysis::CompilerBodySeed do
  it "replays the live body from actual arguments for hover, completion, type definition and hints" do
    with_seed_project do |app|
      app.edit(app.source.sub("    client.queue_for(frame)", "    fresh = client.queue_for(frame)\n    fresh.deq"))
      q = app.query
      q.seed_alignment.should_not be_nil
      inference = app.infer("fresh.deq", "fresh")
      inference.types_for("client").should eq(["Client"])
      inference.types_for("frame").should eq(["Frame"])
      inference.types_for("fresh").should eq(["Queue+", "Nil"])
      app.hover("fresh =", "fresh").should contain("fresh : Queue+ | Nil")
      app.hover("fresh.deq", "fresh").should contain("fresh : Queue+ | Nil")
      pos = app.position("fresh.deq", "deq")
      pos.character += 3
      items = app.workspace.completion(app.server, app.uri, pos, "q").not_nil!.items
      items.map(&.insert_text).should contain("dequeue")
      pos = app.position("fresh =", "fresh")
      targets = app.workspace.type_definitions(app.server, app.uri, pos)
      targets.map { |target| {target.uri, target.range.start.line} }.should eq([{app.uri.to_s, 0}])
      range = LSP::Range.new(start: pos, end: LSP::Position.new(line: pos.line + 1, character: 0))
      app.workspace.inlay_hints(app.uri, range).map(&.label).should eq([": Queue | Nil"])
    end
  end

  it "preserves correlated tuples through the wire and only joins reachable branches" do
    with_seed_project do |app|
      snapshot = app.snapshot
      io = IO::Memory.new
      snapshot.serialize(io)
      io.size.should be < Marmennill::SnapshotLimits.new.snapshot_bytes
      site = snapshot.summary.method_bodies.keys.find(&.name.==("pair")).not_nil!
      {false, true}.each do |deferred|
        copy = SeedAnalysis::ProjectSnapshot.deserialize(IO::Memory.new(io.to_slice), defer_tables: deferred)
        seeds = copy.summary.body_seeds(site).not_nil!
        seeds.map(&.param_bindings).should eq([[{"a", "Int32"}, {"b", "String"}], [{"a", "Symbol"}, {"b", "Bool"}]])
      end
      io.to_slice[4] = 4_u8
      expect_raises(ArgumentError, /header/) { SeedAnalysis::ProjectSnapshot.deserialize(IO::Memory.new(io.to_slice)) }

      app.edit(app.source.sub("  b\nend", "  selected = if a.is_a?(Int32)\n    b\n  end\n  selected\nend"))
      app.hover("selected =", "selected").should contain("selected : String | Nil")
      app.infer("selected =", "selected").types_for("selected", at_cursor: true).should eq(["String", "Nil"])
      app.hover("    b", "b").should contain("b : String\n")
      app.edit(app.source.sub("if a.is_a?(Int32)", "case a\n  when Int32"))
      app.hover("selected =", "selected").should contain("selected : String | Nil")
      app.hover("    b", "b").should contain("b : String\n")
    end
  end

  it "seeds generic self, virtual fields, class variables and forall substitutions after shifts" do
    with_seed_project do |app|
      app.edit(SeedProject::SOURCE.sub("    self\n", "    receiver = self\n"))
      seed = app.infer("receiver =", "receiver").@compiler_seed.not_nil!
      seed.self_type.should eq("Client")
      seed.param_bindings.should be_empty
      app.edit("# 🍏\n\n" + SeedProject::SOURCE.sub("    @queue\n", "    copy = @queue\n    myself = self\n    copy\n"))
      app.infer("copy =", "copy").@compiler_seed.not_nil!.param_bindings.should be_empty
      app.hover("copy =", "copy").should contain("copy : Queue+")
      app.hover("myself =", "myself").should contain("myself : Handler(Int32)")
      app.edit(SeedProject::SOURCE.sub("    @@count\n", "    total = @@count\n    total\n"))
      app.infer("total =", "total").@compiler_seed.not_nil!.class_method.should be_true
      app.hover("total =", "total").should contain("total : Int32")
      app.edit(SeedProject::SOURCE.sub("    value\n", "    outer = [] of T\n    inner = [] of U\n    value\n"))
      app.hover("outer =", "outer").should contain("outer : Array(Int32)")
      app.hover("inner =", "inner").should contain("inner : Array(Symbol)")
      # Read-before-write and write-target hovers on an ivar inside a seeded edited body (Counter#bump reproducer).
      app.edit(SeedProject::SOURCE.sub("    @queue\n", "    old = @queue\n    @queue = :edited\n    copy = @queue\n"))
      app.hover("old = @queue", "old").should contain("old : Queue+")
      app.hover("old = @queue", "@queue").should contain("@queue : Queue+")
      app.hover("@queue = :edited", "@queue").should contain("@queue : Symbol")
      app.hover("copy =", "copy").should contain("copy : Symbol")

      # Unreachable new-type branch falls back cleanly to local type narrowing instead of blanking locals.
      app.edit(SeedProject::SOURCE.sub("  b\nend", "  if a.is_a?(Float64)\n    scaled = a * 2.0\n    scaled\n  else\n    b\n  end\nend"))
      app.hover("scaled = a", "scaled").should contain("scaled : Float64")
      app.hover("    b", "b").should contain("b : String | Bool")
    end
  end

  it "rejects a changed interface and keeps local inference in new and changed methods" do
    with_seed_project do |app|
      app.edit(app.source.sub("handle(client, frame)", "handle(changed, frame, extra)").sub("    client.queue_for(frame)", "    live = :new"))
      app.query.seed_alignment.should be_nil
      app.hover("live =", "live").should contain("live : Symbol")
      app.edit(SeedProject::SOURCE + "\ndef added\n  answer = 42\nend\n")
      app.hover("answer =", "answer").should contain("answer : Int32")
    end
  end

  it "drops an oversized family as a whole, including on deferred decode" do
    calls = (1..SeedAnalysis::CompilerBodySeed::MAX_VARIANTS + 1).join("\n") { |i| "many({#{Array.new(i, "1").join(", ")}})" }
    with_seed_project("def many(x)\n  x\nend", "require \"./handler\"\n" + calls) do |app|
      snapshot = app.snapshot
      site = snapshot.summary.method_bodies.keys.find(&.name.==("many")).not_nil!
      snapshot.summary.body_seeds(site).should be_nil
      io = IO::Memory.new
      snapshot.serialize(io)
      restored = SeedAnalysis::ProjectSnapshot.deserialize(IO::Memory.new(io.to_slice), defer_tables: true)
      restored.summary.body_seeds(site).should be_nil
      app.edit(app.source.sub("  x", "  local = 123"))
      app.hover("local =", "local").should contain("local : Int32")
    end
  end

  it "checks the full actual vector and revalidates the macro environment even after a cache hit" do
    key = "MARMENNILL_SEED_INPUT"
    old = ENV.delete(key)
    calls = SeedProject::CALLS + %Q(\n{% if env("#{key}") %}\n  SWITCH = 1\n{% end %}\n)
    with_seed_project(SeedProject::SOURCE, calls) do |app|
      app.edit(app.source.sub("    client.queue_for(frame)", "    fresh = client.queue_for(:other)"))
      app.query.seed_alignment.should_not be_nil
      app.hover("fresh =", "fresh").should contain("fresh : Queue | ChildQueue | Nil")
      ENV[key] = "changed"
      app.query.seed_alignment.should be_nil
    end
  ensure
    ENV[key] = old if key
  end

  it "keeps all six uninstantiated library reads symbolic" do
    source = "class Pool(T)\n  @total = [] of T\n" + (1..6).join { |i| "  def get_#{i}\n    @total # read #{i}\n  end\n" } + "end\n"
    with_seed_project(source, library: true) do |app|
      app.edit("# edited\n" + source)
      app.query.seed_alignment.should be_nil
      (1..6).each { |i| app.hover("# read #{i}", "@total").should contain("@total : Array(T)") }
    end
  end
end

describe SeedAnalysis::SnapshotCodec::Writer do
  it "measures incremental seed pool bytes and rolls back only above the inclusive limit" do
    table = SeedAnalysis::Summary::SeedTable.new
    site = SeedAnalysis::MethodSite.new("/only-in-seeds.cr", 3, 5, "test")
    empty = [] of {String, String}
    table[site] = [SeedAnalysis::CompilerBodySeed.new(false, "Unique", empty, empty, "Unique", nil)]
    encode = ->(budget : Int64) {
      writer = SeedAnalysis::SnapshotCodec::Writer.new(budget: budget)
      writer.seeds(table, 1, false)
      out_io = IO::Memory.new
      stats = writer.finish(out_io)
      {out_io.to_slice, stats.body_seeds.not_nil!}
    }
    full, coverage = encode.call(1024_i64)
    coverage.status.should eq("capped")
    coverage.bytes.should eq(full.size - 13)
    encode.call(full.size.to_i64).first.should eq(full)
    omitted, skipped = encode.call(full.size.to_i64 - 1)
    omitted.size.should eq(13)
    omitted[5..].should eq(Bytes.new(8))
    skipped.status.should eq("omitted_size_limit")
    skipped.skipped_size.should eq(1)
    skipped.capped.should eq(1)
    skipped.bytes.should eq(coverage.bytes)
    ex = expect_raises(Marmennill::SnapshotError) { encode.call(12_i64) }
    ex.issue.observed_bytes.should eq(13)
  end
end

require "spec"
require "file_utils"
require "../src/marmennill/main"

class LSP::Server
  def compiled_site_links(enabled : Bool)
    @client_capabilities = LSP::ClientCapabilities.from_json(%({"textDocument":{"definition":{"linkSupport":#{enabled}}}}))
  end
end

class Marmennill::Workspace
  def compiled_site_sites(uri)
    request_state(@opened_documents[uri.to_s]).sites
  end
end

private def compiled_site_open(workspace, uri, source)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
end

private def compiled_site_change(workspace, server, uri, source, version)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)]))
end

private def compiled_site_position(source, row, needle, offset = 0)
  line = source.lines[row]
  column = Marmennill::PositionUtils.char_to_utf16_index(line, line.index!(needle) + offset)
  LSP::Position.new(line: row, character: column)
end

private def with_compiled_site(source, provider = "", &)
  root = File.join(Dir.tempdir, "marmennill-compiled_site-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
  uri = Marmennill::Utils.parse_file_uri(File.join(root, "src", "main.cr"))
  File.write(Marmennill::Utils.uri_to_path(uri), source)
  File.write(File.join(root, "src", "models.cr"), provider)
  Marmennill::EnvironmentConfig.run
  server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
  workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
  compiled_site_open(workspace, uri, source)
  workspace.compiled_site_sites(uri).should be_nil
  summary = workspace.compile(server, uri, wants_doc: true).not_nil!
  snapshot = workspace.projects.first.snapshot.not_nil!
  summary.should eq(Marmennill::CompileSummary.new(Marmennill::CompileOutcome::CompleteSemantic, snapshot.id, true))
  snapshot.generation.mode.full_semantic?.should be_true
  workspace.compiled_site_sites(uri).should be(snapshot.compiled_sites)
  yield server, workspace, uri, snapshot, root
ensure
  FileUtils.rm_rf(root) if root
end

describe Marmennill::Lightweight::ProjectSnapshot do
  it "round trips the full binary generation and serves identical queries without compiler results" do
    source = <<-CRYSTAL
      class Envelope(T)
        def initialize(@value : T); end
        # A visible method
        def combine(other : T)
          @value + other
        end
      end
      box = Envelope(String).new("first")
      box.combine( "second")
      CRYSTAL
    with_compiled_site(source) do |server, workspace, uri, snapshot, root|
      bytes = IO::Memory.new
      snapshot.serialize(bytes)
      stats = snapshot.serialized_stats
      stats.total_bytes.should eq(bytes.size)
      stats.tables["compiled_sites"].count.should be > 0
      stats.tables["strings"].bytes.should be > 0
      copy = Marmennill::Lightweight::ProjectSnapshot.deserialize(bytes.rewind)
      copy.generation.should eq(snapshot.generation)
      copy.id.should eq(snapshot.id)
      copy.doc_versions.should eq(snapshot.doc_versions)
      copy.search_paths.should eq(snapshot.search_paths)
      copy.dependencies.should eq(snapshot.dependencies)
      copy.compiled_requires.should eq(snapshot.compiled_requires)
      copy.compiled_edges.not_nil!.edges.should eq(snapshot.compiled_edges.not_nil!.edges)
      copy.detached_snapshot.symbols.should eq(snapshot.detached_snapshot.symbols)
      copy.index.types["Envelope(T)"].methods.should eq(snapshot.index.types["Envelope(T)"].methods)
      site = snapshot.summary.method_bodies.keys.find(&.name.==("combine")).not_nil!
      original = snapshot.summary.method_bodies[site]
      restored = copy.summary.method_bodies[site]
      restored.arguments.should eq(original.arguments)
      restored.virtual_arguments.should eq(original.virtual_arguments)
      restored.fields.should eq(original.fields)
      restored.bindings.should eq(original.bindings)
      restored.bindings.should_not be_empty
      check = IO::Memory.new
      copy.serialize(check)
      check.to_slice.should eq(bytes.to_slice)
      expect_raises(ArgumentError) { Marmennill::Lightweight::ProjectSnapshot.deserialize(IO::Memory.new("wrong")) }

      decoded = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      decoded.projects.first.install_snapshot(copy, copy.generation.epoch).should be_true
      compiled_site_open(decoded, uri, source)
      position = compiled_site_position(source, 8, "combine")
      prefix = compiled_site_position(source, 8, "combine", 3)
      arguments = compiled_site_position(source, 8, "(", 1)
      answers = {workspace, decoded}.map do |ws|
        ws.compiled_site_sites(uri).should_not be_nil
        hover = ws.hover(server, uri, position).not_nil!
        hover.contents.as(LSP::MarkupContent).value.should contain("A visible method")
        definitions = ws.definitions(server, uri, position).as(Array(LSP::Location))
        definitions.map(&.range.start.line).should eq([3])
        types = ws.type_definitions(server, uri, position)
        types.any?(&.uri.ends_with?("/string.cr")).should be_true
        references = ws.references(server, uri, position)
        references.map(&.range.start.line).should eq([3, 8])
        items = ws.completion(server, uri, prefix, nil).not_nil!.items
        items.map(&.insert_text).should contain("combine")
        items.all?(&.insert_text.not_nil!.starts_with?("com")).should be_true
        item = items.find(&.insert_text.==("combine")).not_nil!
        item.text_edit.not_nil!.range.end.character.should eq(11)
        ws.signature_help(uri, arguments).not_nil!.signatures.should_not be_empty
        ws.document_highlights(uri, compiled_site_position(source, 8, "box")).not_nil!.size.should eq(2)
        ws.workspace_symbols("combine").any?(&.name.==("combine")).should be_true
        {hover, definitions, types, references, items}.to_json
      end
      answers.first.should eq(answers.last)
    end
  end

  it "does not truncate large UTF-8 pool entries or omit optional method and field metadata" do
    doc = "🍎" * 20000
    source = <<-CRYSTAL
      # #{doc}
      class Example
        getter! label : String
        @items = [] of Int32
        delegate size, to: @items
        forward_missing_to @items
      end
      SAMPLE = Example.new
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, "/example.cr").not_nil!
    info = index.types["Example"]
    method = info.methods.first
    origin = Marmennill::Lightweight::DetachedSpan.new("/example.cr", 2, 2, 2, 9)
    info.methods << method.copy_with(expanded_source: doc, original_owner: "Parent", macro_origin: origin,
      declaration_id: Marmennill::Lightweight::DetachedSymbolId.for_method(method),
      name_end_location: Crystal::Location.new("/example.cr", 2, 10))
    generation = Marmennill::Lightweight::AnalysisGeneration.new("/example.cr", ["flag"], "closure", {"x" => 2}, Crystal::VERSION, 49_u64)
    facts = Marmennill::Lightweight::FileLexicalFacts.from_source("/example.cr", source)
    detached = Marmennill::Lightweight::DetachedSnapshot.from_index(generation, index, {facts.file => facts})
    calls = Marmennill::ProjectCallDiagnostics.new(project_index: index, prelude_index: index)
    snap = Marmennill::Lightweight::ProjectSnapshot.new(generation, Set{facts.file}, Hash(String, Array(String)).new,
      index, Marmennill::Lightweight::Summary.new, calls, detached)
    io = IO::Memory.new
    snap.serialize(io)
    copy = Marmennill::Lightweight::ProjectSnapshot.deserialize(io.rewind)
    type = copy.index.types["Example"]
    type.doc.should eq(doc)
    type.methods.should eq(info.methods)
    type.delegates.should eq(info.delegates)
    type.forward_missing_to.should eq(info.forward_missing_to)
    type.ivar_initializers.should eq(info.ivar_initializers)
    copy.index.types["SAMPLE"].constant_factory.should eq({"Example", "new"})
    copy.detached_snapshot.file_facts.should eq(detached.file_facts)
  end

  it "merges instantiations and retains distinct same-line UTF-16 declaration targets" do
    source = <<-CRYSTAL
      "🍎"; class Apple; end; class Pear; end
      def identity(item)
        item
      end
      identity(Apple.new)
      identity(Pear.new)
      chosen = ARGV.empty? ? Apple.new : Pear.new
      chosen
      class Fruit; end
      class Orange < Fruit; end
      fruits = [Orange.new] of Fruit
      fruits.each { |fruit| fruit.to_s }
      CRYSTAL
    with_compiled_site(source) do |server, ws, uri, snap, _|
      pos = compiled_site_position(source, 2, "item")
      match = snap.compiled_sites.lookup(Marmennill::Utils.uri_to_path(uri), pos.line, pos.character).not_nil!
      match.ambiguous?.should be_true
      match.variants.map(&.substitution).uniq.size.should eq(2)
      match.type_names.sort.should eq(%w(Apple Pear))
      value = ws.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value
      value.should contain("Apple")
      value.should contain("Pear")
      match.variants.clear
      match.type_definitions.not_nil!.clear
      snap.compiled_sites.lookup(Marmennill::Utils.uri_to_path(uri), pos.line, pos.character).not_nil!.ambiguous?.should be_true
      parameter = compiled_site_position(source, 11, "|fruit", 1)
      formal = snap.compiled_sites.lookup(Marmennill::Utils.uri_to_path(uri), parameter.line, parameter.character).not_nil!
      formal.type_names.should eq(["Fruit+"])
      hover = ws.hover(server, uri, parameter).not_nil!.contents.as(LSP::MarkupContent).value
      hover.lines[1].should eq("fruit : Fruit")
      hover.should contain("Fruit+")
      {pos, compiled_site_position(source, 6, "chosen")}.each do |position|
        targets = ws.type_definitions(server, uri, position)
        targets.map(&.range.start.character).sort.should eq(%w(Apple Pear).map { |name| compiled_site_position(source, 0, name).character })
        targets.map(&.range.start.line).should eq([0, 0])
      end
    end
  end

  it "uses capability-gated links, exact prefix anchors, require targets, aliases and lexical exclusions" do
    source = <<-CRYSTAL
      require "./models"
      "🍎"; value = ::Models::Apple.new
      value
      alias Fruit = Models::Apple
      fruit = Fruit.new
      "value" # value
      CRYSTAL
    provider = %("🍎"; module Models; class Apple; end; end)
    with_compiled_site(source, provider) do |server, ws, uri, snap, _|
      apple = compiled_site_position(source, 1, "Apple")
      prefix = compiled_site_position(source, 1, "Models")
      ws.definitions(server, uri, apple).should be_a(Array(LSP::Location))
      server.compiled_site_links(false)
      ws.definitions(server, uri, apple).should be_a(Array(LSP::Location))
      server.compiled_site_links(true)
      {apple, prefix}.each_with_index do |pos, i|
        links = ws.definitions(server, uri, pos).as(Array(LSP::LocationLink))
        links.size.should eq(1)
        link = links.first
        link.target_uri.should end_with("/models.cr")
        link.target_range.start.character.should eq(compiled_site_position(provider, 0, i == 0 ? "Apple" : "Models").character)
        origin = link.origin_selection_range.not_nil!
        origin.start.character.should eq(prefix.character - 2)
        origin.end.character.should eq(pos.character + (i == 0 ? 5 : 6))
      end
      required = ws.definitions(server, uri, compiled_site_position(source, 0, "models")).as(Array(LSP::LocationLink))
      required.first.target_uri.should end_with("/models.cr")
      ws.type_definitions(server, uri, compiled_site_position(source, 4, "Fruit")).map(&.range.start.line).should eq([3])
      ws.type_definitions(server, uri, compiled_site_position(source, 4, "fruit")).first.uri.should end_with("/models.cr")
      {2, 12}.each do |col|
        pos = LSP::Position.new(line: 5, character: col)
        ws.hover(server, uri, pos).should be_nil
        ws.type_definitions(server, uri, pos).should be_empty
      end
      moved = "\n" + provider
      compiled_site_open(ws, URI.parse(uri.to_s.sub("main.cr", "models.cr")), moved)
      ws.compiled_site_sites(uri).should be_nil
      target = ws.definitions(server, uri, apple).as(Array(LSP::LocationLink)).first.target_range
      {target, ws.type_definitions(server, uri, apple).first.range}.each do |range|
        range.start.line.should eq(1)
        range.start.character.should eq(compiled_site_position(moved, 1, "Apple").character)
      end
    end
  end

  it "uses typed locals, fields and qualified members with complete replacement ranges" do
    source = <<-CRYSTAL
      module Catalog
        class Apple
          @@kind = 42
          def initialize(@label : String); end
          def name
            local = @label
            @@kind
            local
          end
        end
      end
      Catalog::Apple.new("x").name
      CRYSTAL
    with_compiled_site(source) do |server, ws, uri, snap, _|
      facts = Marmennill::Lightweight::DocumentFacts.new(uri.to_s, source)
      { {5, "@label", 2}, {6, "@@kind", 3}, {7, "local", 2}, {11, "Apple", 2} }.each do |row, name, offset|
        position = compiled_site_position(source, row, name, offset)
        context = Marmennill::CompletionContext.detect(source.lines[row], position.character, nil).not_nil!
        evidence = snap.compiled_sites.context(Marmennill::Utils.uri_to_path(uri), facts, row, context).not_nil!
        case name
        when "Apple"
          evidence.receivers.map(&.name).should contain("Catalog")
        when "local"
          evidence.locals[name].should contain("String")
        else
          evidence.owners.map(&.name).should contain("Catalog::Apple")
        end
        items = ws.completion(server, uri, position, nil).not_nil!.items
        edit = items.find(&.insert_text.==(name)).not_nil!.text_edit.not_nil!
        edit.new_text.should eq(name)
        edit.range.start.line.should eq(row)
        edit.range.end.line.should eq(row)
        edit.range.start.character.should eq(compiled_site_position(source, row, name).character)
        edit.range.end.character.should eq(compiled_site_position(source, row, name, name.size).character)
      end
    end
  end

  it "preserves macro provenance, operator calls and authoritative empty type targets" do
    source = <<-CRYSTAL
      macro twice(x)
        {{x}} + {{x}}
      end
      answer = twice(21)
      value = answer+1
      raise "stop"
      CRYSTAL
    with_compiled_site(source) do |server, ws, uri, snap, _|
      call = compiled_site_position(source, 3, "twice")
      match = snap.compiled_sites.lookup(Marmennill::Utils.uri_to_path(uri), call.line, call.character).not_nil!
      match.variants.any? { |variant| variant.macro_origin == match.span }.should be_true
      ws.definitions(server, uri, call).as(Array(LSP::Location)).map(&.range.start.line).should eq([0])
      op = compiled_site_position(source, 4, "+")
      ws.hover(server, uri, op).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Int32")
      stop = compiled_site_position(source, 5, "raise")
      snap.compiled_sites.lookup(Marmennill::Utils.uri_to_path(uri), stop.line, stop.character).not_nil!.type_definitions.should eq([] of LSP::Location)
      ws.type_definitions(server, uri, stop).should be_empty
    end
  end

  it "invalidates a generation when a macro input outside the require graph changes" do
    source = <<-CRYSTAL
      content = {{ read_file(__DIR__ + "/models.cr") }}
      content
      CRYSTAL
    with_compiled_site(source) do |server, ws, uri, snap, root|
      path = File.join(root, "src", "models.cr")
      snap.generation.source_digest(path).should eq(Digest::SHA256.hexdigest(File.read(path)))
      snap.dependencies.should_not contain(path)
      File.write(path, "updated")
      ws.compiled_site_sites(uri).should be_nil
    end
  end

  it "rejects dirty buffers, a same-mtime provider rewrite, changed flags and external entry edits" do
    source = "require \"./models\"\nvalue = Models.read\nvalue\n"
    provider = "module Models; def self.read; 123; end; end"
    with_compiled_site(source, provider) do |server, ws, uri, snap, root|
      pos = compiled_site_position(source, 2, "value")
      hover = -> { ws.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value }
      hover.call.should contain("Int32")
      compiled_site_change(ws, server, uri, source.gsub("Models.read", "true"), 2)
      ws.compiled_site_sites(uri).should be_nil
      hover.call.should contain("Bool")
      compiled_site_change(ws, server, uri, source, 3)
      ws.compiled_site_sites(uri).should be(snap.compiled_sites)
      file = File.join(root, "src", "models.cr")
      mtime = File.info(file).modification_time
      File.write(file, provider.gsub("123", %("x")))
      File.touch(file, mtime)
      ws.compiled_site_sites(uri).should be_nil
      hover.call.should contain("String")
      File.write(file, provider)
      ws.compiled_site_sites(uri).should be(snap.compiled_sites)
      File.write(Marmennill::Utils.uri_to_path(uri), source + "# changed")
      ws.compiled_site_sites(uri).should be_nil
      File.write(Marmennill::Utils.uri_to_path(uri), source)
      manifest = File.join(root, "shard.yml")
      File.write(manifest, File.read(manifest) + "marmennill:\n  flags: [other]\n")
      ws.compiled_site_sites(uri).should be_nil
    end
  end

  it "detects same-size same-mtime rewrites and new glob files after the stat cache warms" do
    source = "require \"./mods/*\"\nvalue = Mods.read\nvalue\n"
    provider = "module Mods; def self.read; 123; end; end"
    root = File.join(Dir.tempdir, "marmennill-stat-cache-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "src", "mods"))
    File.write(File.join(root, "shard.yml"), "name: sample\ntargets:\n  sample:\n    main: src/main.cr\n")
    main = File.join(root, "src", "main.cr")
    mod = File.join(root, "src", "mods", "a.cr")
    File.write(main, source)
    File.write(mod, provider)
    # Wait past the 2-second POSIX racy-timestamp margin so stat caching activates.
    sleep 2.2.seconds
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    ws = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    uri = Marmennill::Utils.parse_file_uri(main)
    ws.open_document(LSP::DidOpenTextDocumentParams.new(
      text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
    ws.compile(server, uri, wants_doc: true).not_nil!
    snap = ws.projects.first.snapshot.not_nil!
    project = ws.projects.first
    project.editor_snapshot?(snap) { true }.should be_true
    project.editor_snapshot?(snap) { true }.should be_true

    {% unless flag?(:win32) %}
      mtime = File.info(mod).modification_time
      File.write(mod, provider.sub("123", "456"))
      File.touch(mod, mtime)
      snap.changed_inputs(nil).should be_true
      File.write(mod, provider)
      snap.changed_inputs(nil).should be_false
      project.editor_snapshot?(snap) { true }.should be_true
    {% end %}

    extra = File.join(root, "src", "mods", "b.cr")
    File.write(extra, "EXTRA = 1\n")
    snap.inputs_match?(project.configuration.lib_path).should be_false
    File.delete(extra)
    snap.inputs_match?(project.configuration.lib_path).should be_true
  ensure
    FileUtils.rm_rf(root) if root
  end
end

private alias SiteTable = Marmennill::Lightweight::CompiledSiteIndex
private alias SiteCodec = Marmennill::Lightweight::SnapshotCodec

private def site_decode(bytes, deferred)
  reader = SiteCodec::Reader.new(IO::Memory.new(bytes), deferred: deferred)
  table = deferred ? reader.defer(SiteTable).get : reader.read(SiteTable)
  reader.finish("Trailing site data")
  table
end

describe SiteTable do
  it "shows the compiled targets of union calls with distinct definitions" do
    source = <<-CRYSTAL
      class Dog
        def speak : String; "woof"; end
        def sound : String; "woof"; end
        def noise; "woof"; end
      end
      class Cat
        def speak : String; "meow"; end
        def sound : Int32; 1; end
        def noise; 1; end
      end
      pet = ARGV.empty? ? Dog.new : Cat.new
      pet.speak
      pet.sound
      pet.noise
      CRYSTAL
    with_compiled_site(source) do |server, workspace, uri, snapshot, _|
      table = snapshot.compiled_sites
      declarations = ->(name : String, types : Array(String)) do
        pos = compiled_site_position(source, source.lines.index!("pet.#{name}"), name)
        match = table.lookup(Marmennill::Utils.uri_to_path(uri), pos.line, pos.character).not_nil!
        match.ambiguous?.should be_true
        match.definitions.not_nil!.map(&.range.start.line).uniq.size.should eq(2)
        match.type_names.sort.should eq(types)
        value = table.hover(match).not_nil!.contents.as(LSP::MarkupContent).value
        workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.should eq(value)
        lines = value.split("```")[1].lines.skip(1)
        lines.shift.should eq("#{name} : #{match.type_names.join(" | ")}") if types.size > 1
        lines.each_slice(2).to_a.sort
      end

      declarations.call("speak", ["String"]).should eq([["# Cat", "def speak() : String"], ["# Dog", "def speak() : String"]])
      declarations.call("sound", %w(Int32 String)).should eq([["# Cat", "def sound : Int32"], ["# Dog", "def sound : String"]])
      declarations.call("noise", %w(Int32 String)).should eq([["# Cat", "def noise"], ["# Dog", "def noise"]])
    end
  end

  it "interns ordered definition lists and isolates mutable lookup results" do
    a = SiteTable::Span.new(1_u32, 0_u32, 0_u32, 0_u32, 1_u32)
    b = a.copy_with(start_line: 2_u32, end_line: 2_u32)
    variant = SiteTable::Variant.new(:path, 0_u32, 0_u32, 0_u32, false, 0_u32, 0_u32, 0_u32,
      0_u32, false, nil, 0_u32, 0_u32, nil)
    variants = [variant, variant.copy_with(definitions: [] of SiteTable::Span),
                variant.copy_with(definitions: [a, b]), variant.copy_with(definitions: [b, a])]
    100.times { variants << variant.copy_with(definitions: [a, b]) }
    table = SiteTable.new(strings: {1_u32 => "/file.cr"}, files: {"/file.cr" => 1_u32},
      sites: {1_u32 => [SiteTable::Site.new(a, 0_u32, variants.size.to_u32)]}, variants: variants)
    bytes = Marmennill::WorkerProtocol.encode(table)
    reader = SiteCodec::Reader.new(IO::Memory.new(bytes))
    reader.read(Hash(UInt32, String))
    reader.read(Hash(String, UInt32))
    reader.read(Array(SiteTable::TypeFact))
    reader.read(Hash(UInt32, Array(SiteTable::Site)))
    reader.read(Array(Array(SiteTable::Span))).should eq([[] of SiteTable::Span, [a, b], [b, a]])
    {true, false}.each do |deferred|
      loaded = site_decode(bytes, deferred)
      match = loaded.lookup("/file.cr", 0, 0).not_nil!
      match.variants.should eq(variants)
      match.variants.last.definitions.not_nil!.clear
      loaded.lookup("/file.cr", 0, 0).not_nil!.variants.should eq(variants)
    end
  end

  it "rejects impossible dictionary lengths and invalid IDs before publishing deferred tables" do
    span = SiteTable::Span.new(1_u32, 0_u32, 0_u32, 0_u32, 1_u32)
    variant = SiteTable::Variant.new(:path, 0_u32, 0_u32, 0_u32, false, 0_u32, 0_u32, 0_u32,
      0_u32, false, nil, 0_u32, 0_u32, [span])
    bytes = Marmennill::WorkerProtocol.encode(SiteTable.new(variants: [variant]))
    # Four empty leading tables, then the dictionary and its first list.
    dict = 9 + 4 * 4
    # The last variant's ID precedes the final empty scopes table.
    { {dict, 256_u32}, {dict, UInt32::MAX}, {dict + 4, 256_u32}, {bytes.size - 8, 1_u32},
     {bytes.size - 8, UInt32::MAX} }.each do |offset, n|
      broken = bytes.dup
      SiteCodec::FORMAT.encode(n, broken[offset, 4])
      {false, true}.each do |deferred|
        reader = SiteCodec::Reader.new(IO::Memory.new(broken), deferred: deferred)
        expect_raises(ArgumentError) do
          deferred ? reader.defer(SiteTable) : reader.read(SiteTable)
        end
      end
    end
  end

  it "formats compiled call hovers as valid Crystal defs grouped by owner" do
    strings = {
       1_u32 => "/file.cr",
       2_u32 => "Dog",
       3_u32 => "Cat",
       4_u32 => "::",
       5_u32 => "speak",
       6_u32 => "build",
       7_u32 => "helper",
       8_u32 => "()",
       9_u32 => "(name : String)",
      10_u32 => "String",
      11_u32 => "Int32",
    }
    types = [
      SiteTable::TypeFact.new(10_u32, 0_u32, [] of SiteTable::Span, false),
      SiteTable::TypeFact.new(2_u32, 0_u32, [] of SiteTable::Span, false),
      SiteTable::TypeFact.new(11_u32, 0_u32, [] of SiteTable::Span, false),
    ]
    union_span = SiteTable::Span.new(1_u32, 0_u32, 0_u32, 0_u32, 5_u32)
    class_span = SiteTable::Span.new(1_u32, 1_u32, 0_u32, 1_u32, 5_u32)
    top_span = SiteTable::Span.new(1_u32, 2_u32, 0_u32, 2_u32, 6_u32)
    dog_def = union_span.copy_with(start_line: 3_u32, end_line: 3_u32)
    cat_def = union_span.copy_with(start_line: 4_u32, end_line: 4_u32)
    dog = SiteTable::Variant.new(:call, 5_u32, 1_u32, 2_u32, false, 0_u32, 8_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, [dog_def])
    cat = dog.copy_with(owner: 3_u32, type_id: 3_u32, definitions: [cat_def])
    variants = [
      dog, dog, cat,
      SiteTable::Variant.new(:call, 6_u32, 2_u32, 2_u32, true, 0_u32, 9_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, nil),
      SiteTable::Variant.new(:call, 7_u32, 3_u32, 4_u32, false, 0_u32, 8_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, nil),
    ]
    sites = {
      1_u32 => [
        SiteTable::Site.new(union_span, 0_u32, 3_u32),
        SiteTable::Site.new(class_span, 3_u32, 1_u32),
        SiteTable::Site.new(top_span, 4_u32, 1_u32),
      ],
    }
    table = SiteTable.new(strings: strings, files: {"/file.cr" => 1_u32}, types: types, sites: sites, variants: variants)

    hover_lines = ->(row : Int32) do
      match = table.lookup("/file.cr", row, 0).not_nil!
      table.hover(match).not_nil!.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1)
    end

    hover_lines.call(0).should eq(["speak : String | Int32", "# Dog", "def speak() : String", "# Cat", "def speak() : Int32"])
    hover_lines.call(1).should eq(["# Dog", "def self.build(name : String) : Dog"])
    hover_lines.call(2).should eq(["def helper() : Int32"])
  end

  it "formats compiled def and macro declaration hovers as valid Crystal syntax with owner headers" do
    parsed = Crystal::Parser.parse(<<-CR).as(Crystal::Expressions)
      def open(x : Int32) : String
        x.to_s
      end
      private def secret(a : Bool = false) : Nil
      end
      protected def guarded : Int32
        1
      end
      abstract def run(n : Int32) : Bool
      def self.build(name : String) : Int32
        name.size
      end
      macro tag(name)
      end
    CR
    formatted = parsed.expressions.map do |node|
      if node.is_a?(Crystal::VisibilityModifier)
        inner = node.exp
        inner.visibility = node.modifier
        node = inner
      end
      case node
      when Crystal::Def, Crystal::Macro
        Marmennill::Utils.format_def(node)
      else
        raise "unexpected #{node.class}"
      end
    end
    formatted.should eq([
      "def open(x : Int32) : String",
      "private def secret(a : Bool = false) : Nil",
      "protected def guarded : Int32",
      "abstract def run(n : Int32) : Bool",
      "def self.build(name : String) : Int32",
      "macro tag(name)",
    ])

    strings = {
      1_u32 => "/file.cr",
      2_u32 => "Marmennill::CompletionContext",
      3_u32 => "::",
      4_u32 => formatted[0],
      5_u32 => formatted[5],
    }
    def_span = SiteTable::Span.new(1_u32, 0_u32, 0_u32, 0_u32, 4_u32)
    macro_span = SiteTable::Span.new(1_u32, 1_u32, 0_u32, 1_u32, 3_u32)
    top_span = SiteTable::Span.new(1_u32, 2_u32, 0_u32, 2_u32, 4_u32)
    variants = [
      SiteTable::Variant.new(:def, 0_u32, 0_u32, 2_u32, false, 4_u32, 0_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, nil),
      SiteTable::Variant.new(:macro, 0_u32, 0_u32, 2_u32, false, 5_u32, 0_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, nil),
      SiteTable::Variant.new(:def, 0_u32, 0_u32, 3_u32, false, 4_u32, 0_u32, 0_u32, 0_u32, true, nil, 0_u32, 0_u32, nil),
    ]
    sites = {
      1_u32 => [
        SiteTable::Site.new(def_span, 0_u32, 1_u32),
        SiteTable::Site.new(macro_span, 1_u32, 1_u32),
        SiteTable::Site.new(top_span, 2_u32, 1_u32),
      ],
    }
    table = SiteTable.new(strings: strings, files: {"/file.cr" => 1_u32}, sites: sites, variants: variants)
    hover_lines = ->(row : Int32) do
      match = table.lookup("/file.cr", row, 0).not_nil!
      table.hover(match).not_nil!.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1)
    end
    hover_lines.call(0).should eq(["# Marmennill::CompletionContext", "def open(x : Int32) : String"])
    hover_lines.call(1).should eq(["# Marmennill::CompletionContext", "macro tag(name)"])
    hover_lines.call(2).should eq(["def open(x : Int32) : String"])
  end

  it "qualifies unexecuted constant constructor types in compiled snapshots" do
    source = <<-CRYSTAL
      module App
        class Box(T)
        end

        class Config
          INSTANCE = Config.new
          BOX = Box(Config).new

          def error_handlers : Int32
            1
          end
        end

        def self.config
          App::Config::INSTANCE
        end

        class CLI
          def initialize
            @config = App.config
          end

          def inspect_handlers
            @config.error_handlers
          end
        end

        module Shadowed
          class Int32
          end

          ROOT_NUM = ::Int32.new(1)
          LOCAL_NUM = Int32.new
          LITERAL_NUM = 1
        end
      end
      CRYSTAL
    with_compiled_site(source) do |server, workspace, uri, snapshot, _root|
      snapshot.index.types["App::Config::INSTANCE"].parent_types.should eq(["App::Config"])
      snapshot.index.types["App::Config::BOX"].parent_types.should eq(["App::Box(App::Config)"])
      snapshot.index.types["App::Shadowed::ROOT_NUM"].parent_types.should eq(["Int32"])
      snapshot.index.types["App::Shadowed::LOCAL_NUM"].parent_types.should eq(["App::Shadowed::Int32"])
      snapshot.index.types["App::Shadowed::LITERAL_NUM"].parent_types.should eq(["Int32"])

      const_hover = workspace.hover(server, uri, compiled_site_position(source, 14, "INSTANCE")).not_nil!
      const_hover.contents.as(LSP::MarkupContent).value.should contain("App::Config")

      ivar_type = workspace.type_definitions(server, uri, compiled_site_position(source, 23, "@config")).not_nil!
      ivar_type.first.as(LSP::Location).range.start.line.should eq(4)

      call_def = workspace.definitions(server, uri, compiled_site_position(source, 23, "error_handlers")).not_nil!
      call_def.first.as(LSP::Location).range.start.line.should eq(8)
    end
  end
end

require "spec"
require "../progress_client"
require "file_utils"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

private def compile_reference_fixture(workspace, server, entry, project)
  server.enable_progress_for_test
  summary = workspace.compile(server, entry, ignore_diagnostics: true).not_nil!
  snapshot = project.snapshot.not_nil!
  summary.snapshot_id.should eq(snapshot.id)
  snapshot.generation.mode.full_semantic?.should be_true
  project.detached_snapshot.should be(snapshot.detached_snapshot)
end

describe Marmennill::Lightweight::References do
  it "keeps method references in their select arm and follows live sources" do
    declarations = <<-CRYSTAL
      class LiveProbe
        def renamed_select_probe
          1
        end
      end

      class OtherProbe
        def renamed_select_probe
          2
        end
      end
      CRYSTAL
    calls = <<-CRYSTAL
      require "./declarations"
      require "./compiled"

      channel = Channel(Int32).new(1)
      receiver = LiveProbe.new
      receiver.renamed_select_probe
      select
      when channel.receive
        receiver = OtherProbe.new
        receiver.renamed_select_probe
      when channel.send(1)
        receiver.renamed_select_probe
      else
        receiver.renamed_select_probe
      end
      CRYSTAL
    compiled = <<-CRYSTAL
      require "./declarations"

      def cross_file_probe
        receiver = LiveProbe.new
        receiver.renamed_select_probe
      end
      puts cross_file_probe
      CRYSTAL

    dir = File.join(Dir.tempdir, "marmennill_select_refs_#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      declarations_uri = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "declarations.cr"))
      calls_uri = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "main.cr"))
      compiled_uri = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "compiled.cr"))
      extra_uri = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "nested", "extra.cr"))
      File.write(File.join(dir, "shard.yml"), "name: select_refs\ntargets:\n  select_refs:\n    main: src/main.cr\n")
      File.write(Marmennill::Utils.uri_to_path(declarations_uri), declarations)
      File.write(Marmennill::Utils.uri_to_path(calls_uri), calls)
      File.write(Marmennill::Utils.uri_to_path(compiled_uri), compiled)
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      [{declarations_uri, declarations}, {calls_uri, calls}].each do |uri, source|
        workspace.open_document(LSP::DidOpenTextDocumentParams.new(
          text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source),
        ))
      end

      check = ->(cursor : {URI, Int32, Int32}, declaration : {URI, Int32, Int32}, uses : Array({URI, Int32, Int32})) do
        uri, line, col = cursor
        {false, true}.each do |include_declaration|
          result = workspace.references(server, uri, LSP::Position.new(line: line, character: col), include_declaration: include_declaration)
          actual = result.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
          expected = include_declaration ? uses + [declaration] : uses
          actual.should eq(expected.map { |u, l, c| {u.to_s, l, c, l, c + "renamed_select_probe".size} }.sort)
        end
      end
      declaration = {declarations_uri, 1, 6}
      other_declaration = {declarations_uri, 7, 6}
      live_calls = [{calls_uri, 5, 9}, {calls_uri, 11, 11}, {calls_uri, 13, 11}]
      compiled_call = {compiled_uri, 4, 11}
      checks = -> {
        ([declaration] + live_calls).each do |cursor|
          check.call(cursor, declaration, live_calls + [compiled_call])
        end
        check.call({calls_uri, 9, 11}, other_declaration, [{calls_uri, 9, 11}])
      }

      checks.call
      project = workspace.projects.first
      compile_reference_fixture(workspace, server, calls_uri, project)
      project.detached_snapshot.not_nil!.resolved_edges.any? { |edge| edge.from_file == Marmennill::Utils.uri_to_path(compiled_uri) && edge.target.name == "renamed_select_probe" }.should be_true
      checks.call

      change = ->(source : String, version : Int32) do
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: calls_uri.to_s, version: version),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)],
        ))
      end
      change.call("\n" + calls, 2)
      check.call(declaration, declaration, live_calls.map { |uri, line, col| {uri, line + 1, col} } + [compiled_call])
      change.call(calls, 3)

      FileUtils.mkdir_p(File.dirname(Marmennill::Utils.uri_to_path(extra_uri)))
      File.write(Marmennill::Utils.uri_to_path(extra_uri), compiled.sub("./declarations", "../declarations"))
      check.call(declaration, declaration, live_calls + [compiled_call, {extra_uri, 4, 11}])
      File.delete(Marmennill::Utils.uri_to_path(extra_uri))
      check.call(declaration, declaration, live_calls + [compiled_call])

      File.write(Marmennill::Utils.uri_to_path(compiled_uri), compiled.sub("LiveProbe", "OtherProbe"))
      check.call(declaration, declaration, live_calls)
      check.call(other_declaration, other_declaration, [{calls_uri, 9, 11}, compiled_call])

      File.write(Marmennill::Utils.uri_to_path(compiled_uri), "\n" + compiled)
      check.call(declaration, declaration, live_calls + [{compiled_uri, 5, 11}])

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: compiled_uri.to_s, language_id: "crystal", version: 1, text: compiled),
      ))
      check.call(declaration, declaration, live_calls + [compiled_call])
      workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(
        text_document: LSP::TextDocumentIdentifier.new(uri: compiled_uri.to_s),
      ))
      check.call(declaration, declaration, live_calls + [{compiled_uri, 5, 11}])

      File.delete(Marmennill::Utils.uri_to_path(compiled_uri))
      check.call(declaration, declaration, live_calls)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps written aliases and qualified segments tied to their own declarations across edits" do
    declarations = <<-CRYSTAL
      module ::East
        class Origin
          class Leaf
          end
        end
        alias Pick = Origin
        Pick.new
        Pick::Leaf.new
      end
      CRYSTAL
    uses = <<-CRYSTAL
      require "./east"
      module West
        class Origin
          class Leaf
          end
        end
        alias Pick = Origin
        Pick.new
        ::East::Pick.new
        East::
          Pick.new
        class Leaf
        end
        class Reader(T) < ::East::Origin
          Leaf.new
        end
      end
      CRYSTAL

    dir = File.join(Dir.tempdir, "marmennill_alias_refs_#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      east = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "east.cr"))
      west = Marmennill::Utils.parse_file_uri(File.join(dir, "src", "main.cr"))
      File.write(File.join(dir, "shard.yml"), "name: alias_refs\ntargets:\n  alias_refs:\n    main: src/main.cr\n")
      File.write(Marmennill::Utils.uri_to_path(east), declarations)
      File.write(Marmennill::Utils.uri_to_path(west), uses)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      project = workspace.projects.first
      { {east, declarations}, {west, uses} }.each do |uri, source|
        workspace.open_document(LSP::DidOpenTextDocumentParams.new(
          text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source),
        ))
      end

      check = ->(declaration : {URI, Int32, Int32}, occurrences : Array({URI, Int32, Int32}), length : Int32) do
        ([declaration] + occurrences).each do |uri, line, col|
          {false, true}.each do |include_declaration|
            result = workspace.references(server, uri, LSP::Position.new(line: line, character: col), include_declaration: include_declaration)
            actual = result.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }
            expected = include_declaration ? [declaration] + occurrences : occurrences
            actual.should eq(expected.map { |u, l, c| {u.to_s, l, c, l, c + length} }.sort), "#{uri}:#{line + 1}:#{col + 1}, includeDeclaration=#{include_declaration}"
          end
        end
      end

      {false, true}.each do |compiled|
        if compiled
          compile_reference_fixture(workspace, server, west, project)
        end
        check.call({east, 5, 8}, [{east, 6, 2}, {east, 7, 2}, {west, 8, 10}, {west, 10, 4}], 4)
        check.call({west, 6, 8}, [{west, 7, 2}], 4)
        check.call({east, 0, 9}, [{west, 8, 4}, {west, 9, 2}, {west, 13, 22}], 4)
        check.call({east, 1, 8}, [{east, 5, 15}, {west, 13, 28}], 6)
        check.call({east, 2, 10}, [{east, 7, 8}, {west, 14, 4}], 4)
      end

      changed = "\n" + declarations.sub("alias Pick = Origin", "alias Pick = ::West::Origin").sub("Pick.new", "Origin.new")
      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: east.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: changed)],
      ))
      check.call({east, 6, 8}, [{east, 8, 2}, {west, 8, 10}, {west, 10, 4}], 4)
      check.call({west, 6, 8}, [{west, 7, 2}], 4)
      check.call({east, 1, 9}, [{west, 8, 4}, {west, 9, 2}, {west, 13, 22}], 4)
      check.call({east, 2, 8}, [{east, 7, 2}, {west, 13, 28}], 6)
      check.call({east, 3, 10}, [{west, 14, 4}], 4)
      check.call({west, 3, 10}, [{east, 8, 8}], 4)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "enforces includeDeclaration algebra, unpacked block args, and zero-duplicate output" do
    src = <<-'CRYSTAL'
    def demo(pairs : Array({Int32, Int32}))
      acc = 0
      pairs.each do |(a, b)|
        acc += a + b
      end
      pairs.each do |a|
        acc
      end
      acc
    end
    CRYSTAL

    file = File.join(Dir.tempdir, "refs_lex_test_#{Random::Secure.hex(6)}.cr")
    File.write(file, src)
    begin
      uri = Marmennill::Utils.parse_file_uri(file)
      idx = Marmennill::Lightweight::Index.from_source(src, file).not_nil!
      query = Marmennill::Lightweight::Query.new(idx)
      lines = src.lines(chomp: false)

      acc_decl_line = lines.index(&.includes?("acc = 0")).not_nil!
      acc_use_line = lines.index(&.includes?("acc += a")).not_nil!
      acc_col = lines[acc_use_line].index("acc").not_nil!

      uses_only = Marmennill::Lightweight::References.references(src, uri, acc_use_line, acc_col, query, nil, include_declaration: false)
      uses_only.size.should eq(3) # += write, block return, final read
      uses_only.any? { |l| l.range.start.line == acc_decl_line }.should be_false

      with_decl = Marmennill::Lightweight::References.references(src, uri, acc_use_line, acc_col, query, nil, include_declaration: true)
      with_decl.size.should eq(4)
      with_decl.any? { |l| l.range.start.line == acc_decl_line }.should be_true

      # Unpacked block parameter `a` in `do |(a, b)|` is isolated from outer `|a|`
      unpack_line = lines.index(&.includes?("|(a, b)|")).not_nil!
      a_use_col = lines[acc_use_line].index("a + b").not_nil!
      a_uses = Marmennill::Lightweight::References.references(src, uri, acc_use_line, a_use_col, query, nil, include_declaration: false)
      a_uses.size.should eq(1)
      a_with_decl = Marmennill::Lightweight::References.references(src, uri, acc_use_line, a_use_col, query, nil, include_declaration: true)
      a_with_decl.size.should eq(2)
      a_with_decl.any? { |l| l.range.start.line == unpack_line }.should be_true
    ensure
      File.delete(file) if File.exists?(file)
    end
  end

  it "avoids double-counting shorthand initialize(@host) in U while finding reads and supporting cancellation" do
    src_models = <<-'CRYSTAL'
    struct Endpoint
      getter host : String
      def initialize(@host : String)
      end

      def label : String
        "#{@host}:80"
      end
    end
    CRYSTAL

    src_caller = <<-'CRYSTAL'
    def build_one
      ep = Endpoint.new("localhost")
      ep.label
    end
    CRYSTAL

    dir = File.join(Dir.tempdir, "marmennill_refs_#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      f_models = File.join(dir, "src", "models.cr")
      f_caller = File.join(dir, "src", "caller.cr")
      File.write(f_models, src_models)
      File.write(f_caller, src_caller)

      idx1 = Marmennill::Lightweight::Index.from_source(src_models, f_models).not_nil!
      idx2 = Marmennill::Lightweight::Index.from_source(src_caller, f_caller).not_nil!
      query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([idx1, idx2]))
      lines_m = src_models.lines(chomp: false)

      init_line = lines_m.index(&.includes?("@host : String")).not_nil!
      read_line = lines_m.index(&.includes?("\#{@host}:80")).not_nil!
      read_col = lines_m[read_line].index("@host").not_nil!

      files_map = {f_models => src_models, f_caller => src_caller}
      u_only = Marmennill::Lightweight::References.references(
        src_models, Marmennill::Utils.parse_file_uri(f_models), read_line, read_col, query, nil, files_map, include_declaration: false, fallback_files: files_map
      )
      u_only.size.should eq(1)
      u_only.first.range.start.line.should eq(read_line)

      u_and_d = Marmennill::Lightweight::References.references(
        src_models, Marmennill::Utils.parse_file_uri(f_models), read_line, read_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      u_and_d.size.should eq(2)
      u_and_d.map(&.range.start.line).sort.should eq([init_line, read_line].sort)

      # Cross-file type & method references reflect unsaved buffer changes immediately
      lines_c = src_caller.lines(chomp: false)
      call_line = lines_c.index(&.includes?("ep.label")).not_nil!
      call_col = lines_c[call_line].index("label").not_nil!
      m_refs = Marmennill::Lightweight::References.references(
        src_caller, Marmennill::Utils.parse_file_uri(f_caller), call_line, call_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      m_refs.size.should eq(2)

      # Cancellation aborts cleanly
      ex = expect_raises(LSP::Exception) do
        Marmennill::Lightweight::References.references(
          src_caller, Marmennill::Utils.parse_file_uri(f_caller), call_line, call_col, query, nil, files_map,
          include_declaration: true, cancelled: -> { true }, fallback_files: files_map
        )
      end
      ex.code.should eq(LSP::ErrorCodes::RequestCancelled)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "distinguishes implicit calls to overloads across a local reassignment" do
    source = <<-CRYSTAL
      class Printer
        def display(value : Int32); end
        def display(value : String); end

        def run
          value = 42
          display(value)
          value = "text"
          display(value)
        end
      end
      CRYSTAL
    path = File.join(Dir.tempdir, "overloaded_#{Random::Secure.hex(6)}.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    [{1, 6}, {2, 8}].each do |pair|
      pair.each do |line|
        col = source.lines[line].index!("display")
        refs = Marmennill::Lightweight::References.references(source, uri, line, col, query, nil)
        refs.map(&.range.start.line).should eq(pair.to_a)
      end
    end
  end

  it "finds callers when references is invoked on an overloaded generic def header" do
    source = <<-CRYSTAL
      module DB
        class Pool(T)
          def initialize(@value : T)
          end

          def checkout : T
            @value
          end

          def checkout(&block : T ->)
            connection = checkout
            yield connection
          end
        end
      end
      CRYSTAL
    dir = File.join(Dir.tempdir, "marmennill_generic_def_refs_#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      File.write(File.join(dir, "shard.yml"), "name: pool_lib\n")
      file = File.join(dir, "src", "pool.cr")
      File.write(file, source)
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      uri = Marmennill::Utils.parse_file_uri(file)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source),
      ))
      lines = source.lines
      header_line = lines.index!(&.includes?("def checkout : T"))
      header_col = lines[header_line].index!("checkout")
      call_line = lines.index!(&.includes?("connection = checkout"))
      refs = workspace.references(server, uri, LSP::Position.new(line: header_line, character: header_col), include_declaration: true).not_nil!
      refs.map(&.range.start.line).sort.should eq([header_line, call_line])
    ensure
      workspace.try(&.shutdown)
      FileUtils.rm_rf(dir)
    end
  end
end

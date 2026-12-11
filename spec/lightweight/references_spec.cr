require "spec"
require "file_utils"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::References do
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
      east = URI.parse("file://#{dir}/src/east.cr")
      west = URI.parse("file://#{dir}/src/main.cr")
      File.write(File.join(dir, "shard.yml"), "name: alias_refs\ntargets:\n  alias_refs:\n    main: src/main.cr\n")
      File.write(east.decoded_path, declarations)
      File.write(west.decoded_path, uses)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, "file://#{dir}")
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
          result = Channel(Crystal::Compiler::Result?).new(1)
          spawn { result.send(workspace.compile(server, west, ignore_diagnostics: true)) }
          deadline = Time.instant + 10.seconds
          while server.requests_sent.empty?
            raise "Timed out waiting for compilation progress" if Time.instant >= deadline
            sleep 10.milliseconds
          end
          server.requests_sent.values.first.as(LSP::WorkDoneProgressCreateRequest).on_response(nil, nil)
          result.receive.should_not be_nil
          project.detached_snapshot.should_not be_nil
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

    file = "/tmp/refs_lex_test.cr"
    File.write(file, src)
    begin
      uri = URI.parse("file://#{file}")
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
      f_models = File.join(dir, "src/models.cr")
      f_caller = File.join(dir, "src/caller.cr")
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
        src_models, URI.parse("file://#{f_models}"), read_line, read_col, query, nil, files_map, include_declaration: false, fallback_files: files_map
      )
      u_only.size.should eq(1)
      u_only.first.range.start.line.should eq(read_line)

      u_and_d = Marmennill::Lightweight::References.references(
        src_models, URI.parse("file://#{f_models}"), read_line, read_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      u_and_d.size.should eq(2)
      u_and_d.map(&.range.start.line).sort.should eq([init_line, read_line].sort)

      # Cross-file type & method references reflect unsaved buffer changes immediately
      lines_c = src_caller.lines(chomp: false)
      call_line = lines_c.index(&.includes?("ep.label")).not_nil!
      call_col = lines_c[call_line].index("label").not_nil!
      m_refs = Marmennill::Lightweight::References.references(
        src_caller, URI.parse("file://#{f_caller}"), call_line, call_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      m_refs.size.should eq(2)

      # Cancellation aborts cleanly
      ex = expect_raises(LSP::Exception) do
        Marmennill::Lightweight::References.references(
          src_caller, URI.parse("file://#{f_caller}"), call_line, call_col, query, nil, files_map,
          include_declaration: true, cancelled: -> { true }, fallback_files: files_map
        )
      end
      ex.code.should eq(LSP::ErrorCodes::RequestCancelled)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

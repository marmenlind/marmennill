require "spec"
require "file_utils"
require "../workspace_helpers"

private def rename_position(line, column)
  LSP::Position.new(line: line, character: column)
end

private def rename_project(files, &)
  dir = File.join(Dir.tempdir, "marmennill_rename_#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(File.join(dir, "src"))
  begin
    File.write(File.join(dir, "shard.yml"), "name: example\n")
    files.each do |name, text|
      path = File.join(dir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
    yield workspace, dir, server
  ensure
    workspace.try(&.shutdown)
    FileUtils.rm_rf(dir)
  end
end

private def open_rename(workspace, path, text)
  uri = Marmennill::Utils.parse_file_uri(File.expand_path(path))
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: text)))
  uri
end

# Mark every expected edit. Compare exact ordered UTF-16 spans, including
# closed files, and verify that prepare selects the same authored token.
private def check_rename(marked, replacement, others = {} of String => String, *, cursor = 0)
  sources = {"src/main.cr" => marked}.merge(others)
  clean = sources.transform_values(&.delete("«»"))
  rename_project(clean) do |workspace, dir, _|
    uri = open_rename(workspace, File.join(dir, "src/main.cr"), clean["src/main.cr"])
    expected = {} of String => Array({Int32, Int32, Int32, String})
    sources.each do |file, source|
      edits = [] of {Int32, Int32, Int32, String}
      source.lines.each_with_index do |line, row|
        line.scan(/«([^»]+)»/) do |match|
          start = line[0...match.begin].delete("«»").each_char.sum { |c| c.ord > 0xffff ? 2 : 1 }
          edits << {row, start, start + match[1].size, match[1]}
        end
      end
      expected[Marmennill::Utils.path_to_uri(File.join(dir, file))] = edits unless edits.empty?
    end
    row, col, finish, name = expected[uri.to_s][cursor]
    pos = rename_position(row, col + name.size // 2)
    result = workspace.rename(uri, pos, replacement).as(LSP::WorkspaceEdit)
    prepared = workspace.rename(uri, pos).as(LSP::PrepareRenameResult)
    prepared.placeholder.should eq(name)
    prepared.range.start.line.should eq(row)
    prepared.range.start.character.should eq(col)
    prepared.range.end.line.should eq(row)
    prepared.range.end.character.should eq(finish)
    result.changes.keys.sort.should eq(expected.keys.sort)
    result.changes.each do |file, edits|
      edits.map { |e| {e.range.start.line, e.range.start.character, e.range.end.line, e.range.end.character, e.new_text} }.should eq(
        expected[file].map do |r, c, last, old|
          prefix = old.starts_with?("@@") ? "@@" : (old.starts_with?('@') ? "@" : "")
          {r, c, r, last, prefix + replacement.lstrip('@')}
        end)
    end
  end
end

private def check_refusal(marked, replacement = "updated", others = {} of String => String)
  source = marked.delete("«")
  rename_project({"src/main.cr" => source}.merge(others)) do |workspace, dir, _|
    uri = open_rename(workspace, File.join(dir, "src/main.cr"), source)
    row = marked.lines.index!(&.includes?('«'))
    pos = rename_position(row, marked.lines[row].index!('«'))
    workspace.rename(uri, pos).should be_nil
    ex = expect_raises(LSP::Exception) { workspace.rename(uri, pos, replacement) }
    ex.code.should eq(LSP::ErrorCodes::InvalidParams)
    ex.message.to_s.should_not be_empty
    ex.message.to_s
  end
end

describe Marmennill::Lightweight::Rename do
  it "isolates homonymous locals in adjacent defs and at top level" do
    check_rename("x = 0; def a; «x» = 1; puts «x»; end; def b; x = 2; end; puts x", "item")
  end

  it "uses the parser's binding for bare calls, explicit calls and locals" do
    check_rename("def foo; 0; end; def run; foo; «foo» = foo(); self.foo; «foo»; end", "bar", cursor: 1)
  end

  it "renames only the value of a named argument" do
    check_rename("«x» = 1; other_call(x: «x»)", "answer")
  end

  it "selects an interpolated Var after multibyte and astral characters" do
    check_rename(%q(«x» = 1; puts "héllo 🎉 #{«x»} x" # x), "answer", cursor: 1)
  end

  it "keeps block parameters separate from captured variables" do
    check_rename("«x» = 0; [1].each { |x| puts x }; 2.times { «x» += 1 }; «x»", "count")
  end

  it "renames only one shadowing block's parameter" do
    check_rename("x = 0; [1].each { |«x»| p «x» }; [2].each { |x| p x }; x", "item")
  end

  it "follows a captured parameter into a proc but skips shadowing procs" do
    check_rename("def run(«x»); -> { «x» }; ->(x : Int32) { x }; end", "item")
  end

  it "keeps fun parameters inside their own scope" do
    check_rename("x = 1; fun plus(«x» : Int32) : Int32; «x» + 1; end; puts x", "input")
  end

  it "keeps locals isolated in sibling blocks" do
    check_rename("2.times { «i» = 1; p «i» }; 2.times { i = 2; p i }", "count")
  end

  it "renames a parameter and only resolved named callers" do
    check_rename("def greet(«person» : String); puts «person»; end", "guest",
      {"src/caller.cr" => %(greet(«person»: "Jo"); other(person: "Bo"))})
  end

  it "keeps explicit external labels when changing the internal name" do
    check_rename("def greet(person «who»); puts «who»; end; greet(person: 1)", "guest", cursor: 1)
  end

  it "changes an explicit external label and leaves internal references alone" do
    check_rename("def greet(«person» who); puts who; end; greet(«person»: 1)", "guest")
  end

  it "renames a shorthand, its bare uses and the corresponding constructor label" do
    check_rename("class Box; def initialize(«@size» : Int32); p «size»; end; def width; «@size»; end; end",
      "@width", {"src/client.cr" => "Box.new(«size»: 1)"})
  end

  it "renames declared fields in reopenings and subclasses without changing another type" do
    check_rename("class Box; «@size» : Int32; def initialize; «@size» = 1; end; end", "width", {
      "src/other.cr" => "class Box; def size; «@size»; end; end; class Other; @size = 2; end",
      "src/sub.cr"   => "class Sub < Box; def reset; «@size» += 1; end; end",
    })
  end

  it "preserves both class variable prefixes with or without a supplied prefix" do
    ["sum", "@@sum"].each do |replacement|
      check_rename("class Stat; «@@count» = 0; @count = 0; end", replacement,
        {"src/sub.cr" => "class Counter < Stat; def inc; «@@count» += 1; end; end"})
    end
  end

  it "finds and renames generic and plain record fields from every occurrence before and after compilation" do
    source = <<-CRYSTAL
      module Outer
        record GenRec(T), gval : T do
          def gdouble : T
            @gval
          end
        end
        record PlainRec, val : Int32 do
          def double : Int32
            @val
          end
        end
      end
      g = Outer::GenRec(Int32).new(5)
      gz = g.gval
      p = Outer::PlainRec.new(5)
      pz = p.val
      CRYSTAL
    with_workspace_document(source) do |server, workspace, uri|
      {false, true}.each do |compiled|
        if compiled
          workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
        end
        [[{1, 20}, {3, 6}, {13, 7}], [{6, 19}, {8, 6}, {15, 7}]].each do |sites|
          sites.each_with_index do |(row, col), i|
            pos = rename_position(row, col + 1)
            refs = workspace.references(server, uri, pos, include_declaration: true)
            refs.map { |r| {r.range.start.line, r.range.start.character} }.should eq(sites)
            edit = workspace.rename(uri, pos, i == 1 ? "@item" : "item").as(LSP::WorkspaceEdit)
            changes = edit.changes[uri.to_s]
            changes.map { |e| {e.range.start.line, e.range.start.character} }.should eq(sites)
            changes.map(&.new_text).should eq(["item", "@item", "item"])
          end
        end
      end
    ensure
      workspace.shutdown
    end
  end

  it "refuses accessor-backed fields even across reopenings" do
    %w[getter setter property].each do |accessor|
      check_refusal("class Box; def initialize(«@value : String); end; end", "name",
        {"src/extra.cr" => "class Box; #{accessor} value : String; end"}).should contain("macro")
    end
  end

  it "renames a cross-file instance method from a call without touching a namesake" do
    check_rename("Item.new.«foo»; Other.new.foo", "bar", {
      "src/item.cr"  => "class Item; def «foo»; 1; end; def call; «foo»; end; end",
      "src/other.cr" => "class Other; def foo; 2; end; end",
    })
  end

  it "renames explicit class methods independently of instance methods" do
    check_rename("class Box; def self.«foo»; 1; end; def foo; 2; end; end", "bar",
      {"spec/box_spec.cr" => "Box.«foo»; Box.new.foo"})
  end

  it "includes predicate suffixes and preserves short block punctuation" do
    check_rename("class Box; def «valid?»; true; end; end", "ready?",
      {"src/use.cr" => "[Box.new].map(&.«valid?»); Box.new.«valid?»"})
  end

  it "includes overloads and overrides in the method family" do
    check_rename("class Base; def «run!»; end; def «run!»(x); end; end", "go!", {
      "src/sub.cr" => "class Sub < Base; def «run!»; super; end; end; Sub.new.«run!»; Base.new.«run!»(1)",
    })
  end

  it "selects a single qualified type segment and its lexical uses" do
    check_rename("module Ns; end; class Ns::«OldType»; end", "NewType", {
      "src/use.cr"   => "module Ns; «OldType».new; end; Ns::«OldType».new",
      "src/other.cr" => "class OldType; end; OldType.new",
    })
  end

  it "renames a namespace segment from a qualified reference" do
    check_rename("«Ns»::Item.new", "Space", {"src/item.cr" => "module «Ns»; end; struct «Ns»::Item; end"})
  end

  it "keeps the nullable suffix and generic parameters outside the edit" do
    check_rename("struct «Wrap»(T); end; x : «Wrap»(String)? = nil", "WrappedValue")
  end

  it "resolves aliases without changing the aliased class" do
    check_rename("class Target; end; alias «Name» = Target; «Name».new; Target.new", "Other")
  end

  it "renames enum names" do
    check_rename("enum «Color»; Red; end; «Color»::Red", "Hue")
  end

  it "renames qualified constants without changing the namespace" do
    check_rename("module Config; «MAX_SIZE» = 10; end", "LIMIT", {"src/use.cr" => "p Config::«MAX_SIZE»"})
  end
end

describe "rename safety" do
  it "refuses names that collide at the declaration or capture a bare use in a mixin" do
    source = <<-CRYSTAL
      module DB
        struct PoolStatement; end
        struct Other; end
        module Session(T)
          struct Prepared(T); end
        end
        class Database
          include Session(String)
          def build; PoolStatement.new; end
        end
      end
      CRYSTAL
    rename_project({"src/main.cr" => source}) do |workspace, dir, _|
      uri = open_rename(workspace, File.join(dir, "src/main.cr"), source)
      pos = rename_position(1, 9)
      workspace.rename(uri, pos).should be_a(LSP::PrepareRenameResult)
      %w[Other Prepared].each do |name|
        ex = expect_raises(LSP::Exception) { workspace.rename(uri, pos, name) }
        ex.code.should eq(LSP::ErrorCodes::InvalidParams)
      end
      workspace.rename(uri, pos, "PooledQuery").as(LSP::WorkspaceEdit).changes[uri.to_s].size.should eq(2)
    end
  end

  it "rejects a parameter name already taken by another parameter or external label" do
    source = "def fetch(name, from source, default = false); default; end"
    rename_project({"src/main.cr" => source}) do |workspace, dir, _|
      uri = open_rename(workspace, File.join(dir, "src/main.cr"), source)
      pos = rename_position(0, source.index!("default"))
      %w[name from source].each do |name|
        ex = expect_raises(LSP::Exception) { workspace.rename(uri, pos, name) }
        ex.code.should eq(LSP::ErrorCodes::InvalidParams)
      end
    end
  end

  it "refuses keywords, punctuation, literals, comments and strings" do
    ["«def f; end", "x = «true", "x = «123", "x = 0 # «x", %(x = 0; puts "«x"), "x = 0; x «+ 1", "x = 0; «:x"].each do |source|
      check_refusal(source)
    end
  end

  it "refuses initialize, synthetic new and operator declarations" do
    check_refusal("class Box; def «initialize; end; end")
    check_refusal("class Box; def initialize; end; end; Box.«new")
    check_refusal("class Box; def «+(other); end; end")
    check_refusal("class Box; def «[]?(index); end; end")
  end

  it "refuses accessor-generated methods, records and macro templates" do
    check_refusal("class Box; getter value : Int32 = 1; end; Box.new.«value")
    check_refusal("record «Point, x : Int32", "Location")
    check_refusal("macro make; def «hello; end; end; make")
    check_refusal("x = 1; {{ «x }}")
    check_refusal("{% if flag?(:linux) %}\nclass «Flag; end\n{% end %}", "NewFlag")
  end

  it "refuses standard library methods and types" do
    check_refusal(%("hello".«size))
    check_refusal("«String.new", "Text")
    check_refusal("[1].«map(&.to_s)")
  end

  it "refuses methods and classes defined in a dependency" do
    deps = {"lib/dep/src/dep.cr" => "class External; def hello; end; end"}
    check_refusal("External.new.«hello", "greet", deps)
    check_refusal("«External.new", "Internal", deps)
  end

  it "aborts on a dependency reopening or reference to a workspace symbol" do
    check_refusal("class «Item; end", "Thing", {"lib/dep/src/dep.cr" => "class Item; end"})
    check_refusal("class Item; def «hello; end; end", "greet", {"lib/dep/src/dep.cr" => "Item.new.hello"})
    check_refusal("class Item; «@count = 0; end", "size", {"lib/dep/src/dep.cr" => "class Item; def count; @count; end; end"})
  end

  it "refuses an external file even when the editor opened it through a symlink" do
    rename_project({} of String => String) do |workspace, dir, _|
      path = File.join(dir, "src", "external.cr")
      File.symlink(__FILE__, path)
      uri = open_rename(workspace, path, "var = 3")
      workspace.rename(uri, rename_position(0, 0)).should be_nil
    end
  end

  it "refuses broken syntax and closed or non-Crystal documents" do
    check_refusal("def run; «foo = 1")
    rename_project({} of String => String) do |workspace, dir, _|
      pos = rename_position(0, 0)
      [open_rename(workspace, File.join(dir, "note.txt"), "a = 1"), Marmennill::Utils.parse_file_uri(File.join(dir, "closed.cr"))].each do |uri|
        workspace.rename(uri, pos).should be_nil
        expect_raises(LSP::Exception) { workspace.rename(uri, pos, "new_var") }
      end
    end
  end

  it "never clamps invalid UTF-16 positions into identifiers" do
    rename_project({} of String => String) do |workspace, dir, _|
      uri = open_rename(workspace, File.join(dir, "src", "a.cr"), %("🎉"; x = 1; x))
      [{-1, 0}, {0, -1}, {0, 2}, {0, 99}, {1, 0}].each do |row, col|
        workspace.rename(uri, rename_position(row, col)).should be_nil
      end
    end
  end

  it "reads dirty text and dirty sibling buffers instead of their disk coordinates" do
    path = "src/main.cr"
    sibling = "src/caller.cr"
    rename_project({path => "def greet; end", sibling => "greet"}) do |workspace, dir, server|
      uri = open_rename(workspace, File.join(dir, path), "def greet; end")
      other = open_rename(workspace, File.join(dir, sibling), %("🎉"; greet))
      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(
          range: nil, text: "\ndef greet; x = 1; x; end")]))
      edits = workspace.rename(uri, rename_position(1, 11), "value").as(LSP::WorkspaceEdit).changes
      edits[uri.to_s].map(&.range.start.character).should eq([11, 18])
      edits = workspace.rename(uri, rename_position(1, 4), "hello").as(LSP::WorkspaceEdit).changes
      edits[other.to_s].map(&.range.start.character).should eq([6])
      edits[uri.to_s].map(&.range.start.line).should eq([1])
    end
  end

  it "rejects keywords, invalid syntax, casing, and prefix changes" do
    rename_project({} of String => String) do |workspace, dir, _|
      source = "class Box\n  @value = 1\n  def read\n    x = 1\n  end\nend"
      uri = open_rename(workspace, File.join(dir, "src", "test.cr"), source)
      [{0, 6, ["lower", "Other::Box", "Box!"]}, {1, 2, ["@@item", "@", "@end", "Upper"]},
       {2, 6, ["", " ", "ab cd", "A::B", "foo=", "+", "[]", "Upper", "initialize"]},
       {3, 4, %w[end def class if nil true false self super _ foo? foo! @value Upper]}].each do |row, col, names|
        names.each do |name|
          ex = expect_raises(LSP::Exception) { workspace.rename(uri, rename_position(row, col), name) }
          ex.code.should eq(LSP::ErrorCodes::InvalidParams)
        end
      end
    end
  end
end

private class RenameController < Marmennill::Controller
  def when_ready : Nil
  end
end

private def send_rename_message(io, message)
  json = message.to_json
  io << "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
  io.flush
end

private def rename_rpc(writer, reader, id, method, params)
  send_rename_message(writer, {jsonrpc: "2.0", id: id, method: method, params: params})
  loop do
    size = reader.read_line.lchop("Content-Length: ").strip.to_i
    reader.read_line.should be_empty
    response = JSON.parse(reader.read_string(size))
    return response if response["id"]? == id
  end
end

describe "rename over JSON-RPC" do
  it "advertises preparation, returns edits or null and reports invalid params without a result" do
    rename_project({} of String => String) do |_, dir, _|
      input, writer = IO.pipe
      reader, output = IO.pipe
      reader.read_timeout = 15.seconds
      server = LSP::Server.new(input, output, Marmennill::SERVER_CAPABILITIES)
      controller = RenameController.new(server, start: false)
      done = Channel(Nil).new
      spawn do
        server.start(controller)
        done.close
      end
      begin
        root = Marmennill::Utils.path_to_uri(dir)
        init = rename_rpc(writer, reader, 1, "initialize", {rootUri: root, capabilities: {} of String => String})
        init["result"]["capabilities"]["renameProvider"]["prepareProvider"].as_bool.should be_true
        uri = "#{root}/src/main.cr"
        open = {textDocument: {uri: uri, text: %("🎉"; x = 1; puts x), languageId: "crystal", version: 1}}
        send_rename_message(writer, {jsonrpc: "2.0", method: "textDocument/didOpen", params: open})
        params = {textDocument: {uri: uri}, position: rename_position(0, 6)}
        prepare = "textDocument/prepareRename"
        rename = "textDocument/rename"
        place = rename_rpc(writer, reader, 2, prepare, params)["result"]
        place["placeholder"].as_s.should eq("x")
        place["range"].should eq(JSON.parse({start: rename_position(0, 6), end: rename_position(0, 7)}.to_json))
        result = rename_rpc(writer, reader, 3, rename, params.merge(newName: "item"))["result"]
        edits = result["changes"][uri].as_a
        edits.map { |e| e["range"]["start"]["character"].as_i }.should eq([6, 18])
        edits.map { |e| e["newText"].as_s }.should eq(["item", "item"])
        invalid = params.merge(position: rename_position(0, 10))
        rename_rpc(writer, reader, 4, prepare, invalid)["result"].raw.should be_nil
        [params.merge(newName: "end"), invalid.merge(newName: "item")].each_with_index do |request, i|
          response = rename_rpc(writer, reader, i + 5, rename, request)
          response["result"]?.should be_nil
          response["error"]["code"].as_i.should eq(-32602)
          response["error"]["message"].as_s.should_not be_empty
        end
      ensure
        writer.close
        done.receive?
        controller.on_shutdown
        input.close
        reader.close
        output.close
      end
    end
  end
end

describe "authored rename sites" do
  it "maps compiled default-argument expansions back to the authored method and label" do
    source = "def store(frame, dirty = false, sync = true)\n  p dirty\nend\nstore(1, dirty: true)\nstore(2)\n"
    rename_project({"src/main.cr" => source}) do |workspace, dir, _|
      path = File.expand_path("src/main.cr", dir)
      uri = open_rename(workspace, path, source)
      project = workspace.projects.first
      query = Marmennill::Lightweight::Query.new(project.source_index.not_nil!)
      id = query.reference_id(query.top_level_methods.first).not_nil!
      # Crystal anchors expanded defs at 'def' and encodes labels in the name.
      calls = ["store:dirty", "store"].map_with_index do |name, i|
        target = id.copy_with(name: name, name_span: Marmennill::Lightweight::DetachedSpan.new(path, 0, 0, 0, name.size))
        site = Marmennill::Lightweight::DetachedSpan.new(path, 3 + i, 0, 3 + i, 5)
        Marmennill::Lightweight::ResolvedEdge.new(path, site, target)
      end
      edges = Marmennill::Lightweight::ReferenceIndex::CompiledEdges.new(calls, {path => Digest::SHA256.hexdigest(source)})
      [{0, 17, "modified", [0, 1, 3]}, {3, 0, "persist", [0, 3, 4]}].each do |row, col, name, rows|
        provider = Marmennill::Lightweight::Rename.new(workspace.opened_documents[uri.to_s], rename_position(row, col), project, workspace.opened_documents.values)
        edit = provider.run(name) { {query, edges} }.as(LSP::WorkspaceEdit)
        edit.changes[uri.to_s].map(&.range.start.line).should eq(rows)
      end
    end
  end

  it "distinguishes unpacked block arguments from outer variables" do
    check_rename("a = 1; [{2,3}].each { |(«a», b)| puts «a», b }; p a", "first")
  end

  it "refuses to leave a use behind in a macro branch" do
    check_refusal("def run(«value)\n{% if flag?(:linux) %}\nputs value\n{% end %}\nputs value\nend")
  end

  it "rejects a stale declaration even if the old text is now part of a longer name" do
    rename_project({"src/main.cr" => "Item.new.greet", "src/item.cr" => "class Item; def greet; end; end"}) do |workspace, dir, _|
      uri = open_rename(workspace, File.expand_path("src/main.cr", dir), "Item.new.greet")
      pos = rename_position(0, 10)
      workspace.rename(uri, pos).should be_a(LSP::PrepareRenameResult)
      File.write(File.expand_path("src/item.cr", dir), "class Item; def greeting; end; end")
      workspace.rename(uri, pos).should be_nil
      expect_raises(LSP::Exception) { workspace.rename(uri, pos, "wave") }
    end
  end

  it "aborts on a resolved edge into a macro or a moved call" do
    # The macro is in another owner, so only the injected reference links
    # its text to the top-level definition.
    source = "def greet; end\ngreet\nclass Caller\n  {{ greet }}\nend\nother\n"
    rename_project({"src/main.cr" => source}) do |workspace, dir, _|
      path = File.expand_path("src/main.cr", dir)
      uri = open_rename(workspace, path, source)
      project = workspace.projects.first
      query = Marmennill::Lightweight::Query.new(project.source_index.not_nil!)
      id = query.reference_id(query.top_level_methods.first).not_nil!
      [{1, 0}, {3, 5}, {5, 0}].each do |row, col|
        span = Marmennill::Lightweight::DetachedSpan.new(path, row, col, row, col + 5)
        edge = Marmennill::Lightweight::ResolvedEdge.new(path, span, id)
        edges = Marmennill::Lightweight::ReferenceIndex::CompiledEdges.new([edge], {path => Digest::SHA256.hexdigest(source)})
        provider = Marmennill::Lightweight::Rename.new(workspace.opened_documents[uri.to_s], rename_position(0, 4), project, workspace.opened_documents.values)
        if row == 1
          edit = provider.run("wave") { {query, edges} }.as(LSP::WorkspaceEdit)
          edit.changes[uri.to_s].map(&.range.start.line).should eq([0, 1])
        else
          expect_raises(LSP::Exception) { provider.run("wave") { {query, edges} } }
        end
      end
    end
  end
end

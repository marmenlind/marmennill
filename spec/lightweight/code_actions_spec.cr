require "spec"
require "../../src/marmennill/main"

private def action_range(row, start = 0, size = 0)
  LSP::Range.new(start: LSP::Position.new(line: row, character: start),
    end: LSP::Position.new(line: row, character: start + size))
end

private def action_diag(message, row = 0, col = 0, size = 0)
  LSP::Diagnostic.new(message: message, range: action_range(row, col, size))
end

private def fixes(source, diag = nil, *, range = nil, only = nil, project = nil, path = "/tmp/action.cr", stored = [] of LSP::Diagnostic)
  uri = Marmennill::Utils.path_to_uri(path)
  document = Marmennill::TextDocument.new(URI.parse(uri), project, source)
  diagnostics = diag ? [diag] : [] of LSP::Diagnostic
  params = LSP::CodeActionParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: uri),
    range: range || diag.try(&.range) || action_range(0),
    context: LSP::CodeActionContext.new(diagnostics: diagnostics, only: only))
  Marmennill::Lightweight::CodeActions.new(document, params, project).actions { stored }
end

private def action_edit(action)
  action.edit.changes.values.first.first
end

private def applied(source, action)
  doc = Marmennill::TextDocument.new(URI.parse("file:///tmp/action.cr"), nil, source)
  edit = action_edit(action)
  doc.update_contents([{edit.new_text, edit.range}])
  Crystal::Parser.parse(doc.contents)
  doc.contents
end

describe Marmennill::Lightweight::CodeActions do
  it "offers a preferred replacement for a single misspelled method" do
    diag = action_diag("undefined method 'siz' for String\nDid you mean 'size'?", 0, 4, 3)
    source = %("a".siz)
    actions = fixes(source, diag)
    actions.size.should eq(1)
    actions.first.is_preferred.should be_true
    actions.first.diagnostics.should eq([diag])
    applied(source, actions.first).should eq(%("a".size))
  end

  it "implements an inherited abstract method at a class header" do
    source = "abstract class AbstractConn\n  abstract def open(port : Int32 = 42) : Bool\nend\nclass MyConn < AbstractConn\nend\n"
    actions = fixes(source, range: action_range(3, 10))
    actions.size.should eq(1)
    applied(source, actions.first).should end_with("  def open(port : Int32 = 42) : Bool\n    raise NotImplementedError.new(\"open\")\n  end\nend\n")
  end

  it "accepts a backtick suggestion for an unresolved local at a zero-width range" do
    source = "total = 1\nputs totl"
    diag = action_diag("undefined local variable or method 'totl' for top-level\nDid you mean `total`?", 1, 5)
    applied(source, fixes(source, diag).first).should eq("total = 1\nputs total")
  end

  it "keeps bullet alternatives in order without preferring either one" do
    diag = action_diag("undefined method 'fob'\nDid you mean:\n  - foo\n  - bar\n", 0, 4, 3)
    actions = fixes("obj.fob(1)", diag)
    actions.map { |a| action_edit(a).new_text }.should eq(%w(foo bar))
    actions.map(&.is_preferred).should eq([false, false])
  end

  it "replaces the full sigil for both instance and class variables" do
    {"instance" => "@", "class" => "@@"}.each do |kind, sigil|
      diag = action_diag("can't infer the type of #{kind} variable '#{sigil}nmae' of Box\nDid you mean '#{sigil}name'?", 1, 7)
      source = "class Box\n  puts #{sigil}nmae\nend"
      applied(source, fixes(source, diag).first).should eq(source.sub("nmae", "name"))
    end
  end

  it "replaces a qualified constant exactly once, even when only the final segment is underlined" do
    source = "Foo::Baz.new"
    diag = action_diag("undefined constant Foo::Baz\nDid you mean 'Foo::Bar'?", 0, 5, 3)
    edit = action_edit(fixes(source, diag).first)
    {edit.range.start.character, edit.range.end.character, edit.new_text}.should eq({0, 8, "Foo::Bar"})
  end

  it "keeps a root qualifier and namespace when only a new segment is given" do
    diag = action_diag("uninitialized constant Baz\nDid you mean 'Bar'?", 0, 7, 3)
    source = "::Foo::Baz"
    applied(source, fixes(source, diag).first).should eq("::Foo::Bar")
  end

  it "edits a named argument label while preserving the colon" do
    source = "run(values: 1)"
    diag = action_diag("no parameter named 'values'\nDid you mean 'value'?", 0, 4, 7)
    edit = action_edit(fixes(source, diag).first)
    {edit.range.start.character, edit.range.end.character, edit.new_text}.should eq({4, 10, "value"})
  end

  it "follows a compiler call-name range to its own named argument across lines" do
    source = "run(\n  values: 1\n)\nother(values: 1)"
    diag = action_diag("no parameter named 'values'\nDid you mean 'value'?\n\nOverloads are:\n - run(value = 0)", 0, 0, 3)
    applied(source, fixes(source, diag).first).should eq(source.sub("values", "value"))
    fixes("run(value: 2, values: 1)", diag).should be_empty
    fixes("run(other(values: 1))", diag).should be_empty
  end

  it "corrects a missing required label only for a unique matching declaration" do
    diag = action_diag("missing argument: value\n\nOverloads are:\n - DB.fetch(name, value : Bool)", 3, 3, 5)
    source = "module DB\n  def self.fetch(name, value : Bool); end\nend\nDB.fetch(1, values: true)"
    applied(source, fixes(source, diag).first).should eq(source.sub("values:", "value:"))
    fixes(source.sub("values:", "valid:"), diag).should be_empty
    fixes(source.sub("values:", "value:"), diag).should be_empty
    fixes(source.sub("DB.fetch", "DB.other"), diag).should be_empty
    fixes(source.sub("DB.fetch", "Foo.fetch"), diag).should be_empty
    fixes(source.sub("value : Bool", "values : Bool"), diag).should be_empty
    fixes(source.sub("end\nend", "end; def self.fetch(name, values : Bool); end\nend"), diag).should be_empty
  end

  it "honors UTF-16 at both edges after emoji and multi-byte characters" do
    source = %("🐟é🦐"; café.siz)
    diag = action_diag("undefined method 'siz'\nDid you mean 'size'?", 0, 14, 3)
    action = fixes(source, diag).first
    edit = action_edit(action)
    {edit.range.start.character, edit.range.end.character}.should eq({14, 17})
    applied(source, action).should eq(%("🐟é🦐"; café.size))
  end

  it "rejects drift, substrings and a token just beyond the diagnostic" do
    diag = action_diag("undefined method 'siz'\nDid you mean 'size'?", 0, 4, 3)
    ["obj.map", "obj.sized", "obj.abc.siz", "obj.a; siz"].each { |src| fixes(src, diag).should be_empty }
  end

  it "does not substitute into macro headers, strings, comments or declarations" do
    diag = action_diag("undefined local variable or method 'fob'\nDid you mean 'foo'?", 0, 4, 3)
    ["{% if fob %}\n{% end %}", "{{  fob }}", %(p " fob"), "#   fob", "def fob; end"].each do |src|
      fixes(src, diag).should be_empty
    end
  end

  it "declines ambiguous ranges, missing originals and code fragments in suggestions" do
    fixes("siz + siz", action_diag("undefined method 'siz'\nDid you mean 'size'?", 0, 0, 9)).should be_empty
    fixes("other", action_diag("Did you mean 'size'?")).should be_empty
    fixes("siz", action_diag("undefined method 'siz'\nDid you mean 'size()'?")).should be_empty
  end

  it "returns no edits for a broken parse, a non-Crystal file or invalid coordinates" do
    diag = action_diag("undefined method 'siz'\nDid you mean 'size'?")
    fixes("siz\ndef bad(", diag).should be_empty
    fixes("siz", diag, path: "/tmp/action.rb").should be_empty
    fixes("siz", diag, range: action_range(-1)).should be_empty
    fixes("siz", diag, range: action_range(4)).should be_empty
  end

  it "limits stored diagnostics to the cursor and lets client diagnostics take precedence" do
    stored = [action_diag("undefined method 'siz'\nDid you mean 'size'?", 0, 0, 3)]
    fixes("siz", range: action_range(0, 1), stored: stored).size.should eq(1)
    fixes("siz", range: action_range(0, 3), stored: stored).should be_empty
    fixes("siz", action_diag("other"), stored: stored).should be_empty
  end

  it "filters only by the quickfix kind or its dotted descendants" do
    diag = action_diag("undefined method 'siz'\nDid you mean 'size'?")
    fixes("siz", diag, only: ["refactor", "source", "quickfixes"]).should be_empty
    fixes("siz", diag, only: ["quickfix"]).size.should eq(1)
    fixes("siz", diag, only: ["quickfix.crystal"]).size.should eq(1)
    fixes("siz", diag, only: [] of String).size.should eq(1)
  end

  it "offers a specific compiler fix and all missing methods in declaration order" do
    source = <<-CRYSTAL
      abstract class Base
        abstract def open(port : Int32 = 42) : Bool
        abstract def close
      end
      class Conn < Base
      end
      CRYSTAL
    diag = action_diag("abstract `def Base#close()` must be implemented by Conn", 4, 6)
    actions = fixes(source, diag)
    actions.map(&.title).should eq(["Implement abstract method 'close'", "Implement missing abstract methods (2)"])
    actions.first.diagnostics.should eq([diag])
    action_edit(actions.first).new_text.should_not contain("def open")
    applied(source, actions.last).should end_with(<<-CRYSTAL)
        def open(port : Int32 = 42) : Bool
          raise NotImplementedError.new("open")
        end

        def close
          raise NotImplementedError.new("close")
        end
      end
      CRYSTAL
  end

  it "accepts quoted subtypes and the alternate compiler quoting" do
    source = "abstract class Base\n  abstract def read(x : Int32)\nend\nclass Reader < Base\nend"
    diag = action_diag("abstract 'def Base#read(x : Int32)' must be implemented by 'Reader'", 3, 0)
    fixes(source, diag).first.diagnostics.should eq([diag])
  end

  it "finds included abstract requirements from either the class or include line" do
    source = <<-CRYSTAL
      module Task
        abstract def run
      end
      abstract class Base
        abstract def finish : Nil
      end
      class Worker < Base
        include Task
      end
      CRYSTAL
    [6, 7].each do |row|
      actions = fixes(source, range: action_range(row, 2))
      actions.map(&.title).should eq(["Implement missing abstract methods (2)"])
      edit = action_edit(actions.first)
      edit.range.start.line.should eq(8)
      edit.new_text.should start_with("\n  def run\n")
      edit.new_text.should contain("\n  def finish : Nil\n")
    end
    fixes(source, range: action_range(8)).should be_empty
  end

  it "matches nested struct indentation and preserves protected splat, default and block parameters" do
    source = <<-CRYSTAL
      module API
        module Handler
          protected abstract def run(*items : String, count : Int32? = nil, **opts, &block : String -> Bool) : Nil
        end
        struct Processor
          include Handler
        end
      end
      CRYSTAL
    action = fixes(source, range: action_range(5)).first
    edit = action_edit(action)
    edit.range.start.line.should eq(6)
    edit.new_text.should eq("\n    protected def run(*items : String, count : Int32? = nil, **opts, &block : String -> Bool) : Nil\n      raise NotImplementedError.new(\"run\")\n    end\n")
    applied(source, action).should end_with("\n  end\nend")
  end

  it "keeps class method receivers and Windows line endings" do
    source = "abstract class Base\r\n  abstract def self.make : String\r\nend\r\nclass Child < Base\r\nend"
    edit = action_edit(fixes(source, range: action_range(3)).first)
    edit.new_text.should eq("  def self.make : String\r\n    raise NotImplementedError.new(\"make\")\r\n  end\r\n")
  end

  it "specializes generic parameters without modifying a string default" do
    source = <<-CRYSTAL
      abstract class Base(T)
        abstract def load(key : String = "T") : T
      end
      class Child < Base(Int32)
      end
      CRYSTAL
    edit = action_edit(fixes(source, range: action_range(3)).first)
    edit.new_text.should contain(%(def load(key : String = "T") : Int32))
  end

  it "targets the diagnosed overload even when the reported site is inside the subclass" do
    source = <<-CRYSTAL
      abstract class Base
        abstract def run(x : Int32)
        abstract def run(x : String)
      end
      class Child < Base
        # empty
      end
      CRYSTAL
    diag = action_diag("abstract `def Base#run(x : String)` must be implemented by `Child`", 5)
    actions = fixes(source, diag)
    actions.size.should eq(2)
    action_edit(actions.first).new_text.should contain("def run(x : String)")
    action_edit(actions.first).new_text.should_not contain("Int32")
    fixes(source.sub("Child", "Other"), diag).should be_empty
  end

  it "does not trust an assignment target, an unrelated qualifier or an adjacent zero-width site" do
    fixes("siz = 1", action_diag("undefined local variable or method 'siz'\nDid you mean 'size'?")).should be_empty
    fixes("Other::Foo::Baz", action_diag("undefined constant Foo::Baz\nDid you mean 'Foo::Bar'?", 0, 12)).should be_empty
    fixes("Foo::Baz", action_diag("undefined constant Baz\nDid you mean 'Bar'?")).should be_empty
    fixes("obj.siz", action_diag("undefined method 'siz'\nDid you mean 'size'?", 0, 3)).should be_empty
  end

  it "preserves multiline argument defaults, external names and typed blocks" do
    source = <<-CRYSTAL
      module Worker
        abstract def run(
          from source : String = "default",
          &block : String -> Bool
        ) : Bool
      end
      class Job
        include Worker
      end
      CRYSTAL
    action = fixes(source, range: action_range(6)).first
    applied(source, action).should contain(%(def run(from source : String = "default", &block : String -> Bool) : Bool))
  end

  it "does not duplicate inherited implementations or broader local overrides" do
    source = <<-CRYSTAL
      abstract class Base
        abstract def run
        abstract def write(x : Int32)
      end
      abstract class Parent < Base
        def run; end
      end
      class Child < Parent
        def write(value); end
      end
      CRYSTAL
    fixes(source, range: action_range(4)).should be_empty
    fixes(source, range: action_range(7)).should be_empty
    fixes(source, action_diag("abstract `def Base#run()` must be implemented by Child", 7)).should be_empty
  end

  it "preserves missing overloads without replacing an implemented one" do
    source = <<-CRYSTAL
      abstract class Store
        abstract def fetch(key : Int32)
        abstract def fetch(key : String)
      end
      class Repo < Store
        def fetch(key : Int32); end
      end
      CRYSTAL
    edit = action_edit(fixes(source, range: action_range(4)).first)
    edit.new_text.should contain("def fetch(key : String)")
    edit.new_text.should_not contain("Int32")
  end
end

private def action_project(files, *, root_links = 0, linked_ancestor = false, &)
  sandbox = File.join(Dir.tempdir, "marmennill-actions-#{Random::Secure.hex(8)}")
  parent = File.join(sandbox, "projects")
  root = File.join(parent, "workspace")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "shard.yml"), "name: example\nversion: 0.1.0\n")
  files.each do |path, text|
    file = File.join(root, path)
    Dir.mkdir_p(File.dirname(file))
    File.write(file, text)
  end
  if linked_ancestor
    link = File.join(sandbox, "linked-projects")
    File.symlink(parent, link)
    root = File.join(link, "workspace")
  end
  root_links.times do |i|
    link = File.join(sandbox, "link-#{i}")
    File.symlink(root, link)
    root = link
  end
  yield Marmennill::Project.new(Marmennill::Utils.parse_file_uri(root)), File.join(root, "src/main.cr")
ensure
  FileUtils.rm_rf(sandbox) if sandbox
end

describe "project code actions" do
  it "does not inherit from a same-named type outside the lexical namespace" do
    source = "module Other\n  abstract class Base\n    abstract def run\n  end\nend\nclass Child < Base\nend"
    fixes(source, range: action_range(5)).should be_empty
  end

  it "ignores a declaration removed from disk since the source index was built" do
    action_project({"src/widget.cr" => "class Widget; end"}) do |project, path|
      project.source_index.not_nil!.types.has_key?("Widget").should be_true
      File.write(File.join(project.root_path, "src/widget.cr"), "class Gadget; end")
      fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
    end
  end

  it "uses a source-only library declaration, qualifying its types outside the module" do
    provider = <<-CRYSTAL
      module DB
        class Statement
        end
        abstract class Connection
          abstract def build(query) : Statement
        end
      end
      CRYSTAL
    action_project({"src/db.cr" => provider}) do |project, path|
      source = "class MyConn < DB::Connection\nend"
      actions = fixes(source, project: project, path: path)
      action_edit(actions.first).new_text.should contain("def build(query) : DB::Statement")
    end
  end

  it "requires a single project declaration after the existing preamble" do
    action_project({"src/models/widget.cr" => "class Widget; end"}) do |project, path|
      source = "#!/usr/bin/env crystal\nrequire \"json\"\n\nWidget.new\n"
      diag = action_diag("undefined constant Widget", 3, 0, 6)
      actions = fixes(source, diag, project: project, path: path)
      actions.map(&.title).should eq([%(Require "./models/widget")])
      applied(source, actions.first).should eq(source.sub("\n\n", "\nrequire \"./models/widget\"\n\n"))
    end
  end

  it "recognizes a second top-level require group after a library namespace" do
    action_project({"src/db/adapter.cr" => "module DB; class Adapter; end; end"}) do |project, path|
      source = "require \"uri\"\nmodule DB; end\nrequire \"./db/pool\"\nDB::Adapter.new\nputs %(forgot to require a driver?)\n"
      diag = action_diag("undefined constant DB::Adapter", 3)
      action = fixes(source, diag, project: project, path: path).first
      applied(source, action).should eq(source.sub("DB::Adapter", "require \"./db/adapter\"\nDB::Adapter"))
      conditional = source.sub("module DB; end", "{% if flag?(:linux) %}").sub("DB::Adapter", "{% end %}\nDB::Adapter")
      fixes(conditional, action_diag("undefined constant DB::Adapter", 4), project: project, path: path).should be_empty
    end
  end

  it "handles a qualified constant, parent directory and a file without imports" do
    action_project({"src/widget.cr" => "class Items::Widget; end"}) do |project, path|
      diag = action_diag("uninitialized constant Items::Widget")
      actions = fixes("Items::Widget.new", diag, project: project, path: File.join(File.dirname(path), "view/show.cr"))
      action_edit(actions.first).new_text.should eq("require \"../widget\"\n")
    end
  end

  it "requires a declaration inside a symlinked workspace" do
    action_project({"src/widget.cr" => "class Widget; end"}, root_links: 1) do |project, path|
      actions = fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path)
      actions.map(&.title).should eq([%(Require "./widget")])
    end
  end

  it "requires a declaration through chained workspace links" do
    action_project({"src/widget.cr" => "class Widget; end"}, root_links: 2) do |project, path|
      actions = fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path)
      actions.map(&.title).should eq([%(Require "./widget")])
    end
  end

  it "requires a declaration under a symlinked workspace ancestor" do
    action_project({"src/widget.cr" => "class Widget; end"}, linked_ancestor: true) do |project, path|
      actions = fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path)
      actions.map(&.title).should eq([%(Require "./widget")])
    end
  end

  it "rejects a declaration linked outside a symlinked workspace" do
    action_project({} of String => String, root_links: 1) do |project, path|
      external = File.join(File.dirname(project.root_path), "external.cr")
      File.write(external, "class Widget; end")
      File.symlink(external, File.join(project.root_path, "src", "widget.cr"))
      project.source_index.not_nil!.types.has_key?("Widget").should be_true
      fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
    end
  end

  it "rejects an indexed directory replaced by a link outside the workspace" do
    action_project({"src/ext/widget.cr" => "class Widget; end"}) do |project, path|
      diag = action_diag("undefined constant Widget")
      fixes("Widget.new", diag, project: project, path: path).map(&.title).should eq([%(Require "./ext/widget")])
      directory = File.join(project.root_path, "src", "ext")
      external = File.join(File.dirname(project.root_path), "external")
      File.rename(directory, external)
      File.symlink(external, directory)
      fixes("Widget.new", diag, project: project, path: path).should be_empty
    end
  end

  it "rejects a symlink to another directory inside the workspace" do
    action_project({"src/ext/widget.cr" => "class Widget; end"}) do |project, path|
      project.source_index.not_nil!.types.has_key?("Widget").should be_true
      directory = File.join(project.root_path, "src", "ext")
      internal = File.join(project.root_path, "internal")
      File.rename(directory, internal)
      File.symlink(internal, directory)
      fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
    end
  end

  {% if flag?(:win32) %}
    it "rejects a junction inside the workspace" do
      action_project({"src/ext/widget.cr" => "class Widget; end"}) do |project, path|
        project.source_index.not_nil!.types.has_key?("Widget").should be_true
        directory = File.join(project.root_path, "src", "ext")
        File.rename(directory, File.join(project.root_path, "internal"))
        Process.run("cmd.exe", ["/d", "/c", "mklink", "/J", "src\\ext", "internal"], chdir: project.root_path).success?.should be_true
        begin
          File.file?(File.join(directory, "widget.cr")).should be_true
          fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
        ensure
          File.delete?(directory)
        end
      end
    end
  {% end %}

  it "suppresses multiple files declaring the same constant" do
    files = {"src/one.cr" => "class Widget; end", "src/two.cr" => "class Widget; end"}
    action_project(files) do |project, path|
      fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
    end
  end

  it "ignores suffix-only matches and dependencies outside the project source tree" do
    files = {"src/other.cr" => "class Other::Widget; end", "lib/pkg/src/dep.cr" => "class Widget; end"}
    action_project(files) do |project, path|
      fixes("Widget.new", action_diag("undefined constant Widget"), project: project, path: path).should be_empty
    end
  end

  it "does not import the current file, an already required file, or a stale constant" do
    action_project({"src/widget.cr" => "class Widget; end"}) do |project, path|
      diag = action_diag("undefined constant Widget", 1)
      ["require \"./widget.cr\"", "require \"./*\"", "class Widget; end"].each do |first|
        fixes("#{first}\nWidget.new", diag, project: project, path: path).should be_empty
      end
      fixes("\nGadget.new", diag, project: project, path: path).should be_empty
    end
  end
end

private class ActionController < Marmennill::Controller
  def when_ready : Nil
  end
end

private def send_action_message(io, message)
  json = message.to_json
  io << "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
  io.flush
end

private def action_request(writer, reader, id, method, params)
  send_action_message(writer, {jsonrpc: "2.0", id: id, method: method, params: params})
  loop do
    size = reader.read_line.lchop("Content-Length: ").strip.to_i
    reader.read_line.should be_empty
    response = JSON.parse(reader.read_string(size))
    next unless response["id"]? == id
    response["error"]?.should be_nil
    return response["result"]
  end
end

describe "textDocument/codeAction" do
  it "advertises quickfix, round-trips edits and reads only current, overlapping workspace diagnostics" do
    input, writer = IO.pipe
    reader, output = IO.pipe
    reader.read_timeout = 10.seconds
    server = LSP::Server.new(input, output, Marmennill::SERVER_CAPABILITIES)
    controller = ActionController.new(server, start: false)
    done = Channel(Nil).new
    spawn do
      server.start(controller)
      done.close
    end
    begin
      init = action_request(writer, reader, 1, "initialize", {rootUri: nil, capabilities: {} of String => String})
      init["capabilities"]["codeActionProvider"]["codeActionKinds"].as_a.map(&.as_s).should eq(["quickfix"])
      uri = "file:///tmp/action-wire.cr"
      method = "textDocument/codeAction"
      diag = action_diag("undefined method 'siz' for String\nDid you mean 'size'?", 0, 5, 3)
      params = {textDocument: {uri: uri}, range: action_range(0, 6), context: {diagnostics: [diag], only: ["quickfix"]}}
      action_request(writer, reader, 2, method, params).as_a.should be_empty
      open = {textDocument: {uri: uri, text: %("😀".siz), languageId: "crystal", version: 1}}
      send_action_message(writer, {jsonrpc: "2.0", method: "textDocument/didOpen", params: open})
      action = action_request(writer, reader, 3, method, params).as_a.first
      action["kind"].as_s.should eq("quickfix")
      action["isPreferred"].as_bool.should be_true
      action["diagnostics"].as_a.first.should eq(JSON.parse(diag.to_json))
      edit = action["edit"]["changes"][uri].as_a.first
      edit.should eq(JSON.parse({newText: "size", range: action_range(0, 5, 3)}.to_json))
      workspace = controller.workspace
      doc = workspace.opened_documents[uri]
      workspace.@diagnostic_store.set_overlay_compiler(uri, [diag], doc.open_token, doc.version?)
      cursor = params.merge(context: {diagnostics: [] of LSP::Diagnostic})
      action_request(writer, reader, 4, method, cursor).as_a.should eq([action])
      action_request(writer, reader, 5, method, cursor.merge(range: action_range(0))).as_a.should be_empty
      filtered = params.merge(context: {diagnostics: [diag], only: ["source.organizeImports"]})
      action_request(writer, reader, 6, method, filtered).as_a.should be_empty

      change = {textDocument: {uri: uri, version: 2}, contentChanges: [{text: %("😀".size)}]}
      send_action_message(writer, {jsonrpc: "2.0", method: "textDocument/didChange", params: change})
      action_request(writer, reader, 7, method, cursor).as_a.should be_empty
      action_request(writer, reader, 8, method, params).as_a.should be_empty
      send_action_message(writer, {jsonrpc: "2.0", method: "textDocument/didClose", params: {textDocument: {uri: uri}}})
      action_request(writer, reader, 9, method, params).as_a.should be_empty
    ensure
      writer.close
      done.receive?
      input.close
      reader.close
      output.close
    end
  end
end

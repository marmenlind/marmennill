require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias Polish = Marmennill::Lightweight

private class PolishBuffer
  getter source : String
  getter line : Int32
  getter column : Int32
  getter path = File.join(Dir.tempdir, "polish-#{Random::Secure.hex(6)}.cr")

  def initialize(marked : String)
    prefix, _, suffix = marked.partition('‸')
    @source = prefix + suffix
    @line = prefix.count('\n')
    text = prefix.rpartition('\n').last
    @column = Marmennill::PositionUtils.char_to_utf16_index(text, text.size)
  end

  def index
    Polish::Index.from_source(source, path) || Polish::Index.from_source(Marmennill::BrokenSourceFixer.fix(source, cursor_line: line), path).not_nil!
  end

  def items(query = Polish::Query.new(index))
    context = Marmennill::CompletionContext.detect(source.lines[line], column, nil).not_nil!
    fixed = Marmennill::BrokenSourceFixer.fix(source, cursor_line: line)
    Polish::Completion.complete_and_reason(fixed, line, context, query, filename: path).first.not_nil!
  end

  def labels
    items.compact_map(&.insert_text)
  end

  def help(declarations : String? = nil)
    query = Polish::Query.new(declarations ? Polish::Index.from_source(declarations, path).not_nil! : index)
    Polish::SignatureHelp.help(source, line, column, query).not_nil!
  end

  def hover
    Polish::Hover.hover(source, line, column, Polish::Query.new(index), filename: path).not_nil!.contents.as(LSP::MarkupContent).value
  end

  def highlights
    Polish::DocumentHighlight.highlights(source, line, column).not_nil!.map { |h| {h.range.start.line, h.range.start.character, h.kind.try(&.value)} }
  end
end

private def polish_tokens(source)
  data = Polish::SemanticTokens.tokens(source).not_nil!.data
  row = column = 0
  tokens = [] of {Int32, Int32, Int32, Int32}
  data.each_slice(5) do |entry|
    row += entry[0]
    column = (entry[0] == 0 ? column : 0) + entry[1]
    tokens << {row, column, entry[2], entry[3]}
  end
  tokens
end

describe "completion ranking" do
  it "advertises only the structural completion triggers" do
    Marmennill::SERVER_CAPABILITIES.completion_provider.not_nil!.trigger_characters.should eq([".", ":", "@", "/", "\""])
  end

  it "keeps authored overloads while collapsing typed instances and ranking identifiers before operators" do
    buffer = PolishBuffer.new <<-CR
      class Root
        def ==(other); false; end
        def !=(other); true; end
      end
      class Response < Root
        def status; 200; end
        def close; end
        def close(force : Bool); end
      end
      def check(resp : Response | Nil)
        resp.‸status
      end
      CR
    index = buffer.index
    summary = Polish::Summary.new
    typed = summary.types["Response"] = Polish::SummaryType.new("Response")
    index.types["Root"].methods.reject(&.generated_new).each do |method|
      %w(Int32 String Bool).each do |type|
        typed.methods << method.copy_with(owner: "Response", original_owner: "Root", instantiated: true,
          args: [Polish::ArgInfo.new("other", type)])
      end
    end
    items = buffer.items(Polish::Query.new(index, summary))
    items.sort_by(&.sort_text.not_nil!).map(&.insert_text).should eq(["close", "close", "status", "!=", "=="])
  end

  it "filters implementation names, initialize and external visibility while retaining private self and protected family calls" do
    declarations = <<-CR
      class Owner
        def initialize; end
        private def secret; end
        protected def guarded; end
        private getter hidden : Int32
        def __crystal_pseudo_test; end
        def public_api; end
      end
      CR
    buffer = PolishBuffer.new(declarations + "\nOwner.new.‸public_api")
    index = buffer.index
    index.types["Owner"].methods << Polish::MethodInfo.new("initialize:port", "Owner", [] of Polish::ArgInfo, nil)
    buffer.items(Polish::Query.new(index)).map(&.insert_text).should eq(["public_api"])
    own = declarations + "\nclass Owner\n  def check\n    "
    PolishBuffer.new(own + "sec‸ret\n  end\nend").labels.should contain("secret")
    PolishBuffer.new(own + "self.‸secret\n  end\nend").labels.should contain("secret")
    via_field = declarations + "\nclass Owner\n  @peer : Owner\n  def check\n    @peer.‸secret\n  end\nend"
    PolishBuffer.new(via_field).labels.should contain("secret")
    PolishBuffer.new(declarations + "\nclass Child < Owner\n  def check(o : Owner)\n    o.‸guarded\n  end\nend").labels.should contain("guarded")
  end

  it "keeps public members of standard-library aliases available before a compile" do
    buffer = PolishBuffer.new("def check(params : HTTP::Params)\n  params.fe‸tch(\"a\", 1)\nend")
    prelude = Polish::PreludeIndex.early_source_index_for_test.not_nil!
    buffer.items(Polish::Query.new(buffer.index, secondary: prelude)).map(&.insert_text).should contain("fetch")
  end

  it "distinguishes factories from abstract or module constructors" do
    declarations = <<-CR
      abstract class Base
        def initialize; end
      end
      abstract class Factory
        def self.new(kind : String); end
      end
      module Namespace
      end
      CR
    %w(Base Namespace).each do |type|
      PolishBuffer.new(declarations + "\n#{type}.‸new").labels.should_not contain("new")
    end
    PolishBuffer.new(declarations + "\nFactory.‸new").labels.count("new").should eq(1)
  end

  it "keeps file-private types, constants and methods local through a prelude round trip" do
    declarations = <<-CR
      private class SecretClass; end
      private struct SecretStruct; end
      private SECRET_CONST = 1
      private def secret_helper; end
      class SecretPublic; end
      def secret_public; end
      CR
    temp = File.tempfile("polish")
    temp.close
    index = Polish::Index.from_source(declarations, "/provider.cr").not_nil!
    Polish::PreludeIndex.save_to_cache_for_test(index, temp.path)
    cached = Polish::PreludeIndex.load_from_cache_for_test(temp.path).not_nil!
    {"Secret" => ["SecretPublic"], "SECRET" => [] of String, "secret" => ["secret_public"]}.each do |prefix, expected|
      buffer = PolishBuffer.new("#{prefix}‸")
      items = buffer.items(Polish::Query.new(buffer.index, secondary: cached))
      items.map(&.insert_text).should eq(expected)
    end
    PolishBuffer.new(declarations + "\nSecret‸").labels.should contain("SecretClass")
    PolishBuffer.new(declarations + "\nsecret‸").labels.should contain("secret_helper")
  ensure
    temp.try(&.delete)
  end

  it "uses typed prefixes and replaces the entire UTF-16 token for methods, names and constants" do
    source = "class Foo\n def bar; end\n def baz; end\n def other; end\nend\nfoo = Foo.new\n"
    PolishBuffer.new(source + "foo1 = Foo.new\nfoo1.‸").labels.should contain("bar")
    items = PolishBuffer.new(source + %("😀"; foo.ba‸r)).items
    items.map(&.insert_text).sort_by(&.to_s).should eq(["bar", "baz"])
    items.each do |item|
      range = item.text_edit.not_nil!.range
      {range.start.character, range.end.character}.should eq({10, 13})
    end
    PolishBuffer.new("foo = 1\nfood = 2\nfo‸x").labels.sort.should eq(%w(foo food))
    scope = "module PG\n  VALUE = 1\n  VERSION = 2\nend\n"
    values = PolishBuffer.new(scope + "PG::V‸ALUE").items
    values.map(&.insert_text).sort_by(&.to_s).should eq(%w(VALUE VERSION))
    values.each { |item| item.kind.should eq(LSP::CompletionItemKind::Constant) }
    flag = PolishBuffer.new("enum Access\n  Read\nend\nAccess::R‸ead").items.first
    flag.kind.should eq(LSP::CompletionItemKind::EnumMember)
  end

  it "completes files and directories only within relative require strings including unclosed strings" do
    dir = File.join(Dir.tempdir, "polish-#{Random::Secure.hex(5)}")
    Dir.mkdir_p(File.join(dir, "dir"))
    File.write(File.join(dir, "demo.cr"), "")
    File.write(File.join(dir, "data.txt"), "")
    file = File.join(dir, "main.cr")
    line = %(require "./)
    items = Polish::Completion.require_items(line, 0, line.size, file, Marmennill::SourceMask.new(line)).not_nil!
    items.map(&.insert_text).should eq(["demo.cr", "dir/"])
    items.map(&.kind).should eq([LSP::CompletionItemKind::File, LSP::CompletionItemKind::Folder])
    nested = %(require "../demx")
    found = Polish::Completion.require_items(nested, 0, nested.size - 2, File.join(dir, "dir", "client.cr"), Marmennill::SourceMask.new(nested)).not_nil!
    found.first.text_edit.not_nil!.range.end.character.should eq(nested.size - 1)
    comment = %(# require "./)
    Polish::Completion.require_items(comment, 0, comment.size, file, Marmennill::SourceMask.new(comment)).should be_nil
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "selects overloads by arity, argument type and named applicability" do
    defs = <<-CR
      def choose(x : Int32, y : Int32); end
      def choose(x : Int32); end
      def choose(x : String); end
      def choose(*, title : String); end
      CR
    overloads = defs + "\ndef choose(x : String, y : Int32); end"
    pending = PolishBuffer.new(overloads + "\nchoose(\"hi\", ‸").help(overloads)
    pending.signatures[pending.active_signature.not_nil!].label.should contain("x : String, y : Int32")
    {"‸\"hi\"" => "x : String", "1‸" => "x : Int32)", "1, ‸" => "y : Int32", "title: ‸\"hi\"" => "title : String"}.each do |args, expected|
      help = PolishBuffer.new(defs + "\nchoose(#{args})").help
      help.signatures[help.active_signature.not_nil!].label.should contain(expected)
    end
  end

  it "maps reordered named and keyword-only arguments to selectable UTF-16 label offsets" do
    defs = "def connect(host : String, port : Int32, *, secure : Bool = false); end\n"
    {"port: ‸1, host: \"x\"" => 1, "port: 1, host: ‸\"x\"" => 0, "\"x\", 1, secure: ‸true" => 2}.each do |args, expected|
      help = PolishBuffer.new(defs + "connect(#{args})").help
      help.active_parameter.should eq(expected)
      help.signatures.first.parameters.not_nil!.size.should eq(3)
    end
    help = PolishBuffer.new(defs + "connect(host: \"0.0.0.0\", port: ‸").help(defs)
    help.active_parameter.should eq(1)
    help = PolishBuffer.new("def log(icon = \"😀\", rest = 0); end\nlog(1, ‸)").help
    help.signatures.first.parameters.not_nil!.last.label.should eq({17, 25})
  end

  it "ignores punctuation inside literals up to opening-quote boundaries and recovers unfinished receivers" do
    defs = "class String\n  def split(delimiter : String, limit : Int32 = 0); end\nend\n"
    source = defs + "word = \"abc\"\n"
    ["\", \"", "\"rgba(1, 2, 3)\"", "%({a, (b)})"].each do |literal|
      PolishBuffer.new(source + "word.split(‸#{literal}, 2)").help.active_parameter.should eq(0)
      PolishBuffer.new(source + "word.split(#{literal}, ‸2)").help.active_parameter.should eq(1)
    end
    PolishBuffer.new(source + "word.split(‸").help(defs).active_parameter.should eq(0)
    PolishBuffer.new(source + "word.split(\",\", ‸").help(defs).active_parameter.should eq(1)
    PolishBuffer.new(source + "word.split \",\", ‸2").help.active_parameter.should eq(1)
  end

  it "renders unnamed foreign parameters" do
    help = PolishBuffer.new("lib LibProbe\n  fun abs(Int32) : Int32\nend\nLibProbe.abs(‸1)").help
    help.signatures.first.label.should eq("abs(arg0 : Int32) : Int32")
  end

  it "preserves method syntax and each overload's own docs on declaration and call" do
    defs = <<-CR
      # Generic docs
      def convert(value : T, size = 10, debug = false, extra = nil, **opts, &block : T -> U) : U forall T, U
        yield value
      end
      # Numeric docs
      def convert(value : Int32) : Int32
        value
      end
      CR
    header = PolishBuffer.new(defs.sub("def convert", "def con‸vert")).hover
    header.should contain("convert(value : T, size = 10, debug = false, extra = nil, **opts, &block : T -> U) : U forall T, U")
    header.should contain("Generic docs")
    header.should_not contain("Numeric docs")
    result = PolishBuffer.new(defs + "\ncon‸vert(1)").hover
    result.should contain("Numeric docs")
    result.should_not contain("Generic docs")
  end

  it "keeps type and accessor comments but shows only the type header for a local or parameter" do
    defs = "# Type tutorial\nclass Account\n  # Name docs\n  property name : String\nend\n"
    PolishBuffer.new(defs.sub("class Account", "class Ac‸count")).hover.should contain("Type tutorial")
    PolishBuffer.new(defs.sub("property name", "property na‸me")).hover.should contain("Name docs")
    PolishBuffer.new(defs + "Account.new.na‸me").hover.should contain("Name docs")
    ["acct = Account.new\nac‸ct", "def f(acct : Account)\n  ac‸ct\nend"].each do |body|
      PolishBuffer.new(defs + body).hover.should eq("```crystal\nacct : Account\n```")
    end
    source = "class Mail(T)\n  def take : T?; end\nend\nMail(Nil).new.ta‸ke"
    PolishBuffer.new(source).hover.lines[1..2].should eq(["# Mail(Nil)", "def take() : Nil"])
  end

  it "outlines authored record members, accessors, constants, macro branches, libraries and top-level functions" do
    source = <<-'CRYSTAL'
      record Point, x : Int32 do
        def twice; x * 2; end
      end
      struct Boxed
        getter width : Int32
        property height : Int32
        setter color : String
        LIMIT = 9
        {% if flag?(:linux) %}
          def conditional; end
        {% else %}
          def other; end
        {% end %}
        {% unless false %}
          def unless_method; end
        {% end %}
        macro finished
          def generated; end
        end
      end
      TOP = 1
      lib LibProbe
        type Handle = Void*
        fun probe(Handle) : Int32
      end
      def standalone; end
      CRYSTAL
    visitor = Marmennill::Analysis::DocumentSymbolsVisitor.new(source.lines)
    Crystal::Parser.parse(source).accept(visitor)
    symbols = visitor.symbols.to_h { |sym| {sym.name, sym} }
    symbols.transform_values(&.kind.value).should eq({"Point" => 23, "Boxed" => 23, "TOP" => 14, "LibProbe" => 2, "standalone" => 12})
    point = symbols["Point"].children.not_nil!
    point.map { |sym| {sym.name, sym.kind.value} }.should eq([{"x", 7}, {"twice", 6}])
    children = symbols["Boxed"].children.not_nil!.to_h { |sym| {sym.name, sym} }
    %w(width height color).each { |name| children[name].kind.value.should eq(7) }
    children["LIMIT"].kind.value.should eq(14)
    %w(conditional other unless_method generated).each { |name| children[name].kind.value.should eq(6) }
    children["conditional"].range.start.line.should eq(9)
    symbols["LibProbe"].children.not_nil!.map(&.name).should eq(%w(Handle probe))
  end

  it "deduplicates symbol coordinates but keeps overloads on separate lines" do
    buffer = PolishBuffer.new("class Box\n def size; end\n def size(n); end\nend‸")
    index = buffer.index
    type = index.types["Box"]
    type.methods << type.methods.first.copy_with(yields: true)
    rows = Polish::WorkspaceSymbol.new(index, File.dirname(buffer.path), "size", {buffer.path => buffer.source}).symbols
    rows.map(&.location.range.start.line).sort.should eq([1, 2])
  end

  it "separates same-named fields by owner and classifies shorthand, assignment and compound writes" do
    source = <<-CR
      class Probe
        @@total = 0
        def initialize(@value : Int32); end
        def bump
          @value += 1
          @@total = @value
          "😀"; @@total
        end
      end
      class Other
        def read; @value; @@total; end
      end
      CR
    PolishBuffer.new(source.sub("= @value", "= @va‸lue")).highlights.should eq([{2, 17, 3}, {4, 4, 3}, {5, 14, 2}])
    PolishBuffer.new(source.sub("@@total =", "@@to‸tal =")).highlights.should eq([{1, 2, 3}, {5, 4, 3}, {6, 10, 2}])
  end

  it "highlights only resolved method and type occurrences in this document" do
    source = "class Probe\n def bump; end\nend\nclass Other\n def bump; end\nend\np = Probe.new\np.bump\np.bump\nOther.new.bump"
    PolishBuffer.new(source.sub("p.bump", "p.bu‸mp")).highlights.map(&.[0]).should eq([1, 7, 8])
    PolishBuffer.new(source.sub("Probe.new", "Pr‸obe.new")).highlights.map(&.[0]).should eq([0, 6])
  end

  it "splits strings, nested interpolations and heredocs into non-overlapping UTF-16 tokens" do
    source = <<-'CRYSTAL'
      def show(user, id)
        "😀 #{user.name} #{id}"
        sql = <<-SQL.strip
          select #{id}, #{user.name}
          SQL
        "outer #{"inner #{user.name}"}"
      end
      CRYSTAL
    tokens = polish_tokens(source)
    tokens.should contain({1, 8, 4, 6})
    tokens.should contain({1, 13, 4, 10})
    tokens.should contain({2, 8, 6, 14})
    tokens.should contain({2, 15, 5, 10})
    tokens.should contain({3, 13, 2, 6})
    tokens.should contain({3, 25, 4, 10})
    tokens.any? { |t| t[0] == 5 && t[3] == 10 }.should be_true
    tokens.each_cons_pair do |left, right|
      (left[1] + left[2]).should be <= right[1] if left[0] == right[0]
    end
  end

  it "keeps full operator names and respects block shadowing of method parameters" do
    %w(== === >= <= !=).each do |op|
      tokens = polish_tokens("def cmp(n)\n  n #{op} 1\n  [1].each { |n| n }\n  n\nend")
      tokens.should contain({1, 4, op.size, 10})
      tokens.should contain({2, 17, 1, 7})
      tokens.should contain({3, 2, 1, 6})
    end
  end

  it "folds macro conditionals and keeps nested folds through an incomplete dot" do
    source = "class Item\n  def run\n    value.\n  end\nend\n{% if true %}\n  X = 1\n{% end %}"
    ranges = Polish::FoldingRange.ranges(source).not_nil!
    ranges.map { |r| {r.start_line, r.end_line} }.should eq([{0, 4}, {1, 3}, {5, 7}])
  end

  it "strictly expands every selection across equal AST, line and document spans" do
    source = "foo(1)"
    position = LSP::Position.new(line: 0, character: 4)
    node = Polish::SelectionRange.ranges(source, [position], source.lines).first
    node.range.start.character.should eq(4)
    node.parent.not_nil!.range.start.character.should eq(0)
    node.parent.not_nil!.parent.should be_nil
  end

  it "keeps worker and edited-buffer results aligned for accessors, locals, overloads and incomplete calls" do
    root = File.join(Dir.tempdir, "polish-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    file = File.join(root, "src", "main.cr")
    uri = Marmennill::Utils.parse_file_uri(file)
    source = <<-'CRYSTAL'
      class Message
        # The dot count.
        getter dots : Int32 = 3
        private def hidden; end
        protected def guarded; end
        def status; 200; end
      end
      def convert(v : T, size = 10, &block : T -> U) : U forall T, U
        yield v
      end
      message = Message.new
      message.status
      word = "abc"
      word.split(", ")
      convert(1) { |x| x + 1 }
      3.times { |n| puts n }
      3.times
      CRYSTAL
    File.write(file, source)
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    workspace.open_document(LSP::DidOpenTextDocumentParams.new(
      text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
    workspace.compile(server, uri, wants_doc: true).not_nil!
    workspace.projects.first.snapshot.not_nil!.generation.mode.full_semantic?.should be_true
    at = ->(row : Int32, col : Int32) { LSP::Position.new(line: row, character: col) }
    hover = ->(row : Int32, col : Int32) { workspace.hover(server, uri, at.call(row, col)).not_nil!.contents.as(LSP::MarkupContent).value }
    edit = ->(version : Int32, suffix : String) do
      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source + "\n" + suffix)]))
    end
    2.times do |i|
      edit.call(2, "# edit") if i == 1
      hover.call(2, 10).should contain("The dot count.")
      hover.call(12, 1).should eq("```crystal\nword : String\n```")
      header = hover.call(14, 1).lines[1]
      header.should contain("size = 10")
      header.should contain("&block : T -> U")
      header.should end_with(" : Int32 forall T, U")
      hover.call(15, 3).should contain("&block")
      hover.call(16, 3).should contain("times()")
      items = workspace.completion(server, uri, at.call(11, 8), nil).not_nil!.items
      labels = items.compact_map(&.insert_text)
      labels.should contain("status")
      labels.any? { |name| name.starts_with?("__crystal_pseudo_") || name.includes?(':') || name.in?("initialize", "guarded", "hidden") }.should be_false
    end
    edit.call(3, "word.split(")
    workspace.signature_help(uri, at.call(17, 11)).not_nil!.active_parameter.should eq(0)
    edit.call(4, %(require "./))
    workspace.completion(server, uri, at.call(17, 11), "/").not_nil!.items.map(&.label).should contain("main.cr")
  ensure
    FileUtils.rm_rf(root) if root
  end
end

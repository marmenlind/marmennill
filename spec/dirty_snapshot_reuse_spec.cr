require "spec"
require "file_utils"
require "../src/marmennill/main"

private alias DirtyRead = Marmennill::Lightweight

class LSP::Server
  def dirty_read_links(enabled = false)
    @client_capabilities = LSP::ClientCapabilities.from_json(%({"textDocument":{"definition":{"linkSupport":#{enabled}}}}))
  end
end

class Marmennill::Workspace
  def dirty_read_view(uri, operation = :hover)
    with_read_view(uri, operation) { |_, _, view| view }.not_nil!
  end

  def dirty_read_clean?(uri)
    request_state(@opened_documents[uri.to_s]).compiled
  end

  def dirty_read_mixed_read(uri, provenance = nil, *, cancelled = nil, &)
    with_read_view(uri, :hover, provenance, cancelled: cancelled) { |_, state, _| yield state.snapshot }
  end
end

private def dirty_read_pos(line, column)
  LSP::Position.new(line: line, character: column)
end

private def dirty_read_range(row, start, finish)
  LSP::Range.new(start: dirty_read_pos(row, start), end: dirty_read_pos(row, finish))
end

private def dirty_read_compare(old, live, macros = Set(String).new)
  base = DirtyRead::FileStructuralDigest.new(DirtyRead::DocumentFacts.new("provider.cr", old), macros)
  current = DirtyRead::FileStructuralDigest.new(DirtyRead::DocumentFacts.new("provider.cr", live), macros)
  DirtyRead::DirtySnapshotReuse.new.compare(base, current)
end

describe DirtyRead::LineDeltaRemapper do
  it "inverts disjoint shifts and projects UTF-16 spans with opposite endpoint affinities" do
    saved = "first\r\n🍎left.right\r\nthird\r\n# gone\r\nlast"
    live = "# new\r\n\r\nfirst\r\n🍎left.   right\r\nthird\r\nlast"
    map = DirtyRead::LineDeltaRemapper.new(saved, live)
    map.trivia?.should be_true
    map.current_to_saved(3, 10).should eq({1, 7})
    map.current_to_saved(3, 9).should be_nil
    map.current_to_saved(3, 1).should be_nil
    map.current_to_saved(0, 0).should be_nil
    map.current_to_saved(5, 0).should eq({4, 0})
    map.saved_to_current(dirty_read_range(1, 2, 7)).try(&.to_json).should eq(dirty_read_range(3, 2, 7).to_json)
    map.saved_to_current(dirty_read_range(1, 7, 12)).try(&.to_json).should eq(dirty_read_range(3, 10, 15).to_json)
    map.saved_to_current(dirty_read_range(1, 2, 12)).should be_nil
    map.saved_to_current(LSP::Range.new(start: dirty_read_pos(2, 0), end: dirty_read_pos(4, 3))).should be_nil
    map.segments.each do |s|
      saved.to_slice[s.saved_bytes].should eq(live.to_slice[s.current_bytes])
    end
  end

  it "keeps interior runs between multiple replacements without certifying the file" do
    map = DirtyRead::LineDeltaRemapper.new("aa middle zz\nuntouched\nend", "🍎x middle other\nuntouched\nfinished")
    map.trivia?.should be_false
    map.current_to_saved(0, 4).should eq({0, 3})
    map.current_to_saved(1, 0).should eq({1, 0})
    map.saved_to_current(dirty_read_range(0, 0, 9)).should be_nil
    map.saved_to_current(dirty_read_range(0, 3, 9)).try(&.to_json).should eq(dirty_read_range(0, 4, 10).to_json)
  end

  it "requires the token's spelling, mask and role to survive a round trip" do
    map = DirtyRead::LineDeltaRemapper.new("x = 1", "   x = 1")
    token = map.current.authored_token_at(0, 3).not_nil!
    map.verified_token(0, 3, token).not_nil![2].text.should eq("x")
    map.verified_token(0, 3, token.copy_with(role: DirtyRead::CursorRole::Read)).should be_nil
    map.verified_token(0, 3, token.copy_with(text: "y")).should be_nil
    comment = DirtyRead::LineDeltaRemapper.new("x", "# x")
    comment.verified_target(dirty_read_range(0, 0, 1)).should be_nil
  end
end

describe DirtyRead::DirtySnapshotReuse do
  it "checks the ordered surface, including fields omitted by AST equality" do
    {
      {"def f; 1; end", "private def f; 1; end"},
      {"def f(x : T) forall T; x; end", "def f(x : T) forall U; x; end"},
      {"def f(a x = 1); x; end", "def f(b x = 1); x; end"},
      {"def f(a = 1); a; end", "def f(a = 2); a; end"},
      {"def f(a : Int32); a; end", "def f(a : String); a; end"},
      {"class A < B; end", "class A < C; end"},
      {"class A; include B; end", "class A; extend B; end"},
      {"class A; @x : Int32; end", "class A; @x : String; end"},
      {"class A; end; class B; end", "class B; end; class A; end"},
      {"alias A = B", "alias A = C"},
      {"lib L; fun f : Int32; end", "lib L; fun f : Int64; end"},
      {"X = 9007199254740992", "X = 9007199254740993"},
      { %(require "./a"), %(require "./b") },
      {"macro x; 1; end", "macro x; 2; end"},
      {"@[Foo(1)]\nclass A; end", "@[Foo(2)]\nclass A; end"},
    }.each do |old, live|
      dirty_read_compare(old, live).map.should be_nil, live
    end
  end

  it "rejects escaping writes, specialization, yield, reflected line changes and macros" do
    {
      {"@x = 1", "@x = 2"},
      {"@@x = 1", %(@@x = "hi")},
      {"helper(1)", "helper(:sym)"},
      {"helper(1)", "helper(256)"},
      {"yield 1", "yield 2"},
      {"with x yield 1", "with x yield 2"},
      {"1", "LibC.read(out @x)"},
      {"helper(pair[0])", "helper(pair[1])"},
      {"1", "return 2 if false; 1"},
      {"1", "{{ 1 }}"},
      {"emit(1)", "emit(2)"},
    }.each do |old, live|
      dirty_read_compare("def f : Nil; #{old}; end", "def f : Nil; #{live}; end", Set{"emit"}).map.should be_nil, live
    end
    dirty_read_compare("def f; x = 1; x; end", %(def f; x = "s"; x; end)).map.should be_nil
    default = "def f(x = __END_LINE__); x; end"
    dirty_read_compare(default, "\n#{default}").map.should be_nil
    {"__LINE__", "{{ 1 }}", "emit(1)"}.each do |expression|
      source = "def f; #{expression}; end\n"
      dirty_read_compare(source, "\n#{source}", Set{"emit"}).map.should be_nil, expression
    end
  end

  it "admits only unchanged primitive exit shapes or dead straight-line locals" do
    dirty_read_compare("def f : Nil; x = 1; x; end", %(def f : Nil; x = "s"; x; end)).local_edit.should be_true
    { {"1", "2"}, {"1.25", "2.5"}, {"true", "false"}, {"'a'", "'b'"}, {":foo", ":bar"},
     { %("log"), %("changed") }, { %(puts "log"), %(puts "changed") }, {"a = 123; a", "a = 456; a"},
     {"tail", "unused = 3; tail"} }.each do |old, live|
      proof = dirty_read_compare("def f; #{old}; end", "def f; #{live}; end")
      proof.local_edit.should be_true, "#{live}: #{proof.reason}"
    end
  end
end

private class DirtyReadWorkspace
  PROVIDER = <<-'SRC'
    class Queue
    end
    class ChildQueue < Queue
    end

    class Store
      @cached = 1
      @@shared = 2

      # original documentation
      def foo(flag)
        flag ? (flag ? Queue.new : ChildQueue.new) : nil
      end

      def same_file(flag)
        local_queue = foo(flag)
        local_queue
      end

      def log : Nil
        message = "initial"
        copied = message
        puts message
      end

      def varied : String | Int32
        101
      end

      def pick
        102
      end

      def cached
        @cached
      end

      def shared
        @@shared
      end

      def helper(x)
        x
      end

      def invoke : Nil
        helper(1)
      end

      def yielding
        yield 1
      end
    end
    SRC
  CONSUMER = <<-'SRC'
    require "./provider"
    store = Store.new
    sibling = store.foo(true)
    puts sibling
    store.same_file(false)
    store.log
    varied_result = store.varied
    picked = store.pick
    value = store.cached
    shared = store.shared
    store.invoke
    store.yielding { |item| puts item }
    SRC

  getter server : LSP::Server
  getter workspace : Marmennill::Workspace
  getter provider : URI
  getter main : URI
  @version = 1

  def initialize(@root : String, extra = "")
    Dir.mkdir_p(File.join(@root, "src"))
    File.write(File.join(@root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    @provider = write("provider.cr", PROVIDER)
    source = extra.empty? ? CONSUMER : CONSUMER + "\n" + extra
    @main = write("main.cr", source)
    @server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    @server.dirty_read_links
    @workspace = Marmennill::Workspace.new(@server, Marmennill::Utils.path_to_uri(@root))
    open(@main, source)
    open(@provider, PROVIDER)
  end

  def compile
    @workspace.compile(@server, @main, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
    @workspace.dirty_read_clean?(@main).should be_true
  end

  def write(file, source)
    path = File.join(@root, "src", file)
    File.write(path, source)
    Marmennill::Utils.parse_file_uri(path)
  end

  def open(uri, text)
    @workspace.open_document(LSP::DidOpenTextDocumentParams.new(text_document: LSP::TextDocumentItem.new(
      uri: uri.to_s, language_id: "crystal", version: 1, text: text)))
  end

  def change(uri, source)
    @version += 1
    @workspace.update_document(@server, LSP::DidChangeTextDocumentParams.new(
      text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: @version),
      content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)]))
  end

  def at(uri, fragment, name)
    lines = @workspace.opened_documents[uri.to_s].contents.lines
    row = lines.index!(&.includes?(fragment))
    dirty_read_pos(row, Marmennill::PositionUtils.char_to_utf16_index(lines[row], lines[row].index!(name)))
  end

  def hover(uri, fragment, name)
    @workspace.hover(@server, uri, at(uri, fragment, name)).not_nil!.contents.as(LSP::MarkupContent).value
  end

  def check_call(fragment, method, target, declaration, owner, result, *, class_method = false)
    pos = at(@main, fragment, method)
    locations = @workspace.definitions(@server, @main, pos).as?(Array(LSP::Location))
    locations.try(&.map { |loc| {loc.uri, loc.range.start.line} }).should eq([{target.to_s, at(target, declaration, method).line}])
    text = hover(@main, fragment, method)
    text.should match(/\n(?:# )?#{Regex.escape(owner)}(?=[.#\n])/)
    prefix = class_method ? /(?:\.|def self\.)/ : /(?:#|def )/
    text.should match(/#{prefix}#{method}\(\) : #{result}\n/)
    hints(@main).find { |h| h.position.line == pos.line }.try(&.label).should eq(": #{result}")
  end

  def hints(uri)
    @workspace.inlay_hints(uri, LSP::Range.new(start: dirty_read_pos(0, 0), end: dirty_read_pos(60, 0)))
  end
end

private def with_dirty_read(extra = "", *, compile = true, &)
  Marmennill::EnvironmentConfig.run(preserve_cache_dir: true)
  dir = File.tempname("marmennill-dirty_read-")
  old = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(dir, "cache")
  app = DirtyReadWorkspace.new(File.join(dir, "project"), extra)
  app.compile if compile
  yield app, app.workspace, app.main, app.provider
ensure
  app.try(&.workspace.shutdown)
  ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = old
  FileUtils.rm_rf(dir) if dir
end

private def replace_read_snapshot(project)
  old = project.snapshot.not_nil!
  replacement = DirtyRead::ProjectSnapshot.new(old.generation, old.dependencies, old.compiled_requires,
    old.index, old.summary, old.call_diagnostics, old.detached_snapshot, old.compiled_edges,
    compiled_sites: old.compiled_sites, search_paths: old.search_paths, doc_versions: old.doc_versions)
  project.install_snapshot(replacement, project.epoch).should be_true
end

describe "read views" do
  it "keeps qualified class methods on receivers declared in another file before compilation and after edits" do
    methods = <<-CRYSTAL
      module HTTP
        def HTTP::Client.quick_get : String; "OK"; end
      end
      module Outer
        def App::Service.hello : String; "hello"; end
        module Middle; end
        class Middle::Inner
          def self.nested : Int32; 1; end
        end
      end
      CRYSTAL
    source = <<-CRYSTAL
      class HTTP::Client; end
      module App::Service; end
      require "./methods"
      resp = HTTP::Client.quick_get
      greeting = App::Service.hello
      inside = Outer::Middle::Inner.nested
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      file = app.write("methods.cr", methods)
      app.open(file, methods)
      app.check_call("resp =", "quick_get", file, "def HTTP::Client", "HTTP::Client", "String", class_method: true)
      app.check_call("greeting =", "hello", file, "def App::Service", "App::Service", "String", class_method: true)
      app.check_call("inside =", "nested", file, "def self.nested", "Outer::Middle::Inner", "Int32", class_method: true)

      app.compile
      edited = methods.sub("module HTTP", "module HTTP\n  def HTTP::Client.quick_post : Int32; 201; end").sub(".hello", ".welcome")
      app.change(file, edited)
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + source.sub(".hello", ".welcome") + "\nposted = HTTP::Client.quick_post")
      app.check_call("posted =", "quick_post", file, "def HTTP::Client.quick_post", "HTTP::Client", "Int32", class_method: true)
      app.check_call("greeting =", "welcome", file, "def App::Service", "App::Service", "String", class_method: true)
    end
  end

  it "dispatches typed constants in their declaration namespace before compilation and after edits" do
    source = <<-CRYSTAL
      struct Item
        def common_m : Int32; 1; end
      end
      module App
        struct Item
          def common_m : String; "app"; end
        end
        TYPED_APP : Item = Item.new
        TYPED_ROOT : ::Item = ::Item.new
        def self.run
          r_typed = TYPED_APP.common_m
          r_root = TYPED_ROOT.common_m
        end
      end
      App.run
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      check = -> {
        app.check_call("r_typed =", "common_m", main, "def common_m : String", "App::Item", "String")
        app.check_call("r_root =", "common_m", main, "def common_m : Int32", "Item", "Int32")
      }
      check.call
      app.compile
      edited = source.gsub("TYPED_APP", "TYPED_NEW").gsub("TYPED_ROOT", "NEW_ROOT")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + edited)
      check.call
    end
  end

  it "resolves named tuple fields and union constants before compilation, after compilation and after edits" do
    source = <<-CRYSTAL
      struct Item
        def common_m : Int32; 1; end
      end
      module App
        struct Item
          def common_m : String; "app"; end
        end
        C_NAMED : NamedTuple(a: Item, b: ::Item) = {a: Item.new, b: ::Item.new}
        C_NIL : Item? = Item.new
        C_UNION : Item | String = Item.new
        def self.get_named : NamedTuple(a: Item, b: ::Item); {a: Item.new, b: ::Item.new}; end
        def self.get_short : {a: Item, b: ::Item}; {a: Item.new, b: ::Item.new}; end
        def self.run
          n1 = get_named
          n2 = get_short
          v_named = C_NAMED
          v_a = C_NAMED[:a].common_m
          v_b = C_NAMED[:b].common_m
          v_nil = C_NIL
          v_union = C_UNION
        end
      end
      App.run
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      check = ->(compiled : Bool) {
        row = app.at(main, "n1 =", "n1").line
        named = {": NamedTuple(a: Item, b: ::Item)", "NamedTuple(a: App::Item, b: ::Item)"}
        item = {": Item", "App::Item"}
        app.hints(main).select { |h| h.position.line >= row }.map { |h| {h.label, h.tooltip} }.should eq([
          named, named, named, {": String", nil}, {": Int32", nil},
          compiled ? item : {": Item?", "App::Item | Nil"}, compiled ? item : {": Item | String", "App::Item | String"},
        ])
        app.check_call("v_a =", "common_m", main, "def common_m : String", "App::Item", "String")
        app.check_call("v_b =", "common_m", main, "def common_m : Int32", "Item", "Int32")
      }
      check.call(false)
      app.compile
      check.call(true)
      edited = source.sub("def self.run", "def self.sibling; 1; end\n  def self.run")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + edited)
      check.call(false)
    end
  end

  it "resolves named tuple constant hovers at the dirty declaration and a new reference" do
    source = <<-CRYSTAL
      struct RootItem; end
      module App
        struct RootItem; end
        C_NAMED : NamedTuple(a: RootItem, b: ::RootItem) = {a: RootItem.new, b: ::RootItem.new}
      end
      def check
        nil
      end
      check
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      edited = source.sub("  C_NAMED", "  EXTRA = 1\n  C_NAMED").sub("  nil", "  val2 = App::C_NAMED")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + edited)
      ["C_NAMED :", "val2 ="].map { |line| app.hover(main, line, "C_NAMED") }.each do |hover|
        hover.should contain("\nNamedTuple(a: App::RootItem, b: RootItem)\n")
      end
    end
  end

  it "keeps unbound class and forall parameters through calls, collections and blocks across edits" do
    source = <<-CRYSTAL
      class Payload; end
      module App
        class Payload; end
        class Box(Payload)
          getter stored : Payload
          def initialize(@stored : Payload); end
          def run(arg : Payload, peer : Box(Payload))
            local1 = arg
            local2 = local1
            arr = [] of Payload
            copy_arr = arr
            h = {} of String => Payload
            copy_h = h
            elem = [arg].first
            [arg].each do |block_item|
              copied = block_item
            end
            picked = arg || @stored
            other = peer.stored
          end
        end
        def self.generic_fn(v : Payload) forall Payload
          c1 = v
          c2 = c1
          first = [v].first
        end
      end
      x = App::Payload.new
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      check = -> {
        row = app.at(main, "local1 =", "local1").line
        app.hints(main).select { |h| h.position.line >= row }.map(&.label).should eq([
          ": Payload", ": Payload", ": Array(Payload)", ": Hash(String, Payload)",
        ] + [": Payload"] * 8)
      }
      check.call
      app.compile
      check.call
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + source.gsub("local2", "renamed"))
      check.call
    end
  end

  it "keeps an unbound getter in a newly reopened class after compiling a specialization" do
    source = <<-CRYSTAL
      class Payload; end
      module App
        class Payload; end
        class Box(Payload)
          getter val : Payload
          def initialize(@val : Payload); end
          def run
            actual = val
          end
        end
        class Box
        end
      end
      App::Box(Int32).new(7).run
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      row = app.at(main, "actual =", "actual").line
      app.hints(main).find { |h| h.position.line == row }.try(&.label).should eq(": Int32")
      changed = source.sub("class Box\n", "class Box\n    def helper\n      from_getter = val\n    end\n")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      row = app.at(main, "from_getter =", "from_getter").line
      app.hints(main).find { |h| h.position.line == row }.try(&.label).should eq(": Payload")
    end
  end

  it "uses resolved named tuple fields for newly added proc bodies" do
    source = <<-CRYSTAL
      struct Item; end
      module App
        struct Item; end
        def self.run
          nil
        end
      end
      App.run
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      edited = source.sub("nil", "local = ->(v : {a: Item, b: ::Item}) { v[:a] }\n    root = ->(v : {a: Item, b: ::Item}) { v[:b] }")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + edited)
      row = app.at(main, "local =", "local").line
      app.hints(main).select { |h| h.position.line >= row }.map { |h| {h.label, h.tooltip} }.should eq([
        {": Proc(NamedTuple(a: Item, b: ::Item), Item)", "Proc(NamedTuple(a: App::Item, b: ::Item), App::Item)"},
        {": Proc(NamedTuple(a: Item, b: ::Item), ::Item)", "Proc(NamedTuple(a: App::Item, b: ::Item), ::Item)"},
      ])
    end
  end

  it "keeps record parameters bare before compilation and after renaming locals" do
    source = <<-CRYSTAL
      module App
        struct Payload; end
        record Box(Payload), val : Payload do
          def read_val(arg : Payload)
            v_ivar = @val
            v_getter = val
            v_arg = arg
            {v_ivar, v_getter, v_arg}
          end
        end
      end
      b = App::Box(Int32).new(7)
      res = b.read_val(8)
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      labels = -> {
        row = app.at(main, " = @val", "@val").line
        app.hints(main).select { |h| h.position.line.in?(row..row + 2) }.map(&.label)
      }
      before = labels.call
      app.compile
      changed = source.gsub(/v_\w+/) { |name| "#{name}2" }
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      [before, labels.call].each { |types| types.should eq([": Payload"] * 3) }
    end
  end

  it "specializes lightweight getters along with fields and arguments" do
    source = <<-CRYSTAL
      module App
        class Box(T)
          getter val : T
          def initialize(@val : T); end
          def read_val(arg : T)
            v_ivar = @val
            v_getter = val
            v_arg = arg
            {v_ivar, v_getter, v_arg}
          end
        end
      end
      b = App::Box(Int32).new(7)
      res = b.read_val(8)
      CRYSTAL
    with_dirty_read(source, compile: false) do |app, _, main|
      row = app.at(main, "v_ivar =", "v_ivar").line
      app.hints(main).select { |h| h.position.line.in?(row..row + 2) }.map(&.label).should eq([": Int32"] * 3)
    end
  end

  %w(T Value).each do |param|
    it "specializes a newly added method on Box(#{param}) without substituting root types" do
      source = <<-CRYSTAL
        class Payload; end
        module App
          class Payload; end
          def self.fetch_root : ::Payload; ::Payload.new; end
          def self.fetch_value : ::Value; 1; end
          class Box(#{param})
            getter val : #{param}
            def initialize(@val : #{param}); end
            def run
              x = @val
              x
            end
          end
        end
        App::Box(Int32).new(7).run
        CRYSTAL
      with_dirty_read(source) do |app, _, main|
        inserted = <<-CRYSTAL
          def newly_added(arg : #{param})
            from_arg = arg
            from_getter = val
            from_ivar = @val
            {from_arg, from_getter, from_ivar}
          end
          def run
            root = App.fetch_root
            value = App.fetch_value
          CRYSTAL
        changed = source.sub("def run", inserted).sub("x = @val", "x = newly_added(@val)")
        app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
        row = app.at(main, "root =", "root").line
        app.hints(main).select { |h| h.position.line.in?(row..row + 2) }.map(&.label).should eq([
          ": ::Payload", param == "Value" ? ": ::Value" : ": Value", ": Tuple(Int32, Int32, Int32)",
        ])
      end
    end
  end

  it "distinguishes a bound forall parameter from roots in an edited method" do
    source = <<-CRYSTAL
      class Payload; end
      ROOT_PAYLOAD = ::Payload.new
      module Service
        def self.fetch_root : ::Payload; ::Payload.new; end
        def self.run_forall(own : Payload) forall Payload
          r = Service.fetch_root
          c = [ROOT_PAYLOAD].first
          o = own
          {r, c, o}
        end
      end
      Service.run_forall(42)
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      changed = source.gsub(/\b[rco]\b/) { |name| "#{name}2" }.sub("o2 = own", "o2 = own\n    arr = [] of ::Payload\n    a2 = arr")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      hints = app.hints(main)
      %w(r2 c2 o2 a2).map do |name|
        row = app.at(main, "#{name} =", name).line
        hints.find { |h| h.position.line == row }.try(&.label)
      end.should eq([": ::Payload", ": ::Payload", ": Int32", ": Array(::Payload)"])
    end
  end

  it "retains specialized class parameters and explicit proc inputs on new lines" do
    source = <<-CRYSTAL
      class Payload; end
      module App
        def self.fetch_root : ::Payload; ::Payload.new; end
        class AuditBox(Payload)
          def run(own : Payload)
            o = own
            o
          end
        end
      end
      App::AuditBox(Int32).new.run(42)
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      inserted = <<-CRYSTAL
        o = own
        new_root = [App.fetch_root].first
        direct = ->(p : ::Payload) { p }
        copied = direct
        fn_tuple = ->(p : Tuple(::Payload, Payload)) { 1 }
        CRYSTAL
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + source.sub("o = own", inserted))
      hints = app.hints(main)
      {"o" => "Int32", "new_root" => "::Payload", "copied" => "Proc(::Payload, ::Payload)", "fn_tuple" => "Proc(Tuple(::Payload, Int32), Int32)"}.each do |name, type|
        row = app.at(main, "#{name} =", name).line
        hints.find { |h| h.position.line == row }.try(&.label).should eq(": #{type}")
      end
      app.hover(main, "copied =", "copied").should contain("copied : Proc(::Payload, ::Payload)")
      app.hover(main, "fn_tuple =", "fn_tuple").should contain("fn_tuple : Proc(Tuple(::Payload, Int32), Int32)")
    end
  end

  it "preserves explicit roots alongside specialized parameters in dirty tuples and unions" do
    source = <<-CRYSTAL
      class Payload
        def greet : String; "root"; end
      end
      class Actual
        def greet : Int32; 42; end
      end
      module App
        class Payload; end
        class Box(Payload)
          def run(own : Payload)
            seed = own
            seed
          end
        end
      end
      App::Box(Actual).new.run(Actual.new)
      CRYSTAL
    with_dirty_read(source) do |app, _, main|
      inserted = <<-CRYSTAL
        arr_tup = [] of Tuple(::Payload, Payload)
        a_left, a_right = arr_tup.first
        a_first = a_left
        a_second = a_right
        a_greet = a_left.greet
        elem = ([] of Payload | ::Payload).first
        if elem.is_a?(::Payload)
          pos_elem = elem
        else
          neg_elem = elem
        end
        h = {} of Payload => ::Payload
        copy_h = h
        CRYSTAL
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + source.sub("seed = own", inserted + "\nseed = own"))
      hints = app.hints(main)
      %w[a_first a_second a_greet pos_elem neg_elem].map do |name|
        row = app.at(main, "#{name} =", name).line
        hints.find { |h| h.position.line == row }.try(&.label)
      end.should eq([": ::Payload", ": Actual", ": String", ": ::Payload", ": Actual"])
      app.hover(main, "elem = (", "elem").should contain("elem : Actual | ::Payload")
      app.hover(main, "copy_h =", "copy_h").should contain("copy_h : Hash(Actual, ::Payload)")
    end
  end

  it "qualifies a constant's root type when only a specialized parameter shadows it" do
    source = <<-CRYSTAL
      class Payload; end
      ROOT_PAYLOAD = ::Payload.new
      module App
        class Box(Payload)
          def check
            c1 = [ROOT_PAYLOAD].first
            c1
          end
        end
      end
      App::Box(Int32).new.check
      CRYSTAL
    with_dirty_read(source) do |app, ws, main|
      row = app.at(main, "c1 =", "c1").line
      label = -> { app.hints(main).find { |h| h.position.line == row }.try(&.label) }
      label.call.should eq(": ::Payload")
      changed = source.gsub("c1", "edited")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      ws.dirty_read_clean?(main).should be_false
      label.call.should eq(": ::Payload")
    end
  end

  it "dispatches on shadowed root receivers after editing an instantiated generic" do
    extra = <<-'SRC'
      class Payload
        def greet : String; "hello"; end
      end
      module App
        class Payload; end
        def self.root_only : ::Payload; ::Payload.new; end
        def self.array_root : Array(::Payload); [::Payload.new]; end
        class Box(Payload)
          def check(root_arg : ::Payload)
            r = App.root_only
            arr = App.array_root
            m1 = root_arg.greet
            m2 = r.greet
            g1 = arr.first.greet
            mapped = arr.map { |el| el.greet }
            {m1, m2, g1, mapped}
          end
        end
      end
      App::Box(Int32).new.check(::Payload.new)
      SRC
    with_dirty_read(extra) do |app, ws, main|
      changed = extra.sub("r = App.root_only", "r2 = [App.root_only].first").sub("arr = App.array_root", "arr2 = [App.array_root].first")
        .sub("r.greet", "r2.greet").gsub("arr.", "arr2.").gsub(/m1|m2|g1/) { |name| "#{name}_new" }.gsub("mapped", "mapped2")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      ws.dirty_read_clean?(main).should be_false
      hints = app.hints(main)
      first = app.at(main, "r2 = [App.root_only]", "r2").line
      hints.select { |h| h.position.line.in?(first..first + 1) }.map(&.label).should eq([": ::Payload", ": Array(::Payload)"])
      %w(m1_new m2_new g1_new mapped2).each do |name|
        fragment = "#{name} ="
        pos = app.at(main, fragment, name)
        type = name == "mapped2" ? "Array(String)" : "String"
        hints.find { |h| h.position.line == pos.line && h.position.character == pos.character + name.size }.try(&.label).should eq(": #{type}")
        app.hover(main, fragment, name).should contain("#{name} : #{type}")
        call = app.at(main, fragment, "greet")
        hover = app.hover(main, fragment, "greet")
        hover.should match(/\n(?:# )?Payload(?=[#\n])/)
        hover.should contain("greet() : String")
        locations = ws.definitions(app.server, main, call).as(Array(LSP::Location))
        locations.map(&.range.start.line).should eq([app.at(main, "def greet", "greet").line])
        ws.completion(app.server, main, call, ".").not_nil!.items.map(&.insert_text).should contain("greet")
      end
    end
  end

  it "retains explicit roots in edited typed collections and procs under a concrete specialization" do
    extra = <<-'SRC'
      class Payload; end
      module App
        class Payload; end
        class Box(Payload)
          def check
            arr = [] of ::Payload
            c3 = arr
            h = {} of String => ::Payload
            c4 = h
            fn = ->(p : ::Payload) { p }
            {c3, c4, fn}
          end
        end
      end
      App::Box(Int32).new.check
      SRC
    with_dirty_read(extra) do |app, ws, main|
      changed = extra.gsub(/c3|c4|fn/) { |name| "#{name}_e" }
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      ws.dirty_read_clean?(main).should be_false
      hints = app.hints(main)
      {"c3_e" => "Array(::Payload)", "c4_e" => "Hash(String, ::Payload)", "fn_e" => "Proc(::Payload, ::Payload)"}.each do |name, type|
        row = app.at(main, name, name).line
        hints.find { |h| h.position.line == row }.try(&.label).should eq(": #{type}")
        app.hover(main, name, name).should contain("#{name} : #{type}")
      end
    end
  end

  it "keeps shadowed root types after an unsaved rename inside an instantiated generic" do
    extra = <<-'SRC'
      class Payload; end
      module App
        class Payload; end
        def self.root_only : ::Payload; ::Payload.new; end
        def self.tuple_payloads : Tuple(App::Payload, ::Payload); {App::Payload.new, ::Payload.new}; end
        def self.array_root : Array(::Payload); [::Payload.new]; end
        class Box(Payload)
          def check
            r = App.root_only
            t = App.tuple_payloads
            a = App.array_root
            {r, t, a}
          end
        end
      end
      App::Box(Int32).new.check
      SRC
    with_dirty_read(extra) do |app, ws, main|
      first = app.at(main, "r = App.root_only", "r").line
      labels = -> { app.hints(main).select { |h| h.position.line.in?(first..first + 2) }.map(&.label) }
      expected = [": ::Payload", ": Tuple(App::Payload, ::Payload)", ": Array(::Payload)"]
      labels.call.should eq(expected)
      changed = extra.sub("r = App", "r2 = App").sub("{r,", "{r2,")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      ws.dirty_read_clean?(main).should be_false
      labels.call.should eq(expected)
    end
  end

  it "qualifies compiled argument and return types after replacing a call in a generic body" do
    extra = <<-'SRC'
      class Payload; end
      module App
        class Payload; end
        def self.root_only : ::Payload; ::Payload.new; end
        def self.unannotated_consume(p : ::Payload); {App::Payload.new, p}; end
        class Box(Payload)
          def check(root_arg : ::Payload, own : Payload)
            a = root_arg
            r = App.root_only
            u = App.unannotated_consume(r)
            {a, own, r, u}
          end
        end
      end
      App::Box(Int32).new.check(::Payload.new, 42)
      SRC
    with_dirty_read(extra) do |app, ws, main|
      first = app.at(main, "a = root_arg", "a").line
      labels = -> { app.hints(main).select { |h| h.position.line.in?(first..first + 2) }.map(&.label) }
      expected = [": ::Payload", ": ::Payload", ": Tuple(App::Payload, ::Payload)"]
      labels.call.should eq(expected)
      changed = extra.sub("a = root_arg", "a2 = root_arg").sub("r = App.root_only", "r2 = [App.root_only].first")
        .sub("u = App.unannotated_consume(r)", "u2 = App.unannotated_consume(r2)").sub("{a, own, r, u}", "{a2, own, r2, u2}")
      app.change(main, DirtyReadWorkspace::CONSUMER + "\n" + changed)
      ws.dirty_read_clean?(main).should be_false
      labels.call.should eq(expected)
    end
  end

  it "retries once with clean provenance when only the snapshot changes" do
    with_dirty_read do |_, ws, main|
      project = ws.projects.first
      provenance = DirtyRead::ReadProvenance.new
      calls = 0
      result = ws.dirty_read_mixed_read(main, provenance) do |snapshot|
        calls += 1
        if calls == 1
          provenance.source = :compiler_seeded_body
          provenance.stale = true
          replace_read_snapshot(project)
        else
          provenance.source.should eq(:lightweight_fallback)
          provenance.stale?.should be_false
        end
        snapshot
      end
      calls.should eq(2)
      result.should be(project.snapshot)
      provenance.seeded?.should be_false
    end
  end

  it "expires after two consecutive snapshot changes" do
    with_dirty_read do |_, ws, main|
      calls = 0
      error = expect_raises(LSP::Exception, "Read view expired") do
        ws.dirty_read_mixed_read(main) do
          calls += 1
          replace_read_snapshot(ws.projects.first)
        end
      end
      error.code.should eq(LSP::ErrorCodes::RequestCancelled)
      calls.should eq(2)
    end
  end

  it "expires without retrying when buffer stamps or the epoch change" do
    with_dirty_read do |app, ws, main, provider|
      [:buffer, :epoch].each do |change|
        calls = 0
        error = expect_raises(LSP::Exception, "Read view expired") do
          ws.dirty_read_mixed_read(main) do
            calls += 1
            if change == :buffer
              app.open(provider, DirtyReadWorkspace::PROVIDER)
            else
              ws.projects.first.epoch += 1_u64
            end
          end
        end
        error.code.should eq(LSP::ErrorCodes::RequestCancelled)
        calls.should eq(1)
      end
    end
  end

  it "honors cancellation before retrying a snapshot change" do
    with_dirty_read do |_, ws, main|
      calls = 0
      error = expect_raises(LSP::Exception, "Request cancelled") do
        ws.dirty_read_mixed_read(main, cancelled: -> { calls > 0 }) do
          calls += 1
          replace_read_snapshot(ws.projects.first)
        end
      end
      error.code.should eq(LSP::ErrorCodes::RequestCancelled)
      calls.should eq(1)
    end
  end

  it "maps virtual types, same-file and cross-file targets, links and entire hint viewports" do
    with_dirty_read do |app, ws, main, provider|
      baseline = app.hints(main)
      baseline.should_not be_empty
      local = app.hints(provider)
      local.should_not be_empty
      app.hover(main, "puts sibling", "sibling").should contain("Queue+ | Nil")
      shifted = "# one\n# two\n\n" + DirtyReadWorkspace::PROVIDER
      app.change(provider, shifted)
      ws.dirty_read_clean?(main).should be_false
      view = ws.dirty_read_view(provider)
      view.eligible?.should be_true, view.vetoes.to_s
      cursor = app.at(provider, "local_queue =", "local_queue")
      path = Marmennill::Utils.uri_to_path(provider)
      map = view.maps[path]
      token = map.current.authored_token_at(cursor.line, cursor.character)
      view.hover(path, cursor, token).not_nil!.contents.as(LSP::MarkupContent).value.should contain("Queue+ | Nil")
      view.hits.should eq(1)
      app.hover(main, "puts sibling", "sibling").should contain("Queue+ | Nil")
      app.hover(provider, "local_queue =", "local_queue").should contain("Queue+ | Nil")
      app.hints(main).to_json.should eq(baseline.to_json)
      local.each { |hint| hint.position.line += 3 }
      app.hints(provider).to_json.should eq(local.to_json)
      app.change(main, "\n" + DirtyReadWorkspace::CONSUMER)
      { {main, "store.foo"}, {provider, "= foo"} }.each do |uri, line|
        origin = app.at(uri, line, "foo")
        target = app.at(provider, "def foo", "foo")
        locations = ws.definitions(app.server, uri, origin).as(Array(LSP::Location))
        locations.map(&.uri).should eq([provider.to_s])
        locations.first.range.start.to_json.should eq(target.to_json)
        app.server.dirty_read_links(true)
        link = ws.definitions(app.server, uri, origin).as(Array(LSP::LocationLink)).first
        link.origin_selection_range.try(&.start.to_json).should eq(origin.to_json)
        link.target_range.to_json.should eq(locations.first.range.to_json)
        link.target_selection_range.to_json.should eq(link.target_range.to_json)
        app.server.dirty_read_links
      end
      targets = ws.type_definitions(app.server, main, app.at(main, "puts sibling", "sibling"))
      targets.map { |target| {target.uri, target.range.start.line} }.should eq([{provider.to_s, 3}])
      app.change(provider, DirtyReadWorkspace::PROVIDER.sub("  # original documentation\n", ""))
      ws.dirty_read_view(main).eligible?.should be_true
      app.hover(main, "puts sibling", "sibling").should contain("Queue+ | Nil")
      ws.definitions(app.server, main, app.at(main, "store.foo", "foo")).as(Array(LSP::Location)).first.range.start.line.should eq(app.at(provider, "def foo", "foo").line)
    end
  end

  it "retains sibling sites for local edits and falls back inside the edited method and for changed docs" do
    with_dirty_read do |app, ws, main, provider|
      app.change(provider, DirtyReadWorkspace::PROVIDER.sub("initial", "revised").sub("101", "202"))
      view = ws.dirty_read_view(main)
      view.eligible?.should be_true, view.vetoes.to_s
      view.classification.should eq(:local)
      pos = app.at(provider, "puts message", "message")
      view.maps[Marmennill::Utils.uri_to_path(provider)].current_to_saved(pos).should be_nil
      app.hover(provider, "puts message", "message").should contain("String")
      hints = app.hints(provider)
      hints.any? { |h| h.position.line == app.at(provider, "copied =", "copied").line && h.label == ": String" }.should be_true
      hints.any? { |h| h.position.line == app.at(provider, "local_queue =", "local_queue").line && h.label.includes?("Queue") }.should be_true
      app.hover(main, "puts sibling", "sibling").should contain("Queue+ | Nil")
      app.hover(provider, "local_queue =", "local_queue").should contain("Queue+ | Nil")
      app.change(provider, DirtyReadWorkspace::PROVIDER.sub("original documentation", "updated documentation"))
      doc_view = ws.dirty_read_view(main)
      origin = app.at(main, "store.foo", "foo")
      facts = DirtyRead::DocumentFacts.new(main.to_s, DirtyReadWorkspace::CONSUMER)
      doc_view.hover(Marmennill::Utils.uri_to_path(main), origin, facts.authored_token_at(origin.line, origin.character)).should be_nil
      doc_view.reason.should eq(:documentation)
      doc = app.hover(main, "store.foo", "foo")
      doc.should_not contain("original documentation")
      doc.should contain("updated documentation")
      app.hover(main, "puts sibling", "sibling").should contain("Queue+ | Nil")
    end
  end

  it "composes adverse edits by union, never authorizes broken syntax, and restores clean identity on undo" do
    with_dirty_read do |app, ws, main, provider|
      app.hover(main, "varied_result", "varied_result").should contain("varied_result : Int32")
      app.hover(main, "picked", "picked").should contain("picked : Int32")
      {
        {"101", %("changed"), "varied_result"},
        {"102", %("x"), "picked"},
        {"helper(1)", %(@cached = "str"), "value ="},
        {"helper(1)", %(@@shared = "str"), "shared ="},
        {"helper(1)", "helper(:sym)", "store.invoke"},
        {"yield 1", %|yield "text"|, "store.yielding"},
        {"def foo(flag)", "def foo(flag = true)", "store.foo"},
        {"def foo(flag)", "def foo(", "store.foo"},
      }.each do |old, replacement, fragment|
        app.change(provider, DirtyReadWorkspace::PROVIDER.sub(old, replacement))
        ws.dirty_read_view(main).eligible?.should be_false, replacement
        if fragment == "store.invoke"
          point = app.at(provider, "    x", "x")
          result = ws.hover(app.server, provider, point).try(&.contents.as(LSP::MarkupContent).value)
          result.to_s.should_not contain("x : Int32\n")
        elsif fragment.in?("value =", "shared =")
          name = fragment.partition(' ').first
          result = ws.hover(app.server, main, app.at(main, fragment, name)).try(&.contents.as(LSP::MarkupContent).value)
          result.to_s.should_not contain("#{name} : Int32\n")
        elsif fragment.in?("varied_result", "picked")
          result = app.hover(main, fragment, fragment)
          result.should_not contain("#{fragment} : Int32\n")
          result.should contain("String")
        end
      end
      app.change(main, "\n" + DirtyReadWorkspace::CONSUMER)
      ws.dirty_read_view(main).eligible?.should be_false
      app.change(provider, DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).eligible?.should be_true
      app.change(main, DirtyReadWorkspace::CONSUMER)
      ws.dirty_read_clean?(main).should be_true
      expect_raises(LSP::Exception, "expired") do
        ws.dirty_read_mixed_read(main) { app.open(provider, DirtyReadWorkspace::PROVIDER) }
      end
    end
  end

  it "rechecks the disk closure, manifest, macro environment and presence inputs on each read" do
    extra = <<-'SRC'
      {% if env("MARMENNILL_READ_INPUT") || file_exists?(__DIR__ + "/switch.cr") %}
        SWITCH = 1
      {% end %}
      SRC
    original = ENV["MARMENNILL_READ_INPUT"]?
    ENV.delete("MARMENNILL_READ_INPUT")
    with_dirty_read(extra) do |app, ws, main, provider|
      app.change(provider, "\n" + DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).eligible?.should be_true
      ENV["MARMENNILL_READ_INPUT"] = "on"
      ws.dirty_read_view(main).eligible?.should be_false
      ENV.delete("MARMENNILL_READ_INPUT")
      switch = app.write("switch.cr", "true")
      ws.dirty_read_view(main).eligible?.should be_false
      File.delete(Marmennill::Utils.uri_to_path(switch))
      ws.dirty_read_view(main).eligible?.should be_true
      path = Marmennill::Utils.uri_to_path(provider)
      time = File.info(path).modification_time
      File.write(path, DirtyReadWorkspace::PROVIDER.sub("101", "909"))
      File.touch(path, time)
      ws.dirty_read_view(main).reason.should eq(:disk)
      File.write(path, DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).eligible?.should be_true
      app.open(switch, "true")
      ws.dirty_read_view(main).reason.should eq(:macro_input)
      File.write(File.join(ws.projects.first.root_path, "shard.lock"), "changed")
      ws.dirty_read_view(main).reason.should eq(:inputs)
    end
  ensure
    ENV["MARMENNILL_READ_INPUT"] = original
  end

  it "retains source coverage in shadow mode and rejects a concurrent change even at the same version" do
    old = ENV["MARMENNILL_DIRTY_REUSE"]?
    with_dirty_read do |app, ws, main, provider|
      app.change(provider, "\n" + DirtyReadWorkspace::PROVIDER)
      ENV["MARMENNILL_DIRTY_REUSE"] = "shadow"
      view = ws.dirty_read_view(main)
      view.reason.should eq(:shadow)
      view.maps.size.should eq(1)
      view.eligible?.should be_false
      app.hover(provider, "puts message", "message").should contain("String")
      ENV["MARMENNILL_DIRTY_REUSE"] = "off"
      ws.dirty_read_view(main).maps.should be_empty
      expect_raises(LSP::Exception, "expired") do
        ws.dirty_read_mixed_read(main) do
          doc = ws.opened_documents[provider.to_s]
          doc.update_contents([{DirtyReadWorkspace::PROVIDER, nil}], version: doc.version?)
          Fiber.yield
        end
      end
    end
  ensure
    ENV["MARMENNILL_DIRTY_REUSE"] = old
  end

  it "does not reuse sites after read_file or reflected AST edits, while allowing unrelated backticks and non-line-sensitive macros" do
    with_dirty_read(%(puts {{ read_file(__DIR__ + "/provider.cr") }})) do |app, ws, main, provider|
      app.change(provider, "# changed\n" + DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).reason.should eq(:opaque_macro)
      app.hover(provider, "puts message", "message").should contain("String")
    end

    # Backtick version probes in live compiled sessions must not disable comment/shift reuse on files with getters.
    backtick_extra = <<-SRC
      BACKTICK_VER = {{ `echo 1.0`.stringify }}
      class Store
        getter extra_tag : Int32 = 7
      end
      SRC
    with_dirty_read(backtick_extra) do |app, ws, main, provider|
      app.change(provider, "# shifted comment\n" + DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).eligible?.should be_true
      app.hover(main, "sibling = store.foo", "sibling").should contain("Queue+ | Nil")
    end

    # Cross-file m.body macro reflection vetoes body edits in the reflected file while permitting pure comment shifts.
    reflect_extra = <<-'SRC'
      class Store
        macro finished
          {% if m = @type.methods.find(&.name.==("log")) %}
            def mirrored_log : Nil
              {{ m.body }}
            end
          {% end %}
        end
      end
      SRC
    with_dirty_read(reflect_extra) do |app, ws, main, provider|
      app.change(provider, "# comment only\n" + DirtyReadWorkspace::PROVIDER)
      ws.dirty_read_view(main).eligible?.should be_true
      app.change(provider, DirtyReadWorkspace::PROVIDER.sub(%("initial"), %("mutated")))
      ws.dirty_read_view(main).reason.should eq(:opaque_macro)
    end
  end
end

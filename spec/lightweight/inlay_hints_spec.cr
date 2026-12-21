require "spec"
require "../workspace_helpers"

private def hint_range(row = 0, col = 0, end_row = 9999, end_col = 0)
  LSP::Range.new(start: LSP::Position.new(line: row, character: col), end: LSP::Position.new(line: end_row, character: end_col))
end

private def inlay_hints(source, range = hint_range, *, prelude = false)
  document = Marmennill::TextDocument.new(URI.parse("file:///tmp/inlay.cr"), nil, source)
  Marmennill::Lightweight::InlayHints.new.hints(document, range) do |ast|
    index = Marmennill::Lightweight::Index.from_source(source, document.path, ast: ast).not_nil!
    secondary = Marmennill::Lightweight::PreludeIndex.available[0] if prelude
    Marmennill::Lightweight::InlayHints::Context.new(Marmennill::Lightweight::Query.new(index, secondary: secondary), document.path)
  end
end

private def compiled_inlay_hints(source)
  with_workspace_document(source) do |server, workspace, uri|
    workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
    workspace.inlay_hints(uri, hint_range)
  ensure
    workspace.shutdown
  end
end

describe Marmennill::Lightweight::InlayHints do
  it "places inferred types at the end of local names and labels positional literals" do
    hints = inlay_hints("def compute(active, count) : Int32; count; end\nx = compute(true, 42)\n")
    hints.map { |hint| {hint.label, hint.position.line, hint.position.character} }.should eq([
      {": Int32", 1, 1}, {"active:", 1, 12}, {"count:", 1, 18},
    ])
  end

  it "resolves call chains and inferred same-file results" do
    source = <<-CRYSTAL
      class Entry
        def name : String; "name"; end
      end
      def load_entry : Entry; Entry.new; end
      def size; 12; end
      entry = load_entry
      name = entry.name
      count = size
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Entry", ": String", ": Int32"])
  end

  it "abbreviates only two-arm nilable unions without adding a tooltip" do
    source = <<-CRYSTAL
      def entries : Array(String); ["item"]; end
      def maybe : String | Nil; nil; end
      def mixed : String | Int32 | Nil; nil; end
      def nested : Tuple(Array(Nil | UInt32), String | Int32 | Nil); end
      items = entries
      value = maybe
      other = mixed
      pair = nested
      CRYSTAL
    hints = inlay_hints(source)
    hints.map(&.label).should eq([": Array(String)", ": String?", ": String | Int32 | Nil", ": Tuple(Array(UInt32?), String | Int32 | Nil)"])
    hints.each do |hint|
      hint.tooltip.should be_nil
      JSON.parse(hint.to_json).as_h.has_key?("tooltip").should be_false
    end
  end

  it "shortens a Nil-first return from an implicit module method call" do
    source = <<-CRYSTAL
      module DB
        class Connection; end
        def self.maybe : Nil | DB::Connection; nil; end
        found = maybe
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Connection?"])
  end

  it "shortens enclosing paths throughout a type and retains the full spelling in the tooltip" do
    source = <<-CRYSTAL
      module A::B
        struct CursorToken; end
        class C
          struct Scope; end
          class Box(T); end
          def scope : A::B::C::Scope; end
          def scopes : Array(A::B::C::Scope); end
          def boxed : A::B::C::Box(A::B::C::Scope | Nil); end
          def token : A::B::CursorToken | Nil; end
          def owner : A::B::C; end
          def table : Hash(A::B::C::Scope, NamedTuple(item: Array(A::B::CursorToken | Nil))); end
          def run
            current = scope
            all = scopes
            box = boxed
            cursor = token
            parent = owner
            data = table
            explicit = A::B::C::Scope.new
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |hint| {hint.label, hint.tooltip} }.should eq([
      {": Scope", "A::B::C::Scope"},
      {": Array(Scope)", "Array(A::B::C::Scope)"},
      {": Box(Scope?)", "A::B::C::Box(A::B::C::Scope | Nil)"},
      {": CursorToken?", "A::B::CursorToken | Nil"},
      {": C", "A::B::C"},
      {": Hash(Scope, NamedTuple(item: Array(CursorToken?)))", "Hash(A::B::C::Scope, NamedTuple(item: Array(A::B::CursorToken | Nil)))"},
    ])
  end

  it "keeps shadowed paths distinct and tests nilability before shortening" do
    source = <<-CRYSTAL
      module Shadow
        class Item; end
        class Nil; end
        class Inner
          class Item; end
          def outer : Shadow::Item; end
          def local_nil : String | Shadow::Nil; end
          def root_nil : String | ::Nil; end
          def run
            item = outer
            local = local_nil
            root = root_nil
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |hint| {hint.label, hint.tooltip} }.should eq([
      {": Shadow::Item", nil},
      {": String | Shadow::Nil", nil},
      {": String?", nil},
    ])
  end

  it "preserves root qualification when a local declaration shadows a root type" do
    source = <<-CRYSTAL
      class Item; end
      class Pair::Entry; end
      module App
        class Item; end
        module Pair; end
        def union_items : App::Item | ::Item; end
        def tuple_items : Tuple(App::Item, ::Item); end
        def solo_root : ::Item; end
        def shadowed_head : Tuple(App::Item, ::Pair::Entry); end
        def run
          both = union_items
          pair = tuple_items
          root = solo_root
          nested = shadowed_head
        end
      end
      CRYSTAL
    inlay_hints(source).map { |hint| {hint.label, hint.tooltip} }.should eq([
      {": Item | ::Item", "App::Item | ::Item"},
      {": Tuple(Item, ::Item)", "Tuple(App::Item, ::Item)"},
      {": ::Item", nil},
      {": Tuple(Item, ::Pair::Entry)", "Tuple(App::Item, ::Pair::Entry)"},
    ])
  end

  it "does not shorten paths shadowed by generic type parameters or method forall variables" do
    source = <<-CRYSTAL
      class Outside::Payload; end
      module App
        class Payload; end
        class Token; end
        class Other; end
        class Box(Payload)
          def app_payload : App::Payload; end
          def outside_payload : Outside::Payload; end
          def triple : Tuple(App::Payload, App::Token, App::Other); end
          def with_forall(value : Token) forall Token
            local_payload = app_payload
            items = triple
            fn = -> { inner = triple }
          end
          class Nested
            def check(box : Box(Int32))
              nested_payload = box.app_payload
            end
          end
          class ::Outside
            def check(box : App::Box(Int32))
              reset = box.outside_payload
            end
          end
        end
        class Separate(Payload); end
        class Separate::Inner
          def check(box : App::Box(Int32))
            reopened = box.app_payload
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |hint| {hint.label, hint.tooltip} }.should eq([
      {": App::Payload", nil},
      {": Tuple(App::Payload, App::Token, Other)", "Tuple(App::Payload, App::Token, App::Other)"},
      {": Tuple(App::Payload, App::Token, Other)", "Tuple(App::Payload, App::Token, App::Other)"},
      {": App::Payload", nil},
      {": Payload", "Outside::Payload"},
      {": App::Payload", nil},
    ])
  end

  it "preserves shadowed roots in nested returns and calls on other generic instances" do
    source = <<-CRYSTAL
      class Payload; end
      class OtherBox(T)
        def get_root_payload : ::Payload; ::Payload.new; end
        def pair(arg : U) : Tuple(U, ::Payload) forall U; {arg, ::Payload.new}; end
        def value : T; T.new; end
      end
      module App
        class Payload; end
        def self.tuple_payloads : Tuple(App::Payload, ::Payload); {App::Payload.new, ::Payload.new}; end
        def self.array_root : Array(::Payload); [::Payload.new]; end
        def self.callback : Proc(::Payload, Array(::Payload | Nil)); ->(p : ::Payload) { [p] of ::Payload | Nil }; end
        def self.fields : NamedTuple(Payload: ::Payload, item: App::Payload); {Payload: ::Payload.new, item: App::Payload.new}; end
        def self.check_forall(other : OtherBox(Int32), local : OtherBox(Value), arg : Payload) forall Value, Payload
          t = App.tuple_payloads
          a = App.array_root
          e = other.get_root_payload
          f = App.callback
          n = App.fields
          v = local.value
          root = local.get_root_payload
          pair = other.pair(v)
        end
        class Box(Payload)
          def check
            t = App.tuple_payloads
          end
        end
      end
      App.check_forall(OtherBox(Int32).new, OtherBox(String).new, 1)
      App::Box(Int32).new.check
      CRYSTAL
    compiled_inlay_hints(source).select(&.kind.==(1)).map(&.label).should eq([
      ": Tuple(App::Payload, ::Payload)", ": Array(::Payload)", ": ::Payload",
      ": Proc(::Payload, Array(::Payload?))", ": NamedTuple(Payload: ::Payload, item: App::Payload)",
      ": String", ": ::Payload", ": Tuple(String, ::Payload)", ": Tuple(App::Payload, ::Payload)",
    ])
  end

  it "preserves multi-segment root paths under class and method type parameters" do
    source = <<-CRYSTAL
      module Payload
        class Item; end
      end
      class Provider
        def fetch_implicit : Payload::Item; Payload::Item.new; end
        def fetch_explicit : ::Payload::Item; ::Payload::Item.new; end
      end
      module App
        class Box(Payload)
          def run(p : Provider)
            x1 = p.fetch_implicit
            x2 = p.fetch_explicit
            x3 = [::Payload::Item.new].first
          end
        end
      end
      CRYSTAL
    [source, source.sub("Box(Payload)", "Box").sub("Provider)", "Provider, value : Payload) forall Payload")].each do |text|
      inlay_hints(text, prelude: true).map(&.label).should eq([
        ": ::Payload::Item", ": ::Payload::Item", ": ::Payload::Item",
      ])
    end
  end

  it "keeps paths qualified when a typed constant shadows the leaf" do
    ["Options", "private Options", "::DB::Worker::Options"].each do |target|
      source = <<-CRYSTAL
        module DB
          class Options; end
          class Worker
            #{target} : Int32 = 1
            def run
              found = [DB::Options.new].first
            end
          end
        end
        CRYSTAL
      inlay_hints(source, prelude: true).map { |h| {h.label, h.tooltip} }.should eq([{": DB::Options", nil}]), target
    end
  end

  it "checks inherited types, included aliases and enums before shortening" do
    source = <<-CRYSTAL
      class Item; end
      module App
        class Item; end
        class Options; end
        class Config; end
        class Base
          class Item; end
        end
        module Settings
          alias Options = String
        end
        class Worker < Base
          include Settings
          enum Config
            Default
          end
          def pair : Tuple(App::Item, ::Item); end
          def settings : Tuple(App::Options, App::Config); end
          def run
            items = pair
            values = settings
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Tuple(App::Item, ::Item)", ": Tuple(App::Options, App::Config)"])
  end

  it "keeps unbound Cache parameters bare through local copies and blocks" do
    source = <<-CRYSTAL
      module App
        class Value; end
        class Cache(Key, Value)
          def run(v : Value)
            v1 = v
            v2 = v1
            arr = [] of Value
            copy_arr = arr
            elem = [v].first
            [v].each do |item|
              copied = item
            end
          end
        end
      end
      x = App::Value.new
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([
      ": Value", ": Value", ": Array(Value)", ": Value", ": Value", ": Value",
    ])
  end

  it "keeps unbound parameters on zero-argument calls in a reopened generic" do
    source = <<-CRYSTAL
      class Payload; end
      module App
        class Payload; end
        class Box(Payload)
          getter stored : Payload
          def initialize(@stored : Payload); end
          def get_stored : Payload; @stored; end
        end
        class Box
          def extra
            zero_arg = get_stored
            explicit_zero = self.get_stored
            getter_val = stored
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Payload"] * 3)
  end

  it "resolves named tuple return fields and typed constants without a prelude" do
    source = <<-CRYSTAL
      struct Item; end
      module App
        struct Item; end
        C_NAMED : NamedTuple(a: Item, b: ::Item) = {a: Item.new, b: ::Item.new}
        C_NIL : Item? = Item.new
        C_UNION : Item | String = Item.new
        def self.get_named : NamedTuple(a: Item, b: ::Item); C_NAMED; end
        def self.get_short : {a: Item, b: ::Item}; C_NAMED; end
        def self.run
          n1 = get_named
          n2 = get_short
          v_named = C_NAMED
          v_nil = C_NIL
          v_union = C_UNION
        end
      end
      CRYSTAL
    named = {": NamedTuple(a: Item, b: ::Item)", "NamedTuple(a: App::Item, b: ::Item)"}
    inlay_hints(source).map { |h| {h.label, h.tooltip} }.should eq([
      named, named, named, {": Item?", "App::Item | Nil"}, {": Item | String", "App::Item | String"},
    ])
  end

  it "uses compiled types for union constants regardless of declaration file or scope" do
    other = <<-CRYSTAL
      module ConstCase
        struct Item; end
        OTHER_UNION : Item | String = Item.new
        OTHER_NIL : Item? = Item.new
      end
      CRYSTAL
    source = <<-CRYSTAL
      require "./other"
      TOP_UNION : ConstCase::Item | String = ConstCase::Item.new
      module ConstCase
        SAME_UNION : Item | String = Item.new
        SAME_NIL : Item? = Item.new
        def self.run
          a = SAME_UNION
          b = SAME_NIL
          c = OTHER_UNION
          d = OTHER_NIL
          e = TOP_UNION
          f = [SAME_UNION].first
        end
      end
      ConstCase.run
      CRYSTAL
    with_workspace_document(source) do |server, workspace, uri|
      File.write(File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "other.cr"), other)
      workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
      hints = workspace.inlay_hints(uri, hint_range)
      hints.map { |h| {h.label, h.tooltip} }.should eq([{": Item", "ConstCase::Item"}] * 6)
    ensure
      workspace.shutdown
    end
  end

  it "keeps unbound class and forall parameters bare when they shadow an enclosing type" do
    source = <<-CRYSTAL
      module App
        class Payload; end
        class Box(Payload)
          getter stored : Payload
          def initialize(@stored : Payload); end
          def app_payload : App::Payload; App::Payload.new; end
          def run(arg : Payload)
            local_app = app_payload
            from_arg = arg
            from_ivar = @stored
            from_getter = stored
            wrapped = [arg]
          end
        end
        def self.generic_fn(v : Payload) forall Payload
          copy = v
          arr = [v]
        end
      end
      CRYSTAL
    [source, "class Payload; end\n#{source}"].each do |text|
      inlay_hints(text).map(&.label).should eq([
        ": App::Payload", ": Payload", ": Payload", ": Payload", ": Array(Payload)", ": Payload", ": Array(Payload)",
      ])
    end
  end

  it "keeps unbound generic variables in calls, fields and typed collections" do
    source = <<-CRYSTAL
      class MyCache(Key, Value)
        @val : Value
        getter stored : Value
        def initialize(@val : Value, @stored : Value); end
        def get_val : Value; @val; end
        def run(arg : Value)
          from_arg = arg
          from_call = get_val
          from_self = self.get_val
          from_field = @val
          from_getter = stored
          arr = [] of Value
          from_arr = arr
        end
      end
      def caller_forall(v : Value) forall Value
        arr = [] of Value
        from_forall_arr = arr
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([
      ": Value", ": Value", ": Value", ": Value", ": Value", ": Array(Value)",
      ": Array(Value)",
    ])
  end

  it "preserves generic parameters in inherited methods, self returns and yielded values" do
    source = <<-CRYSTAL
      class MyCollection(Value)
        include Enumerable(Value)
        def initialize(@item : Value); end
        def each(& : Value ->); yield @item; end
        def me : self; self; end
        def check_uninstantiated
          first_val = first
          self_copy = me
          each do |elem|
            elem
          end
        end
      end
      class BaseBox(T)
        def get : T; end
      end
      class SubBox(Value) < BaseBox(Value)
        def check
          inherited = get
        end
      end
      module App
        record GenRec(Value), item : Value do
          def me : self; self; end
          def check
            copy = me
          end
        end
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map { |h| {h.label, h.tooltip} }.should eq([
      {": Value", nil}, {": MyCollection(Value)", nil}, {": Value", nil}, {": Value", nil},
      {": GenRec(Value)", "App::GenRec(Value)"},
    ])
  end

  it "keeps forall names distinct from local and global paths inside procs and collections" do
    source = <<-CRYSTAL
      class Token; end
      module P2
        class Token; end
        def self.check(v : T) forall T
          callback = ->(v : T) do
            result = [{v, P2::Token.new, ::Token.new}].first
            result
          end
        end
      end
      def check(v : Value) forall Value
        table = {} of String => Value
        copy = table
        mapped = [v].map { |elem| elem }
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([
      ": Proc(T, Tuple(T, Token, ::Token))", ": Tuple(T, Token, ::Token)",
      ": Hash(String, Value)", ": Array(Value)", ": Value",
    ])
  end

  it "resolves relative and global multi-segment headers across generic reopenings" do
    source = <<-CRYSTAL
      module Outer
        module Middle; end
        struct Payload; end
        class Middle::Inner(Payload)
          class Item; end
          def fetch_item : Item; Item.new; end
        end
        class Middle::Inner
          def fetch_payload : Outer::Payload; Outer::Payload.new; end
          def run
            it = fetch_item
            pl = fetch_payload
          end
        end
        class ::Middle::Inner
          class Other; end
          def fetch : Other; Other.new; end
          def run
            global_item = fetch
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |h| {h.label, h.tooltip} }.should eq([
      {": Item", "Outer::Middle::Inner::Item"}, {": Outer::Payload", nil}, {": Other", "Middle::Inner::Other"},
    ])
  end

  it "limits forall variables to the method that declares them" do
    source = <<-CRYSTAL
      module Storage(Key)
        class Payload; end
        def lookup : Array(Key); end
        def non_generic : Storage::Payload; end
        def run(v : Payload) forall Payload
          own = lookup
          plain = non_generic
          keys = [] of Key
          copy = keys
        end
        def other
          local = non_generic
        end
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Array(Key)", ": Storage::Payload", ": Array(Key)", ": Payload"])
  end

  it "uses indexed parameters when a generic receiver is reopened in another file" do
    library = <<-CRYSTAL
      class Payload
        def fetch : String; "root"; end
      end
      class App::Box(Payload)
        getter stored : Payload
        @items : Array(Payload)
        def id_param(x : Payload) : Payload; x; end
      end
      CRYSTAL
    source = <<-CRYSTAL
      class App::Box
        def extra(p : Payload)
          copy_p = p
          guessed = p.fetch
          b = id_param(p)
          explicit = self.id_param(p)
          value = stored
          field = @stored
          items = @items
        end
      end
      CRYSTAL
    document = Marmennill::TextDocument.new(URI.parse("file:///tmp/main.cr"), nil, source)
    hints = Marmennill::Lightweight::InlayHints.new.hints(document, hint_range) do |ast|
      index = Marmennill::Lightweight::Index.from_source(source, document.path, ast: ast).not_nil!
      secondary = Marmennill::Lightweight::Index.from_source(library, "/tmp/box.cr")
      Marmennill::Lightweight::InlayHints::Context.new(Marmennill::Lightweight::Query.new(index, secondary: secondary), document.path)
    end
    hints.map(&.label).should eq([": Payload"] * 5 + [": Array(Payload)"])
  end

  it "keeps a reopened class parameter unbound until its method is specialized" do
    source = <<-CRYSTAL
      class Payload
        def fetch : String; "root"; end
      end
      class Actual
        def fetch : Int32; 42; end
      end
      module App
        class Payload
          def fetch : Symbol; :app; end
        end
        class Box(Payload)
          def initialize(@x : Payload); end
        end
        class Box
          def extra(p : Payload)
            copy_p = p
            guessed = p.fetch
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |h| {h.label, h.tooltip} }.should eq([{": Payload", nil}])
    specialized = source + "\nApp::Box(Actual).new(Actual.new).extra(Actual.new)"
    compiled_inlay_hints(specialized).map(&.label).should eq([": Actual", ": Int32"])
  end

  it "indexes a blockless generic record for its reopening and getter" do
    source = <<-CRYSTAL
      module App
        struct Payload; end
        record Box(Payload), item : Payload
        struct Box
          def check
            found = [App::Payload.new].first
            got = item
            iv = @item
            {found, got, iv}
          end
        end
      end
      b = App::Box(Int32).new(7)
      v = b.item
      CRYSTAL
    expected = [
      {": App::Payload", nil}, {": Payload", nil}, {": Payload", nil}, {"item:", nil}, {": Int32", nil},
    ]
    inlay_hints(source, prelude: true).map { |h| {h.label, h.tooltip} }.should eq(expected)
    with_workspace_document(source) do |_, workspace, uri|
      workspace.inlay_hints(uri, hint_range).map { |h| {h.label, h.tooltip} }.should eq(expected)
    ensure
      workspace.shutdown
    end
  end

  it "respects shadowed names, global paths and type parameters inside record bodies" do
    source = <<-CRYSTAL
      module DB
        struct Options; end
        record Worker, id : Int32 do
          struct Options; end
          def fetch_db_options : DB::Options; DB::Options.new; end
          def run
            db_opt = fetch_db_options
          end
        end
        record ::OutsideRecord, id : Int32 do
          def fetch_db : DB::Options; DB::Options.new; end
          def run
            out_opt = fetch_db
          end
        end
      end
      module App
        struct Payload; end
        record Box(Payload), val : Payload do
          def fetch_app_payload : App::Payload; App::Payload.new; end
          def run
            p_app = fetch_app_payload
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map { |h| {h.label, h.tooltip} }.should eq([
      {": DB::Options", nil}, {": DB::Options", nil}, {": App::Payload", nil},
    ])
  end

  it "inherits and restores type parameters across nested records and reopenings" do
    source = <<-CRYSTAL
      module App
        struct Payload; end
        struct Token; end
        record Box(Payload), val : Payload do
          record Pair(T, Token), one : T, two : Token do
            def both : Tuple(App::Payload, App::Token); end
            def run
              pair = both
            end
          end
          def fetch : App::Token; end
          def run
            restored = fetch
          end
        end
        struct Box
          def extra : App::Payload; end
          def check
            reopened = extra
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Tuple(App::Payload, App::Token)", ": Token", ": App::Payload"])
  end

  it "uses each reopening's own parameter names" do
    source = <<-CRYSTAL
      module App
        struct Payload; end
        struct Token; end
        class Box(Payload)
          def get_payload : App::Payload; App::Payload.new; end
          def first_check
            p = get_payload
          end
        end
        class Box(Token)
          def get_token : App::Token; App::Token.new; end
          def second_check
            t = get_token
          end
        end
      end
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": App::Payload", ": App::Token"])
  end

  it "recovers type parameters on reopened classes, structs and modules" do
    %w(class struct module).each do |kind|
      source = <<-CRYSTAL
        module App
          struct Payload; end
          #{kind} Box(Payload); end
          #{kind} Box
            def run
              found = [App::Payload.new].first
              proof : Payload = 1
              found
            end
          end
        end
        CRYSTAL
      inlay_hints(source, prelude: true).map { |h| {h.label, h.tooltip} }.should eq([{": App::Payload", nil}])
    end
  end

  it "narrows shadowed roots in both branches of is_a? and case" do
    source = <<-CRYSTAL
      class Payload
        def greet : String; "hello"; end
      end
      module App
        class Payload; end
        def self.either(flag : Bool) : ::Payload | String
          flag ? ::Payload.new : "hi"
        end
        class Box(Payload)
          def check(flag : Bool)
            x = App.either(flag)
            if x.is_a?(::Payload)
              y_isa = x
              m_isa = x.greet
            else
              z_isa = x
            end
            case x
            when ::Payload
              y_case = x
            else
              z_case = x
            end
          end
        end
      end
      App::Box(Int32).new.check(true)
      CRYSTAL
    hints = compiled_inlay_hints(source).select(&.kind.==(1))
    hints.map(&.label).should eq([
      ": ::Payload | String", ": ::Payload", ": String", ": String", ": ::Payload", ": String",
    ])
  end

  {"class", "forall"}.each do |scope|
    it "keeps root types in literals, block results and generic calls under a #{scope} parameter" do
      body = <<-CRYSTAL
        root = [::Payload.new]
        g1 = root.first.greet
        arr = [] of ::Payload
        copy = arr
        g2 = copy.first.greet
        h = {} of String => ::Payload
        copy_h = h
        tup = [{App::Payload.new, ::Payload.new}].first
        mapped = [1].map { ::Payload.new }
        echoed = id(::Payload.new)
        g3 = echoed.greet
        mixed = [v, ::Payload.new]
        left, right = tup
        second = right
        g4 = second.greet
        CRYSTAL
      source = <<-CRYSTAL
        class Payload
          def greet : String; "root"; end
        end
        module App
          class Payload; end
          class Box(Payload)
            def id(x : U) : U forall U; x; end
            def run(v : Payload)
              #{body}
            end
          end
        end
        CRYSTAL
      if scope == "forall"
        source = source.sub("Box(Payload)", "Box").sub("def id", "def self.id")
          .sub("def run(v : Payload)", "def self.run(v : Payload) forall Payload")
      end
      inlay_hints(source, prelude: true).select(&.kind.==(1)).map(&.label).should eq([
        ": Array(::Payload)", ": String", ": Array(::Payload)", ": String", ": Hash(String, ::Payload)",
        ": Tuple(App::Payload, ::Payload)", ": Array(::Payload)", ": ::Payload", ": String",
        ": Array(Payload | ::Payload)", ": ::Payload", ": String",
      ])
    end
  end

  it "excludes only the root arm when a union also contains the unbound parameter" do
    source = <<-CRYSTAL
      class Payload; end
      module App
        class Payload; end
        def self.root_only : ::Payload; ::Payload.new; end
        class Box(Payload)
          def check(v : Payload, f1 : Bool, f2 : Bool)
            tri = f1 ? v : (f2 ? App.root_only : "hi")
            if tri.is_a?(::Payload)
              isa_pos = tri
            else
              isa_neg = tri
            end
            case tri
            when ::Payload
              case_pos = tri
            else
              case_neg = tri
            end
            mix = f1 ? v : App.root_only
            unless mix.is_a?(::Payload)
              other = mix
            end
            case mix
            when ::Payload
              concrete = mix
            else
              generic = mix
            end
          end
        end
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([
      ": Payload | ::Payload | String", ": ::Payload", ": Payload | String", ": ::Payload", ": Payload | String",
      ": Payload | ::Payload", ": Payload", ": ::Payload", ": Payload",
    ])
  end

  {"Box(T)" => "Box(Payload)", "Box(Payload)" => "Box"}.each do |before, after|
    it "uses unsaved changes from #{before} to #{after} in a reopened class" do
      source = <<-CRYSTAL
        require "./types"
        module App
          class Box
            def run
              x = fetch
              found = [App::Payload.new].first
            end
          end
        end
        CRYSTAL
      types = <<-CRYSTAL
        module App
          struct Payload; end
          class #{before}
            def fetch : App::Payload; App::Payload.new; end
          end
        end
        CRYSTAL
      with_workspace_document(source) do |server, workspace, uri|
        path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "types.cr")
        File.write(path, types)
        other = Marmennill::Utils.path_to_uri(path)
        open_diagnostics_document(server, workspace, other, types)
        [before, after].each_with_index do |name, i|
          change_diagnostics_document(server, workspace, other, types.sub(before, after), 2) if i == 1
          expected = name == "Box(Payload)" ? {": App::Payload", nil} : {": Payload", "App::Payload"}
          workspace.inlay_hints(uri, hint_range).map { |h| {h.label, h.tooltip} }.should eq([expected, expected])
        end
      ensure
        workspace.shutdown
      end
    end
  end

  {"lightweight", "dirty", "copied proc"}.each do |mode|
    it "narrows shadowed roots in both branches of is_a? and case (#{mode})" do
      source = <<-CRYSTAL
        class Payload
          def greet : String; "hello"; end
        end
        module App
          class Payload; end
          def self.root_only : ::Payload; ::Payload.new; end
          class Box(Payload)
            def check(flag : Bool)
              placeholder = 1
            end
          end
        end
        CRYSTAL
      source += "\nApp::Box(Int32).new.check(true)" if mode == "dirty"
      body = <<-CRYSTAL
        x = flag ? App.root_only : "hi"
        if x.is_a?(::Payload)
          y_isa = x
          m_isa = x.greet
        else
          z_isa = x
          u_isa = x.upcase
          d_isa = u_isa.downcase
        end
        case x
        when ::Payload
          y_case = x
          m_case = x.greet
        else
          z_case = x
          u_case = x.upcase
          d_case = u_case.downcase
        end
        CRYSTAL
      if mode == "copied proc"
        body = "direct = ->(p : ::Payload) { p }\ncopy = direct\n" + body.sub("App.root_only", "copy.call(::Payload.new)")
      end
      changed = source.sub("placeholder = 1", body)
      with_workspace_document(mode == "dirty" ? source : changed) do |server, workspace, uri|
        if mode == "dirty"
          workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
          change_diagnostics_document(server, workspace, uri.to_s, changed, 2)
        end
        hints = workspace.inlay_hints(uri, hint_range).select(&.kind.==(1))
        branch = [": ::Payload", ": String", ": String", ": String", ": String"]
        procs = mode == "copied proc" ? [": Proc(::Payload, ::Payload)"] * 2 : [] of String
        hints.map(&.label).should eq(procs + [": ::Payload | String"] + branch + branch)
        changed.lines.each_with_index do |line, row|
          next unless col = line.index("downcase")
          pos = LSP::Position.new(line: row, character: col)
          hover = workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value
          hover.should contain("String")
          hover.should contain("downcase")
          defs = workspace.definitions(server, uri, pos).as(Array(LSP::Location))
          defs.map(&.uri.ends_with?("/string.cr")).should eq([true])
        end
      ensure
        workspace.shutdown
      end
    end
  end

  it "keeps shadowed roots in compound and implicit method returns before compilation" do
    source = <<-CRYSTAL
      class Payload
        def greet : String; "hello"; end
      end
      class RootProvider
        def self.implicit_root : Payload; Payload.new; end
      end
      module App
        class Payload; end
        def self.either_root(flag : Bool) : ::Payload | String; flag ? ::Payload.new : "hi"; end
        def self.maybe_root : ::Payload?; ::Payload.new; end
        def self.array_root : Array(::Payload); [::Payload.new]; end
        class Box(Payload)
          def passthrough(v : Payload) : Payload; v; end
          def check(flag : Bool, v : Payload)
            local = passthrough(v)
            unknown = local.greet
            eu = App.either_root(flag)
            mn = App.maybe_root
            ar = App.array_root
            ag = ar.first.greet
            imp = RootProvider.implicit_root
            ig = imp.greet
          end
        end
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([
      ": Payload", ": ::Payload | String", ": ::Payload?", ": Array(::Payload)", ": String", ": ::Payload", ": String",
    ])
  end

  it "resolves references, definitions and hints for a shadowed virtual block receiver" do
    source = <<-CRYSTAL
      abstract class BasePayload
        abstract def process(tag : String, count : Int32) : ::Payload
      end
      class Payload < BasePayload
        def process(tag : String, count : Int32) : ::Payload; ::Payload.new; end
      end
      module App
        class BasePayload; end
        class Payload; end
        def self.get_arr : Array(::BasePayload); [::Payload.new] of ::BasePayload; end
        class Box(BasePayload, Payload)
          def run
            arr = App.get_arr
            mapped = arr.map { |el| el.process("c", 3) }
            mapped
          end
        end
      end
      App::Box(Int32, Int32).new.run
      CRYSTAL
    uri = URI.parse("file:///tmp/inlay.cr")
    index = Marmennill::Lightweight::Index.from_source(source, uri.path).not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: Marmennill::Lightweight::PreludeIndex.available[0])
    refs = Marmennill::Lightweight::References.references(source, uri, 1, source.lines[1].index!("process"), query, nil)
    refs.map(&.range.start.line).should eq([1, 4, 13])
    defs = Marmennill::Lightweight::Definitions.definitions(source, uri, 13, source.lines[13].index!("process"), query)
    defs.try(&.map(&.range.start.line)).should eq([4])
    hints = compiled_inlay_hints(source).select { |h| h.position.line == 13 && h.kind == 1 }
    hints.map(&.label).should eq([": Array(::Payload)", ": ::BasePayload"])
  end

  it "qualifies a generic root in both the label and the expanded tooltip" do
    source = <<-CRYSTAL
      class RootGen(T); end
      module App
        class Payload; end
        class Container(RootGen)
          def fetch_gen : ::RootGen(App::Payload)
            ::RootGen(App::Payload).new
          end
          def check_gen
            g1 = [fetch_gen].first
            g1
          end
        end
      end
      App::Container(Int32).new.check_gen
      CRYSTAL
    hints = inlay_hints(source, prelude: true)
    hints.map { |h| {h.label, h.tooltip} }.should eq([{": ::RootGen(Payload)", "::RootGen(App::Payload)"}])
  end

  it "qualifies a root instance read through a constant in a generic scope" do
    source = <<-CRYSTAL
      class Payload; end
      ROOT_PAYLOAD = ::Payload.new
      module App
        class Payload; end
        class Box(Payload)
          def check
            c1 = [ROOT_PAYLOAD].first
            c1
          end
        end
      end
      App::Box(Int32).new.check
      CRYSTAL
    compiled_inlay_hints(source).map(&.label).should eq([": ::Payload"])
  end

  it "keeps compiled constant types rooted when editing a different file" do
    constants = <<-CRYSTAL
      struct Item
        def common_m : Int32; 1; end
      end
      module App
        struct Item
          def common_m : String; "app"; end
        end
        UNTYPED_ROOT = ::Item.new
        TYPED_ROOT : ::Item = ::Item.new
        C_NAMED : NamedTuple(a: Item, b: ::Item) = {a: Item.new, b: ::Item.new}
      end
      CRYSTAL
    source = <<-CRYSTAL
      require "./constants"
      module App
        def self.run
          r1 = UNTYPED_ROOT.common_m
          r2 = TYPED_ROOT.common_m
          r3 = C_NAMED[:b].common_m
          v1 = UNTYPED_ROOT
          v2 = TYPED_ROOT
          v3 = C_NAMED
        end
      end
      App.run
      CRYSTAL
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "constants.cr")
      File.write(path, constants)
      workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
      compiled = workspace.projects.first.snapshot.not_nil!.index
      overlay = Marmennill::Lightweight::Index.from_source("module App; UNTYPED_ROOT = Item.new; end", path).not_nil!
      query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.new, secondary: compiled)
      query.constant_types("App::UNTYPED_ROOT").should eq(["Item"])
      query = Marmennill::Lightweight::Query.new(compiled, overlay: overlay)
      query.constant_types("App::UNTYPED_ROOT").should eq(["App::Item"])
      changed = source.sub("def self.run", "def self.helper; 0; end\n  def self.run")
      change_diagnostics_document(server, workspace, uri.to_s, changed, 2)
      hints = workspace.inlay_hints(uri, hint_range).select(&.kind.==(1))
      hints.map(&.label).should eq([
        ": Int32", ": Int32", ": Int32", ": ::Item", ": ::Item", ": NamedTuple(a: Item, b: ::Item)",
      ])
      hints.last.tooltip.should eq("NamedTuple(a: App::Item, b: ::Item)")
      ["Int32", "Int32", "Int32", "Item", "Item", "NamedTuple(a: App::Item, b: Item)"].each_with_index do |type, i|
        row = 4 + i
        pos = LSP::Position.new(line: row, character: 4)
        workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.should contain(" : #{type}\n")
        col = i < 3 ? changed.lines[row].index!("common_m") : changed.lines[row].index!(" = ") + 3
        token = LSP::Position.new(line: row, character: col)
        hover = workspace.hover(server, uri, token).not_nil!.contents.as(LSP::MarkupContent).value
        if i < 3
          hover.should match(/\n(?:# )?Item(?=[#\n])/)
          hover.should contain("common_m() : Int32")
        else
          hover.should contain("\n#{type}\n")
        end
        targets = workspace.definitions(server, uri, token).as(Array(LSP::Location))
        targets.map { |t| {t.uri, t.range.start.line} }.should eq([{Marmennill::Utils.path_to_uri(path), i < 3 ? 1 : i + 4}])
      end
    ensure
      workspace.shutdown
    end
  end

  {
    "Box(Symbol)"         => {"class Box(Item)\n  def check(own : Item)", "end\nend", "App::Box(Symbol).new.check(:ok)"},
    "UnboundBox"          => {"class UnboundBox(Item)\n  def check(own : Item)", "end\nend", ""},
    "forall Item"         => {"def self.check(own : Item) forall Item", "end", "App.check(:ok)"},
    "unbound forall Item" => {"def self.check(own : Item) forall Item", "end", ""},
  }.each do |scope, parts|
    constants = <<-CRYSTAL
      struct Item
        def greet : String; "root"; end
      end
      module App
        struct Item
          def greet : Int32; 42; end
        end
        UNTYPED_ROOT = ::Item.new
        TYPED_ROOT : ::Item = ::Item.new
        C_TUPLE : Tuple(Item, ::Item) = {Item.new, ::Item.new}
        C_NAMED : NamedTuple(a: Item, b: ::Item) = {a: Item.new, b: ::Item.new}
        C_KEY : NamedTuple(Item: App::Item, b: ::Item) = {Item: App::Item.new, b: ::Item.new}
      end
      CRYSTAL
    header, footer, invocation = parts
    source = <<-CRYSTAL
      require "./constants"
      used = {App::UNTYPED_ROOT, App::TYPED_ROOT, App::C_TUPLE, App::C_NAMED, App::C_KEY}
      module App
        #{header}
          own
        #{footer}
      end
      #{invocation}
      CRYSTAL
    body = <<-CRYSTAL
      u = UNTYPED_ROOT
      t = TYPED_ROOT
      left, right = C_TUPLE
      cr = right
      nb = C_NAMED[:b]
      cl = left
      na = C_NAMED[:a]
      gu = u.greet
      gt = t.greet
      gr = right.greet
      gnb = nb.greet
      direct = C_NAMED[:b].greet
      ck = C_KEY
      ck_item = C_KEY[:Item]
      ck_item_g = ck_item.greet
      ck_b = C_KEY[:b]
      ck_b_g = ck_b.greet
      CRYSTAL
    {"compiled", "lightweight", "same-file", "overlay"}.each do |mode|
      it "preserves constant roots and named tuple keys in #{scope} (#{mode})" do
        initial = mode == "same-file" ? source.sub(%(require "./constants"), constants) : source
        with_workspace_document(initial) do |server, workspace, uri|
          path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "constants.cr")
          File.write(path, constants) unless mode == "same-file"
          unless mode == "lightweight"
            workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
          end
          if mode == "overlay"
            other = Marmennill::Utils.path_to_uri(path)
            open_diagnostics_document(server, workspace, other, constants)
            change_diagnostics_document(server, workspace, other, constants.sub("42", "43"), 2)
          end
          changed = initial.sub("    own", "#{body}\n    own")
          change_diagnostics_document(server, workspace, uri.to_s, changed, 2)
          start = changed.lines.index!("u = UNTYPED_ROOT")
          hints = workspace.inlay_hints(uri, hint_range(start)).select(&.kind.==(1))
          expected = [
            "::Item", "::Item", "::Item", "::Item", "App::Item", "App::Item",
            "String", "String", "String", "String", "String",
            "NamedTuple(Item: App::Item, b: ::Item)", "App::Item", "Int32", "::Item", "String",
          ]
          hints.map(&.label).should eq(expected.map { |type| ": #{type}" })
          hints.zip(expected).each do |hint, type|
            row = hint.position.line
            line = changed.lines[row]
            name = line.partition(" = ").first
            pos = LSP::Position.new(line: row, character: 0)
            workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value.should contain("#{name} : #{type}\n")
            if col = line.index("greet")
              token = LSP::Position.new(line: row, character: col)
              hover = workspace.hover(server, uri, token).not_nil!.contents.as(LSP::MarkupContent).value
              hover.should contain("greet() : #{type}")
              if type == "Int32"
                hover.should contain("App::Item")
              elsif mode == "compiled"
                hover.should match(/\n(?:# )?::Item(?=[#\n])/)
              end
            end
          end
        ensure
          workspace.shutdown
        end
      end
    end
  end

  it "specializes named tuple values without replacing matching field keys" do
    type = "NamedTuple(Item: Item, b: App::Item, c: Item::Nested)"
    Marmennill::Lightweight::TypeUtils.substitute_generic_params(type, {"Item" => "Symbol"}).should eq(
      "NamedTuple(Item: Symbol, b: App::Item, c: Symbol::Nested)")
  end

  it "keeps constant values distinct from a generic class parameter through specialization and edits" do
    source = <<-CRYSTAL
      struct Item
        def greet : String; "hello"; end
      end
      struct Actual
        def greet : Int32; 42; end
      end
      class MyBox(Item)
        ROOT_TYPED : ::Item = ::Item.new
        ROOT_UNTYPED = ::Item.new
        ROOT_ARR : Array(::Item) = [::Item.new]
        ROOT_TUP : Tuple(Int32, ::Item) = {1, ::Item.new}
        def check(own : Item)
          rt = ROOT_TYPED
          rtg = rt.greet
          ru = ROOT_UNTYPED
          rug = ru.greet
          ra = ROOT_ARR.first
          rag = ra.greet
          _, tup_r = ROOT_TUP
          tr = tup_r
          trg = tup_r.greet
          {rt, rtg, ru, rug, ra, rag, tr, trg, own}
        end
      end
      module App
        class Item
          def greet : Bool; true; end
        end
        class MyBox(Item)
          LOCAL_CONST = App::Item.new
          ROOT_CONST = ::Item.new
          def check(own : Item)
            local = LOCAL_CONST
            lg = local.greet
            root = ROOT_CONST
            rg = root.greet
            {local, lg, root, rg, own}
          end
        end
      end
      CRYSTAL
    expected = [": ::Item", ": String"] * 4 + [": App::Item", ": Bool", ": ::Item", ": String"]
    specialized = source + "\nMyBox(Actual).new.check(Actual.new)\nApp::MyBox(Actual).new.check(Actual.new)"
    inlay_hints(source, prelude: true).map(&.label).should eq(expected)
    with_workspace_document(specialized) do |server, workspace, uri|
      check = ->(text : String) {
        hints = workspace.inlay_hints(uri, hint_range).select(&.kind.==(1))
        hints.map(&.label).should eq(expected)
        hints.zip(expected).each do |hint, label|
          row = hint.position.line
          line = text.lines[row]
          name = line.partition(" = ").first.strip
          pos = LSP::Position.new(line: row, character: line.index!(name))
          hover = workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value
          hover.should contain("#{name} #{label}\n")
        end
      }
      check.call(specialized)
      workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
      check.call(specialized)
      changed = specialized.gsub(/\b(rt|ru|ra|tr|local|root)\b/) { |name| "#{name}2" }
      change_diagnostics_document(server, workspace, uri.to_s, changed, 2)
      check.call(changed)
    ensure
      workspace.shutdown
    end
  end

  it "resolves bare constant initializers in the enclosing module in a source overlay" do
    constants = <<-CRYSTAL
      struct Item; end
      module App
        class Item; end
        class MyBox(Item)
          LOCAL_CONST = ::Item.new
          ROOT_CONST = ::Item.new
        end
      end
      CRYSTAL
    source = <<-CRYSTAL
      require "./constants"
      module App
        class MyBox(Item)
          def check
            local = LOCAL_CONST
            root = ROOT_CONST
          end
        end
      end
      App::MyBox(Symbol).new.check
      CRYSTAL
    edited = constants.sub("LOCAL_CONST = ::Item.new", "LOCAL_CONST = Item.new")
    expected = [": App::Item", ": ::Item"]
    inlay_hints(source.sub(%(require "./constants"), edited)).map(&.label).should eq(expected)
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "constants.cr")
      File.write(path, constants)
      workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
      workspace.inlay_hints(uri, hint_range).map(&.label).should eq([": ::Item", ": ::Item"])
      other = Marmennill::Utils.path_to_uri(path)
      open_diagnostics_document(server, workspace, other, constants)
      change_diagnostics_document(server, workspace, other, edited, 2)
      workspace.inlay_hints(uri, hint_range).map(&.label).should eq(expected)
    ensure
      workspace.shutdown
    end
  end

  it "keeps explicit roots distinct from lexical types in clean and dirty generic scopes" do
    body = <<-CRYSTAL
      def extra(r : ::Payload, a : Array(::Payload), own : App::Payload)
        root = r
        fetched = [App.fetch_root].first
        array = a
        arr = [] of ::Payload
        copy = arr
        h = {} of String => ::Payload
        table = h
        fn = ->(p : ::Payload) { p }
        param = own
        wrapped = [own]
      end
      CRYSTAL
    {
      "App::Box(Int32)"  => "class Box\n#{body}\nend",
      "App::Box::Inner"  => "class Box\nclass Inner\n#{body}\nend\nend",
      "App::Box::Nested" => "class Box(Payload)\nclass Nested\n#{body}\nend\nend",
    }.each do |receiver, methods|
      text = <<-CRYSTAL
        class Payload; end
        module App
          class Payload; end
          def self.fetch_root : ::Payload; ::Payload.new; end
          class Box(Payload)
            def unused(value : Payload)
              bare = value
            end
          end
          #{methods}
        end
        #{receiver}.new.extra(::Payload.new, [] of ::Payload, App::Payload.new)
        CRYSTAL
      with_workspace_document(text) do |server, workspace, uri|
        workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
        changed = text.gsub(/\b(root|fetched|array|copy|table|fn)\b/) { |name| "#{name}2" }
        2.times do |i|
          change_diagnostics_document(server, workspace, uri.to_s, changed, 2) if i == 1
          workspace.inlay_hints(uri, hint_range).select(&.kind.==(1)).map(&.label).should eq([
            ": Payload", ": ::Payload", ": ::Payload", ": Array(::Payload)", ": Array(::Payload)",
            ": Hash(String, ::Payload)", ": Proc(::Payload, ::Payload)", ": App::Payload", ": Array(App::Payload)",
          ])
        end
      ensure
        workspace.shutdown
      end
    end
  end

  it "does not dispatch on a root type named like an unbound receiver" do
    source = <<-CRYSTAL
      class Payload
        def fetch : String; "root"; end
      end
      class Actual
        def fetch : Int32; 42; end
      end
      module App
        class Payload; end
        class Box(Payload)
          def run(v : Payload)
            guessed = v.fetch
          end
        end
      end
      CRYSTAL
    inlay_hints(source).should be_empty
    specialized = source + "\nApp::Box(Actual).new.run(Actual.new)"
    compiled_inlay_hints(specialized).map(&.label).should eq([": Int32"])
  end

  it "dispatches through a copied identity proc on the root type in a specialized class" do
    source = <<-CRYSTAL
      class Payload
        def greet : String; "root"; end
      end
      class Actual
        def greet : Int32; 42; end
      end
      class AuditBox(Payload)
        def run
          direct = ->(p : ::Payload) { p }
          copy = direct
          result = copy.call(::Payload.new)
          greeting = copy.call(::Payload.new).greet
        end
      end
      AuditBox(Actual).new.run
      CRYSTAL
    expected = [
      ": Proc(::Payload, ::Payload)", ": Proc(::Payload, ::Payload)", ": ::Payload", ": String",
    ]
    inlay_hints(source, prelude: true).map(&.label).should eq(expected)
    with_workspace_document(source) do |server, workspace, uri|
      workspace.compile(server, uri, wants_doc: true).not_nil!.outcome.complete_semantic?.should be_true
      workspace.inlay_hints(uri, hint_range).map(&.label).should eq(expected)
      changed = source.gsub(/\b(direct|copy|result|greeting)\b/) { |name| "#{name}_new" }
      change_diagnostics_document(server, workspace, uri.to_s, changed, 2)
      hints = workspace.inlay_hints(uri, hint_range)
      hints.map(&.label).should eq(expected)
      %w(direct_new copy_new result_new greeting_new).each_with_index do |name, i|
        row = changed.lines.index!(&.includes?("#{name} ="))
        pos = LSP::Position.new(line: row, character: changed.lines[row].index!(name))
        hover = workspace.hover(server, uri, pos).not_nil!.contents.as(LSP::MarkupContent).value
        hover.should contain("#{name} #{expected[i]}")
      end
    ensure
      workspace.shutdown
    end
  end

  it "preserves explicit global proc parameters alongside unbound generic arguments" do
    body = <<-CRYSTAL
      local = v
      wrapped = [v]
      copied = wrapped
      direct = ->(p : ::Payload) { p }
      copy = direct
      fn_arr = ->(p : Array(::Payload)) { 1 }
      fn_union = ->(p : ::Payload | String) { 1 }
      fn_nil = ->(p : ::Payload?) { 1 }
      fn_tuple = ->(p : Tuple(::Payload, Payload)) { 1 }
      result = copy.call(::Payload.new)
      both = ->(item : Payload, other : ::Payload) { item }
      local
      CRYSTAL
    ["def generic(v : Payload) forall Payload\n#{body}\nend",
     "class AuditBox(Payload)\n  def run(v : Payload)\n#{body}\nend\nend"].each do |definition|
      source = "class Payload; end\n#{definition}"
      inlay_hints(source, prelude: true).map(&.label).should eq([
        ": Payload", ": Array(Payload)", ": Array(Payload)", ": Proc(::Payload, ::Payload)", ": Proc(::Payload, ::Payload)",
        ": Proc(Array(::Payload), Int32)", ": Proc(::Payload | String, Int32)", ": Proc(::Payload?, Int32)",
        ": Proc(Tuple(::Payload, Payload), Int32)", ": ::Payload", ": Proc(Payload, ::Payload, Payload)",
      ])
    end
  end

  it "resolves proc restrictions and results in the lexical scope before formatting" do
    source = <<-CRYSTAL
      struct Item; end
      module App
        struct Item; end
        struct Nil; end
        def self.run
          local = ->(v : Item) { 1 }
          other = ->(v : ::Item) { 1 }
          identity = ->(v : Item) { v }
          custom = ->(v : Int32 | Nil) { 1 }
          root = ->(v : Int32 | ::Nil) { 1 }
          nested = ->(v : Tuple(Array(Item), ::Item)) { 1 }
          callback = ->(v : Proc(Item, ::Item)) { 1 }
          arrow = ->(f : Item -> ::Item) { 1 }
          tuple = ->(v : {Item, Int32}) { 1 }
        end
      end
      CRYSTAL
    inlay_hints(source, prelude: true).map { |h| {h.label, h.tooltip} }.should eq([
      {": Proc(Item, Int32)", "Proc(App::Item, Int32)"},
      {": Proc(::Item, Int32)", nil},
      {": Proc(Item, Item)", "Proc(App::Item, App::Item)"},
      {": Proc(Int32 | App::Nil, Int32)", nil},
      {": Proc(Int32?, Int32)", nil},
      {": Proc(Tuple(Array(Item), ::Item), Int32)", "Proc(Tuple(Array(App::Item), ::Item), Int32)"},
      {": Proc(Proc(Item, ::Item), Int32)", "Proc(Proc(App::Item, ::Item), Int32)"},
      {": Proc(Proc(Item, ::Item), Int32)", "Proc(Proc(App::Item, ::Item), Int32)"},
      {": Proc(Tuple(Item, Int32), Int32)", "Proc(Tuple(App::Item, Int32), Int32)"},
    ])
  end

  it "infers proc results from the resolved named tuple parameter without a prelude" do
    source = <<-CRYSTAL
      struct Item; end
      module App
        struct Item; end
        def self.run
          named = ->(v : NamedTuple(a: Item)) { v[:a] }
          short = ->(v : {a: Item}) { v[:a] }
          local = ->(v : {a: Item, b: ::Item}) { v[:a] }
          root = ->(v : {a: Item, b: ::Item}) { v[:b] }
        end
      end
      CRYSTAL
    inlay_hints(source).map { |h| {h.label, h.tooltip} }.should eq([
      {": Proc(NamedTuple(a: Item), Item)", "Proc(NamedTuple(a: App::Item), App::Item)"},
      {": Proc(NamedTuple(a: Item), Item)", "Proc(NamedTuple(a: App::Item), App::Item)"},
      {": Proc(NamedTuple(a: Item, b: ::Item), Item)", "Proc(NamedTuple(a: App::Item, b: ::Item), App::Item)"},
      {": Proc(NamedTuple(a: Item, b: ::Item), ::Item)", "Proc(NamedTuple(a: App::Item, b: ::Item), ::Item)"},
    ])
  end

  it "respects forward declarations after a return case expression" do
    ["alias Options = String", "class Options; end", "Options = 1"].each do |decl|
      source = <<-CRYSTAL
        module DB
          class Options; end
          class Worker
            def run
              found = [DB::Options.new].first
              return case found
                     when DB::Options
                       1
                     else
                       2
                     end
            end
            #{decl}
          end
        end
        CRYSTAL
      inlay_hints(source, prelude: true).map(&.label).should eq([": DB::Options"])
    end
  end

  it "extends relative headers, resets global paths and restores the enclosing namespace" do
    source = <<-CRYSTAL
      class Outer::Middle::Inner::Item; end
      class Top::Item; end
      def nested_item : Outer::Middle::Inner::Item; end
      def top_item : Top::Item; end
      module Outer
        struct Middle::Inner
          def run
            nested = nested_item
          end
        end
        class ::Top
          def run
            top = top_item
          end
        end
        enum State
          On
          def run
            restored = nested_item
          end
        end
      end
      outside = nested_item
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Item", ": Item", ": Middle::Inner::Item", ": Outer::Middle::Inner::Item"])
  end

  it "uses a separate cursor context at each reassignment" do
    source = <<-CRYSTAL
      def first; 12; end
      def second; "name"; end
      value = first
      value = second
      value = missing_method
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": Int32", ": String"])
  end

  it "labels do/end and brace block arguments including a pair" do
    source = <<-CRYSTAL
      items = [1, 2]
      items.each do |item|
        puts item
      end
      {"key" => 1}.each { |k, v| puts k, v }
      CRYSTAL
    hints = inlay_hints(source, prelude: true)
    hints.map { |hint| {hint.label, hint.position.line, hint.position.character} }.should eq([
      {": Int32", 1, 19}, {": String", 4, 22}, {": Int32", 4, 25},
    ])
  end

  it "labels generic block elements but skips implicit and discarded arguments" do
    source = <<-CRYSTAL
      [[1]].each { |entry| }
      ["hello"].each { |_entry| }
      ["hi"].each(&.size)
      unknown.each { |value| }
      CRYSTAL
    inlay_hints(source, prelude: true).map(&.label).should eq([": Array(Int32)"])
  end

  it "skips obvious literals, casts, constructors, discards and unknown results" do
    source = <<-'CRYSTAL'
      class Box
      end
      def get_box : Box; Box.new; end
      i = 1
      j = -4
      f = 2.5
      s = "hello"
      c = 'c'
      on = true
      off = false
      n = nil
      sym = :key
      re = /pattern/
      nums = [1, 2]
      empty = [] of Box
      obj = Box.new
      other = get_box.as(Box)
      opt = get_box.as?(Box)
      _unused = get_box
      _ = get_box
      x : Box = get_box
      y = unknown_function
      CRYSTAL
    inlay_hints(source).should be_empty
  end

  it "keeps explicit local declarations scoped even outside the range" do
    source = <<-CRYSTAL
      def compute : Int32; 42; end
      def a
        x : Int32
        x = compute
      end
      def b
        x = compute
      end
      CRYSTAL
    inlay_hints(source, hint_range(3)).map(&.position.line).should eq([6])
  end

  it "skips every binding of a chained literal assignment" do
    inlay_hints("ready = unacked = 0_u64").should be_empty
  end

  it "suppresses generic constructors but preserves a factory returning a different type" do
    source = <<-CRYSTAL
      class Box(T)
      end
      class Factory
        def self.new : String; "product"; end
      end
      box = Box(Int32).new
      klass = Box(Int32)
      product = Factory.new
      CRYSTAL
    inlay_hints(source).map(&.label).should eq([": String"])
  end

  it "rejects raw method signatures and unresolved generic arguments from the index" do
    source = "a = one\nb = two\nc = three\nd = four\n"
    document = Marmennill::TextDocument.new(URI.parse("file:///tmp/results.cr"), nil, source)
    index = Marmennill::Lightweight::Index.new
    {"one" => "Foo#bar(Int32)", "two" => "Foo.bar(x : Int32)", "three" => "Array(T)", "four" => "Foo(x : Int32)"}.each do |method, result|
      index.top_level_methods << Marmennill::Lightweight::MethodInfo.new(method, "::", [] of Marmennill::Lightweight::ArgInfo, result)
    end
    hints = Marmennill::Lightweight::InlayHints.new.hints(document, hint_range) do
      Marmennill::Lightweight::InlayHints::Context.new(Marmennill::Lightweight::Query.new(index), document.path)
    end
    hints.should be_empty
  end

  it "never exposes an empty generic slot for a zero-argument proc" do
    source = "factory = -> { 123 }\n"
    inlay_hints(source).should be_empty
  end

  it "hides placeholder and overly wide types" do
    source = <<-CRYSTAL
      def mystery : Unknown; end
      def placeholders : Array(Unknown); end
      def enormous : String | Nil | Int8 | Int16 | Int32 | Int64 | Int128 | UInt8 | UInt32; end
      x = mystery
      y = placeholders
      z = enormous
      CRYSTAL
    inlay_hints(source).should be_empty
  end

  it "includes the type prefix in the 60-character limit" do
    name = "X" * 59
    inlay_hints("class #{name}; end\ndef load : #{name}; #{name}.new; end\nitem = load").should be_empty
  end

  it "keeps exactly the anchors in the half-open UTF-16 range" do
    source = <<-CRYSTAL
      def pack(text, count) : String; text; end
      "🐟é🦐"; café = pack("😂", 4)
      "😀"; [1].each { |item| }
      CRYSTAL
    hints = inlay_hints(source, prelude: true)
    hints.map { |hint| {hint.label, hint.position.line, hint.position.character} }.should eq([
      {": String", 1, 13}, {"text:", 1, 21}, {"count:", 1, 27}, {": Int32", 2, 22},
    ])
    inlay_hints(source, hint_range(1, 21, 1, 27)).map(&.label).should eq(["text:"])
    inlay_hints(source, hint_range(1, 27, 2, 0)).map(&.label).should eq(["count:"])
    inlay_hints(source, hint_range(1, 13, 1, 13)).should be_empty
    inlay_hints(source, hint_range(2, 0, 1, 0)).should be_empty
  end

  it "includes arguments whose call begins above the viewport" do
    source = <<-CRYSTAL
      def connect(host, port, secure); end
      connect(
        "db",
        5432,
        false
      )
      CRYSTAL
    hints = inlay_hints(source, hint_range(3, 0, 4, 0))
    hints.map { |hint| {hint.label, hint.position.character} }.should eq([{"port:", 2}])
  end

  it "labels single literals and a mix of positional argument kinds" do
    source = <<-CRYSTAL
      def set_timeout(delay); end
      def send_data(active, count, fallback, format, title); end
      set_timeout(12)
      send_data(true, 42, nil, :json, "data")
      CRYSTAL
    hints = inlay_hints(source)
    hints.map(&.label).should eq(%w(delay: active: count: fallback: format: title:))
    hints.all? { |h| h.kind == 2 && h.padding_right && !h.padding_left }.should be_true
  end

  it "resolves receiver, implicit self and class methods" do
    source = <<-CRYSTAL
      class Client
        def initialize(@port : Int32); end
        def send_data(active, count); end
        def self.configure(delay, tls); end
        def start
          send_data(true, 42)
        end
      end
      client = Client.new(5432)
      client.send_data(false, 23)
      Client.configure(42, true)
      CRYSTAL
    inlay_hints(source).map(&.label).should eq(%w(active: count: port: active: count: delay: tls:))
  end

  it "skips matching identifiers, call leaves, instance variables and named arguments" do
    source = <<-CRYSTAL
      def notify(user, timeout, secure); end
      user = "a"
      timeout_ms = 80
      notify(user, timeout_ms, secure: true)
      notify(@user, timeout_ms, secure: false)
      notify(session.current_User, timeout_ms, true)
      notify(user: "b", timeout: 10, secure: false)
      CRYSTAL
    inlay_hints(source).map(&.label).should eq(["secure:"])
  end

  it "omits one-letter parameters without hiding useful two-letter labels" do
    source = <<-CRYSTAL
      def write(x, i, io, to, label); end
      io = STDOUT
      "🎉"; write(1, 2, io, 4, label: "ok")
      CRYSTAL
    inlay_hints(source).select(&.kind.==(2)).map(&.label).should eq(["to:"])
  end

  it "keeps useful non-literal arguments of a multi-argument call and external names" do
    source = <<-CRYSTAL
      def notify(to user, timeout); end
      person = "a"
      duration = 10
      notify(person, duration)
      CRYSTAL
    inlay_hints(source).map(&.label).should eq(%w(to: timeout:))
  end

  it "suppresses only names that conflict across shape-compatible overloads" do
    source = <<-CRYSTAL
      def route(path : String, active); end
      def route(port : Int32, active); end
      def route(address); end
      route(42, true)
      route("a")
      CRYSTAL
    inlay_hints(source).map(&.label).should eq(%w(active: address:))
  end

  it "skips operators, setters, predicates and unresolvable calls" do
    source = <<-CRYSTAL
      class Box
        def +(other); end
        def size=(value); end
        def includes?(entry); end
      end
      box = Box.new
      box + 1
      box.size = 10
      box.includes?(12)
      missing(true, nil)
      CRYSTAL
    inlay_hints(source).should be_empty
  end

  it "never labels splats, captured blocks or variadic slots" do
    source = <<-CRYSTAL
      def route(name, *rest, **opts, &block); end
      def many(*args); end
      route("api", *args, **opts, &block)
      many(1, 2)
      CRYSTAL
    inlay_hints(source).map(&.label).should eq(["name:"])
  end

  it "does no semantic work for other languages, invalid syntax, or empty viewports" do
    service = Marmennill::Lightweight::InlayHints.new
    {"other.rb" => "x = compute", "other.cr" => "x = compute\ndef broken(", "large.cr" => "x = compute\n" * 3000}.each do |file, source|
      document = Marmennill::TextDocument.new(URI.parse("file:///tmp/#{file}"), nil, source)
      range = file == "large.cr" ? hint_range(0, 0, 0, 1) : hint_range
      hints = service.hints(document, range) { raise "unexpected query" }
      hints.should be_empty
    end
  end

  it "reuses syntax across 40-line viewports in a 3,000-line file" do
    source = "def compute(flag, count) : Int32; count; end\n" + "value = compute(true, 12)\n" * 2999
    document = Marmennill::TextDocument.new(URI.parse("file:///tmp/large.cr"), nil, source)
    service = Marmennill::Lightweight::InlayHints.new
    previous = nil.as(Crystal::ASTNode?)
    context = nil.as(Marmennill::Lightweight::InlayHints::Context?)
    [1, 2000, 2960].each do |line|
      hints = service.hints(document, hint_range(line, 0, line + 40, 0)) do |ast|
        ast.should be(previous) if previous
        previous = ast
        context ||= begin
          index = Marmennill::Lightweight::Index.from_source(source, document.path, ast: ast).not_nil!
          Marmennill::Lightweight::InlayHints::Context.new(Marmennill::Lightweight::Query.new(index), document.path)
        end
      end
      hints.size.should eq(120)
      hints.first.position.line.should eq(line)
      hints.last.position.line.should eq(line + 39)
    end
  end
end

# Control snapshot publication explicitly after the real server handshake.
private class InlayController < Marmennill::Controller
  def when_ready : Nil
  end
end

private def send_inlay_message(writer, message)
  json = message.to_json
  writer << "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
  writer.flush
end

private def inlay_request(writer, reader, id, method, params)
  send_inlay_message(writer, {jsonrpc: "2.0", id: id, method: method, params: params})
  loop do
    size = reader.read_line.lchop("Content-Length: ").strip.to_i
    reader.read_line.should be_empty
    response = JSON.parse(reader.read_string(size))
    next unless response["id"]? == id
    response["error"]?.should be_nil
    return response["result"]
  end
end

describe "textDocument/inlayHint" do
  it "advertises, serves compiled sites, follows unsaved changes and recovers after syntax errors" do
    root = File.join(Dir.tempdir, "marmennill-inlay-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: example\ntargets:\n  example:\n    main: src/main.cr\n")
    path = File.join(root, "src", "main.cr")
    uri = Marmennill::Utils.path_to_uri(path)
    source = <<-CRYSTAL
      def describe_pair(active, count)
        count.to_s
      end
      "🍒"; answer = describe_pair(true, 12)
      [1, 2].each { |item| puts item }
      module Example
        struct Scope; end
        def self.run
          current = [Scope.new].first
          both = [Item.new, ::Item.new].first
          pair = [{Item.new, ::Item.new}].first
          Box(Int32).new.check
        end
        struct Item; end
        class Box(Scope); end
        class Box
          def check
            shadowed = [Example::Scope.new].first
            concrete = [::Scope.new].first
          end
        end
      end
      struct Item; end
      struct Scope; end
      Example.run
      CRYSTAL
    File.write(path, source)
    Marmennill::EnvironmentConfig.run
    input, writer = IO.pipe
    reader, output = IO.pipe
    reader.read_timeout = 10.seconds
    server = LSP::Server.new(input, output, Marmennill::SERVER_CAPABILITIES)
    controller = InlayController.new(server, start: false)
    done = Channel(Nil).new
    spawn do
      server.start(controller)
      done.close
    end
    begin
      params = {rootUri: Marmennill::Utils.path_to_uri(root), capabilities: {window: {workDoneProgress: false}}}
      init = inlay_request(writer, reader, 1, "initialize", params)
      init["capabilities"]["inlayHintProvider"].as_bool.should be_true
      request = {textDocument: {uri: uri}, range: hint_range(3, 0, 4, 0)}
      inlay_request(writer, reader, 2, "textDocument/inlayHint", request).as_a.should be_empty
      workspace = controller.workspace
      summary = workspace.compile(server, URI.parse(uri), wants_doc: true).not_nil!
      summary.outcome.complete_semantic?.should be_true
      sites = workspace.projects.first.snapshot.not_nil!.compiled_sites.not_nil!
      sites.lookup(path, 3, 15).not_nil!.type_names.should eq(["String"])

      open = {textDocument: {uri: uri, text: source, languageId: "crystal", version: 1}}
      send_inlay_message(writer, {jsonrpc: "2.0", method: "textDocument/didOpen", params: open})
      clean = inlay_request(writer, reader, 3, "textDocument/inlayHint", request).as_a
      clean.map(&.["label"].as_s).should eq([": String", "active:", "count:"])
      clean.first.should eq(JSON.parse(%({"position":{"line":3,"character":12},"label":": String","kind":1,"paddingLeft":false,"paddingRight":false})))
      clean[1].should eq(JSON.parse(%({"position":{"line":3,"character":29},"label":"active:","kind":2,"paddingLeft":false,"paddingRight":true})))
      block_request = {textDocument: {uri: uri}, range: hint_range(4, 0, 5, 0)}
      block_hints = inlay_request(writer, reader, 4, "textDocument/inlayHint", block_request).as_a
      block_hints.map(&.["label"].as_s).should eq([": Int32"])
      sites.lookup(path, 8, 4).not_nil!.type_names.should eq(["Example::Scope"])
      sites.lookup(path, 9, 4).not_nil!.type_names.should eq(["Example::Item", "Item"])
      sites.lookup(path, 10, 4).not_nil!.type_names.should eq(["Tuple(Example::Item, Item)"])
      sites.lookup(path, 18, 8).not_nil!.type_names.should eq(["Scope"])
      scoped_request = {textDocument: {uri: uri}, range: hint_range(8, 0, 19, 0)}
      scoped = inlay_request(writer, reader, 10, "textDocument/inlayHint", scoped_request).as_a
      scoped.map { |h| {h["label"].as_s, h["tooltip"]?.try(&.as_s)} }.should eq([
        {": Scope", "Example::Scope"},
        {": Item | ::Item", "Example::Item | ::Item"},
        {": Tuple(Item, ::Item)", "Tuple(Example::Item, ::Item)"},
        {": Example::Scope", nil}, {": ::Scope", nil},
      ])

      changed = source.sub("active, count)", "enabled, amount) : Int32").sub("count.to_s", "amount")
      changed = changed.sub("shadowed =", "unsaved =").sub("Box(Scope)", "Box(T)")
      {changed, changed + "\ndef broken(", changed}.each_with_index do |text, i|
        edit = {textDocument: {uri: uri, version: i + 2}, contentChanges: [{text: text}]}
        send_inlay_message(writer, {jsonrpc: "2.0", method: "textDocument/didChange", params: edit})
        dirty = inlay_request(writer, reader, i + 5, "textDocument/inlayHint", request).as_a
        workspace.opened_documents[uri].dirty?.should be_true
        if i == 1
          dirty.should be_empty
        else
          edited = inlay_request(writer, reader, i + 20, "textDocument/inlayHint", scoped_request).as_a
          edited.last(2).map { |h| {h["label"].as_s, h["tooltip"]?.try(&.as_s)} }.should eq([
            {": Scope", "Example::Scope"}, {": ::Scope", nil},
          ])
          dirty.map(&.["label"].as_s).should eq([": Int32", "enabled:", "amount:"])
        end
      end
    ensure
      writer.close
      done.receive?
      input.close
      reader.close
      output.close
    end
  ensure
    FileUtils.rm_rf(root) if root
  end
end

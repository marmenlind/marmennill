require "base64"
require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

private class CallResultFixture
  private alias LW = Marmennill::Lightweight

  class_getter prelude : LW::Index do
    LW::PreludeIndex.early_source_index_for_test.not_nil!
  end

  getter index : LW::Index
  private getter query : LW::Query { LW::Query.new(index, secondary: @prelude) }
  @files = {} of String => String
  @path = File.join(Dir.tempdir, "call-result-#{Random::Secure.hex(8)}.cr")

  def initialize(@source : String, helpers = [] of String, @prelude : LW::Index = CallResultFixture.prelude)
    @files[@path] = @source
    helpers.each_with_index { |source, i| @files["#{@path}.#{i}.cr"] = source }
    @index = LW::Index.merge(@files.map { |path, text| LW::Index.from_source(text, path).not_nil! })
  end

  def line(text)
    @source.lines.index! { |line| line.strip == text }
  end

  def hover(text, token)
    row = line(text)
    column = @source.lines[row].index!(token)
    hover, reason = LW::Hover.hover_and_reason(@source, row, column, query, filename: @path, read_source: ->read(String))
    raise reason unless hover
    hover.contents.as(LSP::MarkupContent).value
  end

  def types(text, token)
    row = line(text)
    column = @source.lines[row].index!(token)
    locations = LW::TypeDefinition.type_definitions(@source, Marmennill::Utils.parse_file_uri(@path), row, column, query, filename: @path, read_source: ->read(String))
    locations.try(&.map(&.range.start.line))
  end

  def definitions(text, token)
    locations(text, token).map(&.range.start.line)
  end

  def check_string(name)
    text = "#{name}.upcase"
    hover(text, name).lines[1].should eq("#{name} : String")
    hover(text, "upcase").lines[1].should eq("# String")
    hover(text, "upcase").lines[2].should start_with("def upcase(")
    locations(text, "upcase").map { |loc| {File.basename(loc.uri), loc.range.start.line} }.should eq([{"string.cr", 1415}])
  end

  private def locations(text, token)
    row = line(text)
    column = @source.lines[row].index!(token)
    locations, _ = LW::Definitions.definitions_and_reason(@source, Marmennill::Utils.parse_file_uri(@path), row, column, query, filename: @path, read_source: ->read(String))
    locations || [] of LSP::Location
  end

  private def read(path : String) : String?
    if text = @files[path]?
      return text
    end
    File.read(path) if File.file?(path)
  end
end

describe Marmennill::Lightweight::SnapshotCodec do
  it "reads forwarded block results with and without initializer reader metadata" do
    # Version 3 output from the previous writer for the same Box declaration.
    # Earlier versions omit the trailing (empty) initializer reader table.
    legacy = Base64.decode(<<-BASE64)
      TVBSSgNFAAAAAwAAAEJveAAAAAAEAAAAcGFzcwEAAAB4IgAAAGRlZiBwYXNzKHggPSBuaWwpCiAg
      eWllbGQgc2VsZgplbmQDAAAAbmV3AAAAAAAAAQEBAAAAAQAAAAEAAAABAQEAAAABAAAABwAAAAIA
      AAACAAAAAAAAAAEAAAADAAAAAAABAAAAAAABAQEAAAABAAAADAAAAAEBAQAAAAEAAAAQAAAABAAA
      AAAAAAAAAAEBAAAAAAAAAAEBAAEEAAAAAAAAAAAAAAAABQAAAAAAAAAAAAAAAQAAAAABAAAAAAAA
      AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAQEAAAABAAAAAQAAAAEBAAAA
      AQAAAAcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
      BASE64
    type = Marmennill::Lightweight::Index.from_source("class Box; def pass(x = nil, &); yield self; end; end").not_nil!.types["Box"]
    {1_u8, 2_u8, 3_u8, 4_u8}.each do |version|
      if version < 4
        bytes = legacy.dup
        bytes[4] = version
        bytes = bytes[0, bytes.size - 1] if version < 3
      else
        type.add_initializer_reader("@name", {"@item", "name"})
        writer = Marmennill::Lightweight::SnapshotCodec::Writer.new
        writer.write(type, Marmennill::Lightweight::TypeInfo)
        io = IO::Memory.new
        writer.finish(io)
        bytes = io.to_slice
      end
      reader = Marmennill::Lightweight::SnapshotCodec::Reader.new(IO::Memory.new(bytes), deferred: true)
      loaded = reader.read(Marmennill::Lightweight::TypeInfo)
      reader.finish("Trailing type data")
      method = loaded.methods_named("pass").first
      method.block_result.forwarded?.should be_true
      method.args.first.default_value.should eq(version == 4 ? "nil" : nil)
      loaded.initializer_readers.should eq(type.initializer_readers)
    end
  end
end

describe "Call expression results" do
  it "forwards wildcard results through a local assigned in a nested block" do
    fixture = CallResultFixture.new <<-CRYSTAL
      require "json"
      def parse_user(pull : JSON::PullParser)
        name = pull.on_key!("name") { |p| p.read_string }
        name.upcase
      end
    CRYSTAL
    fixture.check_string("name")
  end

  it "includes the nil default when a nested block may skip the yielded assignment" do
    fixture = CallResultFixture.new <<-CRYSTAL
      require "json"
      def parse_user(pull : JSON::PullParser)
        name = pull.on_key("name") { |p| p.read_string }
        name.try &.upcase
      end
    CRYSTAL
    fixture.hover("name.try &.upcase", "name").lines[1].should eq("name : String | Nil")
    fixture.definitions("name.try &.upcase", "upcase").should eq([1415])
  end

  it "distinguishes captured void blocks from inline yields and wildcard procs" do
    fixture = CallResultFixture.new <<-CRYSTAL
      def inline(& : String ->)
        yield "value"
      end
      def captured(&block : String ->)
        block.call("value")
      end
      def wildcard(&block : String -> _)
        block.call("value")
      end
      first = inline { |text| text.upcase }
      second = captured { |text| text.upcase }
      third = wildcard { |text| text.upcase }
      first.upcase
      second.upcase
      third.upcase
    CRYSTAL
    fixture.check_string("first")
    fixture.definitions("second.upcase", "upcase").should be_empty
    fixture.check_string("third")
  end

  it "keeps the results of yielding wrappers on direct and aliased unions" do
    ["FileStore | MemoryStore", "Store", "Reverse"].each do |restriction|
      fixture = CallResultFixture.new <<-CRYSTAL
        class FileStore
          def with_transaction(&)
            result = yield self
            result
          end
        end
        class MemoryStore
          def with_transaction(&)
            result = yield self
            finish(result)
          end
          def finish(value)
            value
          end
        end
        alias Store = FileStore | MemoryStore
        alias Reverse = MemoryStore | FileStore
        def display(store : #{restriction})
          label = store.with_transaction { "ok" }
          label.upcase
        end
      CRYSTAL
      fixture.check_string("label")
      fixture.definitions(%(label = store.with_transaction { "ok" }), "with_transaction").sort.should eq([1, 7])
    end
  end

  it "specializes both owners of an aliased union for results and block inputs" do
    ["FileStore(FileLabel) | MemoryStore(MemoryLabel)", "Store", "Reverse"].each do |restriction|
      fixture = CallResultFixture.new <<-CRYSTAL
        class FileLabel
          def render : String
            "file"
          end
        end
        class MemoryLabel
          def render : String
            "memory"
          end
        end
        class FileStore(T)
          def visit(& : T -> Nil) : T
            yield @item
            @item
          end
        end
        class MemoryStore(T)
          def visit(& : T -> Nil) : T
            yield @item
            @item
          end
        end
        alias Store = FileStore(FileLabel) | MemoryStore(MemoryLabel)
        alias Reverse = MemoryStore(MemoryLabel) | FileStore(FileLabel)
        def display(store : #{restriction})
          label = store.visit do |item|
            item.render
            nil
          end
          label.render
        end
      CRYSTAL
      fixture.definitions("label = store.visit do |item|", "visit").sort.should eq([11, 17])
      fixture.definitions("item.render", "render").sort.should eq([1, 6])
      fixture.definitions("label.render", "render").sort.should eq([1, 6])
      fixture.types("label.render", "label").not_nil!.sort.should eq([0, 5])
    end
  end

  it "rejects a partial result when one yielding owner lacks evidence" do
    ["FileStore | MemoryStore", "Store"].each do |restriction|
      fixture = CallResultFixture.new <<-CRYSTAL
        class FileStore
          def visit(& : String -> _) : String
            "file"
          end
        end
        class MemoryStore
          def visit(& : String -> _)
            result = yield "memory"
            result = unknown if changed
            result
          end
        end
        alias Store = FileStore | MemoryStore
        def display(store : #{restriction})
          label = store.visit { "ok" }
          label.upcase
        end
      CRYSTAL
      fixture.definitions("label.upcase", "upcase").should be_empty
      fixture.types(%(label = store.visit { "ok" }), "visit").should be_nil
    end
  end

  it "requires a matching yielding method on every receiver" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class First
        def visit(& : String -> _) : String
          yield "first"
        end
      end
      class Second
        def visit : String
          "second"
        end
      end
      alias Pair = First | Second
      def display(pair : Pair)
        label = pair.visit { "ok" }
        label.upcase
      end
    CRYSTAL
    fixture.definitions(%(label = pair.visit { "ok" }), "visit").should be_empty
    fixture.definitions("label.upcase", "upcase").should be_empty
  end

  it "rejects a partial receiver result and an incompatible block overload" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class First
        def read : String
          "hello"
        end
        def visit(id : Int32, &)
          yield id
        end
      end
      class Second
        def read
          unknown
        end
        def visit(id : String, &)
          yield id
        end
      end
      alias Pair = First | Second
      def display(pair : Pair)
        label = pair.read
        label.upcase
        value = pair.visit(1) { "ok" }
        value.upcase
      end
    CRYSTAL
    fixture.definitions("label.upcase", "upcase").should be_empty
    fixture.types("label = pair.read", "read").should be_nil
    fixture.definitions("value.upcase", "upcase").should be_empty
  end

  it "keeps the common helper result without narrowing the union argument" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Resource
        def finish : Bool?
          nil
        end
      end
      class Factory
        def build(name : String)
          build(name.size)
        end
        def build(id : Int32)
          make(id)
        end
        def make(id) : Resource
          Resource.new
        end
        def use(input : String | Int32, &)
          resource = build(input)
          yield resource
        ensure
          resource.finish
          input
        end
      end
    CRYSTAL
    fixture.definitions("resource.finish", "finish").should eq([fixture.line("def finish : Bool?")])
    fixture.hover("resource.finish", "finish").lines[2].should end_with(" : Bool | Nil")
    fixture.hover("input", "input").lines[1].should eq("input : String | Int32")
  end

  it "rejects unresolved, uncovered and conflicting overloads" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Factory
        def build(name : String)
          make(name.size)
        end
        def build(id : Int32)
          make(id).size
        end
        def make(id) : String
          id.to_s
        end
        def single(id : Int32)
          make(id)
        end
        def mixed(name : String) : String
          name
        end
        def mixed(id : Int32)
          missing(id)
        end
        def use(unknown, input : String | Int32, extra : String | Int32 | Symbol)
          a = build(unknown)
          b = build(input)
          c = build(extra)
          d = single(input)
          e = mixed(input)
          a.empty?
          b.empty?
          c.empty?
          d.empty?
          e.empty?
        end
      end
    CRYSTAL
    %w(a b c d e).each { |name| fixture.definitions("#{name}.empty?", "empty?").should be_empty }
  end

  it "binds the yield of a rest forwarding helper and the exit of a conditional iterator" do
    fixture = CallResultFixture.new <<-CRYSTAL
      abstract class Rows
        abstract def advance : Bool
        def visit(&)
          while advance
            yield
          end
        end
      end
      module Reader
        abstract def read : String
        abstract def read(*items, limit : Int32? = nil) : Rows
        def read(*items, limit : Int32? = nil, &)
          result = read(*items, limit: limit)
          yield result ensure cleanup
        end
        def first(*args)
          read(*args, limit: 1) do |rows|
            rows.visit { return rows }
          end
        end
      end
    CRYSTAL
    text = "rows.visit { return rows }"
    fixture.definitions(text, "visit").should eq([fixture.line("def visit(&)")])
    fixture.hover(text, "visit").lines[2].should end_with(" : Nil")
  end

  it "does not pick an overload or a shadowed method when forwarding an unknown rest tuple" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Parser
        def read : String
          ""
        end
        def read(*items) : Int32
          items.size
        end
        def visit(*items, &)
          result = read(*items)
          yield result
        end
        def result : String
          ""
        end
        def run(*items)
          visit(*items) do |result|
            result.empty?
          end
        end
        def find(*items, key : Int32) : String
          key.to_s
        end
        def lookup(*items, key, &)
          item = find(*items, key: key)
          yield item
        end
        def wrong_keyword(*items)
          lookup(*items, key: :symbol) do |value|
            value.empty?
          end
        end
      end
    CRYSTAL
    fixture.definitions("result.empty?", "empty?").should be_empty
    fixture.definitions("value.empty?", "empty?").should be_empty
  end

  it "merges a return from a yielding loop with the nilable default across a union alias" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Entry
        alias Value = Nil | Bool | Int32
        def scan(&)
          i = 0
          while advance
            yield i
          end
        end
        def advance : Bool
          false
        end
        def found(i) : Value
          i
        end
        def get(default)
          scan do |i|
            return found(i) if i > 0
          end
          default
        end
        def run
          if label = get(nil).try &.to_s
            label.empty?
          end
        end
      end
    CRYSTAL
    fixture.hover("label.empty?", "label").lines[1].should eq("label : String")
    fixture.hover("label.empty?", "empty?").lines[2].should end_with(" : Bool")
  end

  it "uses the selected generic indexer through a guarded yield" do
    fixture = CallResultFixture.new <<-CRYSTAL
      record Entry, key : UInt64
      def check(entries : Deque(Entry), desired : UInt64)
        if i = entries.bsearch_index { |entry, _| entry.key >= desired }
          entries[i].key == desired
        end
      end
    CRYSTAL
    fixture.hover("entries[i].key == desired", "==").lines[1..2].should eq(["# UInt64", "def ==(other : UInt64) : Bool"])
  end

  it "follows a field initialized from a typed argument through a yielded receiver" do
    source = <<-CRYSTAL
      class Peer
        getter endpoint
        def initialize(@socket : TCPSocket)
          @endpoint = @socket.remote_address
        end
      end
      def accepts(peers : Array(Peer), address : String)
        peers.any? { |peer| peer.endpoint.address == address }
      end
    CRYSTAL
    text = "peers.any? { |peer| peer.endpoint.address == address }"
    fixture = CallResultFixture.new(source)
    fixture.hover(text, "==").lines[1..2].should eq(["# String", "def ==(other : self) : Bool"])
    conflict = CallResultFixture.new(source, ["class Peer; def reset; @endpoint = nil; end; end"])
    conflict.definitions(text, "==").should be_empty
    shadow = CallResultFixture.new(source, ["class Peer; def endpoint; unknown; end; end"])
    shadow.definitions(text, "==").should be_empty
    override = CallResultFixture.new(source, ["class LocalSocket < TCPSocket; def remote_address : String; \"\"; end; end"])
    override.definitions(text, "==").should be_empty
  end

  it "retains pointer receivers while a loop binding is truthy across prelude publication" do
    source = <<-CRYSTAL
      class Queue < Channel(Int32)
        def wake
          while ptr = dequeue_receiver
            ptr.value.fiber.enqueue
          end
          ptr
        end
      end
    CRYSTAL
    path = File.join(Dir.tempdir, "receiver-#{Random::Secure.hex(8)}.bin")
    begin
      prelude = CallResultFixture.prelude
      Marmennill::Lightweight::PreludeIndex.save_to_cache_for_test(prelude, path)
      loaded = Marmennill::Lightweight::PreludeIndex.load_from_cache_for_test(path).not_nil!
      channel = loaded.types["Channel(T)"]
      init = channel.methods_named("initialize").first
      channel.methods << init.copy_with(args: [init.args.first.copy_with(restriction: "::Int32")])
      channel.prepare_method_lookup
      [prelude, loaded].each do |index|
        fixture = CallResultFixture.new(source, ["class Channel(T); def extra; end; end"], prelude: index)
        fixture.definitions("ptr.value.fiber.enqueue", "value").should eq([295])
        fixture.hover("ptr.value.fiber.enqueue", "ptr").lines[1].should eq("ptr : Pointer(Channel::Receiver(Int32))")
        fixture.hover("ptr", "ptr").lines[1].should contain(" | Nil")
      end
      conflict = CallResultFixture.new(source, ["class Channel(T); def initialize(key : String); end; end"], prelude: loaded)
      conflict.definitions("ptr.value.fiber.enqueue", "value").should be_empty
    ensure
      File.delete?(path)
    end
  end

  it "does not infer loop results when the loop can overwrite the binding" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Buffer
        def take : String?
          nil
        end
        def next_value
          while value = take
            value = 42
            break
          end
          value
        end
        def run
          item = self.next_value
          item.empty?
        end
      end
    CRYSTAL
    fixture.definitions("item.empty?", "empty?").should be_empty
  end

  it "rejects a swap when a second assignment can change the replacement type" do
    source = <<-CRYSTAL
      class Store
        getter items
        @items = Deque(Int32).new
        def drain(change)
          replacement = Deque(Int32).new
          replacement = "changed" if change
          @items, replacement = replacement, @items
        end
      end
      def show(store : Store)
        store.items
      end
    CRYSTAL
    fixture = CallResultFixture.new(source)
    fixture.hover("store.items", "items").lines[1..2].should eq(["# Store", "def items()"])
  end

  it "does not use a predicate as the result of an untyped search" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Search
        def locate(& : String -> _)
          candidate
        end
        def run
          index = locate { |text| text.empty? }
          index.to_s
        end
      end
    CRYSTAL
    fixture.definitions("index.to_s", "to_s").should be_empty
  end

  it "projects a generated writer through a proc result without narrowing the reader" do
    fixture = CallResultFixture.new <<-CRYSTAL
      module Context
      end
      class Client
        property owner : Context
        def initialize(@owner : Context)
        end
      end
      class Customer
        include Context
        def attach(&factory : -> Client)
          client = factory.call
          client.owner = self
          client.owner
        end
      end
    CRYSTAL
    fixture.hover("client.owner = self", "owner").lines[1..2].should eq(["# Client", "def owner=(value : Context) : Customer"])
    fixture.types("client.owner = self", "owner").should eq([fixture.line("class Customer")])
    fixture.hover("client.owner", "owner").lines[1..2].should eq(["# Client", "def owner() : Context"])
    fixture.types("client.owner", "owner").should eq([fixture.line("module Context")])
  end

  it "resolves an included helper against the concrete field before matching an operator" do
    fixture = CallResultFixture.new <<-CRYSTAL
      module Totals
        def snapshot
          {count: current}
        end

        def current
          @counter.get(:relaxed)
        end
      end

      class Group
        include Totals

        def initialize(@counter : Atomic(UInt32))
        end

        def total
          stats = snapshot
          1_u32 + stats[:count]
        end
      end
    CRYSTAL
    fixture.hover("1_u32 + stats[:count]", "+").lines[1..2].should eq(["# UInt32", "def +(other : UInt32) : UInt32"])
  end

  it "keeps the contracts of handwritten setters and unverified inputs" do
    fixture = CallResultFixture.new <<-CRYSTAL
      module Context
      end
      class Client
        property owner : Context
        def initialize(@owner : Context)
        end
        def handler=(value : Context) : Bool
          true
        end
      end
      class Customer
        include Context
        def attach(client : Client, other, flag : Bool)
          client.handler = self
          client.owner = other
          client.owner = flag ? self : other
          client.owner = 1
        end
      end
    CRYSTAL
    fixture.hover("client.handler = self", "handler").lines[1..2].should eq(["# Client", "def handler=(value : Context) : Bool"])
    fixture.hover("client.owner = other", "owner").lines[2].should end_with(" : Context")
    fixture.hover("client.owner = flag ? self : other", "owner").lines[2].should end_with(" : Context")
    fixture.hover("client.owner = 1", "owner").lines[2].should end_with(" : Context")
  end

  it "combines early returns and every live arm of an unknown case subject" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Parser
        def label(input, fallback : String)
          return fallback if input.nil?
          case item = input.fetch
          when String then item
          when Nil then ""
          else raise "invalid"
          end
        end

        def optional(input)
          case input.fetch
          when String then "ok"
          when Int32 then 1
          end
        end

        def unresolved(input)
          case input.fetch
          when String then "ok"
          else input.missing
          end
        end

        def run(input)
          label(input, "empty")
          optional(input)
          unresolved(input)
        end
      end
    CRYSTAL
    fixture.hover(%(label(input, "empty")), "label").lines[1..2].should eq(["# Parser", "def label(input, fallback : String) : String"])
    fixture.hover("optional(input)", "optional").lines[1..2].should eq(["# Parser", "def optional(input) : String | Int32 | Nil"])
    fixture.hover("unresolved(input)", "unresolved").lines[1..2].should eq(["# Parser", "def unresolved(input)"])
    fixture.hover("def label(input, fallback : String)", "label").lines[1..2].should eq(["# Parser", "def label(input, fallback : String)"])
  end

  it "keeps fallthrough Nil through helper calls and preserves writes to captured locals" do
    helpers = Array.new(5) { |i| "class Routes; def previous_#{i}; #{i}; end; end" }
    helpers << %(class Routes; def deny; raise "denied"; end; end)
    fixture = CallResultFixture.new(<<-CRYSTAL, helpers)
      class Routes
        def guard(allowed : Bool)
          deny unless allowed
        end

        def visit
          yield
        end

        def run(flag : Bool)
          captured = 1
          visit { local = previous_0 }
          visit { local = previous_1 }
          visit { local = previous_2 }
          visit { local = previous_3 }
          visit { local = previous_4 }
          visit do
            guard = "hidden"
            next
          end
          visit { captured = "changed" }
          visit do
            guard(flag)
            captured
          end
        end
      end
    CRYSTAL
    fixture.hover("guard(flag)", "guard").lines[1..2].should eq(["# Routes", "def guard(allowed : Bool) : Nil"])
    fixture.hover("captured", "captured").lines[1].should eq("captured : Int32 | String")
  end

  it "visits an earlier block when it contains a caller of the current method" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Runner
        def visit
          yield
        end

        def run
          visit { consume(4_u64) }
        end

        private def consume(item)
          item
        end
      end
    CRYSTAL
    fixture.hover("item", "item").lines[1].should eq("item : UInt64")
  end

  it "specializes the buffer allocation in a slice copy and respects a custom dup" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Wrapper
        def dup : String
          "copy"
        end
        def copy(values : Bytes)
          values.dup
          self.dup
        end
      end
    CRYSTAL
    fixture.hover("values.dup", "dup").lines[1..2].should eq(["# Slice(UInt8)", "def dup() : Slice(UInt8)"])
    fixture.hover("self.dup", "dup").lines[1..2].should eq(["# Wrapper", "def dup() : String"])
  end

  it "retains operator alternatives when the argument is ambiguous" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Measure
        def +(other : Int32) : Int32
          other
        end

        def +(other : String) : String
          other
        end

        def total(other)
          self + other
        end
      end
    CRYSTAL
    signatures = fixture.hover("self + other", "+").lines
    signatures.should contain("# Measure")
    signatures.should contain("def +(other : Int32) : Int32")
    signatures.should contain("def +(other : String) : String")
  end

  it "uses a shared result from two views of one definition only when they agree" do
    source = <<-CRYSTAL
      class Sensor
        enum Mode
          Fast
        end

        def load(mode : Mode = :fast) : UInt32
          1_u32
        end

        def read
          load(:fast)
        end

        def run
          read
        end
      end
    CRYSTAL
    {"UInt32", "UInt64"}.each do |result|
      fixture = CallResultFixture.new(source)
      sensor = fixture.index.types["Sensor"]
      original = sensor.methods.find! { |method| method.name == "load" }
      args = [Marmennill::Lightweight::ArgInfo.new("mode", "Sensor::Mode")]
      sensor.methods << original.copy_with(args: args, return_type: result, original_owner: "Sensor")
      sensor.prepare_method_lookup
      expected = result == "UInt32" ? ["# Sensor", "def read() : UInt32"] : ["# Sensor", "def read()"]
      fixture.hover("read", "read").lines[1..2].should eq(expected)
    end
  end

  it "preserves every result from a union of generic receivers" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Box(T)
        getter value : T
        def initialize(@value : T)
        end
      end

      class Reader
        def content(box : Box(Int32) | Box(String))
          box.value
        end

        def run(input : Box(Int32) | Box(String))
          content(input)
        end
      end
    CRYSTAL
    fixture.hover("content(input)", "content").lines[2].should end_with(" : Int32 | String")
  end

  it "does not narrow a mixed overload result to just its annotated alternative" do
    fixture = CallResultFixture.new <<-CRYSTAL
      class Converter
        def convert(input : Int32)
          input
        end

        def convert(input : String) : Bool
          true
        end

        def +(value : Bool) : String
          value.to_s
        end

        def +(value : Int32) : Int32
          value
        end

        def run(input : String | Int32)
          value = convert(input)
          self + value
        end
      end
    CRYSTAL
    signatures = fixture.hover("self + value", "+").lines
    signatures.should contain("# Converter")
    signatures.should contain("def +(value : Bool) : String")
    signatures.should contain("def +(value : Int32) : Int32")
  end
end

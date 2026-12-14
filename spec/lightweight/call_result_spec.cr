require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

private class CallResultFixture
  private alias LW = Marmennill::Lightweight

  class_getter prelude : LW::Index do
    LW::PreludeIndex.early_source_index_for_test.not_nil!
  end

  getter index : LW::Index
  private getter query : LW::Query { LW::Query.new(index, secondary: self.class.prelude) }
  @files = {} of String => String
  @path = File.join(Dir.tempdir, "call-result-#{Random::Secure.hex(8)}.cr")

  def initialize(@source : String, helpers = [] of String)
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

  private def read(path : String) : String?
    if text = @files[path]?
      return text
    end
    File.read(path) if File.file?(path)
  end
end

describe "Call expression results" do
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
    fixture.hover("client.owner = self", "owner").lines[1].should eq("Client#owner=(value : Context) : Customer")
    fixture.types("client.owner = self", "owner").should eq([fixture.line("class Customer")])
    fixture.hover("client.owner", "owner").lines[1].should eq("Client#owner() : Context")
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
    fixture.hover("1_u32 + stats[:count]", "+").lines[1].should eq("UInt32#+(other : UInt32) : UInt32")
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
    fixture.hover("client.handler = self", "handler").lines[1].should eq("Client#handler=(value : Context) : Bool")
    fixture.hover("client.owner = other", "owner").lines[1].should end_with(" : Context")
    fixture.hover("client.owner = flag ? self : other", "owner").lines[1].should end_with(" : Context")
    fixture.hover("client.owner = 1", "owner").lines[1].should end_with(" : Context")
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
    fixture.hover(%(label(input, "empty")), "label").lines[1].should eq("Parser#label(input, fallback : String) : String")
    fixture.hover("optional(input)", "optional").lines[1].should eq("Parser#optional(input) : String | Int32 | Nil")
    fixture.hover("unresolved(input)", "unresolved").lines[1].should eq("Parser#unresolved(input)")
    fixture.hover("def label(input, fallback : String)", "label").lines[1].should eq("Parser#label(input, fallback : String)")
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
    fixture.hover("guard(flag)", "guard").lines[1].should eq("Routes#guard(allowed : Bool) : Nil")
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
    fixture.hover("values.dup", "dup").lines[1].should eq("Slice(UInt8)#dup() : Slice(UInt8)")
    fixture.hover("self.dup", "dup").lines[1].should eq("Wrapper#dup() : String")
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
    signatures.should contain("Measure#+(other : Int32) : Int32")
    signatures.should contain("Measure#+(other : String) : String")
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
      expected = result == "UInt32" ? "Sensor#read() : UInt32" : "Sensor#read()"
      fixture.hover("read", "read").lines[1].should eq(expected)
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
    fixture.hover("content(input)", "content").lines[1].should end_with(" : Int32 | String")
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
    signatures.should contain("Converter#+(value : Bool) : String")
    signatures.should contain("Converter#+(value : Int32) : Int32")
  end
end

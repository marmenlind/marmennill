require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::Inference do
  it "seeds each call in its own branch and dispatch context" do
    source = <<-CRYSTAL
      abstract class Event
      end

      class Intended < Event
        def marker
          1
        end
      end

      class Decoy < Event
        def marker
          2
        end
      end

      class Remote
      end

      class Worker
        def consume(payload)
          remote_payload = payload
        end

        def route
          consume(Remote.new)
        end
      end

      class Router
        SELECTED = Intended.new

        def initialize(@worker : Worker)
        end

        def route(value : Intended)
          case value
          when Decoy, SELECTED
            consume(value)
          end
          @worker.consume(Remote.new)
          consume(Remote.new, 0)
          Router.consume(Remote.new)
        end

        def dispatch(event)
          case event
          when Intended
            forward(event)
          when Decoy
            forward(event)
          end
        end

        def combined(event : Event | String)
          case event
          when Intended, String
            multiple(event)
          end
        end

        def literals(value : Intended)
          case value
          when Decoy, /anything/
            with_value(value)
          end
        end

        def untyped(value)
          case value
          when Decoy, SELECTED
            inside(value)
          end
          case value
          when Decoy
            selected = value
          end
          after_case(value)
        end

        def start
          untyped(SELECTED)
        end

        def inside(payload)
          forwarded_mixed = payload
        end

        def after_case(payload)
          joined_subject = payload
        end

        def exclude(value : Intended | Decoy)
          case value
          when Decoy
            return
          else
            complement(value)
          end
        end

        def complement(payload)
          remaining_subject = payload
        end

        def consume(payload)
          payload.marker
        end

        def self.consume(payload)
          class_payload = payload
        end

        def consume(payload, tag)
          other_arity = payload
        end

        def forward(payload)
          both_branches = payload
        end

        def multiple(payload)
          multiple_patterns = payload
        end

        def with_value(payload)
          mixed_value = payload
        end
      end
      CRYSTAL
    path = "/tmp/call_site_inference.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    lines = source.lines
    {
      "payload.marker"    => ["Intended"],
      "both_branches"     => ["Decoy", "Intended"],
      "remote_payload"    => ["Remote"],
      "other_arity"       => ["Remote"],
      "class_payload"     => ["Remote"],
      "multiple_patterns" => ["Intended", "String"],
      "mixed_value"       => ["Intended"],
      "forwarded_mixed"   => ["Intended"],
      "joined_subject"    => ["Intended"],
      "remaining_subject" => ["Intended"],
    }.each do |fragment, types|
      row = lines.index!(&.includes?(fragment))
      inference = Marmennill::Lightweight::Inference.for(source, row + 1, lines[row].index!("payload") + 1, query).not_nil!
      inference.types_for("payload").sort.should eq(types), fragment
    end

    row = lines.index!(&.includes?("payload.marker"))
    locations = Marmennill::Lightweight::Definitions.definitions(source, Marmennill::Utils.parse_file_uri(path), row, lines[row].index!("marker"), query)
    locations.not_nil!.map(&.range.start.line).should eq([lines.index!(&.includes?("def marker"))])
  end

  it "keeps identical calls across reassignments and binds named arguments by external name" do
    source = <<-CRYSTAL
      def gather(label payload, unused = nil)
        payload
      end

      def run
        value = "text"
        gather(label: value)
        value = 2
        gather(label: value)
      end
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/gather.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    Marmennill::Lightweight::Inference.for(source, 2, 4, query).not_nil!.types_for("payload").sort.should eq(["Int32", "String"])
  end
end

private def forwarding_query(files)
  indexes = files.map { |path, source| Marmennill::Lightweight::Index.from_source(source, path).not_nil! }
  query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge(indexes))
  query.source_callers = ->(file : String, name : String) do
    files.select { |path, source| file != path && source.includes?(name) }
  end
  query
end

private def forwarded_types(source, path, query, fragment, name)
  lines = source.lines
  row = lines.index!(&.includes?(fragment))
  col = lines[row].index!(name)
  Marmennill::Lightweight::Inference.for(source, row + 1, col + 1, query, filename: path).not_nil!.types_for(name)
end

describe "Forwarded parameter inference" do
  it "binds the receiver of a generic relay to the verified caller and follows edited callers" do
    target = <<-CRYSTAL
      class Packet
      end
      class Other
      end
      class Sink
        def submit(payload)
          payload
        end
        def payload : Other
          Other.new
        end
      end
      class Unrelated
        def submit(payload)
          payload
        end
      end
      CRYSTAL
    relay = <<-CRYSTAL
      struct Relay(T)
        def initialize(@sink : T)
        end
        def send(value)
          @sink.submit(value)
        end
      end
      CRYSTAL
    path = "/tmp/sink.cr"
    caller = "Relay(Sink).new(Sink.new).send(Packet.new)"
    {
      caller                                                           => ["Packet"],
      caller.sub("Packet", "Other")                                    => ["Other"],
      caller.gsub("Sink", "Unrelated")                                 => [] of String,
      caller + "\nRelay(Unrelated).new(Unrelated.new).send(Other.new)" => [] of String,
    }.each do |source, expected|
      query = forwarding_query({path => target, "/tmp/relay.cr" => relay, "/tmp/send.cr" => source})
      forwarded_types(target, path, query, "    payload", "payload").should eq(expected)
      hover = Marmennill::Lightweight::Hover.hover(target, 6, 4, query, filename: path)
      targets = Marmennill::Lightweight::TypeDefinition.type_definitions(target, Marmennill::Utils.parse_file_uri(path), 6, 4, query, filename: path)
      if expected.empty?
        hover.should be_nil
        targets.should be_nil
      else
        hover.not_nil!.contents.as(LSP::MarkupContent).value.lines[1].should eq("payload : #{expected.first}")
        targets.not_nil!.map(&.range.start.line).should eq([expected.first == "Packet" ? 0 : 2])
      end
    end
  end

  it "uses only witnessed positional arguments for the forwarded rest tuple" do
    source = <<-CRYSTAL
      class Recorder
        def record(*entries, label = nil)
          entries
        end
        def forward(key, *values)
          record(*values, label: key)
        end
      end
      CRYSTAL
    path = "/tmp/recorder.cr"
    {
      "Recorder.new.forward(0)"                   => ["Tuple()"],
      "Recorder.new.forward(0, 12, \"abc\")"      => ["Tuple(Int32, String)"],
      "Recorder.new.record()"                     => ["Tuple()"],
      "Recorder.new.record(*{true, 5})"           => ["Tuple(Bool, Int32)"],
      "Recorder.new.forward(0, *unknown)"         => [] of String,
      "Recorder.new.record(*unknown)"             => [] of String,
      "Recorder.new.record(unknown)"              => [] of String,
      "r = {1, unknown}\nRecorder.new.record(*r)" => [] of String,
      ""                                          => [] of String,
    }.each do |caller, expected|
      query = forwarding_query({path => source, "/tmp/main.cr" => caller})
      forwarded_types(source, path, query, "    entries", "entries").should eq(expected), caller
    end
  end
end

describe "Rest parameter binding" do
  it "expands the tuple constructor only for a known argument list" do
    path = "/tmp/tuple_forward.cr"
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {
      "Tuple.new"           => ["Tuple()"],
      "Tuple.new(1)"        => ["Tuple(Int32)"],
      "Tuple.new(1, false)" => ["Tuple(Int32, Bool)"],
      "Tuple.new(*unknown)" => [] of String,
    }.each do |tuple, expected|
      source = "def relay(*parts)\n  parts\nend\nrelay(*#{tuple})"
      index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
      query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
      forwarded_types(source, path, query, "  parts", "parts").should eq(expected), tuple
    end
  end

  it "honors overloads and preserves positional order across typed splats" do
    source = <<-CRYSTAL
      def gather
        nil
      end
      def gather(*values, enabled = false)
        values
      end
      def accept(*numbers : Int32)
        numbers
      end
      def pack(*items : *T) forall T
        items
      end
      def relay(parts : Tuple(String, Bool))
        gather(1, *parts, enabled: true)
      end
      gather()
      accept(1, 2)
      pack(1, "two")
      CRYSTAL
    path = "/tmp/rest_overloads.cr"
    query = forwarding_query({path => source})
    forwarded_types(source, path, query, "  values", "values").should eq(["Tuple(Int32, String, Bool)"])
    forwarded_types(source, path, query, "  numbers", "numbers").should eq(["Tuple(Int32, Int32)"])
    forwarded_types(source, path, query, "  items", "items").should eq(["Tuple(Int32, String)"])
  end
end

describe "Lexical parameter evidence" do
  it "distinguishes a parameter from an explicit call and a call with parentheses" do
    source = <<-CRYSTAL
      class Message
        def content : Message
          self
        end
        def consume(content)
          content
          self.content
          content()
          content.content
        end
      end
      CRYSTAL
    path = "/tmp/local_parameter.cr"
    uri = Marmennill::Utils.parse_file_uri(path)
    query = forwarding_query({path => source})
    {5 => 4, 8 => 12}.each do |row, col|
      Marmennill::Lightweight::Hover.hover(source, row, col, query, filename: path).should be_nil
      Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, col, query, filename: path).should be_nil
    end
    {6 => 9, 7 => 4}.each do |row, col|
      hover = Marmennill::Lightweight::Hover.hover(source, row, col, query, filename: path)
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# Message\ndef content()")
      targets = Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, col, query, filename: path)
      targets.not_nil!.map(&.range.start.line).should eq([0])
    end
  end

  it "refines an abstract class method input only for one verified concrete subtype" do
    source = <<-CRYSTAL
      abstract struct Frame
      end
      struct Declare < Frame
      end
      struct Delete < Frame
      end
      class Factory
        def self.make(frame : Frame)
          finish(frame)
        end
        private def self.finish(input)
          input
        end
      end
      CRYSTAL
    path = "/tmp/factory.cr"
    caller = "Factory.make(Declare.new)"
    {
      caller                                => "Declare",
      caller + "\nFactory.make(Delete.new)" => "Frame",
      caller + "\nFactory.make(unknown)"    => "Frame",
      "Factory.make(Delete.new)"            => "Delete",
      ""                                    => "Frame",
    }.each do |calls, expected|
      query = forwarding_query({path => source, "/tmp/route.cr" => calls})
      forwarded_types(source, path, query, "    finish(frame)", "frame").should eq([expected]), calls
      forwarded_types(source, path, query, "    input", "input").should eq([expected]), calls
    end
  end

  it "uses a unique restriction only when the parameter is forwarded unchanged" do
    source = <<-CRYSTAL
      class Key
      end
      class Other
      end
      class Catalog
        def key : Other
          Other.new
        end
        def order
          sort_items(unknown)
        end
        private def sort_items(key)
          each { lookup(key) }
          lookup(key)
        end
        def each(&)
          yield
        end
        def lookup(item : Key)
        end
      end
      CRYSTAL
    path = "/tmp/catalog.cr"
    {
      source                                                                                            => ["Key"],
      source.sub("def lookup(item : Key)", "def lookup(item : Other)\n  end\n  def lookup(item : Key)") => [] of String,
      source.sub("each {", "key = unknown\n    each {")                                                 => [] of String,
      source.sub("each {", "return unless key.is_a?(Key)\n    each {")                                  => [] of String,
      source.sub("sort_items(unknown)", "sort_items(Other.new)")                                        => ["Other"],
    }.each do |text, expected|
      query = forwarding_query({path => text})
      forwarded_types(text, path, query, "def sort_items(key)", "key").should eq(expected)
    end
  end

  it "does not reuse a compiled parameter after the caller was removed in an overlay" do
    path = "/tmp/outbox.cr"
    caller = "/tmp/client.cr"
    source = "class Outbox\n  def send(packet)\n    packet\n  end\nend"
    live = "Outbox.new.send(42)"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    summary = Marmennill::Lightweight::Summary.new
    site = Marmennill::Lightweight::MethodSite.new(path, 2, 7, "send")
    body = summary.method_bodies[site] = Marmennill::Lightweight::Summary::MethodBody.new
    body.arguments["packet"] = ["Int32"]
    clean = Marmennill::Lightweight::Query.new(index, summary)
    forwarded_types(source, path, clean, "    packet", "packet").should eq(["Int32"])
    {live.sub("42", "true") => ["Bool"], "" => [] of String}.each do |text, expected|
      overlay = Marmennill::Lightweight::Index.from_source(text, caller).not_nil!
      query = Marmennill::Lightweight::Query.new(index, summary, overlay: overlay)
      query.source_callers = ->(_file : String, _name : String) { {caller => text} }
      forwarded_types(source, path, query, "    packet", "packet").should eq(expected)
    end
  end

  it "uses a constructor parameter only for an unambiguous direct delegation" do
    source = <<-CRYSTAL
      class Packet
      end
      class Envelope
        def initialize(id, body : Packet)
        end
      end
      class Sender
        def wrap(payload)
          Envelope.new(self, body: payload)
        end
      end
      CRYSTAL
    path = "/tmp/envelope.cr"
    {
      source                                                                                    => ["Packet"],
      source.sub("class Envelope", "class Envelope\n  def initialize(id, body : Int32)\n  end") => [] of String,
      source.sub("def wrap(payload)", "def wrap(payload : Int32)")                              => ["Int32"],
    }.each do |text, expected|
      query = forwarding_query({path => text})
      forwarded_types(text, path, query, "body: payload", "payload").should eq(expected)
    end
  end
end

describe "Inherited helper arguments" do
  it "checks the selected instance method for implicit calls in external subclasses" do
    source = <<-CRYSTAL
      class Packet
      end
      class Decoy
      end
      abstract class Base
        private def deliver(payload)
          received = payload
        end
        protected def unpack(payload)
          processed = payload
        end
      end
      CRYSTAL
    routes = <<-CRYSTAL
      class Routes < Base
        def register(&block : Packet -> Nil)
          yield Packet.new
        end
        def route
          register do |value|
            deliver(value)
            unpack(value)
          end
        end
        def self.route
          deliver(Decoy.new)
        end
      end
      class Other < Base
        private def deliver(payload : Decoy)
        end
        def route
          deliver(Decoy.new)
        end
      end
      class Unrelated
        def route
          deliver(Decoy.new)
          unpack(Decoy.new)
        end
      end
      Routes.new.deliver(Decoy.new)
      CRYSTAL
    path = "/tmp/base.cr"
    {
      routes                                                                   => ["Packet"],
      routes.sub("deliver(value)", "deliver(unknown)")                         => [] of String,
      routes.sub("deliver(value)", "deliver(value)\n      deliver(Decoy.new)") => [] of String,
      routes.sub("deliver(value)", "self.deliver(value)")                      => ["Packet"],
      routes.sub("deliver(value)", (["deliver(value)"] * 25).join("\n      ")) => [] of String,
    }.each do |caller, expected|
      query = forwarding_query({path => source, "/tmp/routes.cr" => caller})
      forwarded_types(source, path, query, "received", "payload").should eq(expected)
      forwarded_types(source, path, query, "processed", "payload").should eq(["Packet"])
    end
  end

  it "keeps the included contract through two helpers despite unrelated calls" do
    source = <<-CRYSTAL
      class Context
      end
      class Different
      end
      module Handler
        abstract def call(context : Context)
      end
      class Local
        include Handler
        def call(context)
          check(context)
        end
        private def check(value)
          decode(value)
        end
        protected def decode(payload)
          received = payload
        end
      end
      class Other
        def call(context)
        end
      end
      Other.new.call(Different.new)
      CRYSTAL
    path = "/tmp/handler.cr"
    {source => ["Context"], source + "\nLocal.new.call(Different.new)" => ["Different"]}.each do |text, expected|
      query = forwarding_query({path => text})
      forwarded_types(text, path, query, "received", "payload").should eq(expected)
    end
  end
end

describe "Conditional helper inputs" do
  it "excludes unreachable sibling classes but keeps possible descendants in calls and results" do
    source = <<-CRYSTAL
      class Parent
      end
      class Child < Parent
      end
      class Sibling < Parent
      end
      class Driver
        def choose(item)
          selected = item.is_a?(Sibling) ? Sibling.new : Child.new
          selected
        end
        def run(item : Child)
          result = choose(item)
          deliver(Sibling.new) if item.is_a?(Sibling)
          deliver(Child.new)
          observed = result
        end
        def deliver(value)
          received = value
        end
      end
      CRYSTAL
    path = "/tmp/related.cr"
    {
      source                                      => ["Child"],
      source.sub("item : Child", "item : Parent") => ["Child", "Sibling"],
    }.each do |text, expected|
      query = forwarding_query({path => text})
      forwarded_types(text, path, query, "observed", "result").sort.should eq(expected)
      forwarded_types(text, path, query, "received", "value").sort.should eq(expected)
    end
  end

  it "refines an assignment from its incoming value and preserves a numeric shorthand default" do
    source = <<-CRYSTAL
      class Start
      end
      class Frame
        getter interval
        def initialize(@interval = 60_u16)
        end
      end
      class Driver
        def step(value : Start) : Frame?
          Frame.new
        end
        def step(value : Frame) : Start
          Start.new
        end
        def run
          value = Start.new
          if value = step(value)
            process(value)
          end
        end
        private def process(frame)
          duration = frame.interval
          {frame, duration}
        end
      end
      CRYSTAL
    path = "/tmp/guard.cr"
    query = forwarding_query({path => source})
    forwarded_types(source, path, query, "{frame", "frame").should eq(["Frame"])
    forwarded_types(source, path, query, "{frame", "duration").should eq(["UInt16"])
    conflicting = source.sub("getter interval", "getter interval\n  def reset\n    @interval = 1\n  end")
    forwarding_query({path => conflicting}).backing_ivar_types("Frame", "@interval").should be_empty
  end
end

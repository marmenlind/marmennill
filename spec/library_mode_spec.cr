require "spec"
require "file_utils"
require "../src/marmennill/requires"
require "../src/marmennill/main"

private def with_temp_project(& : String ->)
  dir = File.join(Dir.tempdir, "marmennill_lib_spec_#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(File.join(dir, "src"))
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe "Demand-driven Library Mode" do
  it "applies strict 3-tier entry_point? precedence across target, conventional lib root, and standalone" do
    # Tier 1: explicit target
    with_temp_project do |dir|
      File.write(Path[dir, "shard.yml"], "name: demo_app\nversion: 0.1.0\ntargets:\n  demo_app:\n    main: src/cli.cr\n")
      File.write(Path[dir, "src", "cli.cr"], "puts 1\n")
      File.write(Path[dir, "src", "demo_app.cr"], "module DemoApp; end\n")

      proj = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(dir))
      Marmennill::Utils.uri_to_path(proj.entry_point?.not_nil!).should eq(Path[dir, "src", "cli.cr"].to_s)
      proj.entry_point_kind.should eq(:target)
      proj.library_mode?.should be_false
    end

    # Tier 2: targetless shard falls back to conventional src/<shard_underscored>.cr
    with_temp_project do |dir|
      File.write(Path[dir, "shard.yml"], "name: my-lib\nversion: 0.1.0\n")
      File.write(Path[dir, "src", "my_lib.cr"], "module MyLib; end\n")

      proj = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(dir))
      Marmennill::Utils.uri_to_path(proj.entry_point?.not_nil!).should eq(Path[dir, "src", "my_lib.cr"].to_s)
      proj.entry_point_kind.should eq(:library_root)
      proj.library_mode?.should be_true
    end

    # Tier 3: targetless shard without conventional root stays nil
    with_temp_project do |dir|
      File.write(Path[dir, "shard.yml"], "name: orphan_pkg\nversion: 0.1.0\n")
      File.write(Path[dir, "src", "other.cr"], "module Other; end\n")

      proj = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(dir))
      proj.entry_point?.should be_nil
      proj.entry_point_kind.should eq(:none)
      proj.library_mode?.should be_false
    end
  end

  it "resolves depth-2 caller witnesses without same-name guessing on intentional unknowns" do
    types_src = <<-'CRYSTAL'
    module LibDemo
      class Ledger
        def initialize(@prefix : String)
        end

        def process(entry) : String
          entry.label
        end
      end

      class Scanner
        def initialize(@limit : Int32)
        end

        def process(item) : Int32
          item.weight + @limit
        end
      end

      module OrphanHelper
        def self.transform(raw)
          raw
        end

        def self.format(label : String, count : Int32 = 1) : String
          "#{label}:#{count}"
        end
      end

      class UnrelatedSibling
        def compute(raw : String)
          raw.size
        end
      end
    end
    CRYSTAL

    caller_src = <<-'CRYSTAL'
    module LibDemo
      struct Entry
        getter label : String
        def initialize(@label : String)
        end
      end

      class Coordinator
        def route(ep : Entry, ledger : Ledger) : String
          forward(ledger, ep)
        end

        private def forward(ledger : Ledger, item) : String
          ledger.process(item)
        end
      end
    end
    CRYSTAL

    idx1 = Marmennill::Lightweight::Index.from_source(types_src, "/tmp/types.cr").not_nil!
    idx2 = Marmennill::Lightweight::Index.from_source(caller_src, "/tmp/caller.cr").not_nil!
    merged = Marmennill::Lightweight::Index.merge([idx1, idx2])
    query = Marmennill::Lightweight::Query.new(merged)
    query.source_callers = ->(filename : String, method : String) do
      filename == "/tmp/types.cr" && method == "process" ? {"/tmp/caller.cr" => caller_src} : ({} of String => String)
    end

    # Depth-2 verified caller witness: route(ep : Entry, ledger) -> forward(ledger, item) -> ledger.process(item)
    lines = types_src.lines(chomp: false)
    entry_line = lines.index(&.includes?("entry.label")).not_nil!
    entry_col = lines[entry_line].index("entry").not_nil!
    hover_entry = Marmennill::Lightweight::Hover.hover(types_src, entry_line, entry_col, query, filename: "/tmp/types.cr").not_nil!
    hover_entry.contents.as(LSP::MarkupContent).value.should contain("entry : LibDemo::Entry")

    # Disambiguation: Scanner#process must NOT pick up Entry from Ledger#process callers
    item_line = lines.index(&.includes?("item.weight")).not_nil!
    item_col = lines[item_line].index("item").not_nil!
    Marmennill::Lightweight::Hover.hover(types_src, item_line, item_col, query, filename: "/tmp/types.cr").should be_nil

    # Intentional unknown: OrphanHelper.transform(raw) MUST NOT guess Int32/String from sibling defs
    raw_line = lines.index(&.includes?("raw\n")).not_nil!
    raw_col = lines[raw_line].index("raw").not_nil!
    Marmennill::Lightweight::Hover.hover(types_src, raw_line, raw_col, query, filename: "/tmp/types.cr").should be_nil
  end

  it "preserves symbolic generic parameters inside uninstantiated bodies" do
    src = <<-'CRYSTAL'
    class Box(T)
      def initialize(@value : T)
      end

      def unwrap : T
        @value
      end
    end
    CRYSTAL

    index = Marmennill::Lightweight::Index.from_source(src, "/tmp/box.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = src.lines(chomp: false)
    val_line = lines.index(&.includes?("@value\n")).not_nil!
    val_col = lines[val_line].index("@value").not_nil!

    hover = Marmennill::Lightweight::Hover.hover(src, val_line, val_col, query, filename: "/tmp/box.cr").not_nil!
    hover.contents.as(LSP::MarkupContent).value.should contain("@value : T")
  end
end

private def with_library_results(source : String, &)
  with_temp_project do |dir|
    path = File.join(dir, "src", "entries.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    File.write(path, source)
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    lines = source.lines
    yield ->(fragment : String, token : String) {
      row = lines.index!(&.includes?(fragment))
      col = lines[row].index!(token)
      hover = Marmennill::Lightweight::Hover.hover(source, row, col, query, filename: path)
      targets = Marmennill::Lightweight::TypeDefinition.type_definitions(source, uri, row, col, query, filename: path)
      signature = hover.try(&.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n"))
      files = targets.try(&.map { |target| File.basename(target.uri) }) || [] of String
      {signature, files}
    }
  end
end

describe "Source library call results" do
  it "keeps unmatched string values, assigned locals and implicit nil branches" do
    source = <<-'CRYSTAL'
      module Labels
        def self.decode(text, fallback)
          case (original = text).try(&.downcase)
          when nil then fallback
          when "on", "yes" then true
          when "off" then false
          else raise "invalid"
          end
        end

        def self.saved(text)
          normalized : String? = (original = text).try(&.downcase)
          case normalized
          when nil then false
          when "ok" then true
          else original
          end
        end

        def self.partial(text)
          case text
          when "valid" then 1
          end
        end

        def self.early(text)
          case text
          when "yes" then return true
          when "other" then return "other"
          end
          2
        end

        def self.pattern(text)
          case text
          when /ok/ then 1
          else false
          end
        end

        def self.unused(text : String?, missing, flag : Bool)
          Labels.decode(text, false)
          Labels.decode(text, missing)
          Labels.decode(text, flag ? false : missing)
          Labels.decode(missing, true)
          Labels.saved(text)
          Labels.partial("other")
          Labels.early(text)
          Labels.pattern(text)
        end
      end
      CRYSTAL
    with_library_results(source) do |probe|
      signature, targets = probe.call("Labels.decode(text, false)", "decode")
      signature.should eq("# Labels\ndef self.decode(text, fallback) : Bool")
      targets.should contain("bool.cr")
      signature, targets = probe.call("Labels.saved(text)", "saved")
      signature.should eq("# Labels\ndef self.saved(text) : Bool | String | Nil")
      targets.should contain("bool.cr")
      targets.should contain("string.cr")
      signature, targets = probe.call("Labels.partial", "partial")
      signature.should eq("# Labels\ndef self.partial(text) : Int32 | Nil")
      targets.should contain("int.cr")
      signature, targets = probe.call("Labels.early(text)", "early")
      signature.should eq("# Labels\ndef self.early(text) : Bool | String | Int32")
      targets.should contain("bool.cr")
      targets.should contain("string.cr")
      targets.should contain("int.cr")
      # The subject is unknown, but every returning branch is Bool when
      # the fallback is true. An unknown fallback still blocks inference.
      signature, targets = probe.call("Labels.decode(missing, true)", "decode")
      signature.should eq("# Labels\ndef self.decode(text, fallback) : Bool")
      targets.should contain("bool.cr")
      {"Labels.decode(text, missing)", "Labels.decode(text, flag", "Labels.pattern(text)"}.each do |call|
        token = call.partition('.').last.partition('(').first
        signature, targets = probe.call(call, token)
        signature.not_nil!.should end_with(")")
        targets.should be_empty
      end
    end
  end

  it "uses evaluated constants as arguments and enum members as receiver values" do
    source = <<-'CRYSTAL'
      module Delivery
        enum Phase
          Ready
          Waiting
        end

        class Channel
          @phase = Phase::Waiting
          SIZE = 4 * 512
          LIMIT = UInt32::MAX.to_i64

          def ready
            @phase.ready?
          end

          def change
            @phase = Phase::Ready
          end

          def select_value(first, second)
            first < second ? first : second
          end

          def preview
            select_value(1, SIZE // 8)
            select_value(1_i64, LIMIT)
            ready
          end
        end
      end
      CRYSTAL
    with_library_results(source) do |probe|
      {"select_value(1, SIZE // 8)" => "Int32", "select_value(1_i64, LIMIT)" => "Int64"}.each do |call, expected|
        signature, targets = probe.call(call, "select_value")
        signature.not_nil!.should end_with(" : #{expected}")
        targets.should contain("int.cr")
      end
      signature, targets = probe.call("      ready", "ready")
      signature.not_nil!.should end_with(" : Bool")
      targets.should contain("bool.cr")
    end
  end

  it "combines verified implementations and rejects incomplete or ambiguous results" do
    source = <<-'CRYSTAL'
      abstract class Endpoint
        abstract def finish
        abstract def pending
      end

      class Writer < Endpoint
        def finish
          true
        end

        def pending
          true
        end
      end

      class Reader < Endpoint
        def finish
        end

        def pending
          unknown_result
        end
      end

      class Sender
        def initialize(@endpoint : Endpoint)
        end

        def close
          @endpoint.finish
        end

        def waiting
          @endpoint.pending
        end

        def send(value : String) : Int32
          1
        end

        def send(value : Int32) : String
          "one"
        end

        def forward(value)
          send(value)
        end

        def mark(value : Int32) : Int32
          1
        end

        def mark(value : String)
          unknown_result
        end

        def select_result(value)
          case value
          when nil then false
          else value
          end
        end
      end

      def unused(sender : Sender, choice : String | Int32, endpoint : Writer | Reader, unknown)
        sender.close
        sender.waiting
        sender.forward(choice)
        sender.forward(unknown)
        sender.forward(1)
        sender.select_result(sender.mark(choice))
        sender.select_result(sender.mark(unknown))
        sender.select_result(endpoint.pending)
        sender.select_result(sender.mark(1))
      end
      CRYSTAL
    with_library_results(source) do |probe|
      signature, targets = probe.call("sender.close", "close")
      signature.should eq("# Sender\ndef close() : Bool | Nil")
      targets.should contain("bool.cr")
      signature, targets = probe.call("sender.forward(1)", "forward")
      signature.should eq("# Sender\ndef forward(value) : String")
      targets.should contain("string.cr")
      signature, targets = probe.call("sender.select_result(sender.mark(1))", "select_result")
      signature.not_nil!.should end_with(" : Int32")
      targets.should contain("int.cr")
      {
        "sender.waiting", "sender.forward(choice)", "sender.forward(unknown)",
        "sender.select_result(sender.mark(choice))", "sender.select_result(sender.mark(unknown))",
        "sender.select_result(endpoint.pending)",
      }.each do |call|
        signature, targets = probe.call(call, call.partition('.').last.partition('(').first)
        signature.not_nil!.should end_with(")")
        targets.should be_empty
      end
    end
  end
end

describe "Tuple factory results" do
  it "replays tuple positions, rescued yields and forwarded receivers after a provider edit" do
    provider = <<-CRYSTAL
      class Source
      end
      class Start
      end
      class Finish
      end
      class Stream(T)
        def each(& : T ->)
        end
      end
      class Factory
        def self.wrap(value, current = nil, &)
          current ||= value
          {current, yield(current, true)}
        rescue
          current = value
          {current, yield(current, false)}
        end
        def self.make
          wrap(Source.new) { |origin, flag| Stream(Start).new }
        end
        def self.choose(flag)
          flag ? {1, Stream(Start).new} : {2, Stream(Finish).new}
        end
        def self.items(flag)
          _, stream = choose(flag)
          stream
        end
      end
      CRYSTAL
    consumer = <<-CRYSTAL
      class Use
        def run(flag : Bool)
          head, tail = Factory.make
          forward(tail)
          Factory.items(flag).each { |either| either }
        end
        def forward(input)
          input.each { |item| item }
        end
      end
      CRYSTAL
    provider_path = "/tmp/provider.cr"
    path = "/tmp/consumer.cr"
    uri = Marmennill::Utils.parse_file_uri(path)
    original = Marmennill::Lightweight::Index.from_source(provider, provider_path).not_nil!
    index = Marmennill::Lightweight::Index.merge([original, Marmennill::Lightweight::Index.from_source(consumer, path).not_nil!])
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {"Start", "Finish", "Start"}.each_with_index do |selected, i|
      source = provider.sub("Stream(Start).new", "Stream(#{selected}).new")
      overlay = Marmennill::Lightweight::Index.from_source(source, provider_path) unless i == 0
      query = Marmennill::Lightweight::Query.new(index, overlay: overlay, secondary: prelude)
      read = ->(file : String) { file == provider_path ? source : nil }
      {"head" => "Source", "tail" => "Stream(#{selected})", "item" => selected, "either" => "Start | Finish"}.each do |name, type|
        line = consumer.lines.index!(&.includes?(name == "item" ? "|item|" : name))
        column = consumer.lines[line].rindex!(name)
        hover = Marmennill::Lightweight::Hover.hover_and_reason(consumer, line, column, query, filename: path, read_source: read)[0]
        hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]?).should eq("#{name} : #{type}"), name
        targets = Marmennill::Lightweight::TypeDefinition.type_definitions(consumer, uri, line, column, query, filename: path, read_source: read)
        expected = type.split(" | ").map { |part| source.lines.index!(&.starts_with?("class #{part.partition('(').first}")) }
        targets.not_nil!.map(&.range.start.line).sort.should eq(expected), name
      end
    end
  end
end

describe "Guarded tuple factories" do
  it "keeps positional rest evidence when a compiled expansion shares its declaration" do
    path = "/tmp/rest_expansion.cr"
    source = <<-CRYSTAL
      class Merge
        def self.call(*items, more : Enumerable? = nil)
          combine(items, more)
        end
      end
      Merge.call(1)
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    method = index.types["Merge"].methods_named("call").first
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {method.location => ["Tuple(Int32)"], Crystal::Location.new(path, 8, 3) => [] of String}.each do |location, expected|
      summary = Marmennill::Lightweight::Summary.new
      compiled = Marmennill::Lightweight::SummaryType.new("Merge")
      args = [Marmennill::Lightweight::ArgInfo.new("value", "Int32")]
      compiled.methods << method.copy_with(args: args, location: location, name_location: nil, return_type: "Tuple(Int32)")
      summary.types[compiled.name] = compiled
      summary.prepare_lookup_tables
      query = Marmennill::Lightweight::Query.new(index, summary, secondary: prelude)
      inference = Marmennill::Lightweight::Inference.for(source, 3, 5, query, filename: path).not_nil!
      inference.types_for("items").should eq(expected)
      inference.types_for("more").should eq(["Nil"]) unless expected.empty?
    end
  end

  it "uses verified defaults, rejects conflicting values and drops truncated rest evidence" do
    path = "/tmp/rest.cr"
    body = <<-CRYSTAL
      class Merge
        def self.call(*items, more : Enumerable? = nil)
          combine(items, more)
        end
        def self.combine(first, second)
          return first if second.nil? || second.empty?
          return second if first.nil? || first.empty?
          "other"
        end
      end
      CRYSTAL
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {
      "Merge.call"                        => {["Tuple()"], ["Nil"]},
      "Merge.call(1)"                     => {["Tuple(Int32)"], ["Nil"]},
      "Merge.call\nMerge.call(more: [1])" => {["Tuple()"], ["Enumerable(T)", "Nil"]},
      "Merge.call\nMerge.call(unknown)"   => {[] of String, ["Enumerable(T)", "Nil"]},
      "Merge.call\nMerge.call(*unknown)"  => {[] of String, ["Enumerable(T)", "Nil"]},
      "Merge.call\n" * 25                 => {[] of String, ["Enumerable(T)", "Nil"]},
      ""                                  => {[] of String, ["Enumerable(T)", "Nil"]},
    }.each do |caller, (items, more)|
      source = "#{body}\n#{caller}"
      index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
      query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
      inference = Marmennill::Lightweight::Inference.for(source, 3, 5, query, filename: path).not_nil!
      inference.types_for("items").should eq(items), caller
      inference.types_for("more").should eq(more), caller
      if more == ["Nil"]
        hover = Marmennill::Lightweight::Hover.hover(source, 2, 5, query, filename: path).not_nil!
        hover.contents.as(LSP::MarkupContent).value.lines[2].should end_with(" : #{items.first}")
      end
    end
  end
end

describe "Tuple evidence across files" do
  it "uses a compiled default argument wrapper only at the original declaration" do
    path = "/tmp/default_argument.cr"
    source = <<-CRYSTAL
      class Connection
        def channel(id = nil)
          unknown
        end
        def open
          {channel, true}
        end
      end
      channel, flag = Connection.new.open
      {channel, flag}
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    method = index.types["Connection"].methods_named("channel").first
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {method.location => ["String"], Crystal::Location.new(path, 9, 3) => [] of String}.each do |location, expected|
      summary = Marmennill::Lightweight::Summary.new
      compiled = Marmennill::Lightweight::SummaryType.new("Connection")
      compiled.methods << method.copy_with(args: [] of Marmennill::Lightweight::ArgInfo, location: location, name_location: nil, return_type: "String")
      summary.types[compiled.name] = compiled
      summary.prepare_lookup_tables
      query = Marmennill::Lightweight::Query.new(index, summary, secondary: prelude)
      result = Marmennill::Lightweight::Inference.for(source, source.lines.size, 2, query, filename: path).not_nil!
      result.types_for("channel").should eq(expected)
      result.types_for("flag").should eq(["Bool"])
    end
  end

  it "invalidates a compiled wrapper when its tuple provider changes" do
    path = "/tmp/wrapper.cr"
    provider = "/tmp/producer.cr"
    source = <<-CRYSTAL
      class Facade
        def self.pair
          Provider.wrap { |key| key }
        end
      end
      first, second = Facade.pair
      {first, second}
      CRYSTAL
    old = <<-CRYSTAL
      class Before
      end
      class After
      end
      class Provider
        def self.wrap(&)
          {1, yield Before.new}
        end
      end
      CRYSTAL
    wrapper = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    index = Marmennill::Lightweight::Index.merge([wrapper, Marmennill::Lightweight::Index.from_source(old, provider).not_nil!])
    summary = Marmennill::Lightweight::Summary.new
    compiled = Marmennill::Lightweight::SummaryType.new("Facade")
    compiled.methods << wrapper.types["Facade"].methods_named("pair").first.copy_with(return_type: "Tuple(Int32, Before)")
    summary.types[compiled.name] = compiled
    summary.prepare_lookup_tables
    {"Before", "After", "Before"}.each_with_index do |type, i|
      current = old.sub("Before.new", "#{type}.new")
      overlay = Marmennill::Lightweight::Index.from_source(current, provider) unless i == 0
      query = Marmennill::Lightweight::Query.new(index, summary, overlay: overlay)
      read = ->(file : String) { file == provider ? current : nil }
      line = source.lines.size - 1
      column = source.lines.last.index!("second")
      hover = Marmennill::Lightweight::Hover.hover_and_reason(source, line, column, query, filename: path, read_source: read)[0]
      hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]?).should eq("second : #{type}")
      locations = Marmennill::Lightweight::TypeDefinition.type_definitions(source, Marmennill::Utils.parse_file_uri(path), line, column, query, filename: path, read_source: read)
      locations.not_nil!.map(&.range.start.line).should eq([type == "After" ? 2 : 0])
    end
  end

  it "specializes generic block inputs only with consistent tuple callers" do
    source = <<-CRYSTAL
      class Sink
        def self.write(data : Enumerable)
          data.to_a.map { |element| element }
        end
        def send(values : Enumerable)
          Sink.write(values)
        end
      end
      CRYSTAL
    path = "/tmp/dispatch.cr"
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {
      "Sink.new.send(Tuple.new)"                     => {"Tuple()", ["NoReturn"]},
      "Sink.new.send({1, true})"                     => {"Tuple(Int32, Bool)", ["Int32", "Bool"]},
      "Sink.new.send(Tuple.new)\nSink.new.send({1})" => {"Enumerable(T)", ["T"]},
      "Sink.new.send(Tuple.new)\n" * 25              => {"Enumerable(T)", ["T"]},
      ""                                             => {"Enumerable(T)", ["T"]},
    }.each do |caller, (receiver, elements)|
      text = "#{source}\n#{caller}"
      index = Marmennill::Lightweight::Index.from_source(text, path).not_nil!
      query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
      result = Marmennill::Lightweight::Inference.for(text, 3, text.lines[2].rindex!("element") + 1, query, filename: path).not_nil!
      result.types_for("data").should eq([receiver]), caller
      result.types_for("element").should eq(elements), caller
    end
  end
end

describe "Abstract receivers in library bodies" do
  it "selects each included contract before merging nested block inputs" do
    source = <<-'CRYSTAL'
      class Receipt
        def stamp
        end
      end
      class Invoice
        def stamp
        end
      end
      module Stream(T)
        abstract def deliver(& : T -> Nil)
        def replay
          self.deliver do |item|
            item.stamp
          end
        end
      end
      module Forward(U)
        include Stream(U)
      end
      abstract class Left
        include Forward(Receipt)
        def deliver(& : Receipt -> Nil)
          yield Receipt.new
        end
      end
      class Right
        include Stream(Invoice)
        def deliver(& : Invoice -> Nil)
          yield Invoice.new
        end
      end
      class Other
        def deliver(& : Other -> Nil)
          yield self
        end
        def stamp
        end
      end
      CRYSTAL
    path = "/tmp/stream.cr"
    uri = Marmennill::Utils.parse_file_uri(path)
    lines = source.lines
    row = lines.index!(&.includes?("self.deliver"))
    col = lines[row].index!("deliver")
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    implementations = Marmennill::Lightweight::Definitions.definitions(source, uri, row, col, query)
    implementations.not_nil!.map(&.range.start.line).sort.should eq([21, 27])
    targets = Marmennill::Lightweight::Definitions.definitions(source, uri, row + 1, lines[row + 1].index!("stamp"), query)
    targets.not_nil!.map(&.range.start.line).sort.should eq([1, 5])

    {"class Missing\n  include Stream(Unknown)\nend", "class Open(V)\n  include Stream(V)\nend",
     "class Wrong\n  include Stream(Invoice)\n  def deliver(& : Receipt -> Nil)\n  end\nend",
     "class Conflict\n  include Stream(Invoice)\n  include Stream(Receipt)\nend"}.each do |extra|
      text = "#{source}\n#{extra}"
      query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_source(text, path).not_nil!)
      Marmennill::Lightweight::Definitions.definitions(text, uri, row + 1, lines[row + 1].index!("stamp"), query).should be_nil
    end
  end

  it "requires a unique implementation for each receiver before replaying a block argument" do
    source = <<-'CRYSTAL'
      class Message
        def each(& : Label -> Nil)
          yield Label.new
        end
      end
      class Label
      end
      abstract class Endpoint
        abstract def push(value)
      end
      class Sink < Endpoint
        def push(value)
          value.each do |label|
            label
          end
        end
      end
      class Peer < Endpoint
        def push(value)
        end
      end
      class Other
        def push(value)
        end
      end
      abstract class Feed
        abstract def each(& : Message -> Nil)
      end
      CRYSTAL
    caller = <<-'CRYSTAL'
      def forward(feed : Feed, target : Endpoint)
        feed.each do |message|
          target.push(message)
        end
      end
      CRYSTAL
    path = "/tmp/sink.cr"
    {
      {source, caller, ["Label"]},
      {"#{source}\n#{caller}", "", ["Label"]},
      {"#{source}\n#{caller}", caller.sub("target.push(message)", "target.push(Other.new)"), [] of String},
      {source, caller.sub("target : Endpoint", "target : Other"), [] of String},
      {source, caller.sub("target : Endpoint", "target : Endpoint | Other"), [] of String},
      {source, caller.sub("target.push(message)", "target.push(message)\n    target.push(Other.new)"), [] of String},
      {source, caller.sub("target.push(message)", "target.push(unknown)"), [] of String},
      {source, caller.sub("target.push(message)", "target.push(message)\n    target.push(unknown)"), [] of String},
      {source, caller.sub("target.push(message)", (["target.push(message)"] * 25).join("\n    ")), [] of String},
      {source.sub("class Peer < Endpoint", "class Peer < Endpoint\n  def push(value : Message)\n  end"), caller, [] of String},
      {source + "\nclass Missing < Endpoint\nend", caller, [] of String},
    }.each do |text, calls, expected|
      files = {path => text, "/tmp/forward.cr" => calls}
      index = Marmennill::Lightweight::Index.merge(files.map { |file, body| Marmennill::Lightweight::Index.from_source(body, file).not_nil! })
      query = Marmennill::Lightweight::Query.new(index)
      query.source_callers = ->(file : String, name : String) { files.reject { |other, _| other == file } }
      row = text.lines.index! { |line| line.strip == "label" }
      inference = Marmennill::Lightweight::Inference.for(text, row + 1, 7, query, filename: path).not_nil!
      inference.types_for("label").should eq(expected), calls
      next unless text == source && calls == caller
      {"Sink", "Peer"}.each do |owner|
        methods = index.types[owner].methods
        method = methods.find!(&.name.==("push"))
        methods << method.copy_with(args: [method.args.first.copy_with(restriction: "Message")])
      end
      index.prepare_method_lookup
      compiled = Marmennill::Lightweight::Query.new(index)
      compiled.source_callers = query.source_callers
      inference = Marmennill::Lightweight::Inference.for(text, row + 1, 7, compiled, filename: path).not_nil!
      inference.types_for("label").should eq(["Label"])
    end
  end

  it "narrows a guarded block receiver only when the selected helper cannot return" do
    source = <<-'CRYSTAL'
      class Delivery
      end
      class ChannelSource
        def read(& : Delivery -> Nil)
          yield Delivery.new
        end
      end
      class Other
      end
      class Controller < Parent
        def handle(input : ChannelSource | Other)
          unless input.is_a?(ChannelSource)
            reject("unsupported")
          end
          input.read do |delivery|
            delivery
          end
        end
      end
      CRYSTAL
    provider = <<-'CRYSTAL'
      abstract class Parent
        private def reject(message)
          stop(message)
        end
        private def stop(message)
          raise message
        end
      end
      CRYSTAL
    path = "/tmp/controller.cr"
    dep = "/tmp/guard.cr"
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    base = Marmennill::Lightweight::Index.merge([Marmennill::Lightweight::Index.from_source(source, path).not_nil!,
                                                 Marmennill::Lightweight::Index.from_source(provider, dep).not_nil!])
    {
      {provider, ["Delivery"]},
      {provider.sub("raise message", "nil"), [] of String},
      {provider.sub("raise message", "return if unknown\n    raise message"), [] of String},
      {provider, ["Delivery"]},
    }.each do |text, expected|
      overlay = Marmennill::Lightweight::Index.from_source(text, dep) if text != provider
      query = Marmennill::Lightweight::Query.new(base, overlay: overlay, secondary: prelude)
      reader = ->(file : String) { text if file == dep }
      row = source.lines.index! { |line| line.strip == "delivery" }
      inference = Marmennill::Lightweight::Inference.for(source, row + 1, 7, query, filename: path, read_source: reader).not_nil!
      inference.types_for("delivery").should eq(expected), text
    end
  end
end

describe "Inherited library fields" do
  it "keeps hover and type definition on the declaring owner's types across provider edits" do
    provider = <<-CRYSTAL
      module Portal
        class Endpoint
        end
      end
      module Domain
        class Payload
        end
        class Replacement
        end
        class Owner
          @selected : Payload?
          def initialize(@param : Payload, @endpoint : ::Portal::Endpoint)
          end
          def param : Replacement
            Replacement.new
          end
        end
      end
      CRYSTAL
    consumer = <<-CRYSTAL
      require "./owner"
      module Client
        class Payload
        end
        module Portal
          class Endpoint
          end
        end
        class Child < ::Domain::Owner
          @@param : Payload = Payload.new
          def read(param : Payload)
            copied = @param
            @selected = ::Domain::Payload.new
            {param, @param, @endpoint, @selected, @@param, copied}
          end
        end
      end
      CRYSTAL
    with_temp_project do |root|
      previous_cache = ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"]?
      ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = File.join(root, ".snapshots")
      File.write(File.join(root, "shard.yml"), "name: example\nversion: 0.1.0\n")
      path = File.join(root, "src", "example.cr")
      owner = File.join(root, "src", "owner.cr")
      File.write(path, consumer)
      File.write(owner, provider)
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(path)
      {path, owner}.each do |file|
        workspace.open_document(LSP::DidOpenTextDocumentParams.new(
          text_document: LSP::TextDocumentItem.new(uri: Marmennill::Utils.path_to_uri(file), language_id: "crystal", version: 1, text: File.read(file))))
      end
      row = consumer.lines.index!(&.includes?("{param"))
      check = ->(token : String, type : String?) do
        position = LSP::Position.new(line: row, character: consumer.lines[row].index!(token))
        hover = workspace.hover(server, uri, position)
        hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]?).should eq(type.try { |name| "#{token} : #{name}" })
        targets = workspace.type_definitions(server, uri, position)
        if type
          file, source = type.starts_with?("Client::") ? {path, consumer} : {owner, provider}
          line = source.lines.index! { |text| text.strip == "class #{type.rpartition("::").last}" }
          targets.map { |target| {target.uri, target.range.start.line} }.should eq([{Marmennill::Utils.path_to_uri(file), line}])
        else
          targets.should be_empty
        end
      end
      edit = ->(source : String, version : Int32) do
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: Marmennill::Utils.path_to_uri(owner), version: version),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: source)]))
      end
      original = -> do
        check.call("@param", "Domain::Payload")
        check.call("copied", "Domain::Payload")
        check.call("@endpoint", "Portal::Endpoint")
        check.call("@selected", "Domain::Payload")
        check.call("param", "Client::Payload")
        check.call("@@param", "Client::Payload")
      end
      original.call
      workspace.compile(server, uri, wants_doc: true).not_nil!.committed.should be_true
      original.call
      edit.call(provider.sub("@param : Payload", "@param : Replacement"), 2)
      check.call("@param", "Domain::Replacement")
      check.call("copied", "Domain::Replacement")
      edit.call(provider.sub("@param", "@removed"), 3)
      check.call("@param", nil)
      check.call("copied", "Domain::Replacement")
      check.call("@endpoint", "Portal::Endpoint")
      edit.call(provider.sub("@param : Payload", "@param = Payload.build"), 4)
      check.call("@param", nil)
      edit.call(provider.sub("@param : Payload", "@param : ::Replacement"), 5)
      check.call("@param", nil)
      edit.call(provider.sub("class Payload", "class Removed"), 6)
      check.call("@param", nil)
      edit.call(provider.sub("@param", "@removed").sub("def param", "def other"), 7)
      check.call("copied", nil)
      edit.call(provider, 8)
      original.call
    ensure
      workspace.try(&.shutdown)
      ENV["MARMENNILL_SNAPSHOT_CACHE_DIR"] = previous_cache
    end
  end
end

describe "Class-valued library receivers" do
  it "qualifies class-valued factories in the provider and follows edits through construction" do
    provider = <<-CRYSTAL
      module Registry
        class First
        end
        class Second
        end
        abstract class Adapter
          def settings : First
            First.new
          end
        end
        class Replacement
          def settings : Second
            Second.new
          end
        end
        def self.catalog
          @@catalog ||= {} of String => Adapter.class
        end
        def self.fetch(key) : Adapter.class
          catalog[key]? || raise "missing"
        end
        def self.build(key)
          fetch(key).new
        end
      end
      CRYSTAL
    consumer = <<-CRYSTAL
      class Adapter
      end
      class Example
        class Adapter
        end
        def run(key : String)
          item = Registry.build(key)
          result = item.settings
          direct = Registry.fetch(key).new
          direct.settings
        end
      end
      CRYSTAL
    dep = "/tmp/registry.cr"
    path = "/tmp/example.cr"
    uri = Marmennill::Utils.parse_file_uri(path)
    index = Marmennill::Lightweight::Index.merge([Marmennill::Lightweight::Index.from_source(provider, dep).not_nil!,
                                                  Marmennill::Lightweight::Index.from_source(consumer, path).not_nil!])
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    {"Adapter", "Replacement", "Adapter"}.each_with_index do |selected, i|
      source = provider.gsub("Adapter.class", "#{selected}.class")
      overlay = Marmennill::Lightweight::Index.from_source(source, dep) unless i == 0
      query = Marmennill::Lightweight::Query.new(index, overlay: overlay, secondary: prelude)
      read = ->(file : String) { file == dep ? source : nil }
      result = selected == "Adapter" ? "First" : "Second"
      receiver = selected == "Adapter" ? "Registry::Adapter+" : "Registry::Replacement"
      catalog = source.lines.index!(&.includes?("catalog[key]"))
      hover = Marmennill::Lightweight::Hover.hover(source, catalog, source.lines[catalog].index!("catalog"), query, filename: dep)
      hover.try(&.contents.as(LSP::MarkupContent).value.lines[1..2]).should eq(["# Registry", "def self.catalog() : Hash(String, Registry::#{selected}.class)"])
      {"item" => receiver, "fetch" => "#{receiver}.class", "new" => receiver, "result" => "Registry::#{result}"}.each do |token, type|
        line = consumer.lines.index!(&.includes?(token))
        col = consumer.lines[line].index!(token)
        hover = Marmennill::Lightweight::Hover.hover_and_reason(consumer, line, col, query, filename: path, read_source: read)[0]
        (hover.try(&.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n")) || "").should end_with(" : #{type}"), token
      end
      {"item.settings", "direct.settings"}.each do |fragment|
        line = consumer.lines.index!(&.includes?(fragment))
        col = consumer.lines[line].index!("settings")
        definitions = Marmennill::Lightweight::Definitions.definitions_and_reason(consumer, uri, line, col, query, filename: path, read_source: read)[0]
        targets = Marmennill::Lightweight::TypeDefinition.type_definitions(consumer, uri, line, col, query, filename: path, read_source: read)
        definitions.try(&.map(&.range.start.line)).should eq([source.lines.index!(&.includes?("def settings : #{result}"))])
        targets.try(&.map(&.range.start.line)).should eq([source.lines.index!(&.includes?("class #{result}"))])
      end
    end
  end
end

describe "Metaclass dispatch" do
  it "keeps guarded class values, exact literals and explicit constructor results distinct" do
    source = <<-CRYSTAL
      module Services
        abstract class Endpoint
          def self.label : String
            "endpoint"
          end
          def label : Int32
            1
          end
        end
        class Local < Endpoint
        end
        class Remote < Endpoint
        end
        class Special < Remote
        end
        class Factory
          def self.new : Local
            Local.new
          end
        end
        def self.chosen(key)
          registry = {"local" => Local}
          registry[key]? || raise "missing"
        end
        def self.run(k : Endpoint.class, catalog : Hash(String, Endpoint.class), key : String, mixed : Local | Local.class, remote : Remote.class)
          direct = k.new
          picked = catalog[key]? || raise "missing"
          indirect = picked.new
          class_label = picked.label
          instance_label = indirect.label
          kind = Remote
          concrete = kind.new
          dynamic = remote.new
          literal = chosen(key).new
          factory = Factory
          custom = factory.new
          uncertain = mixed.new
        end
      end
      CRYSTAL
    with_library_results(source) do |probe|
      {
        "direct"         => "Services::Endpoint+",
        "picked"         => "Services::Endpoint+.class",
        "indirect"       => "Services::Endpoint+",
        "class_label"    => "String",
        "instance_label" => "Int32",
        "kind"           => "Services::Remote.class",
        "concrete"       => "Services::Remote",
        "dynamic"        => "Services::Remote+",
        "literal"        => "Services::Local",
        "custom"         => "Services::Local",
      }.each do |local, type|
        signature, _ = probe.call("  #{local} =", local)
        signature.should eq("#{local} : #{type}")
      end
      signature, targets = probe.call("uncertain =", "uncertain")
      signature.should be_nil
      targets.should be_empty
    end
  end
end

describe "Abstract library receivers" do
  it "distinguishes a virtual self passed to a verified interface from a declaration alone" do
    source = <<-CRYSTAL
      module Handler
        abstract def handle(message : Message)
        abstract def skip(message : Message)
      end
      abstract class Message
        def submit(to : Handler)
          to.handle(self)
        end
        protected def discard(to : Handler)
          to.skip(self)
        end
      end
      class Writer
        include Handler
        def handle(message : Message)
          consume(message)
        end
        def skip(message : Message)
          ignore(message)
        end
      end
      class Reader
        include Handler
        def handle(message : Message)
        end
        def skip(message : Message)
        end
      end
      CRYSTAL
    with_library_results(source) do |probe|
      probe.call("to.handle", "self")[0].should eq("self : Message+")
      probe.call("consume(message)", "message")[0].should eq("message : Message+")
      probe.call("ignore(message)", "message")[0].should eq("message : Message")
      probe.call("def handle(message : Message)", "Message")[0].should eq("Message")
    end
    with_library_results(source.sub("to.handle(self)", "nil")) do |probe|
      probe.call("consume(message)", "message")[0].should eq("message : Message")
    end
  end
end

describe "Generic contract callers" do
  it "keeps each receiver's evidence separate through edits and ignores unreachable callers" do
    source = <<-CRYSTAL
      require "./routes"
      class Packet
      end
      class Reply
      end
      module Builder
        abstract def build(input)
      end
      module Session(T)
        def prepared
          Adapter(T).new(self)
        end
        struct Adapter(T)
          include Builder
          def initialize(@session : T)
          end
          def build(input)
            @session.submit(input)
          end
        end
      end
      class First
        include Session(First)
        def submit(payload)
          first_result = payload
        end
      end
      class Second
        include Session(Second)
        def submit(payload)
          second_result = payload
        end
      end
      CRYSTAL
    routes = <<-CRYSTAL
      def send_first(receiver : First, value : Packet)
        receiver.prepared.build(value)
      end
      def send_second(receiver : Second, value : Reply)
        receiver.prepared.build(value)
      end
      CRYSTAL
    with_temp_project do |root|
      File.write(File.join(root, "shard.yml"), "name: example\nversion: 0.1.0\n")
      path = File.join(root, "src", "example.cr")
      provider = File.join(root, "src", "routes.cr")
      File.write(path, source)
      File.write(provider, routes)
      File.write(File.join(root, "src", "unused.cr"), "First.new.prepared.build(Reply.new)")
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      uri = Marmennill::Utils.parse_file_uri(path)
      {path, provider}.each do |file|
        workspace.open_document(LSP::DidOpenTextDocumentParams.new(
          text_document: LSP::TextDocumentItem.new(uri: Marmennill::Utils.path_to_uri(file), language_id: "crystal", version: 1, text: File.read(file))))
      end
      check = ->(fragment : String, type : String?) do
        row = source.lines.index!(&.includes?(fragment))
        pos = LSP::Position.new(line: row, character: source.lines[row].index!("payload"))
        hover = workspace.hover(server, uri, pos)
        hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]?).should eq(type.try { |name| "payload : #{name}" }), fragment
        targets = workspace.type_definitions(server, uri, pos)
        expected = type ? [source.lines.index!(&.includes?("class #{type}"))] : [] of Int32
        targets.map(&.range.start.line).should eq(expected)
      end
      check.call("first_result", "Packet")
      check.call("second_result", "Reply")
      {
        routes.sub("value : Packet", "value : Reply")                                              => "Reply",
        routes + "\nFirst.new.prepared.build(Reply.new)"                                           => nil,
        routes + "\nFirst.new.prepared.build(unknown)"                                             => nil,
        routes.sub("receiver : First", "receiver : Second").sub("value : Packet", "value : Reply") => nil,
        routes                                                                                     => "Packet",
      }.each_with_index do |(text, expected), version|
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: Marmennill::Utils.path_to_uri(provider), version: version + 2),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: text)]))
        check.call("first_result", expected)
        check.call("second_result", "Reply")
      end
    ensure
      workspace.try(&.shutdown)
    end
  end
end

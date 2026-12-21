require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/definitions"

private def definition_uri(filename : String)
  Marmennill::Utils.parse_file_uri(File.join(Dir.tempdir, filename))
end

private def build_definition_query(source : String, file_uri : URI, *, secondary : Marmennill::Lightweight::Index? = nil)
  index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri))
  raise "expected syntax index" unless index
  Marmennill::Lightweight::Query.new(index, secondary: secondary)
end

private def build_program_definition_query(source : String)
  path = File.join(Dir.tempdir, "marmennill-lightweight-definitions-#{Random::Secure.hex(8)}.cr")
  File.write(path, source)

  begin
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(
      server,
      Marmennill::Utils.parse_file_uri(path),
      lib_path: File.join(Dir.current, "lib"),
      top_level: true,
      ignore_diagnostics: true,
    )
    raise "expected top-level semantic result" unless result
    Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_program(result.program))
  ensure
    File.delete(path) if File.exists?(path)
  end
end

private def each_definition_query(source : String, uri : URI, *, secondary : Marmennill::Lightweight::Index? = nil, top_level = true, &)
  yield build_definition_query(source, uri, secondary: secondary)
  Marmennill::EnvironmentConfig.run
  server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
  input = Crystal::Compiler::Source.new(Marmennill::Utils.uri_to_path(uri), source)
  result = Marmennill::Analysis.compile(server, [input], top_level: top_level, ignore_diagnostics: true).not_nil!
  summary = Marmennill::Lightweight::Summary.from_result(result) unless top_level
  yield Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_program(result.program), summary: summary)
end

private def definition_ranges(source, uri, row, name, query)
  column = source.lines[row].index!(name)
  targets, _ = Marmennill::Lightweight::Definitions.definitions_and_reason(source, uri, row, column, query, filename: Marmennill::Utils.uri_to_path(uri))
  raise "expected definition for #{name} on line #{row + 1}" unless targets
  targets.map do |target|
    range = target.range
    {target.uri, range.start.line, range.start.character, range.end.line, range.end.character}
  end.sort
end

describe Marmennill::Lightweight::Definitions do
  it "keeps the resolved superclass when a sibling shadows its name" do
    source = <<-CRYSTAL
      class Stream
        def chunk : Int32
          1
        end
      end
      module ArchiveExample
        class Stream < ::Stream
          def chunk : Int32
            2
          end
        end
        class Reader < ::Stream
        end
        class Writer < Stream
        end
      end
      ArchiveExample::Reader.new.chunk
      ArchiveExample::Writer.new.chunk
    CRYSTAL
    uri = definition_uri("shadowed-parent.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 16, "chunk", query).map(&.[1]).should eq([1])
      definition_ranges(source, uri, 17, "chunk", query).map(&.[1]).should eq([7])
    end
  end

  it "reveals an inherited method when an edited file removes its override" do
    uri = definition_uri("reader.cr")
    source = "Child.new.code"
    owner = Marmennill::Utils.uri_to_path(definition_uri("owner.cr"))
    base = <<-CRYSTAL
      class Parent
        def code : Int64
          1_i64
        end
      end
      class Child < Parent
        def code : Int32
          1
        end
      end
    CRYSTAL
    indexed = Marmennill::Lightweight::Index.from_source(base, owner).not_nil!
    edited = Marmennill::Lightweight::Index.from_source(base.sub("code : Int32", "renamed : Int32"), owner).not_nil!
    original = Marmennill::Lightweight::Query.new(indexed)
    query = Marmennill::Lightweight::Query.new(indexed, overlay: edited)
    definition_ranges(source, uri, 0, "code", query).map(&.[1]).should eq([1])
    definition_ranges(source, uri, 0, "code", original).map(&.[1]).should eq([6])
  end

  it "selects the accessor field name for each concrete owner before and after compilation" do
    source = <<-CRYSTAL
      require "http/server/handler"

      class ReplyHandler
        include HTTP::Handler

        def call(context input) : Nil
          input.response
          nil
        end
      end

      class LocalReply
        property response = "local"
        getter display_name = "reply"
      end

      LocalReply.new.response
      LocalReply.new.display_name

      handler = ReplyHandler.new
      handler.next = ReplyHandler.new
      handler.call_next(HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new)))
      CRYSTAL
    uri = definition_uri("reply_handler.cr")
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    context = prelude.types["HTTP::Server::Context"].location.not_nil!.original_filename.not_nil!
    each_definition_query(source, uri, secondary: prelude, top_level: false) do |query|
      definition_ranges(source, uri, 6, "response", query).should eq([{Marmennill::Utils.path_to_uri(context), 10, 11, 10, 19}])
      definition_ranges(source, uri, 16, "response", query).should eq([{uri.to_s, 12, 11, 12, 19}])
      definition_ranges(source, uri, 17, "display_name", query).should eq([{uri.to_s, 13, 9, 13, 21}])
    end
  end

  it "uses concrete default and supplied arguments instead of an inherited restriction" do
    source = <<-CRYSTAL
      class Promised
        def marker
          :promised
        end
      end

      class Actual
        def marker
          :actual
        end
      end

      abstract class Base
        abstract def run(payload : Promised)
      end

      class Worker < Base
        def run(payload = Actual.new)
          payload.marker
        end
      end

      Worker.new.run
      CRYSTAL
    uri = definition_uri("default_argument.cr")
    supplied = source.sub("payload = Actual.new", "payload").sub("Worker.new.run", "Worker.new.run(Actual.new)")
    {source, supplied}.each do |fixture|
      each_definition_query(fixture, uri, top_level: false) do |query|
        definition_ranges(fixture, uri, 18, "marker", query).should eq([{uri.to_s, 7, 6, 7, 12}])
      end
    end
  end

  it "selects the handwritten initializer at its name and resolves constructor calls by overload" do
    source = <<-CRYSTAL
      class Entry
        def initialize(@id : Int32)
        end

        def initialize(id : String)
          initialize(1)
        end
      end

      class LabeledEntry < Entry
        def initialize(id : Int32, @label : String)
          super(id)
        end
      end

      Entry.new(1)
      Entry.new("1")
      LabeledEntry.new(1, "a")
      CRYSTAL
    uri = definition_uri("entries.cr")
    each_definition_query(source, uri) do |query|
      numeric = [{uri.to_s, 1, 6, 1, 16}]
      text = [{uri.to_s, 4, 6, 4, 16}]
      labeled = [{uri.to_s, 10, 6, 10, 16}]
      definition_ranges(source, uri, 1, "initialize", query).should eq(numeric)
      definition_ranges(source, uri, 4, "initialize", query).should eq(text)
      definition_ranges(source, uri, 5, "initialize", query).should eq(numeric)
      definition_ranges(source, uri, 10, "initialize", query).should eq(labeled)
      definition_ranges(source, uri, 11, "super", query).should eq(numeric)
      definition_ranges(source, uri, 15, "new", query).should eq(numeric)
      definition_ranges(source, uri, 16, "new", query).should eq(text)
      definition_ranges(source, uri, 17, "new", query).should eq(labeled)
    end
  end

  it "looks up module-body macros on Object before the global scope" do
    source = <<-CRYSTAL
      macro install_feature
        def self.status
          :global
        end
      end

      class Object
        macro install_feature
          def self.tracking
            :object
          end
        end
      end

      module Shipping
        def self.status
          :handwritten
        end

        install_feature
      end
      Shipping.status
      Shipping.tracking
      module GlobalShipping
        ::install_feature
      end
      class Package
        install_feature
      end
      GlobalShipping.status
      Package.tracking
      CRYSTAL
    uri = definition_uri("shipping.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 21, "status", query).should eq([{uri.to_s, 15, 11, 15, 17}])
      definition_ranges(source, uri, 22, "tracking", query).should eq([{uri.to_s, 19, 2, 19, 10}])
      definition_ranges(source, uri, 29, "status", query).should eq([{uri.to_s, 24, 2, 24, 8}])
      definition_ranges(source, uri, 30, "tracking", query).should eq([{uri.to_s, 27, 2, 27, 10}])
    end
  end

  it "selects a matching macro from the later include" do
    source = <<-CRYSTAL
      module Legacy
        macro install_feature
          def status
            :legacy
          end
        end
      end

      module Current
        macro install_feature
          def tracking
            :current
          end
        end
      end

      class Shipment
        include Legacy
        include Current

        def status
          :handwritten
        end

        install_feature
      end
      Shipment.new.status
      Shipment.new.tracking
      CRYSTAL
    uri = definition_uri("shipment.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 26, "status", query).should eq([{uri.to_s, 20, 6, 20, 12}])
      definition_ranges(source, uri, 27, "tracking", query).should eq([{uri.to_s, 24, 2, 24, 10}])
    end
  end

  it "resolves each generated member to its receiver's macro invocation before and after compilation" do
    models = <<-CRYSTAL
      macro emit_label(key, text)
        def badge_{{ key.id }} : String
          {{ text }}
        end
        def self.badge_{{ key.id }}
        end
      end
      class Courier
        emit_label mode, "air"
      end
      class Dispatcher
          emit_label mode, "ground"
        def Courier.badge_mode
        end
      end
      CRYSTAL
    source = <<-CRYSTAL
      courier = Courier.new
      courier.badge_mode
      dispatcher = Dispatcher.new
      dispatcher.badge_mode
      def read_badge(model : Courier | Dispatcher)
        model.badge_mode
      end
      Courier.badge_mode
      Dispatcher.badge_mode
      CRYSTAL
    uri = definition_uri("dispatch.cr")
    models_uri = definition_uri("dispatch models.cr")
    each_definition_query(models, models_uri) do |query|
      left = {models_uri.to_s, 8, 2, 8, 12}
      right = {models_uri.to_s, 11, 4, 11, 14}
      replacement = {models_uri.to_s, 12, 14, 12, 24}
      [{1, [left]}, {3, [right]}, {5, [left, right]}, {7, [replacement]}, {8, [right]}].each do |call_row, expected|
        definition_ranges(source, uri, call_row, "badge_mode", query).should eq(expected)
      end
    end
  end

  it "maps macro-loop methods to each inner def line before and after compilation" do
    source = <<-CRYSTAL
      class Generated
        {% for name in %w(alpha beta) %}
          @{{name.id}} : Int32 = 0

          def first_{{name.id}}
            @{{name.id}}
          end

          def second_{{name.id}}
            @{{name.id}}
          end
        {% end %}
      end

      generated = Generated.new
      generated.first_alpha
      generated.second_beta
      CRYSTAL
    uri = definition_uri("generated_loop_methods.cr")
    lines = source.lines
    first_def = lines.index! { |line| line.includes?("def first_") }
    second_def = lines.index! { |line| line.includes?("def second_") }
    first_call = lines.index! { |line| line.strip == "generated.first_alpha" }
    second_call = lines.index! { |line| line.strip == "generated.second_beta" }
    first_column = lines[first_def].index!("first_")
    second_column = lines[second_def].index!("second_")

    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, first_call, "first_alpha", query).map { |target_uri, line, column, _, _| {target_uri, line, column} }.should eq([{uri.to_s, first_def, first_column}])
      definition_ranges(source, uri, second_call, "second_beta", query).map { |target_uri, line, column, _, _| {target_uri, line, column} }.should eq([{uri.to_s, second_def, second_column}])
    end
  end

  it "replaces only the matching generated declaration when a handwritten method follows it" do
    source = <<-CRYSTAL
      macro label(key)
        def {{ key.id }}_label(value : Int32)
        end
        def {{ key.id }}_label
        end
      end
      class Parcel
        label old

        def old_label
        end
      end
      parcel = Parcel.new
      parcel.old_label
      parcel.old_label(1)
      CRYSTAL
    uri = definition_uri("parcel.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 13, "old_label", query).should eq([{uri.to_s, 9, 6, 9, 15}])
      definition_ranges(source, uri, 14, "old_label", query).should eq([{uri.to_s, 7, 2, 7, 11}])
    end
  end

  it "keeps distinct restrictions when a replacement renames a positional parameter" do
    source = <<-CRYSTAL
      class Scanner
        macro parser(type)
          def parse(value : {{ type }})
          end
        end
        parser String
        parser Int32
        def parse(text : String)
        end
      end
      scanner = Scanner.new
      scanner.parse("one")
      scanner.parse(1)
      CRYSTAL
    uri = definition_uri("scanner.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 11, "parse", query).should eq([{uri.to_s, 7, 6, 7, 11}])
      definition_ranges(source, uri, 12, "parse", query).should eq([{uri.to_s, 6, 2, 6, 7}])
    end
  end

  it "resolves overloads that use a local value from a macro loop" do
    source = <<-CRYSTAL
      class Recorder
        enum Channel
          Fast
          Slow
        end
        {% for name in %w(fast slow) %}
          {% channel = name.id.camelcase %}
          def {{ name.id }}(*, code : Int32) : Nil
            Channel::{{ channel }}
            nil
          end

          def {{ name.id }}(*, code : Int32 = 0)
            yield Channel::{{ channel }}
          end
        {% end %}
      end
      recorder = Recorder.new
      recorder.fast(code: 1)
      recorder.slow(code: 2) { |channel| channel }
      CRYSTAL
    uri = definition_uri("recorder.cr")
    each_definition_query(source, uri) do |query|
      definition_ranges(source, uri, 18, "fast", query).should eq([{uri.to_s, 5, 2, 5, 6}])
      definition_ranges(source, uri, 19, "slow", query).should eq([{uri.to_s, 5, 2, 5, 6}])
    end
  end

  it "returns the macro template and a source sibling when another definition has no origin" do
    generated = <<-CRYSTAL
      class Generated
        {% for word in %w(
          hit
        ) %}
          def get_{{ word.id }}!
          end
        {% end %}
      end
    CRYSTAL
    regular = "class Regular\n  def get_hit!\n  end\nend"
    anonymous = regular.sub("Regular", "Anonymous")
    source = "def read(item : Generated | Anonymous | Regular)\n  item.get_hit!\nend"
    index = Marmennill::Lightweight::Index.merge([
      Marmennill::Lightweight::Index.from_source(generated, File.join(Dir.tempdir, "macro template.cr")).not_nil!,
      Marmennill::Lightweight::Index.from_source(anonymous).not_nil!,
      Marmennill::Lightweight::Index.from_source(regular, File.join(Dir.tempdir, "regular.cr")).not_nil!,
    ])
    File.tempfile("macro-index") do |file|
      # Windows cannot atomically replace an open destination.
      file.close
      Marmennill::Lightweight::PreludeIndex.save_to_cache_for_test(index, file.path)
      cached = Marmennill::Lightweight::PreludeIndex.load_from_cache_for_test(file.path).not_nil!
      {index, cached}.each do |snapshot|
        query = Marmennill::Lightweight::Query.new(snapshot)
        hits = Marmennill::Lightweight::Definitions.definitions(source, definition_uri("read.cr"), 1, 7, query)
        hits.try(&.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} }.sort).should eq([
          {definition_uri("macro template.cr").to_s, 4, 10, 4, 28},
          {definition_uri("regular.cr").to_s, 1, 6, 1, 14},
        ])
      end
    ensure
      file.delete
    end
  end

  it "resolves stdlib receivers and dispatches overrides to the project" do
    Marmennill::EnvironmentConfig.run
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    source = <<-CRYSTAL
      class Stream < IPSocket
        def close
        end
      end
      class Items
        include Indexable(Int32)
        def each(&)
        end
      end
      def run(socket : TCPSocket, ip : Stream, values : StaticArray(Int32, 2), &done : Int32 ->)
        socket.close
        ip.close
        values.each { }
        Items.new.each { }
        done.call(1)
        {answer: 0_u32}[:answer].zero?
        {answer: 0_u32}["answer"]?.zero?
        0_u64.zero?
        Time.instant - 1.second
      end
    CRYSTAL
    file = "/tmp/stdlib-dispatch.cr"
    project = Marmennill::Lightweight::Index.from_source(source, file).not_nil!
    query = Marmennill::Lightweight::Query.new(project, secondary: prelude)
    expected = [
      {"close", "socket/ip_socket.cr"},
      {"close", file},
      {"each", "indexable.cr"},
      {"each", file},
      {"call", "primitives.cr"},
      {"zero?", "number.cr"},
      {"zero?", "number.cr"},
      {"zero?", "number.cr"},
      {"-", "time/instant.cr"},
    ]
    expected.each_with_index do |(token, path), i|
      line = i + 10
      column = source.lines[line].index!(token)
      hits, reason = Marmennill::Lightweight::Definitions.definitions_and_reason(source, Marmennill::Utils.parse_file_uri(file), line, column, query)
      hits = hits || fail("#{source.lines[line]}: #{reason}")
      hits.map(&.uri).uniq.size.should eq(1)
      hits.first.uri.ends_with?(path).should be_true
    end
  end

  it "navigates blocking and non-blocking select expressions to the tuple overload" do
    Marmennill::EnvironmentConfig.run
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    query = Marmennill::Lightweight::Query.new(prelude)
    source = <<-CRYSTAL
      def wait(channel : Channel(Int32))
        select
        when channel.receive
        end
        select
        when channel.receive
        else
        end
      end
    CRYSTAL
    [{1, "select"}, {4, "non_blocking_select"}].each do |line, name|
      hits, reason = Marmennill::Lightweight::Definitions.definitions_and_reason(source, definition_uri("select.cr"), line, source.lines[line].index!("select"), query)
      hits = hits || fail("#{name}: #{reason}")
      hits.size.should eq(1)
      location = hits.first
      File.read_lines(Marmennill::Utils.uri_to_path(location.uri))[location.range.start.line].should contain("def self.#{name}(ops : Indexable")
    end
  end

  it "resolves reads and writes to the declaration visible at the cursor" do
    source = <<-CRYSTAL
      class Example
        private def first(arg)
          puts arg
          arg = 2
          outer = 3
          run { |item| local = item; puts local }; run { |item| local = item; puts local, outer }
          puts local
          puts later; later = 1
        end

        protected def second("external arg" arg)
          puts arg
        end
      end
    CRYSTAL
    uri = definition_uri("locals.cr")
    lines = source.lines
    query = build_definition_query(source, uri)
    {
      {2, lines[2].index!("arg"), 1, lines[1].index!("arg"), "arg"},
      {3, lines[3].index!("arg"), 1, lines[1].index!("arg"), "arg"},
      {5, lines[5].rindex!("local"), 5, lines[5].rindex!("local ="), "local"},
      {5, lines[5].rindex!("= item") + 2, 5, lines[5].rindex!("|item") + 1, "item"},
      {5, lines[5].rindex!("outer"), 4, lines[4].index!("outer"), "outer"},
      {11, lines[11].index!("arg"), 10, lines[10].rindex!("arg"), "arg"},
    }.each do |row, col, target, start, name|
      locations = Marmennill::Lightweight::Definitions.definitions(source, uri, row, col, query)
      locations.try(&.map { |loc| {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character} })
        .should eq([{uri.to_s, target, start, target, start + name.size}]), lines[row]
    end
    { {6, "local"}, {7, "later"} }.each do |row, name|
      Marmennill::Lightweight::Definitions.definitions(source, uri, row, lines[row].index!(name), query).should be_nil
    end
  end

  it "dispatches try on the receiver arms and yields only the non-nil receiver" do
    source = <<-CRYSTAL
      class Customer
        def describe : String
          "customer"
        end
      end

      def show(maybe_c : Customer?)
        tried = maybe_c.try(&.describe) || "missing"
        maybe_c.try { |customer| customer.describe }
        if maybe_c
          present = maybe_c.try(&.describe)
          present
        end
        tried
      end

      class Subscriber < Customer
        def try(&)
          yield 1
        end
      end

      Customer.new.try(&.describe)
      nil.try { "unreachable" }
      Subscriber.new.try { |ticket| ticket }
    CRYSTAL
    uri = definition_uri("customer.cr")
    index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(uri)).not_nil!
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    [Marmennill::Lightweight::Query.new(index, secondary: early), build_program_definition_query(source)].each do |query|
      nil_target = {"nil.cr", 100}
      object_target = {"object.cr", 391}
      subscriber_target = {"customer.cr", 18}
      {7 => [subscriber_target, nil_target, object_target], 10 => [subscriber_target, object_target], 22 => [object_target], 23 => [nil_target], 24 => [subscriber_target]}.each do |row, targets|
        column = source.lines[row].index!("try")
        locations = Marmennill::Lightweight::Definitions.definitions(source, uri, row, column, query)
        locations.try(&.map { |loc|
          base = File.basename(loc.uri)
          base = "customer.cr" if base.starts_with?("marmennill-lightweight-definitions-")
          {base, loc.range.start.line + 1}
        }.sort).should eq(targets)
      end

      { {7, "try", "String | Nil"}, {8, "customer", "Customer"}, {10, "try", "String"},
       {11, "present", "String"}, {13, "tried", "String"}, {23, "try", "Nil"}, {24, "ticket", "Int32"} }.each do |row, name, type|
        hover = Marmennill::Lightweight::Hover.hover(source, row, source.lines[row].rindex!(name), query)
        hover.try(&.contents.as(LSP::MarkupContent).value.lines.find { |entry| !entry.starts_with?("```") && !entry.starts_with?("# ") }).should match(/ : #{Regex.escape(type)}$/), source.lines[row]
      end
    end
  end

  it "resolves shadowed constants at declarations and references in source and compiled indexes" do
    source = <<-CRYSTAL
      Log = 1
      module Outer
        Log = 2
        def self.value
          {Log, ::Log, Outer::Log}
        end
      end
      puts Outer.value
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    old_index = Marmennill::Lightweight::Index.from_source("Log = 0\nmodule Outer\n  Log = 0\nend", "/tmp/old.cr").not_nil!
    queries = [
      Marmennill::Lightweight::Query.new(source_index),
      Marmennill::Lightweight::Query.new(old_index, overlay: source_index),
      build_program_definition_query(source),
    ]
    queries.each do |query|
      lines = source.lines
      { {2, lines[2].index("Log").not_nil!, 2},
       {4, lines[4].index("Log").not_nil!, 2},
       {4, lines[4].index("::Log").not_nil! + 2, 0},
       {4, lines[4].index("Outer::Log").not_nil! + 7, 2} }.each do |line, column, expected|
        locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line, column, query)
        locations.should_not be_nil
        locations.not_nil!.first.range.start.line.should eq(expected)
        locations.not_nil!.first.uri.should eq(file_uri.to_s) unless query == queries.last
      end
    end
  end

  it "finds type definitions in standalone syntax-only files" do
    source = <<-CRYSTAL
      class Clazz
      end

      puts Clazz
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("puts Clazz") }
    character = lines[line_number].rindex("Clazz").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(0)
  end

  it "returns all reopened declarations for a nilable type in source and compiled indexes" do
    source = <<-CRYSTAL
      class Widget
      end

      class Widget
      end

      def accept(value : Widget?)
      end
    CRYSTAL
    file_uri = definition_uri("reopened-widget.cr")
    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    compiled_index = build_program_definition_query(source)
    {Marmennill::Lightweight::Query.new(source_index), compiled_index}.each do |query|
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("Widget?") }
      column = lines[line_number].index("Widget").not_nil! + 2
      locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, column, query)
      locations.should_not be_nil
      actual = locations.not_nil!
      actual.map(&.range.start.line).should eq([0, 3])
      actual.map(&.range.start.character).should eq([8, 8])
    end
  end

  it "finds method definitions for resolved receivers" do
    source = <<-CRYSTAL
      class Clazz
        def method1(num : Int32)
          2
        end
      end

      puts Clazz.new.method1(num: 42)
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("Clazz.new.method1") }
    character = lines[line_number].rindex("method1").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds top-level method definitions" do
    source = <<-CRYSTAL
      def helper
        1
      end

      helper
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "helper" }
    character = lines[line_number].index("helper").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(0)
  end

  it "selects stdlib raise overloads before and after compiler publication while preserving shadowing" do
    source = <<-CRYSTAL
      class ClosedError < ::Channel::ClosedError
      end

      class Store
        def close
          raise ClosedError.new
          raise("already closed")
          raise IO::EOFError.new
        end

        def uncertain(error : String | ClosedError)
          raise error
        end
      end

      class RecoveringStore < Store
        def raise(error : ClosedError)
        end

        def close
          raise ClosedError.new
          self.raise ClosedError.new
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    cold_query = Marmennill::Lightweight::Query.new(index, secondary: prelude)

    [cold_query, build_program_definition_query(source)].each do |query|
      { {5, 242}, {6, 266}, {7, 242}, {20, 17}, {21, 17} }.each do |line, expected|
        column = source.lines[line].index("raise").not_nil!
        locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line, column, query).not_nil!
        locations.map { |location| location.range.start.line + 1 }.should eq([expected])
        locations.first.uri.ends_with?("/raise.cr").should eq(expected > 200)
      end

      column = source.lines[11].index("raise").not_nil!
      locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, 11, column, query).not_nil!
      locations.map { |location| location.range.start.line + 1 }.sort.should eq([242, 266])
    end
  end

  it "finds method definitions through richer helper chains" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo(candidate : Greeter | Nil)
        lookup = {"primary" => Greeter.new}
        lookup.dig.shout

        items = [Greeter.new]
        items.find!.shout
        items.compact_map
        candidate.try &.shout
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_program_definition_query(source)
    lines = source.lines(chomp: false)

    dig_line_number = lines.index! { |line| line.strip == "lookup.dig.shout" }
    dig_character = lines[dig_line_number].rindex("shout").not_nil! + 2
    dig_locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, dig_line_number, dig_character, query)
    dig_locations.should_not be_nil
    dig_locations.not_nil!.first.range.start.line.should eq(1)

    find_bang_line_number = lines.index! { |line| line.strip == "items.find!.shout" }
    find_bang_character = lines[find_bang_line_number].rindex("shout").not_nil! + 2
    find_bang_locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, find_bang_line_number, find_bang_character, query)
    find_bang_locations.should_not be_nil
    find_bang_locations.not_nil!.first.range.start.line.should eq(1)

    inherited_line_number = lines.index! { |line| line.strip == "items.compact_map" }
    inherited_character = lines[inherited_line_number].rindex("compact_map").not_nil! + 2
    inherited_locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, inherited_line_number, inherited_character, query)
    inherited_locations.should_not be_nil

    try_line_number = lines.index! { |line| line.strip == "candidate.try &.shout" }
    try_character = lines[try_line_number].rindex("shout").not_nil! + 2
    try_locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, try_line_number, try_character, query)
    try_locations.should_not be_nil
    try_locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds namespace-relative type definitions through the indexed location" do
    source = <<-CRYSTAL
      module Outer
        class Inner
        end

        def demo
          Inner.new
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "Inner.new" }
    character = lines[line_number].rindex("Inner").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "finds the declaration of an instance variable" do
    source = <<-CRYSTAL
      class Greeter
        @server : String

        def initialize(@server : String)
        end

        def demo
          @server
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)

    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "@server" }
    character = lines[line_number].rindex("@server").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "jumps to the accessor macro for a bare getter self-call" do
    source = <<-CRYSTAL
      class Clazz
        getter! workspace : Clazz

        def demo
          workspace
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "workspace" }
    character = lines[line_number].index("workspace").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "jumps to the first assignment for an undeclared ivar" do
    source = <<-CRYSTAL
      class Clazz
        def initialize
          @service = Service.new
        end

        def demo
          @service
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.strip == "@service" }
    character = lines[line_number].index("@service").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(2)
  end

  it "finds the shorthand ivar argument of initialize" do
    source = <<-CRYSTAL
      class Greeter
        def initialize(@server : String)
        end
      end
    CRYSTAL

    file_uri = definition_uri("standalone.cr")
    query = build_definition_query(source, file_uri)

    lines = source.lines(chomp: false)
    line_number = lines.index! { |line| line.includes?("initialize") }
    character = lines[line_number].index("@server").not_nil! + 2

    locations = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_number, character, query)
    locations.should_not be_nil
    locations.not_nil!.first.range.start.line.should eq(1)
  end

  it "resolves binary operators across spacing, grouping, multiline, inheritance, overrides, overloads, and dirty overlays" do
    source = <<-CRYSTAL
      class Parent
        def +(other : Int32) : self
          self
        end

        def <<(other) : self
          self
        end

        def ==(other : self) : Bool
          true
        end
      end

      class Child < Parent
      end

      class OverrideChild < Parent
        def +(other : Int32) : self
          self
        end
      end

      class OverloadChild < Parent
        def +(other : String) : String
          other
        end
      end

      class Outer
        private class Buffer < Parent
        end

        def write(io : Buffer)
          io << "a" << 1 << "b"
        end
      end

      def foo! : Int32
        1
      end

      def demo(x : Child, o : OverrideChild, v : OverloadChild, u)
        x+1
        x + 1
        (x + 1) + 2
        (x + 1) +
          2
        (o + 1) +
          2
        (v + 1) + "a"
        x==x
        foo!
        u+1
      end
    CRYSTAL

    file_uri = definition_uri("operators.cr")
    query = build_definition_query(source, file_uri)
    lines = source.lines(chomp: false)

    parent_plus = lines.index! { |line| line.includes?("def +(other : Int32)") }
    parent_lshift = lines.index! { |line| line.includes?("def <<(other)") }
    parent_eq = lines.index! { |line| line.includes?("def ==(other : self)") }
    override_plus = lines.index!(parent_plus + 1) { |line| line.includes?("def +(other : Int32)") }
    overload_plus = lines.index! { |line| line.includes?("def +(other : String)") }
    foo_bang = lines.index! { |line| line.includes?("def foo!") }

    chain_line = lines.index! { |line| line.includes?(%(io << "a" << 1 << "b")) }
    first_shift = lines[chain_line].index("<<").not_nil!
    last_shift = lines[chain_line].rindex("<<").not_nil!
    [first_shift, last_shift].each do |col|
      locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, chain_line, col, query)
      locs.should_not be_nil
      locs.not_nil!.map(&.range.start.line).should eq([parent_lshift])
    end

    compact_line = lines.index! { |line| line.strip == "x+1" }
    spaced_line = lines.index! { |line| line.strip == "x + 1" }
    grouped_line = lines.index! { |line| line.strip == "(x + 1) + 2" }
    multiline_line = lines.index! { |line| line.strip == "(x + 1) +" }
    override_line = lines.index! { |line| line.strip == "(o + 1) +" }
    overload_line = lines.index! { |line| line.strip == %((v + 1) + "a") }
    eq_line = lines.index! { |line| line.strip == "x==x" }
    bang_line = lines.index! { |line| line.strip == "foo!" }
    untyped_line = lines.index! { |line| line.strip == "u+1" }

    {
      {compact_line, lines[compact_line].index("+").not_nil!, parent_plus},
      {spaced_line, lines[spaced_line].index("+").not_nil!, parent_plus},
      {grouped_line, lines[grouped_line].index("+").not_nil!, parent_plus},
      {grouped_line, lines[grouped_line].rindex("+").not_nil!, parent_plus},
      {multiline_line, lines[multiline_line].index("+").not_nil!, parent_plus},
      {multiline_line, lines[multiline_line].rindex("+").not_nil!, parent_plus},
      {override_line, lines[override_line].index("+").not_nil!, override_plus},
      {override_line, lines[override_line].rindex("+").not_nil!, override_plus},
      {overload_line, lines[overload_line].index("+").not_nil!, parent_plus},
      {overload_line, lines[overload_line].rindex("+").not_nil!, overload_plus},
      {eq_line, lines[eq_line].index("==").not_nil!, parent_eq},
      {bang_line, lines[bang_line].index("!").not_nil!, foo_bang},
    }.each do |line_num, col, expected_line|
      locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_num, col, query)
      locs.should_not be_nil
      locs.not_nil!.map(&.range.start.line).should eq([expected_line])
    end

    Marmennill::Lightweight::Definitions.definitions(source, file_uri, untyped_line, lines[untyped_line].index("+").not_nil!, query).should be_nil

    dirty_source = source.sub(/class Child < Parent\n\s*end/, "class Child < Parent\n  def +(other : Int32) : self\n    self\n  end\nend")
    base_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    overlay_index = Marmennill::Lightweight::Index.from_source(dirty_source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    dirty_query = Marmennill::Lightweight::Query.new(base_index, overlay: overlay_index)
    dirty_lines = dirty_source.lines(chomp: false)
    child_override = dirty_lines.index!(parent_plus + 1) { |line| line.includes?("def +(other : Int32)") }
    dirty_compact = dirty_lines.index! { |line| line.strip == "x+1" }
    dirty_locs = Marmennill::Lightweight::Definitions.definitions(dirty_source, file_uri, dirty_compact, dirty_lines[dirty_compact].index("+").not_nil!, dirty_query)
    dirty_locs.should_not be_nil
    dirty_locs.not_nil!.map(&.range.start.line).should eq([child_override])
  end

  it "resolves cold stdlib primitive, comparison, string, and io binary operators" do
    Marmennill::EnvironmentConfig.run
    early_index = Marmennill::Lightweight::PreludeIndex.available[0].not_nil!

    source = <<-CRYSTAL
      class Writer
        private class Buffer < IO
          def read(slice : Bytes) : Int32
            0
          end

          def write(slice : Bytes) : Nil
          end
        end

        MAX_LIMIT = 255

        def initialize
          @io = Buffer.new
          @count = 0_i64
        end

        def emit(name : String)
          io = @io
          io << "# " << name << "\\n"
          total = @count + 1_i64
          over = name.bytesize > MAX_LIMIT
          same = name == "ok"
          joined = name + "!"
          @count += 1_i64
          {total, over, same, joined}
        end
      end
    CRYSTAL

    file_uri = definition_uri("stdlib_ops.cr")
    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    query = Marmennill::Lightweight::Query.new(source_index, secondary: early_index)
    lines = source.lines(chomp: false)

    shift_line = lines.index! { |line| line.includes?(%(io << "# " << name <<)) }
    plus_line = lines.index! { |line| line.includes?("@count + 1_i64") }
    gt_line = lines.index! { |line| line.includes?("name.bytesize > MAX_LIMIT") }
    eq_line = lines.index! { |line| line.includes?(%(name == "ok")) }
    str_plus_line = lines.index! { |line| line.includes?(%(name + "!")) }
    op_assign_line = lines.index! { |line| line.includes?("@count += 1_i64") }

    {
      {shift_line, lines[shift_line].rindex("<<").not_nil!, "io.cr", 177},
      {plus_line, lines[plus_line].index("+").not_nil!, "primitives.cr", 427},
      {gt_line, lines[gt_line].index(">").not_nil!, "primitives.cr", 427},
      {eq_line, lines[eq_line].index("==").not_nil!, "string.cr", 3076},
      {str_plus_line, lines[str_plus_line].index("+").not_nil!, "string.cr", 3262},
      {op_assign_line, lines[op_assign_line].index("+=").not_nil!, "primitives.cr", 427},
    }.each do |line_num, col, expected_file, expected_line|
      locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_num, col, query)
      locs.should_not be_nil
      locs.not_nil!.size.should eq(1)
      locs.not_nil!.first.uri.should end_with("/#{expected_file}")
      locs.not_nil!.first.range.start.line.should eq(expected_line)
    end
  end

  it "resolves writer operators from inherited signatures and concrete callers" do
    source = <<-CRYSTAL
      struct Endpoint
        def to_s(io output)
          output << "address" << ':'
          nil
        end
      end

      class CustomWriter
        def <<(value) : self
          self
        end
      end

      def write_unknown(io)
        io << "unknown"
      end
      CRYSTAL
    Marmennill::EnvironmentConfig.run
    uri = definition_uri("writer_operators.cr")
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    io_file = prelude.types["IO"].location.not_nil!.original_filename.not_nil!
    io_operator = {Marmennill::Utils.path_to_uri(io_file), 177, 6, 177, 8}

    each_definition_query(source, uri, secondary: prelude) do |query|
      definition_ranges(source, uri, 2, "<<", query).should eq([io_operator])
      definition_ranges(source, uri, 2, "<< ':'", query).should eq([io_operator])
      column = source.lines[14].index!("<<")
      Marmennill::Lightweight::Definitions.definitions(source, uri, 14, column, query).should be_nil
    end

    custom_source = "#{source}\nEndpoint.new.to_s(CustomWriter.new)\n"
    each_definition_query(custom_source, uri, secondary: prelude) do |query|
      custom_operator = {uri.to_s, 8, 6, 8, 8}
      definition_ranges(custom_source, uri, 2, "<<", query).should eq([custom_operator])
      definition_ranges(custom_source, uri, 2, "<< ':'", query).should eq([custom_operator])
    end
  end

  it "resolves a writer passed through a block with ensure cleanup" do
    source = <<-CRYSTAL
      class Store
        private class Pending
          getter items : Array(String) = Array(String).new
        end

        @lock = Mutex.new

        def add
          update { |batch| append(batch) }
        end

        private def update(&)
          batch = Pending.new
          @lock.synchronize { yield batch }
        ensure
          batch.try { |pending| pending.items.clear }
        end

        private def append(batch)
          batch.items << "value"
        end
      end
      CRYSTAL
    Marmennill::EnvironmentConfig.run
    uri = definition_uri("block_writer.cr")
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    array_file = prelude.types["Array(T)"].location.not_nil!.original_filename.not_nil!
    each_definition_query(source, uri, secondary: prelude) do |query|
      definition_ranges(source, uri, 19, "<<", query).should eq([{Marmennill::Utils.path_to_uri(array_file), 408, 6, 408, 8}])
    end
  end

  it "does not mis-type non-new factory or literal-call constants on cold or dirty queries" do
    Marmennill::EnvironmentConfig.run
    early_index = Marmennill::Lightweight::PreludeIndex.available[0].not_nil!

    source = <<-CRYSTAL
      class Product
        def run : String
          "ok"
        end
      end

      class Builder
        def self.build : Product
          Product.new
        end

        def run : String
          "wrong"
        end
      end

      module App
        RESULT = Builder.build
        COUNT = "hello".size

        def self.demo
          RESULT.run
          COUNT.to_s
          COUNT + 1
        end
      end
    CRYSTAL

    file_uri = definition_uri("constant_calls.cr")
    lines = source.lines(chomp: false)
    product_run = lines.index! { |line| line.includes?("def run : String") }
    builder_run = lines.index!(product_run + 1) { |line| line.includes?("def run : String") }
    result_line = lines.index! { |line| line.includes?("RESULT.run") }
    count_to_s_line = lines.index! { |line| line.includes?("COUNT.to_s") }
    count_plus_line = lines.index! { |line| line.includes?("COUNT + 1") }

    cold_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    cold_query = Marmennill::Lightweight::Query.new(cold_index, secondary: early_index)
    cold_result = Marmennill::Lightweight::Definitions.definitions(source, file_uri, result_line, lines[result_line].index("run").not_nil!, cold_query)
    if cold_result
      cold_result.map(&.range.start.line).should eq([product_run])
      cold_result.map(&.range.start.line).should_not contain(builder_run)
    end
    cold_to_s = Marmennill::Lightweight::Definitions.definitions(source, file_uri, count_to_s_line, lines[count_to_s_line].index("to_s").not_nil!, cold_query)
    if cold_to_s
      cold_to_s.each { |loc| loc.uri.should_not end_with("/string.cr") }
    end
    cold_plus = Marmennill::Lightweight::Definitions.definitions(source, file_uri, count_plus_line, lines[count_plus_line].index("+").not_nil!, cold_query)
    if cold_plus
      cold_plus.each { |loc| loc.uri.should_not end_with("/string.cr") }
    end

    compiled_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    compiled_index.types["App::RESULT"].parent_types << "Product"
    compiled_index.types["App::COUNT"].parent_types << "Int32"
    dirty_source = source + "\n"
    overlay_index = Marmennill::Lightweight::Index.from_source(dirty_source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    dirty_query = Marmennill::Lightweight::Query.new(compiled_index, overlay: overlay_index, secondary: early_index)

    result_locs = Marmennill::Lightweight::Definitions.definitions(dirty_source, file_uri, result_line, lines[result_line].index("run").not_nil!, dirty_query)
    result_locs.should_not be_nil
    result_locs.not_nil!.map(&.range.start.line).should eq([product_run])
    result_locs.not_nil!.map(&.range.start.line).should_not contain(builder_run)

    to_s_locs = Marmennill::Lightweight::Definitions.definitions(dirty_source, file_uri, count_to_s_line, lines[count_to_s_line].index("to_s").not_nil!, dirty_query)
    if to_s_locs
      to_s_locs.each { |loc| loc.uri.should_not end_with("/string.cr") }
    end

    plus_locs = Marmennill::Lightweight::Definitions.definitions(dirty_source, file_uri, count_plus_line, lines[count_plus_line].index("+").not_nil!, dirty_query)
    if plus_locs
      plus_locs.each { |loc| loc.uri.should_not end_with("/string.cr") }
    end
  end
end

describe "indexed call dispatch" do
  it "resolves cross-file inherited overloads, aliases and shorthand receivers" do
    directory = File.expand_path("../fixtures/inherited_dispatch", __DIR__)
    path = File.join(directory, "main.cr")
    uri = Marmennill::Utils.parse_file_uri(path)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.lines.should eq(%w(plain2 block2 named plain2 block3 entry entry entry entry entry 42 first1 last first3 plain2 block2 12 plain2 key))
    source = File.read(path)
    index = Marmennill::Lightweight::Index.merge(["parent.cr", "main.cr"].map do |name|
      file = File.join(directory, name)
      Marmennill::Lightweight::Index.from_source(File.read(file), file).not_nil!
    end)
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    result = Marmennill::Analysis.compile(server, uri, lib_path: File.join(Dir.current, "lib")).not_nil!
    [
      Marmennill::Lightweight::Query.new(index, secondary: early),
      Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.from_program(result.program),
        Marmennill::Lightweight::Summary.from_result(result), secondary: early),
    ].each do |query|
      {
        17 => {"label", "parent.cr", 4},
        21 => {"select_item", "parent.cr", 18},
        22 => {"select_item", "parent.cr", 22},
        23 => {"select_item", "main.cr", 4},
        24 => {"select_item", "parent.cr", 18},
        25 => {"select_item", "parent.cr", 22},
        26 => {"label", "parent.cr", 4},
        27 => {"label", "parent.cr", 4},
        28 => {"label", "parent.cr", 4},
        33 => {"label", "parent.cr", 4},
        34 => {"around", "parent.cr", 29},
        45 => {"rank", "parent.cr", 46},
        46 => {"rank", "parent.cr", 52},
        47 => {"rank", "parent.cr", 46},
        55 => {"select_item", "parent.cr", 18},
        59 => {"select_item", "parent.cr", 22},
        65 => {"[", "main.cr", 50},
        73 => {"select_item", "parent.cr", 18},
        74 => {"select_item", "main.cr", 68},
      }.each do |row, (name, filename, expected)|
        line = source.lines[row - 1]
        column = line.index!(name)
        locations = Marmennill::Lightweight::Definitions.definitions(source, uri, row - 1, column, query)
        locations.try(&.map { |location| {File.basename(location.uri), location.range.start.line + 1} }).should eq([{filename, expected}]), line
        if row == 34
          hover = Marmennill::Lightweight::Hover.hover(source, row - 1, column, query).not_nil!
          hover.contents.as(LSP::MarkupContent).value.should contain("def around(&) : Int32")
        end
        next unless name == "label"
        hover = Marmennill::Lightweight::Hover.hover(source, row - 1, column, query)
        (hover.try(&.contents.as(LSP::MarkupContent).value) || "").should contain("def label() : String"), line
        context = Marmennill::CompletionContext.detect(line, column + 1, nil).not_nil!
        items = Marmennill::Lightweight::Completion.complete(source, row - 1, context, query)
        items.try(&.any? { |item| item.filter_text == name }).should be_true, line
      end
    end
  end

  it "resolves bracket, block and iterator calls through the cold prelude" do
    path = File.expand_path("../fixtures/inherited_dispatch/stdlib.cr", __DIR__)
    source = File.read(path)
    uri = Marmennill::Utils.parse_file_uri(path)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.lines.should eq(%w(one two item item locked locked one one))
    index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(uri)).not_nil!
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: early)
    bracket = source.lines[12].index!('[')
    indexed = Marmennill::Lightweight::Definitions.definitions(source, uri, 12, bracket, query).not_nil!
    indexed.map(&.range.start.line).should eq([109])
    {
       7 => {"synchronize", "sync/mutex.cr", 28},
       8 => {"each", "indexable.cr", 493},
       9 => {"each", "indexable.cr", 510},
      13 => {"as_s", "json/any.cr", 247},
      14 => {"as_s", "json/any.cr", 247},
      18 => {"each", "indexable.cr", 493},
      21 => {"each", "indexable.cr", 493},
      22 => {"synchronize", "sync/mutex.cr", 28},
      25 => {"synchronize", "sync/mutex.cr", 28},
      26 => {"as_s", "json/any.cr", 247},
      29 => {"as_s", "json/any.cr", 247},
    }.each do |row, (name, target, expected)|
      line = source.lines[row - 1]
      column = line.index!(name)
      locations = Marmennill::Lightweight::Definitions.definitions(source, uri, row - 1, column, query)
      locations.try(&.map { |loc| {loc.uri.ends_with?(target), loc.range.start.line + 1} }).should eq([{true, expected}]), line
      context = Marmennill::CompletionContext.detect(line, column + 1, nil).not_nil!
      items = Marmennill::Lightweight::Completion.complete(source, row - 1, context, query)
      items.try(&.any? { |item| item.filter_text == name }).should be_true, line
    end
  end

  it "distinguishes exact concrete receivers from virtual and polymorphic receivers" do
    source = <<-CRYSTAL
      class Parent
        def label : Int32
          1
        end

        def from_bare_self : Int32
          label
        end

        def from_explicit_self : Int32
          self.label
        end

        def dup_self : self
          self
        end
      end

      class Child < Parent
        def label : Int32
          2
        end
      end

      def restricted(p : Parent)
        p.label
      end

      def narrowed_union(p : Parent | String)
        p.label if p.is_a?(Parent)
      end

      def branch_reassigned(cond : Bool, other : Parent)
        p = Parent.new
        if cond
          p = other
        end
        p.label
      end

      def exercise(cond : Bool)
        parent = Parent.new
        parent.label
        Parent.new.label
        copied = parent
        copied.label
        Parent.new.dup_self.label
        Parent.new.tap { |x| x.label }
        Parent.new.try(&.label)

        maybe_exact = cond ? Parent.new : nil
        if maybe_exact
          maybe_exact.label
        end
        maybe_exact.not_nil!.label

        exact_union = cond ? Parent.new : "str"
        if exact_union.is_a?(Parent)
          exact_union.label
        end

        first_elem, _ = {Parent.new, 1}
        first_elem.label

        mixed = cond ? Parent.new : Child.new
        mixed.label

        reassigned = Parent.new
        if cond
          reassigned = Child.new
        end
        reassigned.label

        casted = parent.as(Parent)
        casted.label

        arr = Array(Parent).new
        arr.first.label

        pairs = Array({Int32, Parent}).new
        _, item = pairs[0]
        item.label
      end

      exercise(true)
      restricted(Parent.new)
      restricted(Child.new)
      narrowed_union(Parent.new)
      narrowed_union(Child.new)
      branch_reassigned(true, Child.new)
      Parent.new.from_bare_self
      Child.new.from_bare_self
      Parent.new.from_explicit_self
      Child.new.from_explicit_self
    CRYSTAL

    file_uri = definition_uri("exact_vs_virtual.cr")
    lines = source.lines
    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    queries = [
      Marmennill::Lightweight::Query.new(source_index, secondary: early),
      build_program_definition_query(source),
    ]

    parent_label = lines.index! { |l| l.includes?("def label : Int32") }
    child_label = lines.index!(parent_label + 1) { |l| l.includes?("def label : Int32") }

    queries.each do |query|
      {
        {lines.index! { |l| l.strip == "parent.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "Parent.new.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "copied.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "Parent.new.dup_self.label" }, [parent_label]},
        {lines.index! { |l| l.includes?("Parent.new.tap") }, [parent_label]},
        {lines.index! { |l| l.includes?("Parent.new.try") }, [parent_label]},
        {lines.index! { |l| l.strip == "maybe_exact.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "maybe_exact.not_nil!.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "exact_union.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "first_elem.label" }, [parent_label]},
        {lines.index! { |l| l.strip == "label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "self.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "p.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.includes?("p.label if p.is_a?") }, [parent_label, child_label]},
        {lines.rindex! { |l| l.strip == "p.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "mixed.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "reassigned.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "casted.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "arr.first.label" }, [parent_label, child_label]},
        {lines.index! { |l| l.strip == "item.label" }, [parent_label, child_label]},
      }.each do |line_num, expected|
        col = lines[line_num].rindex("label").not_nil!
        locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_num, col, query)
        locs.should_not be_nil, "expected definitions on #{lines[line_num].strip}"
        locs.not_nil!.map(&.range.start.line).sort.should eq(expected.sort), "mismatch on #{lines[line_num].strip}"
      end
    end
  end

  it "keeps reachable overrides when an exact receiver joins a virtual receiver" do
    source = <<-CRYSTAL
      class Parent
        def label : Int32
          1
        end
      end

      class Child < Parent
        def label : Int32
          2
        end
      end

      def exercise(flag : Bool, virtual : Parent)
        exact = Parent.new
        exact.label
        joined = if flag
                   copy = exact
                   copy
                 else
                   virtual
                 end
        joined.label
      end
    CRYSTAL
    uri = definition_uri("joined_receiver.cr")
    index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(uri)).not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = source.lines
    definitions = lines.each_index.select { |line| lines[line].includes?("def label") }.to_a

    {"exact.label" => definitions.first(1), "joined.label" => definitions}.each do |call, expected|
      line = lines.index!(&.includes?(call))
      locations = Marmennill::Lightweight::Definitions.definitions(source, uri, line, lines[line].index!("label"), query)
      locations.not_nil!.map(&.range.start.line).sort.should eq(expected)
    end
  end

  it "resolves abstract class, abstract module, and virtual subclass dispatch before and after compilation" do
    source = <<-CRYSTAL
      module Validatable
        abstract def validate : Bool

        def valid_label : String
          validate ? "ok" : "invalid"
        end
      end

      module Replicator
        abstract def replace_file(path : String) : Nil
        abstract def replace_file(fd : Int32) : Nil
      end

      class SyncServer
        include Replicator

        def replace_file(path : String) : Nil
        end

        def replace_file(fd : Int32) : Nil
        end
      end

      abstract class BaseUser
        abstract def permissions : Array(String)

        def shared : String
          "base"
        end

        def all_overridden : String
          "base"
        end
      end

      class OAuthUser < BaseUser
        include Validatable
        getter permissions : Array(String) = [] of String

        def validate : Bool
          true
        end

        def all_overridden : String
          "oauth"
        end
      end

      class LocalUser < BaseUser
        include Validatable
        getter permissions : Array(String) = [] of String

        def validate : Bool
          false
        end

        def all_overridden : String
          "local"
        end
      end

      abstract class UnusedAbstract
        abstract def orphan : Int32
      end

      class Consumer
        def self.kind : String
          "base"
        end

        def reject(id : Int32, requeue = false)
          {id, requeue}
        end
      end

      class StreamConsumer < Consumer
        def self.kind : String
          "stream"
        end

        def reject(id : Int32, requeue : Bool)
          {id, requeue}
        end
      end

      class Queue
        private def init_store
          durable?
        end

        def durable? : Bool
          false
        end
      end

      class DurableQueue < Queue
        def durable? : Bool
          true
        end
      end

      class DelayedQueue < Queue
        private def init_store
          false
        end

        def durable? : Bool
          true
        end
      end

      def exercise(user : BaseUser, unused : UnusedAbstract, repl : Replicator, consumer : Consumer, leaf : StreamConsumer, obj : Object)
        user.permissions
        user.shared
        user.all_overridden
        unused.orphan
        repl.replace_file(42)
        consumer.reject(1, requeue: true)
        leaf.reject(1, requeue: true)
        Consumer.kind
        obj.to_s
      end
    CRYSTAL

    file_uri = definition_uri("virtual_dispatch.cr")
    lines = source.lines
    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    queries = [
      Marmennill::Lightweight::Query.new(source_index, secondary: early),
      build_program_definition_query(source),
    ]

    oauth_perms = lines.index! { |l| l.includes?("getter permissions") }
    local_perms = lines.index!(oauth_perms + 1) { |l| l.includes?("getter permissions") }
    oauth_validate = lines.index! { |l| l.includes?("def validate : Bool") && !l.includes?("abstract") }
    local_validate = lines.index!(oauth_validate + 1) { |l| l.includes?("def validate : Bool") }
    base_shared = lines.index! { |l| l.includes?("def shared : String") }
    oauth_overridden = lines.index! { |l| l.includes?("def all_overridden : String") }
    oauth_overridden = lines.index!(oauth_overridden + 1) { |l| l.includes?("def all_overridden : String") }
    local_overridden = lines.index!(oauth_overridden + 1) { |l| l.includes?("def all_overridden : String") }
    unused_orphan = lines.index! { |l| l.includes?("abstract def orphan : Int32") }
    server_replace_fd = lines.index! { |l| l.includes?("def replace_file(fd : Int32) : Nil") && !l.includes?("abstract") }
    consumer_reject = lines.index! { |l| l.includes?("def reject(id : Int32, requeue = false)") }
    stream_reject = lines.index! { |l| l.includes?("def reject(id : Int32, requeue : Bool)") }
    consumer_kind = lines.index! { |l| l.includes?("def self.kind : String") }
    queue_durable = lines.index! { |l| l.includes?("def durable? : Bool") }
    durable_queue_durable = lines.index!(queue_durable + 1) { |l| l.includes?("def durable? : Bool") }

    queries.each do |query|
      {
        {lines.index! { |l| l.includes?("validate ?") }, "validate", [oauth_validate, local_validate]},
        {lines.index! { |l| l.includes?("user.permissions") }, "permissions", [oauth_perms, local_perms]},
        {lines.index! { |l| l.includes?("user.shared") }, "shared", [base_shared]},
        {lines.index! { |l| l.includes?("user.all_overridden") }, "all_overridden", [oauth_overridden, local_overridden]},
        {lines.index! { |l| l.includes?("unused.orphan") }, "orphan", [unused_orphan]},
        {lines.index! { |l| l.includes?("repl.replace_file(42)") }, "replace_file", [server_replace_fd]},
        {lines.index! { |l| l.includes?("consumer.reject(") }, "reject", [consumer_reject, stream_reject]},
        {lines.index! { |l| l.includes?("leaf.reject(") }, "reject", [stream_reject]},
        {lines.index! { |l| l.includes?("Consumer.kind") }, "kind", [consumer_kind]},
        {lines.index! { |l| l.strip == "durable?" }, "durable?", [queue_durable, durable_queue_durable]},
      }.each do |line_num, token, expected|
        col = lines[line_num].rindex(token).not_nil!
        locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, line_num, col, query)
        locs.should_not be_nil, "expected definitions for #{token}"
        locs.not_nil!.map(&.range.start.line).sort.should eq(expected.sort), "mismatch for #{token}"
      end

      obj_line = lines.index! { |l| l.includes?("obj.to_s") }
      obj_locs = Marmennill::Lightweight::Definitions.definitions(source, file_uri, obj_line, lines[obj_line].rindex("to_s").not_nil!, query)
      obj_locs.should_not be_nil
      obj_locs.not_nil!.all? { |loc| loc.uri.ends_with?("/object.cr") }.should be_true
    end
  end

  it "resolves mixin module self-calls against concrete includers while keeping top-level fallback" do
    source = <<-CRYSTAL
      class Controller
        private def not_found(msg : String)
          msg
        end
      end

      module QueueHelpers
        private def find_queue(name : String?)
          not_found("missing") unless name
          raise "empty" if name == ""
          name
        end
      end

      class QueuesController < Controller
        include QueueHelpers
      end

      class BindingsController < Controller
        include QueueHelpers
      end
    CRYSTAL

    file_uri = definition_uri("mixin_self_call.cr")
    lines = source.lines
    not_found_def = lines.index! { |l| l.includes?("private def not_found") }
    not_found_call = lines.index! { |l| l.includes?(%(not_found("missing"))) }
    raise_call = lines.index! { |l| l.includes?(%(raise "empty")) }

    source_index = Marmennill::Lightweight::Index.from_source(source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    dirty_source = source + "\n"
    overlay_index = Marmennill::Lightweight::Index.from_source(dirty_source, Marmennill::Utils.uri_to_path(file_uri)).not_nil!
    early = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!

    [
      {source, Marmennill::Lightweight::Query.new(source_index, secondary: early)},
      {dirty_source, Marmennill::Lightweight::Query.new(source_index, overlay: overlay_index, secondary: early)},
      {source, build_program_definition_query(source)},
    ].each do |text, query|
      locs = Marmennill::Lightweight::Definitions.definitions(text, file_uri, not_found_call, lines[not_found_call].index("not_found").not_nil!, query)
      locs.should_not be_nil
      locs.not_nil!.map(&.range.start.line).should eq([not_found_def])

      raise_locs = Marmennill::Lightweight::Definitions.definitions(text, file_uri, raise_call, lines[raise_call].index("raise").not_nil!, query)
      raise_locs.should_not be_nil
      raise_locs.not_nil!.first.uri.should end_with("/raise.cr")
    end
  end

  it "narrows setters, non-splat overloads, top-level overloads, metaclass numeric ops, NamedTuple#merge, and flow guards" do
    Marmennill::EnvironmentConfig.run
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    source = <<-CRYSTAL
      class Buffer
        def pos : Int32
          0
        end

        def pos=(value : Int32)
          value
        end
      end

      class Runner
        def self.delay : Time::Span
          1.second
        end

        def details
          {count: 1}
        end

        def run(buf : Buffer, items : Array(Int32), raw : Array(Int32) | String, maybe : String?)
          buf.pos = 4
          table = Hash(String, Int32).new
          items.push(1)
          sleep(self.class.delay)
          total = 1_i64 + self.class.delay.total_nanoseconds.to_i64
          details.merge({extra: 2}).to_json
          raise "bad" unless raw.is_a?(Array)
          raw.size
          if maybe.nil? || maybe.empty?
            total
          end
        end
      end
    CRYSTAL
    file = "/tmp/overload_and_flow.cr"
    uri = Marmennill::Utils.parse_file_uri(file)
    index = Marmennill::Lightweight::Index.from_source(source, file).not_nil!
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    lines = source.lines

    pos_line = lines.index!(&.includes?("buf.pos = 4"))
    pos_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, pos_line, lines[pos_line].index!("pos"), query).not_nil!
    pos_locs.map(&.range.start.line).should eq([lines.index!(&.includes?("def pos="))])

    hash_line = lines.index!(&.includes?("Hash(String, Int32).new"))
    hash_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, hash_line, lines[hash_line].index!("new"), query).not_nil!
    hash_locs.size.should eq(1)
    hash_locs.first.uri.should end_with("/hash.cr")

    push_line = lines.index!(&.includes?("items.push(1)"))
    push_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, push_line, lines[push_line].index!("push"), query).not_nil!
    push_locs.size.should eq(1)
    File.read_lines(Marmennill::Utils.uri_to_path(push_locs.first.uri))[push_locs.first.range.start.line].should contain("def push(value : T)")

    sleep_line = lines.index!(&.includes?("sleep(self.class.delay)"))
    sleep_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, sleep_line, lines[sleep_line].index!("sleep"), query).not_nil!
    sleep_locs.size.should eq(1)
    File.read_lines(Marmennill::Utils.uri_to_path(sleep_locs.first.uri))[sleep_locs.first.range.start.line].should contain("Time::Span")

    plus_line = lines.index!(&.includes?("1_i64 + self.class.delay"))
    plus_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, plus_line, lines[plus_line].index!("+"), query).not_nil!
    plus_locs.map(&.uri).uniq.should eq(plus_locs.map(&.uri).uniq.select(&.ends_with?("/primitives.cr")))

    json_line = lines.index!(&.includes?("details.merge({extra: 2}).to_json"))
    json_locs = Marmennill::Lightweight::Definitions.definitions_and_reason(source, uri, json_line, lines[json_line].index!("to_json"), query, filename: file)[0].not_nil!
    json_locs.first.uri.should end_with("/json/to_json.cr")

    size_line = lines.index!(&.includes?("raw.size"))
    size_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, size_line, lines[size_line].index!("size"), query).not_nil!
    size_locs.map(&.uri).uniq.size.should eq(1)
    size_locs.first.uri.should end_with("/array.cr")

    empty_line = lines.index!(&.includes?("maybe.empty?"))
    empty_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, empty_line, lines[empty_line].index!("empty?"), query).not_nil!
    empty_locs.first.uri.should end_with("/string.cr")
  end

  it "distinguishes a method call from a same-named parameter on the same line" do
    source = <<-CRYSTAL
      class Server
        def start(controller)
        end
      end

      class Controller
        def initialize(@server : Server, *, start : Bool = true)
          @server.start(self) if start
        end
      end
    CRYSTAL
    uri = URI.parse("file:///tmp/dup_ident.cr")
    path = Marmennill::Utils.uri_to_path(uri)
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    lines = source.lines
    call_line = lines.index!(&.includes?("@server.start(self) if start"))
    method_col = lines[call_line].index!("start")
    param_col = lines[call_line].rindex!("start")
    method_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, call_line, method_col, query).not_nil!
    method_locs.map(&.range.start.line).should eq([lines.index!(&.includes?("def start"))])
    param_locs = Marmennill::Lightweight::Definitions.definitions(source, uri, call_line, param_col, query).not_nil!
    param_locs.map(&.range.start.line).should eq([lines.index!(&.includes?("def initialize"))])
  end
end

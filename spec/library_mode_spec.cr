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
      signature = hover.try(&.contents.as(LSP::MarkupContent).value.lines[1]?)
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
      signature.should eq("Labels.decode(text, fallback) : Bool")
      targets.should contain("bool.cr")
      signature, targets = probe.call("Labels.saved(text)", "saved")
      signature.should eq("Labels.saved(text) : Bool | String | Nil")
      targets.should contain("bool.cr")
      targets.should contain("string.cr")
      signature, targets = probe.call("Labels.partial", "partial")
      signature.should eq("Labels.partial(text) : Int32 | Nil")
      targets.should contain("int.cr")
      signature, targets = probe.call("Labels.early(text)", "early")
      signature.should eq("Labels.early(text) : Bool | String | Int32")
      targets.should contain("bool.cr")
      targets.should contain("string.cr")
      targets.should contain("int.cr")
      {"Labels.decode(text, missing)", "Labels.decode(text, flag", "Labels.decode(missing, true)", "Labels.pattern(text)"}.each do |call|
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
      signature.should eq("Sender#close() : Bool | Nil")
      targets.should contain("bool.cr")
      signature, targets = probe.call("sender.forward(1)", "forward")
      signature.should eq("Sender#forward(value) : String")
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

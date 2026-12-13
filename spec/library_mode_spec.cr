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

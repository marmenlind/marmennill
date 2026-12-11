require "spec"
require "file_utils"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::References do
  it "enforces includeDeclaration algebra, unpacked block args, and zero-duplicate output" do
    src = <<-'CRYSTAL'
    def demo(pairs : Array({Int32, Int32}))
      acc = 0
      pairs.each do |(a, b)|
        acc += a + b
      end
      pairs.each do |a|
        acc
      end
      acc
    end
    CRYSTAL

    file = "/tmp/refs_lex_test.cr"
    File.write(file, src)
    begin
      uri = URI.parse("file://#{file}")
      idx = Marmennill::Lightweight::Index.from_source(src, file).not_nil!
      query = Marmennill::Lightweight::Query.new(idx)
      lines = src.lines(chomp: false)

      acc_decl_line = lines.index(&.includes?("acc = 0")).not_nil!
      acc_use_line = lines.index(&.includes?("acc += a")).not_nil!
      acc_col = lines[acc_use_line].index("acc").not_nil!

      uses_only = Marmennill::Lightweight::References.references(src, uri, acc_use_line, acc_col, query, nil, include_declaration: false)
      uses_only.size.should eq(3) # += write, block return, final read
      uses_only.any? { |l| l.range.start.line == acc_decl_line }.should be_false

      with_decl = Marmennill::Lightweight::References.references(src, uri, acc_use_line, acc_col, query, nil, include_declaration: true)
      with_decl.size.should eq(4)
      with_decl.any? { |l| l.range.start.line == acc_decl_line }.should be_true

      # Unpacked block parameter `a` in `do |(a, b)|` is isolated from outer `|a|`
      unpack_line = lines.index(&.includes?("|(a, b)|")).not_nil!
      a_use_col = lines[acc_use_line].index("a + b").not_nil!
      a_uses = Marmennill::Lightweight::References.references(src, uri, acc_use_line, a_use_col, query, nil, include_declaration: false)
      a_uses.size.should eq(1)
      a_with_decl = Marmennill::Lightweight::References.references(src, uri, acc_use_line, a_use_col, query, nil, include_declaration: true)
      a_with_decl.size.should eq(2)
      a_with_decl.any? { |l| l.range.start.line == unpack_line }.should be_true
    ensure
      File.delete(file) if File.exists?(file)
    end
  end

  it "avoids double-counting shorthand initialize(@host) in U while finding reads and supporting cancellation" do
    src_models = <<-'CRYSTAL'
    struct Endpoint
      getter host : String
      def initialize(@host : String)
      end

      def label : String
        "#{@host}:80"
      end
    end
    CRYSTAL

    src_caller = <<-'CRYSTAL'
    def build_one
      ep = Endpoint.new("localhost")
      ep.label
    end
    CRYSTAL

    dir = File.join(Dir.tempdir, "marmennill_refs_#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      f_models = File.join(dir, "src/models.cr")
      f_caller = File.join(dir, "src/caller.cr")
      File.write(f_models, src_models)
      File.write(f_caller, src_caller)

      idx1 = Marmennill::Lightweight::Index.from_source(src_models, f_models).not_nil!
      idx2 = Marmennill::Lightweight::Index.from_source(src_caller, f_caller).not_nil!
      query = Marmennill::Lightweight::Query.new(Marmennill::Lightweight::Index.merge([idx1, idx2]))
      lines_m = src_models.lines(chomp: false)

      init_line = lines_m.index(&.includes?("@host : String")).not_nil!
      read_line = lines_m.index(&.includes?("\#{@host}:80")).not_nil!
      read_col = lines_m[read_line].index("@host").not_nil!

      files_map = {f_models => src_models, f_caller => src_caller}
      u_only = Marmennill::Lightweight::References.references(
        src_models, URI.parse("file://#{f_models}"), read_line, read_col, query, nil, files_map, include_declaration: false, fallback_files: files_map
      )
      u_only.size.should eq(1)
      u_only.first.range.start.line.should eq(read_line)

      u_and_d = Marmennill::Lightweight::References.references(
        src_models, URI.parse("file://#{f_models}"), read_line, read_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      u_and_d.size.should eq(2)
      u_and_d.map(&.range.start.line).sort.should eq([init_line, read_line].sort)

      # Cross-file type & method references reflect unsaved buffer changes immediately
      lines_c = src_caller.lines(chomp: false)
      call_line = lines_c.index(&.includes?("ep.label")).not_nil!
      call_col = lines_c[call_line].index("label").not_nil!
      m_refs = Marmennill::Lightweight::References.references(
        src_caller, URI.parse("file://#{f_caller}"), call_line, call_col, query, nil, files_map, include_declaration: true, fallback_files: files_map
      )
      m_refs.size.should eq(2)

      # Cancellation aborts cleanly
      ex = expect_raises(LSP::Exception) do
        Marmennill::Lightweight::References.references(
          src_caller, URI.parse("file://#{f_caller}"), call_line, call_col, query, nil, files_map,
          include_declaration: true, cancelled: ->{ true }, fallback_files: files_map
        )
      end
      ex.code.should eq(LSP::ErrorCodes::RequestCancelled)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

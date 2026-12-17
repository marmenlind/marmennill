require "spec"
require "./progress_client"
require "file_utils"
require "../src/marmennill/requires"
require "../src/marmennill/main"

describe "compiler regressions" do

  it "unwinds VirtualFile diagnostics to true_filename and clamps out-of-bounds spans (#1)" do
    dir = File.join(Dir.tempdir, "marmennill_diag_clamp_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      path = File.join(dir, "spec.cr")
      File.write(path, "puts 1\n  # end\n")
      macro_def = Crystal::Macro.new("record_it", [] of Crystal::Arg, Crystal::Nop.new)
      outer_vf = Crystal::VirtualFile.new(macro_def, "expanded", Crystal::Location.new(path, 2, 1))
      inner_vf = Crystal::VirtualFile.new(macro_def, "nested", Crystal::Location.new(outer_vf, 12, 3))
      err = Crystal::TypeException.new("undefined constant DB::Database", 42, 11, inner_vf, 12)

      diags = Marmennill::Diagnostics.new
      diags.append_from_exception(err)
      list = diags[Marmennill::Utils.path_to_uri(path)]
      list.size.should eq(1)
      diag = list.first
      diag.source.should eq(path)
      diag.range.start.line.should eq(1)
      diag.range.start.character.should eq(0)
      diag.range.end.line.should eq(1)
      diag.range.end.character.should be <= 7
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "restores expression nesting before a require after a tolerant assignment error" do
    dir = File.join(Dir.tempdir, "marmennill_nesting_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      main = File.join(dir, "main.cr")
      sibling = File.join(dir, "sibling.cr")
      File.write(sibling, "module Sibling\nend\n")
      broken = "value = MissingEntry.call\nrequire \"./sibling\"\n"
      compiler = Crystal::Compiler.new
      compiler.prelude = "empty"
      compiler.no_cleanup = true
      compiler.no_codegen = true
      errors = ->(source : String) do
        program = compiler.error_tolerant_compile(Crystal::Compiler::Source.new(main, source), "").program
        program.semantic_failure.should be_nil
        program.error_stack.map { |error| {error.true_filename, error.message} }
      end

      entry_error = {main, "undefined constant MissingEntry"}
      errors.call(broken).should eq([entry_error])
      errors.call(broken.sub("MissingEntry.call", "1")).should be_empty

      File.write(sibling, "module Sibling\n  other = MissingSibling.call\nend\n")
      errors.call(broken).should eq([entry_error, {sibling, "undefined constant MissingSibling"}])
      expect_raises(Crystal::TypeException, "undefined constant MissingEntry") do
        compiler.compile(Crystal::Compiler::Source.new(main, broken), "")
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps the enclosing assignment active when its call fails" do
    program = Crystal::Program.new
    program.error_tolerant = true
    visitor = Crystal::MainVisitor.new(program)
    assignment = Crystal::Parser.parse("value = MissingEntry.call").as(Crystal::Assign)

    visitor.visit_any(assignment)
    assignment.value.accept(visitor)
    program.error_stack.size.should eq(1)
    visitor.inside_exp?.should be_true
    visitor.end_visit_any(assignment)
    visitor.inside_exp?.should be_false
  end

  it "anchors abstract, private, and protected type definitions on the type name (#2)" do
    dir = File.join(Dir.tempdir, "marmennill_abstract_def_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      base_path = File.join(dir, "src", "base.cr")
      File.write(File.join(dir, "shard.yml"), "name: abs_test\ntargets:\n  abs_test:\n    main: src/base.cr\n")
      base_src = "module App\n  abstract class Base\n  end\n\n  private class Inner\n  end\nend\n"
      File.write(base_path, base_src)

      compiler = Crystal::Compiler.new
      compiler.prelude = "empty"
      top = compiler.top_level_semantic(Crystal::Compiler::Source.new(base_path, base_src)).program
      idx = Marmennill::Lightweight::Index.from_program(top)
      loc = idx.types["App::Base"].declaration_locations.first.name_location.not_nil!
      loc.line_number.should eq(2)
      loc.column_number.should eq(base_src.lines[1].index!("Base") + 1)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "serves references for unopened files, excludes lib/, handles EnumDef, and retains macro-block calls post-compile (#3, #4, F7)" do
    dir = File.join(Dir.tempdir, "marmennill_unopened_refs_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    FileUtils.mkdir_p(File.join(dir, "lib", "ext", "src"))
    begin
      File.write(File.join(dir, "shard.yml"), "name: ref_unopened\ntargets:\n  ref_unopened:\n    main: src/main.cr\n")
      item_path = File.join(dir, "src", "item.cr")
      main_path = File.join(dir, "src", "main.cr")
      ext_path = File.join(dir, "lib", "ext", "src", "ext.cr")
      item_src = <<-CRYSTAL
        enum Color
          Red
          Green
        end

        class Cfg
          def self.instance
            1
          end
        end

        class Item
          def color : Color
            Color::Red
          end
        end
        CRYSTAL
      main_src = <<-CRYSTAL
        require "./item"

        macro route(&block)
          -> { {{yield}} }
        end

        x = Item.new
        x.color
        c = Color::Red
        f = route do
          Cfg.instance
        end
        f.call
        CRYSTAL
      ext_src = "class Item\nend\n"
      File.write(item_path, item_src)
      File.write(main_path, main_src)
      File.write(ext_path, ext_src)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      item_uri = Marmennill::Utils.parse_file_uri(item_path)
      main_uri = Marmennill::Utils.parse_file_uri(main_path)

      # Unopened file references work without adding to opened_documents and exclude lib/
      refs = workspace.references(server, item_uri, LSP::Position.new(line: 11, character: 6), include_declaration: true)
      workspace.opened_documents.has_key?(item_uri.to_s).should be_false
      refs.map { |l| Marmennill::Utils.uri_to_path(l.uri) }.should contain(main_path)
      refs.any? { |l| Marmennill::Utils.uri_to_path(l.uri) == ext_path }.should be_false

      # EnumDef Crystal::Arg member declaration matches Color::Red usages
      enum_refs = workspace.references(server, item_uri, LSP::Position.new(line: 1, character: 2), include_declaration: true)
      enum_lines = enum_refs.map { |l| {Marmennill::Utils.uri_to_path(l.uri), l.range.start.line} }
      enum_lines.should contain({item_path, 1})
      enum_lines.should contain({item_path, 13})
      enum_lines.should contain({main_path, 8})

      # Open main.cr and compile; verify macro-expanded ProcLiteral call (Cfg.instance) is retained post-compile
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: main_uri.to_s, language_id: "crystal", version: 1, text: main_src),
      ))
      server.enable_progress_for_test
      workspace.compile(server, main_uri, ignore_diagnostics: true).should_not be_nil

      post_refs = workspace.references(server, item_uri, LSP::Position.new(line: 6, character: 11), include_declaration: true)
      post_lines = post_refs.map { |l| {Marmennill::Utils.uri_to_path(l.uri), l.range.start.line} }
      post_lines.should contain({main_path, 10})
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "resets TextDocument#dirty? when an edit is undone back to saved_contents (#5)" do
    dir = File.join(Dir.tempdir, "marmennill_undo_dirty_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      path = File.join(dir, "undo.cr")
      File.write(path, "puts 1\n")
      doc = Marmennill::TextDocument.new(Marmennill::Utils.parse_file_uri(path), nil, "puts 1\n", 1)
      doc.dirty?.should be_false
      doc.update_contents([{"\n\nputs 1\n", nil}], version: 2)
      doc.dirty?.should be_true
      doc.update_contents([{"puts 1\n", nil}], version: 3)
      doc.dirty?.should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps NamedTuple typeDefinition primary location in named_tuple.cr instead of json/to_json.cr (F8)" do
    index = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test.not_nil!
    expected = Crystal::CrystalPath.expanded_paths(include_lib: false)
      .map { |dir| File.join(dir, "named_tuple.cr") }
      .find { |path| File.file?(path) }
    expected.should_not be_nil
    index.types["NamedTuple"]?.try(&.location.try(&.original_filename)).should eq(expected)
  end

  it "seeds untyped args across union-typed peer calls in strict call-site matching (F4)" do
    source = <<-CRYSTAL
      class Box
        def tag(x) : Int32
          1
        end
      end

      class Caller
        def run(v : Int32 | String)
          Box.new.tag(v)
        end
      end
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/f4.cr").not_nil!
    # At the parameter declaration, normal cursor inference needs x. At
    # the literal, request the complete argument scope as completion does.
    { {1, "x", false}, {2, "1", true} }.each do |row, token, eager|
      query = Marmennill::Lightweight::Query.new(index)
      col = source.lines[row].index!(token)
      inf = Marmennill::Lightweight::Inference.for(source, row + 1, col + 1, query,
        filename: "/tmp/f4.cr", eager_args: eager).not_nil!
      inf.from_caller_witness?("x").should be_true
      inf.types_for("x").should contain("Int32")
      inf.types_for("x").should contain("String")
    end
  end

  it "finds class-method references through subclasses and type aliases via downward lookup" do
    dir = File.join(Dir.tempdir, "marmennill_cls_alias_refs_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      File.write(File.join(dir, "shard.yml"), "name: cls_alias\ntargets:\n  cls_alias:\n    main: src/main.cr\n")
      main_path = File.join(dir, "src", "main.cr")
      main_src = <<-CRYSTAL
        class BaseCfg
          def self.instance
            1
          end
        end

        class SubCfg < BaseCfg
        end

        alias AliasCfg = BaseCfg
        alias SubAliasCfg = SubCfg

        BaseCfg.instance
        SubCfg.instance
        AliasCfg.instance
        SubAliasCfg.instance
        CRYSTAL
      File.write(main_path, main_src)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)

      refs = workspace.references(server, main_uri, LSP::Position.new(line: 1, character: 12), include_declaration: false)
      ref_lines = refs.select { |l| Marmennill::Utils.uri_to_path(l.uri) == main_path }.map(&.range.start.line).sort
      ref_lines.should eq([12, 13, 14, 15])
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "compiles programs with constants inside record macros under CleanupTransformer without NilAssertionError" do
    dir = File.join(Dir.tempdir, "marmennill_macro_cleanup_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      path = File.join(dir, "sample.cr")
      source = <<-CRYSTAL
        record SampleRec, x : Int32 do
          CONST_VAL = 42_i64
          def value : Int64
            @x.to_i64 + CONST_VAL
          end
        end
        SampleRec.new(1).value
        CRYSTAL
      File.write(path, source)

      compiler = Crystal::Compiler.new
      compiler.no_codegen = true
      result = compiler.compile(Crystal::Compiler::Source.new(path, source), File.join(dir, "out"))
      result.program.error_stack.should be_empty
      result.node.should_not be_nil
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "collects ivar references across subclasses and included mixin modules without leaking to unrelated classes" do
    dir = File.join(Dir.tempdir, "marmennill_ivar_family_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(File.join(dir, "src"))
    begin
      File.write(File.join(dir, "shard.yml"), "name: ivar_fam\ntargets:\n  ivar_fam:\n    main: src/main.cr\n")
      main_path = File.join(dir, "src", "main.cr")
      main_src = <<-CRYSTAL
        module SharedUtil
        end

        abstract class CtrlBase
          def initialize(@srv : Int32)
          end
        end

        module CtrlHelper
          def read_srv
            @srv
          end
        end

        class UsersCtrl < CtrlBase
          include SharedUtil
          include CtrlHelper

          def direct
            @srv
          end
        end

        class Unrelated
          include SharedUtil

          def initialize(@srv : Int32)
          end
        end
        CRYSTAL
      File.write(main_path, main_src)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)

      base_refs = workspace.references(server, main_uri, LSP::Position.new(line: 4, character: 18), include_declaration: true)
      base_lines = base_refs.select { |l| Marmennill::Utils.uri_to_path(l.uri) == main_path }.map(&.range.start.line).sort
      base_lines.should eq([4, 10, 19])
      base_lines.should_not contain(26)

      helper_refs = workspace.references(server, main_uri, LSP::Position.new(line: 10, character: 5), include_declaration: true)
      helper_lines = helper_refs.select { |l| Marmennill::Utils.uri_to_path(l.uri) == main_path }.map(&.range.start.line).sort
      helper_lines.should eq([4, 10, 19])
      helper_lines.should_not contain(26)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
  it "does not leak module-owned ivar references into sibling subclasses without that ivar (M2)" do
    dir = File.join(Dir.tempdir, "marmennill_m2_sibling_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      main_path = File.join(dir, "main.cr")
      src = <<-CRYSTAL
        class SharedBase
        end

        module ModA
          def read
            @number
          end
        end

        class SubA < SharedBase
          include ModA

          def initialize(@number : Int32)
          end
        end

        class SubB < SharedBase
          def initialize(@number : String)
          end

          def other
            @number
          end
        end
        CRYSTAL
      File.write(main_path, src)

      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)

      refs = workspace.references(server, main_uri, LSP::Position.new(line: 5, character: 5), include_declaration: true)
      lines = refs.select { |l| Marmennill::Utils.uri_to_path(l.uri) == main_path }.map(&.range.start.line).sort
      lines.should eq([5, 12])
      lines.should_not contain(17)
      lines.should_not contain(21)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "converts local call diagnostics to UTF-16 columns when source contains astral characters (M4)" do
    dir = File.join(Dir.tempdir, "marmennill_m4_utf16_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    begin
      path = File.join(dir, "main.cr")
      saved = "def foo(a)\n  a\nend\nx = \"a\"; foo(1)\n"
      live = "def foo(a)\n  a\nend\nx = \"\u{1F600}\"; foo(1, 2)\n"
      parser = Crystal::Parser.new(live)
      parser.filename = path
      ast = parser.parse

      prelude = Marmennill::Lightweight::PreludeIndex.available[0].not_nil!
      checker = Marmennill::ProjectCallDiagnostics.from_indexes(nil, prelude).not_nil!
      result = checker.check(path, ast, saved, [] of {String, String, String?}, source: live).not_nil!
      result.diagnostics.size.should be >= 1
      diag = result.diagnostics.first
      diag.range.start.line.should eq(3)
      # Scalar column of `foo` is 9 (x = "\u{1F600}"; ); UTF-16 surrogate pair adds +1 => 10
      diag.range.start.character.should eq(10)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

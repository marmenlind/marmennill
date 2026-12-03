require "spec"
require "../../src/crystalline/main"

private def snapshot_locations(index : Crystalline::Lightweight::Index)
  index.types.values.flat_map do |type|
    [type.location, type.name_location] + type.methods.flat_map { |method| [method.location, method.name_location] }
  end + index.top_level_methods.flat_map { |method| [method.location, method.name_location] }
end

describe "Lightweight compiler snapshots" do
  it "keeps macro definitions and typed returns without retaining compiler macro owners" do
    Crystalline::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    source = Crystal::Compiler::Source.new("/tmp/snapshot.cr", <<-CRYSTAL)
      class Snapshot
        getter value : String = "value"
      end
      Snapshot.new.value
    CRYSTAL
    result = Crystalline::Analysis.compile(server, [source], ignore_diagnostics: true, wants_doc: true).not_nil!
    definition = result.program.types["Snapshot"].defs.not_nil!["value"].first.def
    original = definition.location.not_nil!
    original.filename.should be_a(Crystal::VirtualFile)

    index = Crystalline::Lightweight::Index.from_program(result.program)
    summary = Crystalline::Lightweight::Summary.from_result(result)
    method = index.types["Snapshot"].methods.find { |item| item.name == "value" }.not_nil!
    method.location.not_nil!.original_filename.should eq(original.original_filename)
    method.location.not_nil!.line_number.should eq(original.line_number)
    method.location.not_nil!.column_number.should eq(original.column_number)
    summary.types["Snapshot"].methods.find { |item| item.name == "value" }.not_nil!.return_type.should eq("String")

    locations = snapshot_locations(index) + summary.types.values.flat_map do |type|
      type.methods.flat_map { |item| [item.location, item.name_location] }
    end
    locations.compact.each { |location| location.filename.should_not be_a(Crystal::VirtualFile) }
    definition.location.should be(original)
    original.filename.should be_a(Crystal::VirtualFile)
  end

  it "detaches nested macro locations on types and preserves ordinary locations" do
    macro_def = Crystal::Macro.new("generated", [] of Crystal::Arg, Crystal::Nop.new)
    original = Crystal::Location.new("/tmp/source.cr", 12, 4)
    outer = Crystal::Location.new(Crystal::VirtualFile.new(macro_def, "outer", original), 3, 5)
    nested = Crystal::Location.new(Crystal::VirtualFile.new(macro_def, "inner", outer), 2, 8)
    type = Crystalline::Lightweight::TypeInfo.new("Generated", Crystalline::Lightweight::TypeKind::Class, location: nested, name_location: nested)
    [type.location, type.name_location].each do |location|
      location.not_nil!.filename.should eq("/tmp/source.cr")
      location.not_nil!.line_number.should eq(2)
      location.not_nil!.column_number.should eq(8)
    end
    Crystalline::Lightweight.source_location(original).should be(original)
    Crystalline::Lightweight.source_location(nil).should be_nil
  end
end

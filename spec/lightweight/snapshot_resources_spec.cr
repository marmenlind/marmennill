require "spec"
require "../../src/marmennill/main"

private def snapshot_locations(index : Marmennill::Lightweight::Index)
  index.types.values.flat_map do |type|
    [type.location, type.name_location] + type.methods.flat_map { |method| [method.location, method.name_location] }
  end + index.top_level_methods.flat_map { |method| [method.location, method.name_location] }
end

describe "Lightweight compiler snapshots" do
  it "keeps macro definitions and typed returns without retaining compiler macro owners" do
    Marmennill::EnvironmentConfig.run
    server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
    source = Crystal::Compiler::Source.new("/tmp/snapshot.cr", <<-CRYSTAL)
      class Snapshot
        getter value : String = "value"
      end
      Snapshot.new.value
    CRYSTAL
    result = Marmennill::Analysis.compile(server, [source], ignore_diagnostics: true, wants_doc: true).not_nil!
    definition = result.program.types["Snapshot"].defs.not_nil!["value"].first.def
    original = definition.location.not_nil!
    original.filename.should be_a(Crystal::VirtualFile)

    index = Marmennill::Lightweight::Index.from_program(result.program)
    summary = Marmennill::Lightweight::Summary.from_result(result)
    method = index.types["Snapshot"].methods.find { |item| item.name == "value" }.not_nil!
    method.location.should be(original.expanded_location)
    typed_method = summary.types["Snapshot"].methods.find { |item| item.name == "value" }.not_nil!
    typed_method.return_type.should eq("String")
    invocation = original.expanded_location.not_nil!
    field = Crystal::Location.new(invocation.filename, invocation.line_number, invocation.column_number + "getter ".size)
    {method, typed_method}.each do |accessor|
      accessor.origin.accessor?.should be_true
      accessor.name_location.should eq(field)
      accessor.name_size.should eq("value".size)
    end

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
    type = Marmennill::Lightweight::TypeInfo.new("Generated", Marmennill::Lightweight::TypeKind::Class, location: nested, name_location: nested)
    [type.location, type.name_location].each do |location|
      location.should be(original)
    end
    macro_def.location = original
    without_call = Crystal::Location.new(Crystal::VirtualFile.new(macro_def, "generated", nil), 6, 9)
    Marmennill::Lightweight.source_location(without_call).should be(original)
    Marmennill::Lightweight.source_location(original).should be(original)
    Marmennill::Lightweight.source_location(nil).should be_nil
  end
end

# Use Crystal's own semantic pass, independent of the language server.
# The shared require list imports the stock compiler without its command-line driver.
require "../src/marmennill/requires"
require "compiler/crystal/tools/typed_def_processor"
require "json"

class Crystal::BenchmarkVisitor < Crystal::Visitor
  include Crystal::TypedDefProcessor

  def initialize(@target_location : Location, @files : Set(String))
  end

  def process(result : Compiler::Result)
    process_result(result)
    result.node.accept(self)
  end

  @visited = Set(Def).new.compare_by_identity
  @methods = [] of Int32?

  def visit(node : Def)
    @methods << node.location.try(&.line_number)
    @visited.add?(node)
  end

  def end_visit(node : Def)
    @methods.pop
  end

  def visit(node : ASTNode)
    if node.is_a?(Call)
      node.target_defs.try &.each { |definition| definition.accept(self) }
    end
    return true unless node.is_a?(Var | Call | Path)
    loc = node.is_a?(Call) ? node.name_location : node.location
    return true unless loc && @files.includes?(loc.filename)
    type = node.type?
    type = type.base_type if type.is_a?(VirtualType)
    definitions = case node
                  when Call
                    node.target_defs.try &.compact_map(&.location)
                  when Path
                    node.target_type.try &.locations
                  end
    puts({file: loc.filename.to_s, line: loc.line_number, column: loc.column_number,
          method: @methods.last?, variable: node.is_a?(Var) ? node.name : nil,
          type: type.to_s, declarations: targets(type.try(&.locations)),
          definitions: targets(definitions)}.to_json)
    true
  end

  private def targets(locations)
    locations.try &.map { |loc| {loc.filename.to_s, loc.line_number} }
  end
end

main = File.expand_path(ARGV.shift)
compiler = Crystal::Compiler.new
compiler.no_codegen = true
compiler.no_cleanup = true
result = compiler.compile(Crystal::Compiler::Source.new(main, File.read(main)), "")
Crystal::BenchmarkVisitor.new(Crystal::Location.new(main, 1, 1), ARGV.map { |f| File.expand_path(f) }.to_set).process(result)

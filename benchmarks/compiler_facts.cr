# Stock semantic analysis, with the same compiler imports as the application.
require "../src/marmennill/requires"
require "compiler/crystal/tools/typed_def_processor"
require "json"

class Crystal::BenchmarkVisitor < Crystal::Visitor
  include Crystal::TypedDefProcessor

  @visited = Set(Def).new.compare_by_identity
  @methods = [] of Def
  @root = Dir.current + "/"
  @stdlib = File.expand_path(Crystal::CrystalPath.default_paths.find { |p| File.exists?(File.join(p, "prelude.cr")) }.not_nil!) + "/"

  def initialize(@target_location : Location)
  end

  def process(result : Compiler::Result)
    process_result(result)
    result.node.accept(self)
  end

  def visit(node : Def)
    @methods << node
    @visited.add?(node)
  end

  def end_visit(node : Def)
    @methods.pop
  end

  private def site(loc : Location?)
    return unless loc && (file = loc.filename).is_a?(String)
    if file.starts_with?(@root)
      file = file.lchop(@root)
    elsif file.starts_with?(@stdlib)
      file = "@crystal/" + file.lchop(@stdlib)
    else
      return
    end
    {file, loc.line_number, loc.column_number}
  end

  private def nominal(type : Type)
    type = type.devirtualize
    type = type.generic_type if type.is_a?(GenericInstanceType)
    type.locations.try(&.compact_map { |loc| site(loc) }) || [] of Tuple(String, Int32, Int32)
  end

  def visit(node : ASTNode)
    if node.is_a?(Call)
      node.target_defs.try &.each { |definition| definition.accept(self) }
    end
    return true unless node.is_a?(Var | Arg | InstanceVar | Call | Path | Assign)
    loc = node.is_a?(Call) ? node.name_location : node.location
    return true unless loc && (file = loc.filename).is_a?(String) && file.starts_with?(@root + "src/")
    here = site(loc).not_nil!
    scope = @methods.last?
    owner = site(scope.try(&.location))
    case node
    when Assign
      if (target = node.target).is_a?(Var) && (rhs = node.value).is_a?(Call) && rhs.type?
        puts({at: site(target.location), kind: "assign", name: target.name, rhs: rhs.name, scope: owner}.to_json)
      end
      return true
    when Call
      name = node.name
      kind = "call"
      definitions = node.target_defs.try &.compact_map { |d| site(d.name_location || d.location) }
    when Path
      name = node.names.last
      kind = "path"
      definitions = (node.target_const || node.target_type).try &.locations.try &.compact_map { |l| site(l) }
      here = {here[0], here[1], here[2] + node.name_size - name.size}
    when InstanceVar
      name = node.name
      kind = "ivar"
    when Arg, Var
      name = node.name
      kind = node.is_a?(Arg) || scope.try(&.args.any? { |a| a.name == name }) ? "parameter" : "local"
    else
      return true
    end
    type = node.type?
    return true unless type || definitions
    declarations = if type.is_a?(UnionType)
                     type.union_types.reject(&.nil_type?).flat_map { |t| nominal(t) }
                   elsif type && !type.nil_type?
                     nominal(type)
                   end
    puts({at: here, kind: kind, name: name, scope: owner, type: type.try(&.to_s),
          declarations: declarations, definitions: definitions}.to_json)
    true
  end
end

main = File.expand_path(ARGV.shift)
compiler = Crystal::Compiler.new
compiler.no_codegen = true
compiler.no_cleanup = true
result = compiler.compile(Crystal::Compiler::Source.new(main, File.read(main)), "")
Crystal::BenchmarkVisitor.new(Crystal::Location.new(main, 1, 1)).process(result)

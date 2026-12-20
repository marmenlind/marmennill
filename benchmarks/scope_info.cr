require "compiler/crystal/syntax"
require "json"

class ScopeInfo < Crystal::Visitor
  @scope = ""
  @namespace = ""
  @declared = Set(String).new
  @defaults = {} of String => Array(String)
  @active = {} of String => Array(String)
  @free = Set(String).new

  def initialize(@cursor : Crystal::Location)
  end

  def result
    scope = @namespace
    until scope.empty?
      (@active[scope]? || @defaults[scope]?).try { |names| @free.concat(names) }
      scope = scope.rpartition("::").first
    end
    {namespace: @namespace, declared: @declared, type_vars: @free}
  end

  private def declare(path)
    path.names.reduce(path.global? ? "" : @scope) do |prefix, part|
      name = prefix.empty? ? part : "#{prefix}::#{part}"
      @declared << name
      name
    end
  end

  def visit(node : Crystal::ASTNode)
    case node
    when Crystal::Macro, Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor
      return false
    when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::LibDef
      path = node.name
      vars = node.type_vars if node.is_a?(Crystal::ClassDef | Crystal::ModuleDef)
    when Crystal::Call
      return true if node.obj || node.name != "record" || !(arg = node.args.first?)
      vars = arg.type_vars.map(&.to_s.lchop('*')) if arg.is_a?(Crystal::Generic)
      path = (arg.is_a?(Crystal::Generic) ? arg.name : arg).as?(Crystal::Path) || return true
    when Crystal::Def
      node.free_vars.try { |names| @free.concat(names) } if @cursor.between?(node.location, node.end_location)
    when Crystal::Alias, Crystal::AnnotationDef
      declare(node.name)
    when Crystal::Assign, Crystal::TypeDeclaration
      target = node.is_a?(Crystal::Assign) ? node.target : node.var
      declare(target) if target.is_a?(Crystal::Path)
    when Crystal::TypeDef, Crystal::CStructOrUnionDef
      declare(Crystal::Path.new(node.name))
    end
    return true unless path
    name = declare(path)
    @defaults[name] ||= vars if vars
    body = node.is_a?(Crystal::Call) ? node.block : node
    return false unless body
    if @cursor.between?(body.location, body.end_location)
      @namespace = name
      @active.clear if path.global?
      @active[name] = vars if vars
    end
    parent, @scope = @scope, name
    node.members.each { |m| declare(Crystal::Path.new(m.name)) if m.is_a?(Crystal::Arg) } if node.is_a?(Crystal::EnumDef)
    body.accept_children(self)
    @scope = parent
    false
  end
end

def parse(source, recover = true)
  Crystal::Parser.new(source).tap { |parser| parser.filename = "" }.parse
rescue Crystal::SyntaxException
  return unless recover
  repaired = source.gsub(/(\b[A-Z]\w*) :(?=[A-Z]\w* *=)/, "\\1: ").gsub(/([(,]\s*)end(?=\s+:\s*[A-Z])/, "\\1arg")
  parse(repaired, false) unless repaired == source
end

source = STDIN.gets_to_end
row, units = ARGV.map(&.to_i)
line = (source.lines[row]? || "").to_utf16
column = String.from_utf16(line[0, Math.min(units, line.size)]).size + 1
info = ScopeInfo.new(Crystal::Location.new("", row + 1, column))
parse(source).try &.accept(info)
info.result.to_json(STDOUT)

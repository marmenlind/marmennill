require "compiler/crystal/crystal_path"
require "compiler/crystal/syntax"

module Marmennill::SourceImports
  extend self

  def collect(node : Crystal::ASTNode, imports : Array(String), flags : Set(String)?)
    case node
    when Crystal::Require
      imports << node.string
    when Crystal::Expressions
      node.expressions.each { |child| collect(child, imports, flags) }
    when Crystal::ClassDef, Crystal::ModuleDef, Crystal::LibDef
      collect(node.body, imports, flags)
    when Crystal::MacroIf
      return unless flags
      condition = flag_condition(node.cond, flags)
      collect(node.then, imports, flags) unless condition == false
      collect(node.else, imports, flags) unless condition == true
    when Crystal::MacroLiteral
      read(node.value, imports, flags) if flags
    end
  end

  def read(source : String, imports : Array(String), flags : Set(String))
    return unless source.includes?("require")
    offset = 0
    last = 0
    source.each_line(chomp: false) do |line|
      offset += line.bytesize
      last = offset if line.includes?("require") && !line.lstrip.starts_with?('#') && line.matches?(/\brequire\b/)
    end
    return if last == 0
    ast = begin
      Crystal::Parser.parse(source.byte_slice(0, last))
    rescue Crystal::SyntaxException
      Crystal::Parser.parse(source)
    end
    collect(ast, imports, flags)
  rescue Crystal::SyntaxException
  end

  private def flag_condition(node : Crystal::ASTNode, flags : Set(String)) : Bool?
    case node
    when Crystal::BoolLiteral
      node.value
    when Crystal::Not
      value = flag_condition(node.exp, flags)
      !value unless value.nil?
    when Crystal::And, Crystal::Or
      left, right = flag_condition(node.left, flags), flag_condition(node.right, flags)
      if node.is_a?(Crystal::And)
        return false if left == false || right == false
      else
        return true if left == true || right == true
      end
      left unless left.nil? || right.nil?
    when Crystal::Call
      arg = node.args.first?
      if node.name == "flag?" && node.obj.nil? && arg.is_a?(Crystal::SymbolLiteral | Crystal::StringLiteral)
        !!Crystal::Program.flag_value(flags.to_a, arg.value)
      end
    end
  end
end

class Marmennill::RequireGraph
  getter flags : Set(String)
  @disk_imports = {} of String => Array(String)
  @disk_targets = {} of {String, String} => Array(String)
  @entry_files : Set(String)?
  @compiled : Hash(String, Array(String))?

  def compiled?
    !@compiled.nil?
  end

  def initialize(lib_dir : String, flags : Array(String))
    @path = Crystal::CrystalPath.for_project(lib_dir)
    @default_flags = flags.empty?
    @flags = Marmennill.default_crystal_flags.dup.concat(flags).to_set
  end

  def self.compiled_imports(program : Crystal::Program)
    imports = {} of String => Array(String)
    program.requires.each { |file| imports[file] = [] of String }
    program.recorded_requires.each do |edge|
      if file = edge.relative_to
        (imports[file] ||= [] of String) << edge.filename
      end
    end
    imports
  end

  def compiled(imports : Hash(String, Array(String)))
    @compiled = imports
    @entry_files = nil
  end

  def reachable(entry : String?, document : String, sources : Hash(String, String), indexed : Hash(String, Array(String))?, hints : Hash(String, Array(String))? = nil) : Set(String)
    hints = nil unless @default_flags
    if sources.empty? && entry
      files = @entry_files ||= traverse([entry], sources, indexed, hints)
      return files if files.includes?(document)
      return files | traverse([document], sources, indexed, hints)
    end
    traverse([entry, document].compact, sources, indexed, hints)
  end

  # Resolve only local imports here. Re-expand wildcards against disk on
  # each routing decision, without scanning the prelude or starting workers.
  def imports_source?(entry : String, path : String) : Bool
    pending = [entry]
    seen = Set(String).new
    paths = RequirePaths.new({} of String => String, @path)
    while file = pending.pop?
      return true if file == path
      next unless seen.add?(file)
      imports = @compiled.try(&.[file]?) || (@disk_imports[file] ||= read_imports(file))
      imports.each do |name|
        pending.concat(paths.find(name, file)) if name.starts_with?('.')
      end
    end
    false
  end

  private def traverse(roots, sources, indexed, hints)
    pending = roots + @path.find("prelude")
    seen = Set(String).new
    paths = RequirePaths.new(sources, @path)
    while file = pending.pop?
      next unless seen.add?(file)
      compiled = @compiled.try(&.[file]?)
      imports = if source = sources[file]?
                  SourceImports.read(source, list = [] of String, @flags)
                  if compiled && list == (indexed.try(&.[file]?) || (@disk_imports[file] ||= read_imports(file)))
                    compiled
                  else
                    list
                  end
                else
                  compiled || indexed.try(&.[file]?) || hints.try(&.[file]?) || (@disk_imports[file] ||= read_imports(file))
                end
      imports.each do |name|
        key = {name.starts_with?('.') ? File.dirname(file) : "", name}
        targets = if sources.empty?
                    @disk_targets[key] ||= paths.find(name, file)
                  else
                    paths.find(name, file)
                  end
        pending.concat(targets)
      end
    end
    seen
  end

  private def read_imports(file)
    list = [] of String
    SourceImports.read(File.read(file), list, @flags)
    list
  rescue File::Error
    [] of String
  end
end

class Marmennill::RequirePaths
  @wildcards = {} of Path => Array(String)

  def initialize(@opened_sources : Hash(String, String), @crystal_path : Crystal::CrystalPath)
  end

  def find(required : String, file : String) : Array(String)
    dir = File.dirname(file)
    if @opened_sources.empty? || !required.starts_with?('.')
      return @crystal_path.find(required, file)
    end
    if required.ends_with?("/*") || required.ends_with?("/**")
      wildcard = Path[dir, required].normalize
      return @wildcards[wildcard] ||= wildcard_files(wildcard.parent, wildcard.basename == "**")
    end

    @crystal_path.each_file_expansion(required, dir) do |candidate|
      path = File.expand_path(candidate)
      return [path] if @opened_sources.has_key?(path) || File.file?(path)
    end
    [] of String
  rescue Crystal::CrystalPath::NotFoundError
    [] of String
  end

  private def wildcard_files(root : Path, recursive : Bool) : Array(String)
    files = @opened_sources.keys.select do |path|
      next false unless path.ends_with?(".cr")
      parts = Path[path].relative_to?(root).try(&.parts)
      parts && parts.first? != ".." && (recursive || parts.size == 1)
    end

    dirs = [root]
    while dir = dirs.pop?
      begin
        Dir.each_child(dir) do |name|
          path = dir / name
          if name.ends_with?(".cr") && File.file?(path)
            files << path.to_s
          elsif recursive && File.directory?(path) && !File.symlink?(path)
            dirs << path
          end
        end
      rescue File::Error
        next
      end
    end
    files.uniq!.sort_by! { |path| {Path[path].parent.parts, path} }
  end
end

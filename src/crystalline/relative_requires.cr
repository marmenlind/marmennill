require "./project"
require "./broken_source_fixer"
require "./source_mask"

class Crystalline::RelativeRequires
  @expanded_wildcards = Set(Path).new
  @crystal_path = Crystal::CrystalPath.new([] of String)

  def initialize(@opened_sources : Hash(String, String), @snapshot : Project::SourceIndex?)
  end

  def indexes(root : String)
    disk = [@snapshot.try(&.index)].compact
    overlay = [] of Lightweight::Index
    seen = Set(String).new
    pending = [root]

    while path = pending.pop?
      source = @opened_sources[path]?
      identity = begin
        File.realpath(path)
      rescue File::Error
        next unless source
        path
      end
      next unless seen.add?(identity)
      requires = source ? nil : @snapshot.try(&.relative_requires[path]?)
      unless requires
        requires = [] of String
        contents = source || begin
          File.read(path)
        rescue File::Error
          next
        end
        if index = index_source(contents, path, requires)
          (source ? overlay : disk) << index
        end
      end

      dir = File.dirname(path)
      dependencies = requires.flat_map { |required| candidates(required, dir) }
      dependencies.reverse_each { |candidate| pending << candidate }
    end

    {merge(disk), merge(overlay)}
  end

  private def merge(indexes : Array(Lightweight::Index)) : Lightweight::Index?
    indexes.size <= 1 ? indexes.first? : Lightweight::Index.merge(indexes)
  end

  private def index_source(source : String, path : String, requires : Array(String)) : Lightweight::Index?
    if index = Lightweight::Index.from_source(source, path, requires)
      return index
    end
    fixed = BrokenSourceFixer.fix(source)
    if fixed != source && (index = Lightweight::Index.from_source(fixed, path, requires))
      return index
    end
    mask = SourceMask.new(source)
    source.each_line.with_index do |line, number|
      if match = line.match(/^[ \t]*(require)[ \t]+"(\.[^"]*)"/)
        requires << match[2] unless mask.comment_or_string?(number, match.begin(1))
      end
    end
    nil
  end

  private def candidates(required : String, dir : String) : Array(String)
    if required.ends_with?("/*") || required.ends_with?("/**")
      wildcard = Path[dir, required].normalize
      return [] of String unless @expanded_wildcards.add?(wildcard)
      return wildcard_files(wildcard.parent, wildcard.basename == "**")
    end

    @crystal_path.each_file_expansion(required, dir) do |candidate|
      path = File.expand_path(candidate)
      return [path] if @opened_sources.has_key?(path) || File.file?(path)
    end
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

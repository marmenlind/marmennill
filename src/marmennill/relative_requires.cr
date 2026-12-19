require "./project"
require "./broken_source_fixer"
require "./source_mask"

class Marmennill::RelativeRequires
  def initialize(@opened_sources : Hash(String, String), @snapshot : Project::SourceIndex? = nil)
  end

  def indexes(root : String, extra_roots : Array(String)? = nil)
    disk = [@snapshot.try(&.index)].compact
    overlay = [] of Lightweight::Index
    roots = [root]
    roots.concat(extra_roots) if extra_roots
    walk(roots) do |path, contents, requires|
      if index = index_source(contents, path, requires)
        (@opened_sources.has_key?(path) ? overlay : disk) << index
      elsif extra_roots.try(&.includes?(path))
        overlay << Lightweight::Index.new.tap(&.source_files.add(path))
      end
    end
    {merge(disk), merge(overlay)}
  end

  # Dirty snapshot files are explicit roots. Stop at every other compiled
  # file so its semantic declarations remain authoritative.
  def overlay(roots, compiled, *, flags, members, parsed_path, parsed_ast)
    indexes = [] of Lightweight::Index
    walk(roots, compiled) do |path, contents, requires|
      ast = parsed_ast if path == parsed_path
      index = index_source(contents, path, requires, flags, members, ast)
      indexes << (index || Lightweight::Index.new.tap(&.source_files.add(path)))
    end
    merge(indexes)
  end

  private def walk(roots, compiled = nil, &)
    seen = Set(String).new
    pending = roots.reverse
    paths = RequirePaths.new(@opened_sources, Crystal::CrystalPath.new([] of String))

    while path = pending.pop?
      next if seen.includes?(path)
      source = @opened_sources[path]?
      identity = begin
        File.realpath(path)
      rescue File::Error
        next unless source
        File.expand_path(path)
      end
      next if compiled.try(&.includes?(identity)) && !roots.includes?(path)
      next unless seen.add?(identity)
      if !source && @opened_sources.has_key?(identity)
        path = identity
        source = @opened_sources[path]
      end
      requires = source ? nil : @snapshot.try(&.requires[path]?)
      unless requires
        requires = [] of String
        contents = source || begin
          File.read(path)
        rescue File::Error
          next
        end
        yield path, contents, requires
      end

      requires.reverse_each do |required|
        next unless required.starts_with?('.')
        paths.find(required, path).reverse_each do |candidate|
          next unless candidate.ends_with?(".cr")
          next if compiled.try(&.includes?(candidate))
          pending << candidate
        end
      end
    end
  end

  private def merge(indexes : Array(Lightweight::Index)) : Lightweight::Index?
    indexes.size <= 1 ? indexes.first? : Lightweight::Index.merge(indexes)
  end

  private def index_source(source : String, path : String, requires : Array(String), flags = nil, members = nil, ast = nil) : Lightweight::Index?
    if index = Lightweight::Index.from_source(source, path, requires, flags, members, ast: ast)
      return index
    end
    fixed = BrokenSourceFixer.fix(source)
    if fixed != source && (index = Lightweight::Index.from_source(fixed, path, requires, flags, members))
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
end

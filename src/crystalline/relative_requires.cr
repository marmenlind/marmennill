require "./project"
require "./broken_source_fixer"
require "./source_mask"

class Crystalline::RelativeRequires
  def initialize(@opened_sources : Hash(String, String), @snapshot : Project::SourceIndex?)
  end

  def indexes(root : String)
    disk = [@snapshot.try(&.index)].compact
    overlay = [] of Lightweight::Index
    seen = Set(String).new
    pending = [root]
    paths = RequirePaths.new(@opened_sources, Crystal::CrystalPath.new([] of String))

    while path = pending.pop?
      source = @opened_sources[path]?
      identity = begin
        File.realpath(path)
      rescue File::Error
        next unless source
        path
      end
      next unless seen.add?(identity)
      requires = source ? nil : @snapshot.try(&.requires[path]?)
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

      dependencies = requires.select(&.starts_with?('.')).flat_map { |required| paths.find(required, path) }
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
end

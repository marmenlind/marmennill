require "file/tempfile"

module Marmennill::CachePaths
  def self.root_dir : String?
    base = ENV["XDG_CACHE_HOME"]?.presence
    {% if flag?(:win32) %}
      base = ENV["LOCALAPPDATA"]?.presence || base
    {% end %}
    base ||= ENV["HOME"]?.presence.try { |home| File.join(home, ".cache") }
    base ||= ENV["LOCALAPPDATA"]?.presence
    File.expand_path(File.join(base || Dir.tempdir, "marmennill"))
  rescue IO::Error | ArgumentError
    nil
  end

  def self.write_atomic(path : String, bytes : Bytes) : Nil
    write_atomic(path) { |io| io.write(bytes) }
  end

  def self.write_atomic(path : String, &) : Nil
    dir = File.dirname(path)
    Dir.mkdir_p(dir)
    temp_path = nil
    temp = File.tempfile("#{File.basename(path)}.tmp.", nil, dir: dir) do |file|
      temp_path = file.path
      yield file
    end
    File.rename(temp.path, path)
  rescue ex
    File.delete?(temp_path) if temp_path
    raise ex
  end
end

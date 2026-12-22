require "spec"
require "file_utils"
require "../src/marmennill/main"

module Marmennill::EnvironmentConfig
  def self.with_fresh_discovery(&)
    previous = @@discovered_env
    @@discovered_env = nil
    yield
  ensure
    @@discovered_env = previous
  end
end

describe Marmennill::EnvironmentConfig do
  describe ".unquote_env_value" do
    it "passes unquoted values through" do
      Marmennill::EnvironmentConfig.unquote_env_value("/usr/lib/crystal").should eq("/usr/lib/crystal")
    end

    it "strips simple single-quoted values" do
      Marmennill::EnvironmentConfig.unquote_env_value("'-Dfoo'").should eq("-Dfoo")
    end

    it "decodes empty quoted values" do
      Marmennill::EnvironmentConfig.unquote_env_value("''").should eq("")
    end

    it "decodes single quotes escaped as \"'\"" do
      Marmennill::EnvironmentConfig.unquote_env_value(%q{'a'"'"'b'}).should eq("a'b")
    end

    it "keeps double quotes inside single-quoted values" do
      Marmennill::EnvironmentConfig.unquote_env_value(%q{'a"b'}).should eq("a\"b")
    end

    it "leaves malformed quoting untouched" do
      Marmennill::EnvironmentConfig.unquote_env_value("'unterminated").should eq("'unterminated")
      Marmennill::EnvironmentConfig.unquote_env_value("unopened'").should eq("unopened'")
    end
  end

  describe ".parse_crystal_env_output" do
    it "keeps '=' characters inside env values" do
      # A value containing '=' (e.g. `CRYSTAL_OPTS='-Dfoo=1'`) must not be
      # truncated at the second '=': a truncated value would keep its
      # opening quote, and the next `crystal env` run would re-escape it,
      # growing the variable until subprocess spawning fails with E2BIG.
      result = Marmennill::EnvironmentConfig.parse_crystal_env_output(
        "CRYSTAL_PATH='/usr/lib/crystal'\nCRYSTAL_OPTS='-Dfoo=1'\n"
      )
      result["CRYSTAL_OPTS"].should eq("-Dfoo=1")
      result["CRYSTAL_PATH"].should eq("/usr/lib/crystal")
    end

    it "keeps the first occurrence of each search path in order" do
      entries = ["", "lib", "/second path", "", "lib", "/third", "/second path", "/bin/../third", ""]
      value = entries.join(Process::PATH_DELIMITER)
      expected = ["lib", "/second path", "/third"].join(Process::PATH_DELIMITER)
      result = Marmennill::EnvironmentConfig.parse_crystal_env_output(
        "CRYSTAL_PATH='#{value}'\nCRYSTAL_LIBRARY_PATH='#{value}'\nCRYSTAL_OPTS='#{value}'\n"
      )
      result["CRYSTAL_PATH"].should eq(expected)
      result["CRYSTAL_LIBRARY_PATH"].should eq(expected)
      result["CRYSTAL_OPTS"].should eq(value)
    end

    it "keeps the project lib marker distinct from a relative directory" do
      value = ["./lib", "lib", "lib"].join(Process::PATH_DELIMITER)
      result = Marmennill::EnvironmentConfig.parse_crystal_env_output("CRYSTAL_PATH='#{value}'")
      result["CRYSTAL_PATH"].split(Process::PATH_DELIMITER).should eq(["./lib", "lib"])
    end
  end

  describe ".ensure_crystal_path!" do
    {"CRYSTAL_PATH", "CRYSTAL_LIBRARY_PATH"}.each do |key|
      it "discovers both defaults even when #{key} is initially overridden" do
        previous = ENV["CRYSTAL_PATH"]?
        prev_lib = ENV["CRYSTAL_LIBRARY_PATH"]?
        begin
          ENV.delete("CRYSTAL_PATH")
          ENV.delete("CRYSTAL_LIBRARY_PATH")
          defaults = Marmennill::EnvironmentConfig.parse_crystal_env_output(`crystal env`)
          expected_path = defaults["CRYSTAL_PATH"]
          expected_lib = defaults["CRYSTAL_LIBRARY_PATH"].presence

          Marmennill::EnvironmentConfig.with_fresh_discovery do
            ENV[key] = "custom-override"
            Marmennill::EnvironmentConfig.ensure_crystal_path!
            ENV[key].should eq("custom-override")
            if key == "CRYSTAL_PATH"
              ENV["CRYSTAL_LIBRARY_PATH"]?.should eq(expected_lib)
            else
              ENV["CRYSTAL_PATH"].should eq(expected_path)
            end
            ENV.delete(key)
            Crystal::CrystalPath.expanded_paths(include_lib: false).should_not be_empty
            ENV["CRYSTAL_PATH"].should eq(expected_path)
            ENV["CRYSTAL_LIBRARY_PATH"]?.should eq(expected_lib)
          end
        ensure
          ENV["CRYSTAL_PATH"] = previous
          ENV["CRYSTAL_LIBRARY_PATH"] = prev_lib
        end
      end
    end
  end

  it "keeps paths stable across repeated prepends and expansion" do
    keys = %w(CRYSTAL_PATH CRYSTAL_LIBRARY_PATH CRYSTAL_CACHE_DIR CRYSTAL_EXEC_PATH CRYSTAL_VERSION CRYSTAL_OPTS)
    previous = keys.to_h { |key| {key, ENV[key]?} }
    begin
      delimiter = Process::PATH_DELIMITER
      src = File.expand_path("custom-src")
      library = File.expand_path("custom-lib")
      ENV["CRYSTAL_PATH"] = "lib"
      ENV["CRYSTAL_LIBRARY_PATH"] = library
      3.times do
        ENV["CRYSTAL_PATH"] = ["custom-src", ENV["CRYSTAL_PATH"]].join(delimiter)
        ENV["CRYSTAL_LIBRARY_PATH"] = [library, ENV["CRYSTAL_LIBRARY_PATH"]].join(delimiter)
        Marmennill::EnvironmentConfig.run
        ENV["CRYSTAL_PATH"].split(delimiter).should eq([src, "lib"])
        libraries = ENV["CRYSTAL_LIBRARY_PATH"].split(delimiter)
        libraries.count(library).should eq(1)
        libraries.should eq(libraries.uniq)
      end
    ensure
      previous.each { |key, value| ENV[key] = value }
    end
  end

  {% unless flag?(:win32) %}
    it "keeps library paths stable when the crystal wrapper prepends its library on every run" do
      dir = File.join(Dir.tempdir, "marmennill-env-#{Random::Secure.hex(8)}")
      previous = ENV["PATH"]?
      prev_path = ENV["CRYSTAL_PATH"]?
      prev_lib = ENV["CRYSTAL_LIBRARY_PATH"]?
      Dir.mkdir(dir)
      begin
        wrapper = File.join(dir, "crystal")
        File.write(wrapper, <<-'SH')
          #!/bin/sh
          [ "$1" = env ] || exit 1
          printf 'CRYSTAL_PATH=/embedded/bin/../src:%s\n' "$CRYSTAL_PATH"
          printf 'CRYSTAL_LIBRARY_PATH=/embedded/lib:%s\n' "$CRYSTAL_LIBRARY_PATH"
          SH
        File.chmod(wrapper, 0o755)
        ENV["PATH"] = dir
        Marmennill::EnvironmentConfig.with_fresh_discovery do
          ENV.delete("CRYSTAL_PATH")
          ENV.delete("CRYSTAL_LIBRARY_PATH")
          Marmennill::EnvironmentConfig.ensure_crystal_path!
          ENV["CRYSTAL_PATH"].should eq("/embedded/bin/../src")
          ENV["CRYSTAL_LIBRARY_PATH"].should eq("/embedded/lib")
        end
        ENV["CRYSTAL_PATH"] = "lib:/custom-src"
        ENV["CRYSTAL_LIBRARY_PATH"] = "/first:/second"
        3.times do
          Marmennill::EnvironmentConfig.run
          ENV["CRYSTAL_PATH"].should eq("/embedded/src:lib:/custom-src")
          ENV["CRYSTAL_LIBRARY_PATH"].should eq("/embedded/lib:/first:/second")
        end
      ensure
        ENV["PATH"] = previous
        ENV["CRYSTAL_PATH"] = prev_path
        ENV["CRYSTAL_LIBRARY_PATH"] = prev_lib
        FileUtils.rm_rf(dir)
      end
    end
  {% end %}
end

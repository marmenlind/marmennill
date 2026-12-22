require "spec"
require "file_utils"
require "../src/marmennill/main"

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
      entries = ["lib", "/second path", "lib", "/third", "/second path"]
      value = entries.join(Process::PATH_DELIMITER)
      expected = ["lib", "/second path", "/third"].join(Process::PATH_DELIMITER)
      result = Marmennill::EnvironmentConfig.parse_crystal_env_output(
        "CRYSTAL_PATH='#{value}'\nCRYSTAL_LIBRARY_PATH='#{value}'\nCRYSTAL_OPTS='#{value}'\n"
      )
      result["CRYSTAL_PATH"].should eq(expected)
      result["CRYSTAL_LIBRARY_PATH"].should eq(expected)
      result["CRYSTAL_OPTS"].should eq(value)
    end
  end

  describe ".ensure_crystal_path!" do
    it "populates missing paths from crystal env and respects explicit overrides" do
      previous = ENV["CRYSTAL_PATH"]?
      prev_lib = ENV["CRYSTAL_LIBRARY_PATH"]?
      begin
        ENV.delete("CRYSTAL_PATH")
        ENV.delete("CRYSTAL_LIBRARY_PATH")
        expected_lib = Marmennill::EnvironmentConfig.parse_crystal_env_output(`crystal env`)["CRYSTAL_LIBRARY_PATH"]?
        Crystal::CrystalPath.expanded_paths(include_lib: false).should_not be_empty
        ENV["CRYSTAL_PATH"]?.should_not be_nil

        ENV["CRYSTAL_PATH"] = "/custom-override-path"
        ENV.delete("CRYSTAL_LIBRARY_PATH")
        Marmennill::EnvironmentConfig.ensure_crystal_path!
        ENV["CRYSTAL_PATH"].should eq("/custom-override-path")
        if expected_lib && !expected_lib.empty?
          ENV["CRYSTAL_LIBRARY_PATH"]?.should eq(expected_lib)
        end

        ENV.delete("CRYSTAL_PATH")
        ENV["CRYSTAL_LIBRARY_PATH"] = "/custom-lib"
        Marmennill::EnvironmentConfig.ensure_crystal_path!
        ENV["CRYSTAL_LIBRARY_PATH"].should eq("/custom-lib")
      ensure
        ENV["CRYSTAL_PATH"] = previous
        ENV["CRYSTAL_LIBRARY_PATH"] = prev_lib
      end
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
          printf 'CRYSTAL_LIBRARY_PATH=/embedded/lib:%s\n' "$CRYSTAL_LIBRARY_PATH"
          SH
        File.chmod(wrapper, 0o755)
        ENV["PATH"] = dir
        ENV["CRYSTAL_PATH"] = "lib:/custom-src"
        ENV["CRYSTAL_LIBRARY_PATH"] = "/first:/second"
        3.times do
          Marmennill::EnvironmentConfig.run
          Marmennill::EnvironmentConfig.ensure_crystal_path!
          ENV["CRYSTAL_PATH"].should eq("lib:/custom-src")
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

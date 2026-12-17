require "spec"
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
  end

  describe ".ensure_crystal_path!" do
    it "populates CRYSTAL_PATH from crystal env when unset while respecting explicit overrides" do
      previous = ENV["CRYSTAL_PATH"]?
      begin
        ENV.delete("CRYSTAL_PATH")
        paths = Crystal::CrystalPath.expanded_paths(include_lib: false)
        paths.should_not be_empty
        ENV["CRYSTAL_PATH"]?.should_not be_nil

        custom = "/custom-override-path"
        prev_lib = ENV["CRYSTAL_LIBRARY_PATH"]?
        begin
          ENV["CRYSTAL_PATH"] = custom
          ENV.delete("CRYSTAL_LIBRARY_PATH")
          Marmennill::EnvironmentConfig.ensure_crystal_path!
          ENV["CRYSTAL_PATH"].should eq(custom)
          expected_lib = Marmennill::EnvironmentConfig.parse_crystal_env_output(`crystal env`)["CRYSTAL_LIBRARY_PATH"]?
          if expected_lib && !expected_lib.empty?
            ENV["CRYSTAL_LIBRARY_PATH"]?.should eq(expected_lib)
          end
        ensure
          if prev_lib
            ENV["CRYSTAL_LIBRARY_PATH"] = prev_lib
          else
            ENV.delete("CRYSTAL_LIBRARY_PATH")
          end
        end
      ensure
        if previous
          ENV["CRYSTAL_PATH"] = previous
        else
          ENV.delete("CRYSTAL_PATH")
        end
      end
    end
  end
end

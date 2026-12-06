require "spec"
require "file_utils"
require "../src/marmennill/project"

describe Marmennill::Project do
  it "does not match unrelated files once dependencies are known" do
    root = File.join(Dir.tempdir, "marmennill-project-spec-#{Random::Secure.hex(8)}")
    begin
      Dir.mkdir_p(root)
      project = Marmennill::Project.new(URI.parse("file://#{root}"))
      dependency_path = File.join(root, "src", "main.cr")
      unrelated_path = File.join(root, "scratch.cr")
      Dir.mkdir_p(File.dirname(dependency_path))
      File.write(dependency_path, "")
      File.write(unrelated_path, "")

      project.dependencies << dependency_path

      Marmennill::Project.best_fit_for_file([project], URI.parse("file://#{dependency_path}")).should eq(project)
      Marmennill::Project.best_fit_for_file([project], URI.parse("file://#{unrelated_path}")).should be_nil

      Marmennill::Project.best_fit_for_file([project], URI.parse("file://#{unrelated_path}"), require_dependency: false).should eq(project)
      Marmennill::Project.best_fit_for_file([project], URI.parse("file://#{dependency_path}"), require_dependency: false).should eq(project)

      outside = URI.parse("file://#{File.dirname(root)}/shared.cr")
      Marmennill::Project.best_fit_for_file([project], outside, require_dependency: false).should be_nil
      Marmennill::Project.best_fit_for_file([project], outside).should be_nil
      project.dependencies << outside.decoded_path
      Marmennill::Project.best_fit_for_file([project], outside).should eq(project)
      Marmennill::Project.best_fit_for_file([project], outside, require_dependency: false).should be_nil
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

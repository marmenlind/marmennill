require "spec"
require "../src/marmennill/requires"
require "../src/marmennill/utils"

describe Marmennill::Utils do
  it "skips an enclosing class the top-level visitor has not resolved" do
    nodes = [Crystal::ClassDef.new(Crystal::Path.new("Unvisited")), Crystal::Path.new("Foo")] of Crystal::ASTNode
    Marmennill::Utils.resolve_path(Crystal::Path.new("Foo"), nodes).should be_nil
  end

  it "keeps Windows drive letters in the URI path and escapes individual segments" do
    path = "C:\\a b\\foo.cr"
    uri = Marmennill::Utils.parse_file_uri(path)
    uri.to_s.should eq("file:///C:/a%20b/foo.cr")
    Marmennill::Utils.uri_to_path(uri).should eq(File.join("C:", "a b", "foo.cr"))
    Marmennill::Utils.path_to_uri("C:/foo bar/baz.cr").should eq("file:///C:/foo%20bar/baz.cr")
    Marmennill::Utils.uri_to_path("file:///C:/foo%20bar/baz.cr").should eq(File.join("C:", "foo bar", "baz.cr"))
  end

  it "recognizes a percent-encoded drive colon after decoding" do
    path = Marmennill::Utils.uri_to_path("file:///c%3A/a/foo.cr")
    path.should eq(File.join("c:", "a", "foo.cr"))
    Marmennill::Utils.path_to_uri(path).should eq("file:///c:/a/foo.cr")
  end

  it "preserves Unix roots and decodes escaped path data exactly once" do
    Marmennill::Utils.path_to_uri("/tmp/foo/bar.cr").should eq("file:///tmp/foo/bar.cr")
    path = "/tmp/a b/%20+#?.cr"
    uri = Marmennill::Utils.path_to_uri(path)
    uri.should eq("file:///tmp/a%20b/%2520%2B%23%3F.cr")
    Marmennill::Utils.uri_to_path(uri).should eq(path)
  end
end

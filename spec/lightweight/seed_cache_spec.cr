require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"
require "../../src/marmennill/lightweight/query"
require "../../src/marmennill/lightweight/inference"
require "../../src/marmennill/lightweight/hover"

private def repo_root : String
  File.expand_path("../..", __DIR__)
end

private def prelude_index : Marmennill::Lightweight::Index
  Marmennill::Lightweight::PreludeIndex.ensure_loaded
  deadline = Time.instant + 30.seconds
  until (index = Marmennill::Lightweight::PreludeIndex.get) && index.types.has_key?("Crystal::Token")
    raise "Compiler prelude failed to load" if Time.instant >= deadline
    sleep 50.milliseconds
  end
  index
end

# The pre-compile query shape from Workspace#lightweight_query_for: the
# project's parse-only source index as base, the stdlib prelude underneath,
# and the per-file overlay on top.
private def lightweight_query_for_repo_file(rel : String, source : String) : Marmennill::Lightweight::Query
  path = File.join(repo_root, rel)
  project = Marmennill::Project.new(Marmennill::Utils.parse_file_uri(repo_root))
  overlay = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
  Marmennill::Lightweight::Query.new(project.source_index.not_nil!, secondary: prelude_index, overlay: overlay)
end

Marmennill::EnvironmentConfig.run

describe Marmennill::Lightweight do
  # The untyped-arg seed scan is cursor-independent and memoized per def on
  # the query (commit 3fd5c44): repeated requests on the same buffer must
  # return IDENTICAL types, for both a directly-typed arg and the
  # caller-walk (`token`) family.
  describe "untyped-arg seed cache" do
    it "returns identical types for cold and cached requests" do
      source = File.read(File.join(repo_root, "src/marmennill/lightweight/inference.cr"))
      query = lightweight_query_for_repo_file("src/marmennill/lightweight/inference.cr", source)
      li = source.lines.index { |l| l.includes?("node.expressions.each") } || raise "seed site line not found"

      types = [] of Array(String)
      3.times do
        inference = Marmennill::Lightweight::Inference.for(source, li + 1, 10, query)
        types << inference.not_nil!.types_for("node").sort
      end

      types[0].should eq(["Crystal::Expressions"])
      types[1].should eq(types[0])
      types[2].should eq(types[0])
    end

    it "keeps the caller-walk token family resolving through the cache" do
      # Keep the caller unambiguous. Lexer#next_token has no declared
      # return type, whereas the public #token getter has one. The argument
      # of token_length must still be inferred by walking back to its caller.
      source = <<-CR
        class TokenReader
          def measure(lexer : Crystal::Lexer)
            lexer.next_token
            token_length(lexer.token)
          end

          private def token_length(token)
            case token.type
            when .ident?
              token.value.to_s.size
            else
              token.type.to_s.size
            end
          end
        end
        CR
      query = lightweight_query_for_repo_file("src/token_reader.cr", source)
      li = source.lines.index { |l| l.includes?("case token.type") } || raise "token site line not found"
      col = source.lines[li].index("type").not_nil!

      hov, why = Marmennill::Lightweight::Hover.hover_and_reason(source, li, col, query)
      hov.should_not be_nil, why
      hov2, _ = Marmennill::Lightweight::Hover.hover_and_reason(source, li, col, query)
      hov2.should_not be_nil

      inference = Marmennill::Lightweight::Inference.for(source, li + 1, col + 1, query)
      inference.not_nil!.types_for("token").should contain("Crystal::Token")
    end
  end
end

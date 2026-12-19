require "compiler/crystal/syntax"

module Marmennill::Lightweight
  class MemberSources
    record FileData, source : String, names : Set(String), calls : Set(String), functions : Set(String), bare_calls : Set(String)

    getter files : Hash(String, FileData)

    def initialize(@files = {} of String => FileData)
    end

    def add(file : String, source : String, ast : Crystal::ASTNode)
      names = TypeReferences.new
      ast.accept(names)
      @files[file] = FileData.new(source, names.names, names.calls, names.functions, names.bare_calls)
    end

    private class TypeReferences < Crystal::Visitor
      getter names = Set(String).new
      getter calls = Set(String).new
      getter functions = Set(String).new
      getter bare_calls = Set(String).new
      @inside_type = false

      def visit(node : Crystal::Call)
        calls << node.name
        bare_calls << node.name unless node.obj
        true
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef)
        names << node.name.names.last
        previous = @inside_type
        @inside_type = true
        node.accept_children(self)
        @inside_type = previous
        false
      end

      def visit(node : Crystal::Macro)
        functions << node.name unless @inside_type
        true
      end

      def visit(node : Crystal::Def)
        functions << node.name unless @inside_type || node.receiver
        true
      end

      def visit(node : Crystal::Path)
        names << node.names.last
        false
      end

      def visit(node : Crystal::MacroLiteral | Crystal::StringLiteral)
        value = node.value
        return false unless value.valid_encoding?
        value.scan(/\b[A-Z]\w*/) { |match| names << match[0] }
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end
  end
end

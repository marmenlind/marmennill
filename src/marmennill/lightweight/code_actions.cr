require "lsp/server"
require "lsp/base/workspace_edit"
require "levenshtein"
require "../text_document"
require "./query"

module LSP
  struct CodeActionContext
    include Initializer
    include JSON::Serializable

    property diagnostics : Array(Diagnostic) = [] of Diagnostic
    property only : Array(String)?
  end

  struct CodeActionParams
    include Initializer
    include JSON::Serializable

    @[JSON::Field(key: "textDocument")]
    property text_document : TextDocumentIdentifier
    property range : Range
    property context : CodeActionContext
  end

  struct CodeAction
    include Initializer
    include JSON::Serializable

    property title : String
    property kind : String = "quickfix"
    property diagnostics : Array(Diagnostic)?
    @[JSON::Field(key: "isPreferred")]
    property is_preferred : Bool?
    property edit : WorkspaceEdit
  end

  class CodeActionRequest < RequestMessage(Array(CodeAction))
    @method = "textDocument/codeAction"
    property params : CodeActionParams
  end
end

module Marmennill::Lightweight
  class CodeActions
    private record Token, name : String, location : Crystal::Location, call : Crystal::Call? = nil
    private record Target, name : String, node : Crystal::ClassDef, includes : Array(Int32)
    private record Stub, method : MethodInfo, header : String

    private CONSTANT   = /\b(?:undefined|uninitialized) constant ['`"]?((?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)['`"]?(?=\s|$|[.,])/
    private NAMED      = /\b(?:no parameter named|(?:unknown|unexpected|invalid) named argument)[: ]+['`"]?([a-z_]\w*):?['`"]?(?=\s|$|[.,])/
    private MISSING    = /\Amissing argument: ([a-z_]\w*)\n\nOverloads are:\n - ([A-Z]\w*(?:::[A-Z]\w*)*)\.([a-z_]\w*[?!]?)\([^\n]*\)\s*\z/
    private IDENTIFIER = /\b(?:method|(?:local |instance |class )?variable) ['`"](@{0,2}[\p{L}_][\p{L}\p{N}_]*[!?]?)['`"]/
    private ABSTRACT   = /abstract ['`"]def ([\w:]+)([#.])([^\s('`"]+)(\([^\n]*\))?['`"] must be implemented by ['`"]?([\w:]+)['`"]?(?=\s|$)/
    private PATH       = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/
    private NAME       = /\A@{0,2}[\p{L}_][\p{L}\p{N}_]*[!?]?\z/

    @result = [] of LSP::CodeAction
    @query : Query?
    @snapshot : Project::SourceIndex?
    @lines : Array(String)
    @newline : String

    def initialize(@document : TextDocument, @params : LSP::CodeActionParams, @project : Project? = nil,
                   @opened = [] of TextDocument)
      @lines = @document.contents.lines
      @newline = @document.contents.includes?("\r\n") ? "\r\n" : "\n"
    end

    def actions(&) : Array(LSP::CodeAction)
      return @result unless @document.path.ends_with?(".cr") && valid?(@params.range)
      if only = @params.context.only
        return @result unless only.empty? || only.any? { |kind| kind == "quickfix" || kind.starts_with?("quickfix.") }
      end

      diagnostics = @params.context.diagnostics
      diagnostics = yield.select { |diag| overlap?(diag.range, @params.range) } if diagnostics.empty?
      diagnostics = diagnostics.select { |diag| valid?(diag.range) }
      if diagnostics.empty?
        rows = @params.range.start.line..Math.min(@params.range.end.line, @lines.size - 1)
        return @result unless rows.any? { |i| @lines[i].matches?(/\b(?:class|struct|include)\b/) }
      end
      parser = Crystal::Parser.new(@document.contents)
      parser.filename = @document.path
      ast = parser.parse
      syntax = Syntax.new(collect_tokens: !diagnostics.empty?)
      ast.accept(syntax)
      diagnostics.each do |diag|
        if match = diag.message.match(CONSTANT)
          if token = verified_token(syntax, diag, match[1], :constant)
            replacements(diag, token, :constant)
            missing_require(diag, token.name, ast) if @project
          end
        elsif match = diag.message.match(MISSING)
          missing_label(diag, match, syntax, ast)
        elsif diag.message.includes?("Did you mean")
          if match = diag.message.match(NAMED)
            kind = :named
          elsif match = diag.message.match(IDENTIFIER)
            kind = :identifier
          else
            next
          end
          if token = verified_token(syntax, diag, match[1], kind)
            replacements(diag, token, kind)
          end
        end
      end
      syntax.targets.each { |target| implement(target, diagnostics, ast, syntax) }
      @result.uniq do |action|
        edit = action.edit.changes[@params.text_document.uri].first
        {point(edit.range.start), point(edit.range.end), edit.new_text}
      end
    rescue Crystal::SyntaxException | File::Error
      [] of LSP::CodeAction
    end

    private def point(pos)
      {pos.line, pos.character}
    end

    private def valid?(range)
      pos = range.start
      pos.line >= 0 && pos.line < @lines.size && pos.character >= 0 && range.end.character >= 0 && point(pos) <= point(range.end)
    end

    private def overlap?(left, right)
      a, b = point(left.start), point(left.end)
      c, d = point(right.start), point(right.end)
      (a == c) || (a < d && c < b)
    end

    private def edit_range(row, column = 0, size = 0)
      line = @lines[row]
      LSP::Range.new(
        start: LSP::Position.new(line: row, character: PositionUtils.char_to_utf16_index(line, column)),
        end: LSP::Position.new(line: row, character: PositionUtils.char_to_utf16_index(line, column + size)))
    end

    private def add(title, range, text, diagnostic = nil, preferred = nil)
      edit = LSP::TextEdit.new(range: range, new_text: text)
      changes = {@params.text_document.uri => [edit]}
      @result << LSP::CodeAction.new(title: title, edit: LSP::WorkspaceEdit.new(changes: changes),
        diagnostics: diagnostic ? [diagnostic] : nil, is_preferred: preferred)
    end

    # Only use names from a fresh, unrepaired parse. A matching substring in
    # a comment, macro template or unrelated argument is never a witness.
    private class Syntax < Crystal::Visitor
      getter tokens = [] of Token
      getter targets = [] of Target
      getter definitions = {} of {Int32, Int32} => Crystal::Def
      @namespace = ""

      def initialize(@collect_tokens = false)
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::Macro, Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor, Crystal::Annotation
          return false
        when Crystal::ClassDef, Crystal::ModuleDef
          previous = @namespace
          name = TypeUtils.generic_type_name(node)
          name = "#{previous}::#{name}" unless previous.empty? || name.includes?("::")
          @namespace = TypeUtils.lexical_namespace(name.lchop("::"))
          if node.is_a?(Crystal::ClassDef) && !node.abstract?
            body = node.body
            members = body.is_a?(Crystal::Expressions) ? body.expressions : [body]
            rows = members.compact_map do |member|
              member.location.try { |loc| loc.line_number - 1 } if member.is_a?(Crystal::Include)
            end
            @targets << Target.new(name.lchop("::"), node, rows) if node.superclass || !rows.empty?
          end
          node.accept_children(self)
          @namespace = previous
          return false
        when Crystal::Def
          if node.abstract? && (loc = node.name_location)
            @definitions[{loc.line_number, loc.column_number}] = node
          end
          return @collect_tokens
        when Crystal::Assign
          node.value.accept(self)
          return false
        when Crystal::Call
          token(node.name, node.name_location)
          node.named_args.try &.each { |arg| token(arg.name, arg.location, node) }
        when Crystal::Var, Crystal::ClassVar, Crystal::InstanceVar
          token(node.name, node.location)
        when Crystal::Path
          token(node.to_s, node.location) if @collect_tokens
        end
        true
      end

      private def token(name, location, call = nil)
        @tokens << Token.new(name, location, call) if @collect_tokens && location
      end
    end

    private def verified_token(syntax, diag, expected, kind)
      found = nil
      syntax.tokens.each do |token|
        next unless (kind == :named) == !!token.call
        if kind == :constant
          next unless token.name.lchop("::") == expected.lchop("::") ||
                      (!expected.includes?("::") && token.name.ends_with?("::#{expected}"))
        else
          next unless token.name == expected
        end
        loc = token.location
        row, start = loc.line_number - 1, loc.column_number - 1
        next unless (line = @lines[row]?) && line[start, token.name.size]? == token.name
        next if token.call && line[start + token.name.size]? != ':'
        # Crystal points "no parameter named" at the call's name. Follow
        # only that exact call's own named arguments, never a nearby call.
        offset = kind == :constant && !expected.includes?("::") ? token.name.size - expected.size : 0
        unless covers?(diag.range, row, start + offset, token.name.size - offset)
          next unless (call = token.call) && (site = call.name_location)
          next unless covers?(diag.range, site.line_number - 1, site.column_number - 1, call.name.size)
        end
        return if found
        found = token
      end
      found
    end

    private def covers?(range, row, start, size)
      return false unless range.start.line <= row <= range.end.line
      line = @lines[row]
      left = range.start.line == row ? PositionUtils.utf16_to_char_index(line, range.start.character) : 0
      right = range.end.line == row ? PositionUtils.utf16_to_char_index(line, range.end.character) : line.size
      left < start + size && (start < right || (start == left && left == right))
    end

    private def suggestions(message)
      names = [] of String
      if match = message.match(/Did you mean (['`])([^'`\s]+)\1\?/)
        names << match[2]
      elsif match = message.match(/Did you mean:[ \t]*\r?\n((?:[ \t]*-[ \t]+[^\n]+\n?)+)/)
        match[1].each_line { |line| names << line.strip.lchop('-').strip.strip("'`") }
      end
      names.uniq
    end

    # For required parameters Crystal can report only the missing label.
    # Limit this case to one qualified call, one label, and one declaration
    # whose argument list accepts the correction but not the original.
    private def missing_label(diag, match, syntax, ast)
      return if @document.dirty?
      expected, owner, name = match[1], match[2], match[3]
      candidates = syntax.tokens.select do |token|
        next false unless (call = token.call) && call.name == name && call.named_args.try(&.size) == 1
        next false unless call.obj.as?(Crystal::Path).try(&.to_s.lchop("::")) == owner
        next false unless loc = call.name_location
        range = edit_range(loc.line_number - 1, loc.column_number - 1, name.size)
        point(range.start) == point(diag.range.start) && point(range.end) == point(diag.range.end)
      end
      return unless candidates.size == 1
      token = candidates.first
      return unless Levenshtein.distance(token.name, expected) == 1
      return unless verified_token(syntax, diag, token.name, :named) == token
      call = token.call.not_nil!
      methods = query(ast).methods_named(owner, name, class_method: true)
      return unless methods.size == 1
      method = methods.first
      return unless method.class_method && method.owner == owner
      return if method.double_splat || method.args.any? { |arg| arg.splat || arg.keyword == token.name }
      return unless method.args.any? { |arg| arg.keyword == expected && !arg.optional }
      return if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      fixed = call.clone
      fixed.named_args.not_nil!.first.name = expected
      return unless method.accepts?(fixed)
      replacements(diag, token, :named, [expected])
    end

    private def replacements(diag, token, kind, names = suggestions(diag.message))
      names.each do |suggestion|
        name = token.name
        case kind
        when :constant
          next unless PATH.matches?(suggestion)
          prefix = name.rpartition("::")[0]
          if !suggestion.includes?("::") && name.includes?("::")
            suggestion = "#{prefix}::#{suggestion}"
          elsif name.starts_with?("::") && !suggestion.starts_with?("::")
            suggestion = "::#{suggestion}"
          end
        when :named
          suggestion = suggestion.rchop(':')
          next unless suggestion.matches?(/\A[a-z_]\w*\z/)
          next if token.call.try(&.named_args).try(&.any? { |arg| arg.name == suggestion })
        else
          next unless NAME.matches?(suggestion)
          next unless name.count('@') == suggestion.count('@')
        end
        next if name == suggestion
        loc = token.location
        range = edit_range(loc.line_number - 1, loc.column_number - 1, name.size)
        add("Replace '#{name}' with '#{suggestion}'", range, suggestion, diag, names.size == 1)
      end
    end

    # A compiled dependency graph omits precisely the files a missing
    # require needs. Overlay open buffers on the project's source index.
    private def query(ast)
      @query ||= begin
        @snapshot = @project.try(&.source_snapshot)
        base = @snapshot.try(&.index)
        overlays = [Index.from_source(@document.contents, @document.path, ast: ast).not_nil!]
        if project = @project
          root = Utils.directory_prefix(project.root_path)
          @opened.each do |doc|
            next if doc.same?(@document) || !doc.path.starts_with?(root) || !doc.path.ends_with?(".cr")
            next if @snapshot.try(&.members.files[doc.path]?.try(&.source)) == doc.contents
            overlays << (Index.from_source(doc.contents, doc.path) || Index.new.tap(&.source_files.add(doc.path)))
          end
        end
        overlay = overlays.size == 1 ? overlays.first : Index.merge(overlays)
        Query.new(base || Index.new, overlay: overlay, replaced_files: overlay.source_files)
      end
    end

    private def unlinked_source?(project_prefix, file)
      component = Path[project_prefix]
      Path[file.lchop(project_prefix)].each_part do |part|
        return false if part == ".." || part == "."
        component = component / part
        {% if flag?(:win32) %}
          attributes = LibC.GetFileAttributesW(Crystal::System.to_wstr(component.to_s))
          return false if attributes == LibC::INVALID_FILE_ATTRIBUTES || attributes.bits_set?(LibC::FILE_ATTRIBUTE_REPARSE_POINT)
        {% else %}
          return false if File.symlink?(component)
        {% end %}
      end
      true
    end

    private def missing_require(diag, name, ast)
      return unless project = @project
      path = @document.path
      root = Utils.directory_prefix(File.join(project.root_path, "src"))
      project_prefix = Utils.directory_prefix(project.root_path)
      return unless path.starts_with?(project_prefix)
      name = name.lchop("::")
      index = query(ast)
      return unless type = index.find_type_info(name)
      return unless type.kind.class? || type.kind.struct? || type.kind.module? || type.kind.enum? || type.kind.alias?
      return unless declarations = index.type_declarations(name)
      return if declarations.any? { |decl| decl.location.original_filename == path }
      files = declarations.compact_map(&.location.original_filename).select(&.starts_with?(root)).uniq
      return unless files.size == 1
      file = files.first
      return unless File.file?(file)
      return unless unlinked_source?(project_prefix, file)
      return unless indexed_source(file) == File.read(file)
      relative = Path[file].relative_to?(File.dirname(path)).try(&.to_posix.to_s.rchop(".cr"))
      return unless relative && relative.matches?(/\A[\w.\/-]+\z/)
      relative = "./#{relative}" unless relative.starts_with?("../")
      paths = RequirePaths.new({path => @document.contents}, Crystal::CrystalPath.new([] of String))
      return unless paths.find(relative, path) == [file]

      # Libraries can load their children after declaring the namespace.
      # Only extend unconditional top-level groups preceding the use.
      nodes = ast.is_a?(Crystal::Expressions) ? ast.expressions : [ast]
      imports = nodes.compact_map do |node|
        node.location.try(&.line_number) if node.is_a?(Crystal::Require)
      end
      row = @lines.first?.try(&.starts_with?("#!")) ? 1 : 0
      @lines.each_with_index do |line, i|
        next if line.blank? || line.lstrip.starts_with?('#')
        if match = line.match(/\Arequire\s+"([^"]+)"\s*(?:#.*)?\z/)
          return unless imports.includes?(i + 1)
          return if paths.find(match[1], path).includes?(file)
          row = i + 1 if i < diag.range.start.line
        else
          return if line.matches?(/\brequire\s*["%(]/)
        end
      end
      return if row >= @lines.size
      statement = %(require "#{relative}")
      add(%(Require "#{relative}"), edit_range(row), statement + @newline, diag)
    end

    private def selected?(row)
      range = @params.range
      range.start.line <= row && (row < range.end.line || (row == range.end.line && (range.end.character > 0 || range.start.line == row)))
    end

    private def implement(target, diagnostics, ast, syntax)
      node = target.node
      return unless (first = node.location) && (last = node.end_location)
      row = first.line_number - 1
      closing = last.line_number - 1
      on_header = selected?(row) || target.includes.any? { |i| selected?(i) }
      reports = diagnostics.compact_map do |diag|
        next unless match = diag.message.match(ABSTRACT)
        {diag, match} if match[5].lchop("::") == target.name && row <= diag.range.start.line <= closing
      end
      return unless on_header || !reports.empty?

      line = @lines[closing]
      return unless line.matches?(/\A[ \t]*end\b/) && line.index("end") == last.column_number - 3
      indent = line[/\A[ \t]*/] + "  "
      range = edit_range(closing)
      gap = closing > row + 1 && !@lines[closing - 1].blank? ? @newline : ""
      index = query(ast)
      # Completion can guess a unique short name from another namespace.
      # A stub needs an actual lexical parent declaration.
      namespace = TypeUtils.lexical_namespace(target.name).rpartition("::").first
      return unless type = index.find_type(target.name)
      parents = type.parent_types + [type.superclass].compact
      parents.each do |parent|
        name = TypeUtils.lexical_namespace(parent)
        scope = name.starts_with?("::") ? nil : namespace
        return unless index.reference_path_item(name.lchop("::"), scope, lexical: true)
      end
      # For completion, the class-method view also exposes module instance
      # methods. Only true class methods need a self. implementation here.
      methods = index.methods_for(target.name) + index.methods_for(target.name, class_method: true).select(&.class_method)
      missing = methods.select do |method|
        method.abstract_def && method.owner != target.name && methods.none? { |candidate| implements?(candidate, method) }
      end
      # The query walks mixins in lookup order. Restore declaration order
      # within each source file, including class and instance methods.
      missing = missing.group_by(&.name_location.try(&.original_filename)).values.flat_map do |group|
        group.sort_by { |method| method.name_location.try(&.line_number) || 0 }
      end
      stubs = missing.compact_map do |method|
        if header = signature(method, target.name, index, syntax)
          Stub.new(method, header)
        end
      end
      return if stubs.empty?

      triggered = on_header
      reports.each do |diag, match|
        candidates = stubs.select do |stub|
          method = stub.method
          method.name == match[3] && method.class_method == (match[2] == ".") && method.owner == match[1]
        end
        if candidates.size > 1 && (args = match[4]?)
          candidates.select! { |stub| stub.header.includes?("#{match[3]}#{args}") }
        end
        if candidates.size == 1
          triggered = true
          stub = candidates.first
          add(stub_title(stub), range, gap + render(stub, indent), diag)
        end
      end
      if triggered && stubs.size == missing.size
        title = stubs.size == 1 ? stub_title(stubs.first) : "Implement missing abstract methods (#{stubs.size})"
        add(title, range, gap + stubs.join(@newline) { |stub| render(stub, indent) })
      end
    end

    # Query already shadows exact signatures. A more general implementation
    # (e.g. an untyped parameter) can also discharge the abstract contract.
    private def implements?(candidate, method)
      return false if candidate.abstract_def || candidate.name != method.name || candidate.class_method != method.class_method
      return false unless candidate.yields == method.yields
      method.args.each_with_index do |arg, i|
        actual = candidate.args[i]? || return false
        return true if actual.splat
        return false if arg.splat || (arg.optional && !actual.optional)
        return false if actual.restriction && actual.restriction != arg.restriction
      end
      candidate.args.skip(method.args.size).all? { |arg| arg.splat || arg.optional }
    end

    private def stub_title(stub)
      "Implement abstract method '#{stub.method.class_method ? "self." : ""}#{stub.method.name}'"
    end

    private def render(stub, indent)
      body = %(raise NotImplementedError.new("#{stub.method.name}"))
      "#{indent}#{stub.header}#{@newline}#{indent}  #{body}#{@newline}#{indent}end#{@newline}"
    end

    @providers = {} of String => {Syntax, Array(String)}

    private def indexed_source(file)
      @opened.find { |doc| doc.path == file }.try(&.contents) || @snapshot.try(&.members.files[file]?.try(&.source))
    end

    # ArgInfo records optionality but not the default expression. Recover
    # the actual declaration at its indexed site, never from error text.
    private def signature(method, target, index, syntax)
      return unless loc = method.name_location
      return unless file = loc.original_filename
      if file == @document.path
        lines = @lines
      else
        syntax, lines = @providers[file] ||= begin
          return unless source = indexed_source(file)
          return unless @opened.any? { |doc| doc.path == file } || (File.file?(file) && File.read(file) == source)
          provider = Syntax.new
          Crystal::Parser.parse(source).accept(provider)
          {provider, source.lines}
        end
      end
      definition = syntax.definitions[{loc.line_number, loc.column_number}]?
      return unless definition && definition.name == method.name && !!definition.receiver == method.class_method
      return unless (start = definition.location) && (finish = definition.end_location)
      line = lines[start.line_number - 1]
      visibility = line[...start.column_number - 1].strip
      visibility = "" unless visibility.in?("protected", "private")
      header = if start.line_number == finish.line_number && !definition.free_vars && finish.column_number >= loc.column_number + method.name.size - 1
                 line[start.column_number - 1...finish.column_number]
               else
                 definition.to_s.strip
               end
      return unless header.starts_with?("abstract def ") && !header.includes?('\n')
      header = Signature.new(index, method, target).qualify(header)
      "#{visibility} #{header.lchop("abstract ")}".lstrip
    end

    # Keep default literals intact when a subclass lives outside the
    # declaring namespace. Rewrite only paths verified by the parser.
    private class Signature < Crystal::Visitor
      @changes = {} of Int32 => {String, String}
      @bindings : Hash(String, String)
      @scope : String

      def initialize(@index : Query, method : MethodInfo, @target : String)
        @scope = TypeUtils.lexical_namespace(method.owner)
        @bindings = @index.generic_bindings_for(method.owner).reject { |name, _| method.free_vars.includes?(name) }
      end

      def qualify(header)
        Crystal::Parser.parse(header).accept(self)
        @changes.keys.sort!.reverse_each do |start|
          name, replacement = @changes[start]
          if header[start, name.size]? == name
            header = header[...start] + replacement + header[start + name.size..]
          end
        end
        header
      end

      def visit(node : Crystal::Path)
        return false if node.global?
        return false unless loc = node.location
        name = node.to_s
        replacement = @bindings[name]?
        scope = @scope
        until replacement || scope.empty? || @target.starts_with?("#{scope}::")
          candidate = "#{scope}::#{name}"
          replacement = candidate if @index.find_type(candidate)
          scope = scope.rpartition("::").first
        end
        @changes[loc.column_number - 1] = {name, replacement} if replacement
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end
  end
end

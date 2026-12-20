require "./references"
require "./prelude_index"
require "../relative_requires"
require "../text_document"

module Marmennill::Lightweight
  # A plan belongs to one request. Preparation and editing both resolve and
  # verify it from scratch, including buffers changed since prepareRename.
  class Rename
    private LOCAL    = /\A[a-z_][a-zA-Z0-9_]*\z/
    private METHOD   = /\A[a-z_][a-zA-Z0-9_]*[?!]?\z/
    private TYPE     = /\A[A-Z][a-zA-Z0-9_]*\z/
    private RESERVED = Crystal::Keyword.values.map(&.to_s).to_set.add("_")
    private UNSAFE   = "Cannot verify every occurrence of this symbol in the current source."
    private EXTERNAL = "Rename is limited to project files outside lib/ and the Crystal standard library."
    private ACCESSOR = "Expand the getter, setter or property macro before renaming this field."

    private record Candidate, range : LSP::Range, old : String, replacement : String
    private alias Entry = ReferenceIndex::ParsedEntry
    private alias Location = Crystal::Location

    @buffers : Hash(String, String)
    @sources = {} of String => String
    @entries = {} of String => Entry
    @syntax = {} of {String, String} => Syntax
    @plan = {} of String => Array(Candidate)
    @definitions = {} of String => Definitions
    @index : ReferenceIndex
    @edges : ReferenceIndex::CompiledEdges?
    @root : String
    @real_root : String

    def initialize(@document : TextDocument, @position : LSP::Position, @project : Project,
                   documents : Array(TextDocument), @cancelled : (-> Bool)? = nil)
      @root = File.expand_path(@project.root_path)
      @real_root = File.realpath(@root) rescue @root
      @buffers = documents.select { |doc| doc.uri.scheme == "file" }.to_h { |doc| {doc.path, doc.contents} }
      @index = @project.reference_index
    end

    def run(new_name : String?, &)
      path = @document.path
      check_owned(path)
      entry = parsed(path)
      row, col = @position.line, @position.character
      refuse if row < 0 || col < 0
      line = entry.lines[row]? || refuse
      char = PositionUtils.utf16_to_char_index(line, col)
      refuse unless PositionUtils.char_to_utf16_index(line, char) == col
      token = line.scan(/@{0,2}[a-zA-Z_][a-zA-Z_0-9]*[?!]?/).find { |m| m.begin <= char < m.end } || refuse
      name = token[0]
      refuse if RESERVED.includes?(name)
      cursor = Location.new(path, row + 1, token.begin + 1)
      syntax = sites_for(path, name.lstrip('@'))
      refuse if syntax.template?(cursor)
      binding = syntax.bindings.find(&.uses.includes?(cursor))
      refuse("Crystal constructors cannot be renamed.") if !binding && name == "initialize"
      field = name.starts_with?('@')
      constant = name.matches?(TYPE)
      replacement = validate(name, new_name, field, constant, !!binding)

      if binding && !binding.parameter
        add_binding(binding, name, replacement)
      else
        query, @edges = yield entry.ast
        query ||= source_query
        if binding
          add_binding(binding, name, replacement)
          named_arguments(query, binding.parameter.not_nil!, name, replacement)
        elsif field && (loc = Definitions.record_field_at(entry.ast, name, cursor).try(&.location)) && (site = syntax.accessor_tokens[loc]?)
          rename_accessor(query, site, loc, name.lchop('@'), replacement.lchop('@'))
        elsif field
          fields(query, syntax, cursor, name, replacement)
        elsif constant
          types(query, name, replacement)
        elsif site = syntax.accessor_tokens[cursor]?
          rename_accessor(query, site, cursor, name, replacement)
        else
          methods(query, syntax, cursor, name, replacement)
        end
      end

      changes = verify
      range = Utils.lsp_range(entry.lines, cursor, name.size)
      refuse unless changes[Utils.path_to_uri(path)]?.try(&.any? { |edit| same_range?(edit.range, range) })
      if new_name
        LSP::WorkspaceEdit.new(changes: changes)
      else
        LSP::PrepareRenameResult.new(range: range, placeholder: name)
      end
    rescue ex : LSP::Exception
      raise ex if new_name || ex.code.request_cancelled?
      nil
    rescue ex
      LSP::Log.debug(exception: ex) { "Unable to verify rename" }
      refuse(UNSAFE) if new_name
    end

    # Before the first snapshot, use the same relative-require graph as
    # navigation, replacing saved signatures even for a body-only change.
    private def source_query
      base, overlay = RelativeRequires.new(@buffers, @project.source_snapshot).indexes(@document.path)
      extras = @buffers.compact_map do |path, text|
        next if overlay.try(&.source_files.includes?(path)) || !inside?(path, @root) || !path.ends_with?(".cr")
        Index.from_source(text, path, ast: parsed(path).ast)
      end
      overlay = Index.merge(extras + [overlay].compact) unless extras.empty?
      Query.new(base || Index.new, overlay: overlay, replaced_files: overlay.try(&.source_files), secondary: PreludeIndex.available.first)
    end

    private def refuse(message = "Select a renameable Crystal symbol in this project.") : NoReturn
      raise LSP::Exception.new(code: :invalid_params, message: message)
    end

    private def validate(name, new_name, field, constant, local)
      pattern = constant ? TYPE : (local || field ? LOCAL : METHOD)
      prefix = field ? (name.starts_with?("@@") ? "@@" : "@") : ""
      value = (new_name || name).lchop(prefix)
      if !pattern.matches?(value) || RESERVED.includes?(value) || (!local && !field && value == "initialize")
        refuse("Invalid Crystal name. Choose a non-keyword identifier#{constant ? " starting with an uppercase letter" : " starting with a lowercase letter or underscore"}.")
      end
      prefix + value
    end

    private def check_owned(path)
      refuse(EXTERNAL) unless path.ends_with?(".cr") && inside?(File.expand_path(path), @root)
      # Also check symlinks, including parents of a newly created buffer.
      ancestor = path
      until File.exists?(ancestor)
        refuse(EXTERNAL) if File.symlink?(ancestor) || ancestor == File.dirname(ancestor)
        ancestor = File.dirname(ancestor)
      end
      real = File.join(File.realpath(ancestor), Path[path].relative_to(ancestor).to_s)
      refuse(EXTERNAL) unless inside?(File.expand_path(real), @real_root)
    end

    private def inside?(path, root)
      path.starts_with?(Utils.directory_prefix(root)) &&
        !path.starts_with?(File.join(root, "lib", "")) && !path.starts_with?("/usr/share/crystal/")
    end

    private def source(path)
      @sources[path] ||= @buffers[path]? || File.read(path)
    end

    private def parsed(path)
      @entries[path] ||= @index.parsed_file(path, source(path)) || refuse(UNSAFE)
    end

    private def sites_for(path, name)
      @syntax[{path, name}] ||= Syntax.new(parsed(path), name)
    end

    private def check_cancelled
      raise LSP::Exception.new(code: :request_cancelled, message: "Request cancelled") if @cancelled.try(&.call)
    end

    # Include dependencies in the search. Filtering them out up front would
    # turn an external declaration or use into a misleading partial rename.
    private def files
      paths = Dir.glob(Path[@root, "*.cr"]).to_set
      %w[src spec lib].each do |dir|
        Dir.glob(Path[@root, dir, "**", "*.cr"]) { |path| paths << path }
      end
      @project.dependencies.each do |path|
        paths << path if path.ends_with?(".cr") && !path.starts_with?("/usr/share/crystal/")
      end
      paths.concat(@buffers.keys.select(&.ends_with?(".cr")))
      paths
    end

    # Keep only candidate files alive. A shorthand field and its constructor
    # labels share this scan, but never reuse it across editor requests.
    private def matching_files(name)
      matches = {} of String => String
      pattern = Regex.new("(?<![a-zA-Z0-9_])#{Regex.escape(name)}(?![a-zA-Z0-9_])")
      files.each do |path|
        check_cancelled
        text = @sources[path]? || @buffers[path]? || File.read(path)
        next unless text.includes?(name) && text.matches?(pattern)
        matches[path] = @sources[path] = text
      end
      matches
    end

    private def add(loc : Location?, old, replacement)
      refuse(UNSAFE) unless loc && (path = loc.filename.as?(String))
      add(path, Utils.lsp_range(parsed(path).lines, loc, old.size), old, replacement)
    end

    private def add(path, range, old, replacement)
      (@plan[path] ||= [] of Candidate) << Candidate.new(range, old, replacement)
    end

    private def same_range?(left, right)
      left.start.line == right.start.line && left.start.character == right.start.character &&
        left.end.line == right.end.line && left.end.character == right.end.character
    end

    # Convert the actual outgoing UTF-16 ranges back to source indices. Do
    # this after resolution so a changed file invalidates the entire plan.
    private def verify
      changes = {} of String => Array(LSP::TextEdit)
      @plan.each do |path, candidates|
        check_owned(path)
        text = @buffers[path]? || File.read(path)
        refuse(UNSAFE) unless text == source(path)
        lines = text.lines
        edits = [] of LSP::TextEdit
        candidates.sort_by! { |c| {c.range.start.line, c.range.start.character} }
        candidates.each do |candidate|
          range = candidate.range
          row = range.start.line
          refuse(UNSAFE) unless row >= 0 && row == range.end.line && (line = lines[row]?)
          start = PositionUtils.utf16_to_char_index(line, range.start.character)
          finish = PositionUtils.utf16_to_char_index(line, range.end.character)
          refuse(UNSAFE) unless start >= 0 && PositionUtils.char_to_utf16_index(line, start) == range.start.character &&
                                PositionUtils.char_to_utf16_index(line, finish) == range.end.character &&
                                line[start...finish]? == candidate.old
          if previous = edits.last?
            next if same_range?(previous.range, range) && previous.new_text == candidate.replacement
            refuse(UNSAFE) if previous.range.end.line == row && previous.range.end.character > range.start.character
          end
          edits << LSP::TextEdit.new(range: range, new_text: candidate.replacement)
        end
        changes[Utils.path_to_uri(path)] = edits
      end
      changes
    end

    private class Binding
      getter uses = [] of Location
      getter scope : Crystal::ASTNode?
      getter parameter : Crystal::Def?
      getter shorthand : Location?
      property unsafe = false

      def initialize(@scope, @parameter = nil, @shorthand = nil)
      end
    end

    # Only Var nodes participate in lexical binding. This distinguishes a
    # read from foo(), self.foo, the label in foo(x: x), and a bare call
    # before the first assignment. Blocks inherit existing bindings.
    private class Syntax < Crystal::Visitor
      getter bindings = [] of Binding
      getter fields = [] of {String, Location, Bool, Binding?}
      getter accessor_tokens = {} of Location => {String, String}
      getter writers = [] of Crystal::Call
      getter accessors = Set({String, Bool}).new
      getter template_owners = Set(String).new
      getter indirect = [] of Crystal::ReadInstanceVar
      getter defs = [] of DetachedSymbolId
      getter def_starts = {} of {Int32, Int32} => DetachedSymbolId
      getter calls = [] of Crystal::Call
      getter named_calls = [] of Crystal::Call
      getter declarations = [] of {String, Location}
      getter path_owners = {} of Location => String
      @templates = [] of Crystal::ASTNode
      @owner = "::"
      @binding : Binding?
      @scope : Crystal::ASTNode?
      @method : Crystal::Def?

      def initialize(@entry : Entry, @name : String)
        @entry.ast.accept(self)
      end

      def template?(loc)
        @templates.any? { |node| loc.between?(node.location, node.end_location) }
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::Macro, Crystal::MacroIf, Crystal::MacroFor, Crystal::MacroExpression, Crystal::MacroVerbatim
          @templates << node
          if mentions_name?(node)
            @template_owners << @owner
            @binding.try(&.unsafe = true) unless node.is_a?(Crystal::Macro)
          end
          return false
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::LibDef
          owner = declare(node.name)
          scope(owner, node) { node.accept_children(self) }
          return false
        when Crystal::Alias, Crystal::AnnotationDef
          declare(node.name)
        when Crystal::Assign
          declare(node.target.as(Crystal::Path)) if node.target.is_a?(Crystal::Path)
        when Crystal::TypeDeclaration
          declare(node.var.as(Crystal::Path)) if node.var.is_a?(Crystal::Path)
        when Crystal::Path
          if !node.global? && node.names.first == @name && (loc = node.location)
            @path_owners[loc] = @owner
          end
        when Crystal::Def
          owner = node.receiver.as?(Crystal::Path).try { |path| qualify(path) } || @owner
          if node.name == @name && (id = DetachedSymbolId.for_def(node, owner, !!node.receiver))
            @defs << id
            if loc = node.location
              @def_starts[{loc.line_number - 1, loc.column_number - 1}] = id
            end
          end
          scope(owner, node) { node.accept_children(self) }
          return false
        when Crystal::FunDef
          scope(@owner, node) { node.accept_children(self) }
          return false
        when Crystal::ProcLiteral
          parent, previous = @binding, @scope
          @scope = node
          node.def.accept_children(self)
          @binding, @scope = parent, previous
          return false
        when Crystal::Block
          parent, previous = @binding, @scope
          @scope = node
          @binding = nil
          node.args.each(&.accept(self))
          node.unpacks.try &.each_value { |unpack| unpack.accept(self) }
          @binding ||= parent
          node.body.accept(self)
          @binding, @scope = parent, previous
          return false
        when Crystal::Rescue
          # The exception name is stored without a source location.
          return false if node.name == @name
        when Crystal::Arg
          argument(node)
        when Crystal::Var
          if node.name == @name && (loc = node.location)
            binding = @binding ||= bind
            binding.uses << loc unless binding.shorthand && !node.end_location
          end
        when Crystal::ReadInstanceVar
          @indirect << node if node.name.lstrip('@') == @name
        when Crystal::InstanceVar, Crystal::ClassVar
          if node.name.lstrip('@') == @name && (loc = node.location)
            # Shorthand args also introduce a synthetic assignment at the
            # argument's location. Its real field token was recorded above.
            if node.end_location || !@binding.try(&.shorthand)
              @fields << {@owner, loc, node.is_a?(Crystal::ClassVar), nil}
            end
          end
        when Crystal::Call
          if !node.obj && Index::ACCESSOR_MACROS.includes?(node.name)
            accessor(node)
            return false
          end
          if owner = Lightweight.record_owner(node, @owner == "::" ? nil : @owner)
            scope(owner, node) do
              accessor(node)
              node.block.try(&.accept(self))
            end
            return false
          end
          @calls << node if node.name == @name
          @writers << node if node.name == "#{@name}="
          @named_calls << node if node.named_args.try(&.any? { |arg| arg.name == @name })
        end
        true
      end

      private def mentions_name?(node)
        first = node.location || return false
        last = node.end_location || return false
        pattern = Regex.new("(?<![a-zA-Z0-9_])#{Regex.escape(@name)}(?![a-zA-Z0-9_])")
        (first.line_number..last.line_number).any? do |number|
          line = @entry.lines[number - 1]
          line = line[0, last.column_number] if number == last.line_number
          line = line[first.column_number - 1..] if number == first.line_number
          line.matches?(pattern)
        end
      end

      private def scope(owner, node, &)
        previous = {@owner, @binding, @method, @scope}
        @owner, @binding, @method, @scope = owner, nil, node.as?(Crystal::Def), node
        yield
        @owner, @binding, @method, @scope = previous
      end

      private def qualify(path)
        name = path.to_s.lchop("::")
        path.global? || @owner == "::" ? name : "#{@owner}::#{name}"
      end

      private def declare(path)
        full = qualify(path)
        if path.names.last == @name && (loc = path.end_location)
          start = Location.new(loc.filename, loc.line_number, loc.column_number - @name.size + 1)
          @declarations << {full, start}
        end
        full
      end

      private def bind(method = nil, shorthand = nil)
        binding = Binding.new(@scope, method, shorthand)
        @bindings << binding
        binding
      end

      private def argument(arg)
        return unless loc = arg.location
        if @name.matches?(TYPE)
          @declarations << {"#{@owner}::#{@name}", loc} if arg.name == @name
          return
        end
        method = @method
        method = nil unless method && method.args.any?(&.same?(arg))
        if arg.external_name != arg.name
          bind(method).uses << loc if method && arg.external_name == @name
          return unless arg.name == @name
          # The compiler anchors an Arg on its external name.
          row = loc.line_number - 1
          parser = Crystal::Parser.new(@entry.lines[row..].join)
          parser.current_pos = @entry.lines[row][0, loc.column_number - 1].bytesize
          parser.set_location(loc.filename, loc.line_number, loc.column_number)
          parser.next_token
          if parser.string_literal_start?
            parser.parse_string_without_interpolation("external name")
          else
            parser.next_token_skip_space
          end
          loc = parser.token.location
          method = nil
        end
        return unless arg.name == @name
        if @entry.lines[loc.line_number - 1][loc.column_number - 1]? == '@'
          binding = @binding = bind(method, loc)
          @fields << {@owner, loc, @entry.lines[loc.line_number - 1][loc.column_number]? == '@', binding}
        else
          binding = @binding = bind(method)
          binding.uses << loc
        end
      end

      private def accessor(call)
        call.args.each do |arg|
          next unless field = Lightweight.field_token(arg)
          next unless field[0] == @name
          @accessors << {@owner, call.name.starts_with?("class_")}
          @accessor_tokens[field[1]] = {@owner, call.name} unless call.block && call.name != "record"
        end
      end
    end

    # Only an explicit field argument authorizes renaming a generated
    # reader/writer pair. An arbitrary generated method call does not.
    private def rename_accessor(query, site, cursor, name, replacement)
      owner, kind = site
      refuse(ACCESSOR) unless kind.in?("property", "getter", "setter", "record") && LOCAL.matches?(replacement)
      accessors = query.accessors_at(owner, cursor)
      refuse(ACCESSOR) if accessors.empty?
      span = DetachedSpan.from_location(cursor, name.size) || refuse(UNSAFE)
      family = query.var_owner_family(owner, "@#{name}", class_var: false)
      family << owner
      family.each do |type|
        next unless info = query.find_type_info(type)
        if name != replacement
          refuse(UNSAFE) if info.defines_var?("@#{replacement}", class_var: false) ||
                            query.methods_for(type).any? { |m| m.name.rchop('=') == replacement }
        end
        query.methods_for(type).each do |method|
          next unless method.name.rchop('=') == name
          refuse(ACCESSOR) unless method.origin.accessor? && method.name_location == cursor
        end
      end
      add(cursor, name, replacement)
      matches = matching_files(name)
      calls = Set(DetachedSpan).new
      matches.each_key do |path|
        check_cancelled
        syntax = sites_for(path, name)
        refuse(UNSAFE) if syntax.template_owners.intersects?(family) || !syntax.indirect.empty?
        refuse(UNSAFE) if kind == "record" && !syntax.named_calls.empty?
        syntax.accessor_tokens.each { |loc, field| refuse(ACCESSOR) if family.includes?(field[0]) && loc != cursor }
        syntax.fields.each do |type, loc, side, binding|
          next if side || !family.includes?(type)
          refuse(UNSAFE) if binding # constructor shorthand also changes a named parameter
          add(loc, "@#{name}", "@#{replacement}")
        end
        (syntax.calls + syntax.writers).each do |call|
          next unless accessors.any? { |m| m.name == call.name }
          loc = call.name_location || refuse(UNSAFE)
          resolved = targets(query, loc)
          refuse(UNSAFE) if resolved.empty?
          next unless resolved.any? { |id| id.name_span == span }
          refuse(UNSAFE) unless resolved.all? { |id| id.name_span == span }
          calls << (DetachedSpan.from_location(loc, name.size) || refuse(UNSAFE))
          add(loc, name, replacement)
        end
      end
      accessors.each do |method|
        id = query.reference_id(method) || refuse(UNSAFE)
        @edges.try &.each_for_target(id) { |edge| refuse(UNSAFE) unless calls.includes?(edge.from_span) }
      end
    end

    private def add_binding(binding, name, replacement)
      refuse(UNSAFE) if binding.unsafe
      refuse("Rename the shorthand field parameter instead.") if binding.shorthand
      if name != replacement
        # Both visitors walk the same parsed tree. Distinguish sibling
        # blocks and adjacent methods by the node that owns each binding.
        sites_for(@document.path, replacement).bindings.each do |other|
          next unless other.scope.same?(binding.scope)
          next if binding.parameter && other.parameter # Checked with external labels below.
          refuse("A local named #{replacement} already exists in this scope.")
        end
      end
      binding.uses.each { |loc| add(loc, name, replacement) }
    end

    private def fields(query, syntax, cursor, name, replacement)
      class_var = name.starts_with?("@@")
      core = name.lstrip('@')
      selected = syntax.fields.find { |_, loc, side, _| loc == cursor && side == class_var } || refuse
      owner = selected[0]
      refuse if owner == "::"
      family = query.var_owner_family(owner, name, class_var: class_var)
      query.type_hierarchy_depths(owner).each_key do |parent|
        if query.find_type_info(parent).try(&.defines_var?(name, class_var: class_var))
          family.concat(query.var_owner_family(parent, name, class_var: class_var))
        end
      end
      if name != replacement && family.any? { |type| query.visible_fields_for(type, class_var: class_var).has_key?(replacement) }
        refuse("A field named #{replacement} already exists.")
      end
      matches = matching_files(core)
      matches.each do |path, text|
        check_cancelled
        next unless text.includes?(name) || text.matches?(/\b(?:class_)?(?:getter|setter|property)\b/)
        sites = sites_for(path, core)
        refuse(ACCESSOR) if sites.accessors.any? { |type, side| side == class_var && family.includes?(type) }
        refuse(UNSAFE) if sites.template_owners.any? { |type| family.includes?(type) }
        unless class_var
          sites.indirect.each do |read|
            loc = read.end_location || refuse(UNSAFE)
            start = Location.new(path, loc.line_number, loc.column_number - name.size + 1)
            context = Inference.for(text, start.line_number, start.column_number, query, filename: path, ast: parsed(path).ast)
            receivers = context.try(&.receiver_types(read.obj)) || refuse(UNSAFE)
            refuse(UNSAFE) if receivers.empty?
            matching_receivers = receivers.count { |type| family.includes?(type.partition('(').first) }
            next if matching_receivers == 0
            refuse(UNSAFE) unless matching_receivers == receivers.size
            add(start, name, replacement)
          end
        end
        sites.fields.each do |type, loc, side, binding|
          next unless side == class_var && family.includes?(type)
          add(loc, name, replacement)
          next unless binding
          refuse(UNSAFE) if binding.unsafe
          new_core = replacement.lstrip('@')
          binding.uses.each { |use| add(use, core, new_core) }
          if method = binding.parameter
            named_arguments(query, method, core, new_core, matches)
          end
        end
      end
    end

    # References resolves each authored path segment (including aliases and
    # lexical namespace lookups). Require an actual declaration in the result,
    # then check the unscoped index too: navigation can omit lib/ reopenings.
    private def types(query, name, replacement)
      sources = matching_files(name)
      locations = References.references(@document.contents, @document.uri, @position.line, @position.character,
        query, @project, @buffers, fallback_files: sources, cancelled: @cancelled)
      declared = {} of String => Array(Location)
      scopes = Set(String).new
      locations.group_by(&.uri).each do |uri, refs|
        path = Utils.uri_to_path(uri)
        check_owned(path)
        entry = parsed(path)
        syntax = sites_for(path, name)
        refs.each do |ref|
          range = ref.range
          row = range.start.line
          col = PositionUtils.utf16_to_char_index(entry.lines[row], range.start.character)
          loc = Location.new(path, row + 1, col + 1)
          refuse(UNSAFE) if syntax.template?(loc)
          if owner = syntax.path_owners[loc]?
            scopes << owner unless owner == "::"
          end
          syntax.declarations.each do |full, declaration|
            (declared[full] ||= [] of Location) << loc if loc == declaration
          end
          add(path, range, name, replacement)
        end
      end
      refuse(UNSAFE) unless declared.size == 1
      full, declarations = declared.first
      if name != replacement
        # A bare reference can bind to a different type in an included
        # module even if the new name is free beside the declaration.
        destination = full.rchop(name) + replacement
        refuse("A declaration named #{destination} already exists.") if query.type_declarations(destination)
        scopes.each do |scope|
          refuse("The name #{replacement} is already in scope in #{scope}.") if type_in_scope?(query, scope, replacement)
        end
      end
      query.type_declarations(full).try &.each do |entry|
        loc = entry.name_location
        path = loc.filename.as?(String) || refuse(UNSAFE)
        check_owned(path)
        refuse(UNSAFE) unless declarations.any? { |d| d.filename == path && d.line_number == loc.line_number }
      end
    end

    private def type_in_scope?(query, scope, name)
      return true if query.reference_path_item(name, scope, lexical: true)
      # Look up nested types on the generic module declaration.
      query.type_hierarchy_depths(scope).any? do |parent, _|
        query.type_declarations("#{TypeUtils.lexical_namespace(parent)}::#{name}")
      end
    end

    private def targets(query, loc : Location)
      path = loc.filename.as(String)
      row, col = loc.line_number - 1, loc.column_number - 1
      if (edges = @edges) && (ids = @index.targets_at(edges, path, row, col))
        return ids.map { |id| authored_target(id) }
      end
      entry = parsed(path)
      resolver = @definitions[path] ||= Definitions.new(source(path), Utils.parse_file_uri(path), query,
        filename: path, lines: entry.lines, parsed_ast: entry.ast, read_source: ->(file : String) { @buffers[file]? })
      resolver.method_targets_at(row, PositionUtils.char_to_utf16_index(entry.lines[row], col))
    end

    # Crystal gives default-argument expansions names like "store:dirty"
    # and anchors them on the def keyword. Recover the exact declaration
    # from that AST location, never by the method name alone.
    private def authored_target(id)
      return id unless id.kind.method? && !id.macro_origin && inside?(id.file, @root)
      name = id.name.partition(':').first
      span = id.name_span
      site = {span.start_line, span.start_col}
      if original = sites_for(id.file, name).def_starts[site]?
        return original if original.class_method == id.class_method
      end
      id
    end

    private def named_arguments(query, method, name, replacement, matches = matching_files(name))
      if name != replacement && method.args.any? { |arg| arg.name == replacement || arg.external_name == replacement }
        refuse("A parameter named #{replacement} already exists.")
      end
      declaration = DetachedSpan.from_location(method.name_location, method.name.size) || refuse(UNSAFE)
      names = [method.name, "super"]
      names << "new" if method.name == "initialize"
      matches.each do |path, text|
        check_cancelled
        next unless text.includes?("#{name}:") && names.any? { |word| text.includes?(word) }
        sites_for(path, name).named_calls.each do |call|
          next unless names.includes?(call.name)
          next unless label = call.named_args.try(&.find { |arg| arg.name == name })
          loc = call.name_location || refuse(UNSAFE)
          resolved = targets(query, loc)
          next unless resolved.any? { |id| id.name_span == declaration }
          refuse(UNSAFE) unless resolved.all? { |id| id.name_span == declaration }
          add(label.location, name, replacement)
        end
      end
    end

    private def methods(query, syntax, cursor, name, replacement)
      span = DetachedSpan.from_location(cursor, name.size)
      if declaration = syntax.defs.find { |id| id.name_span == span }
        selected = [declaration]
      elsif syntax.calls.any? { |call| call.name_location == cursor }
        selected = targets(query, cursor)
        if selected.size == 1 && (method = query.declaration_for(selected.first)) && method.origin.accessor? &&
           (loc = method.name_location) && (site = sites_for(selected.first.file, name).accessor_tokens[loc]?) && site[1] == "record"
          return rename_accessor(query, site, loc, name, replacement)
        end
      end
      refuse unless selected && !selected.empty?
      selected.each { |id| check_method(id, name) }
      side = selected.first.class_method
      owner = selected.first.owner.partition('(').first
      family = Set{owner}
      indexed = [] of MethodInfo
      if owner == "::"
        if name != replacement && query.top_level_methods.any?(&.name.==(replacement))
          refuse("A method named #{replacement} already exists.")
        end
        indexed = query.top_level_methods.select(&.name.==(name))
      else
        # Include overloads and overrides, but never mix the two method
        # sides or unrelated receivers at a polymorphic call site.
        roots = [owner]
        query.type_hierarchy_depths(owner).each_key do |ancestor|
          if query.find_type_info(ancestor).try(&.methods_named(name).any? { |m| m.class_method == side })
            roots << ancestor
          end
        end
        family = query.type_family(roots)
        family.each do |type|
          next unless info = query.find_type_info(type)
          if name != replacement && info.methods_named(replacement).any? { |m| m.class_method == side }
            refuse("A method named #{replacement} already exists in #{type}.")
          end
          info.methods_named(name).each do |m|
            indexed << m if m.class_method == side
          end
        end
      end
      required = selected.to_set
      indexed.each do |method|
        id = query.reference_id(method) || refuse(UNSAFE)
        check_method(id, name)
        required << id
      end

      declarations = Set(DetachedSpan).new
      calls = {} of DetachedSpan => Location
      matching_files(name).each_key do |path|
        check_cancelled
        sites = sites_for(path, name)
        refuse(UNSAFE) if sites.template_owners.any? { |type| family.includes?(type) }
        sites.defs.each do |id|
          next unless family.includes?(id.owner) && id.class_method == side
          check_method(id, name)
          declarations << id.name_span
          required << id
          add(path, id.name_span.to_lsp_location({path => parsed(path).lines}).range, name, replacement)
        end
        sites.calls.each do |call|
          next unless loc = call.name_location
          calls[DetachedSpan.from_location(loc, name.size) || refuse(UNSAFE)] = loc
        end
      end
      # Check both directions. A stale or generated edge may have no Call
      # node at its reported offset, even when the text happens to match.
      required.each do |id|
        refuse(UNSAFE) unless declarations.includes?(id.name_span)
        @edges.try &.each_for_target(id) do |edge|
          check_owned(edge.from_file)
          refuse(UNSAFE) unless calls.has_key?(edge.from_span)
        end
      end
      calls.each_value do |loc|
        check_cancelled
        resolved = targets(query, loc)
        next unless resolved.any? { |id| declarations.includes?(id.name_span) }
        refuse(UNSAFE) unless resolved.all? { |id| declarations.includes?(id.name_span) }
        add(loc, name, replacement)
      end
    end

    private def check_method(id, name)
      check_owned(id.file)
      refuse(UNSAFE) if id.macro_origin || !id.kind.method? || id.name != name
    end
  end
end

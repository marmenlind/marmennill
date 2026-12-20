require "lsp/server"
require "compiler/crystal/syntax"
require "../source_mask"
require "../position_utils"
require "../utils"
require "../project"
require "./document_facts"
require "./type_evidence"
require "./occurrences"
require "./definitions"
require "./reference_index"

module Marmennill::Lightweight
  class References
    alias SpanKey = Tuple(String, Int32, Int32, Int32, Int32)
    private FALLBACK_INDEX = ReferenceIndex.new

    def self.references(
      source : String,
      file_uri : URI,
      line_number : Int32,
      column_number : Int32,
      query : Query?,
      project : Project?,
      open_buffers : Hash(String, String) = {} of String => String,
      *,
      include_declaration : Bool = true,
      scope : Proc(Set(String))? = nil,
      filename : String? = nil,
      cancelled : (-> Bool)? = nil,
      fallback_files : Hash(String, String)? = nil,
      has_unsaved : Bool = false,
      snapshot : ProjectSnapshot? = project.try(&.snapshot),
      provenance : ReadProvenance? = nil,
    ) : Array(LSP::Location)
      new(
        source: source,
        file_uri: file_uri,
        line_number: line_number,
        column_number: column_number,
        query: query,
        project: project,
        open_buffers: open_buffers,
        include_declaration: include_declaration,
        scope: scope,
        filename: filename,
        cancelled: cancelled,
        fallback_files: fallback_files,
        has_unsaved: has_unsaved,
        snapshot: snapshot,
        provenance: provenance,
      ).find_all
    end

    def initialize(
      @source : String,
      @file_uri : URI,
      @line_number : Int32,
      @column_number : Int32,
      @query : Query?,
      @project : Project?,
      @open_buffers : Hash(String, String),
      @include_declaration : Bool,
      @scope : Proc(Set(String))? = nil,
      @filename : String? = nil,
      @cancelled : (-> Bool)? = nil,
      @fallback_files : Hash(String, String)? = nil,
      @has_unsaved : Bool = false,
      @snapshot : ProjectSnapshot? = nil,
      @provenance : ReadProvenance? = nil,
    )
      @reference_index = @project.try(&.reference_index) || FALLBACK_INDEX
      @lines_cache = {} of String => Array(String)
      @lines_cache[Utils.uri_to_path(@file_uri)] = @source.lines(chomp: false)
    end

    def find_all : Array(LSP::Location)
      check_cancelled!
      lines = @lines_cache[Utils.uri_to_path(@file_uri)]
      line = lines[@line_number]?
      return [] of LSP::Location unless line

      char_col = PositionUtils.utf16_to_char_index(line, @column_number)
      mask = SourceMask.new(@source)
      if mask.comment_or_string?(@line_number, char_col.clamp(0, Math.max(0, line.size - 1)))
        return [] of LSP::Location
      end

      # 1. Lexical local / parameter / unpacked block variable
      if occs = Occurrences.at(@source, @line_number, @column_number)
        selected = @include_declaration ? occs.occurrences : occs.occurrences.reject(&.declaration)
        loc_map = {} of SpanKey => LSP::Location
        selected.each do |occ|
          loc = LSP::Location.new(uri: @file_uri.to_s, range: occ.range)
          add_unique_location(loc_map, loc)
        end
        return sort_locations(loc_map)
      end

      query = @query
      return [] of LSP::Location unless query

      span = DocumentFacts.token_span(line, @column_number)
      if !span
        if op_result = Resolver.binary_operator_at_cursor(@source, line, @line_number, @column_number, query, mask, allow_preceding: true, filename: @filename)
          return method_references_for(op_result[1].flat_map(&.[1]), query)
        end
        return [] of LSP::Location
      end

      start_index, end_index = span
      token = line[start_index, end_index - start_index]?
      return [] of LSP::Location unless token && !token.empty?

      if op_result = Resolver.binary_operator_at_cursor(@source, line, @line_number, @column_number, query, mask, allow_preceding: false, filename: @filename)
        return method_references_for(op_result[1].flat_map(&.[1]), query)
      end

      # Check headers before dotted calls, including `def self.name`.
      if Resolver.local_name?(token) && (header = resolve_def_header(token, start_index, query))
        return method_references_for(header, query)
      end

      # 2. Method call after `.`
      if start_index > 0 && line[start_index - 1] == '.' && !(start_index > 1 && line[start_index - 2] == '.')
        return call_references_for(token, start_index, query) do
          receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line[0, start_index - 1])
          resolve_method_targets(receiver, token, start_index - 1, query)
        end
      end

      # 3. `super`
      if token == "super"
        if target = Resolver.super_at(@source, @line_number, start_index, query, filename: @filename)
          return method_references_for([target], query)
        end
        return [] of LSP::Location
      end

      # 4. Type / Module / Alias / Constant (including qualified prefix segments)
      type_token = token.rchop('?').rchop("::")
      if Resolver.type_name?(type_token.lchop("::"))
        return type_references_for(type_token.rpartition("::").last, start_index + type_token.size, query)
      end

      # 5. Instance var / Class var
      if Resolver.instance_var_name?(token) || Resolver.class_var_name?(token)
        return var_references_for(token, start_index, query)
      end

      # 6. Def header or bare self-call / top-level call
      if Resolver.local_name?(token)
        return call_references_for(token, start_index, query) { resolve_self_call(token, start_index, query) }
      end

      [] of LSP::Location
    end

    private def check_cancelled! : Nil
      if @cancelled.try(&.call)
        raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled")
      end
    end

    private def add_unique_location(map : Hash(SpanKey, LSP::Location), loc : LSP::Location) : Nil
      r = loc.range
      key = {loc.uri, r.start.line, r.start.character, r.end.line, r.end.character}
      map[key] ||= loc
    end

    private def add_span(map : Hash(SpanKey, LSP::Location), span : DetachedSpan) : Nil
      unless @lines_cache.has_key?(span.file)
        if source = @open_buffers[span.file]?
          @lines_cache[span.file] = source.lines(chomp: false)
        else
          return unless File.file?(span.file)
        end
      end
      add_unique_location(map, span.to_lsp_location(@lines_cache))
    end

    private def sort_locations(map : Hash(SpanKey, LSP::Location)) : Array(LSP::Location)
      map.values.sort_by { |l| {l.uri, l.range.start.line, l.range.start.character} }
    end

    private def workspace_files : Hash(String, String)
      files = {} of String => String
      if fb = @fallback_files
        fb.each { |p, s| files[p] = s }
      elsif project = @project
        root_prefix = Utils.directory_prefix(project.root_path)
        lib_prefix = Utils.directory_prefix(project.default_lib_path)
        cur_query_path = Utils.uri_to_path(@file_uri)
        src_dir = Path[project.root_path, "src"]
        if Dir.exists?(src_dir)
          Dir.glob(Path[src_dir, "**", "*.cr"]).sort.each do |path|
            next unless File.file?(path)
            content = @open_buffers[path]? || @reference_index.read_disk_source(path)
            files[path] = content if content
          end
        else
          Dir.glob(Path[project.root_path, "*.cr"]).sort.each do |path|
            next unless File.file?(path)
            content = @open_buffers[path]? || @reference_index.read_disk_source(path)
            files[path] = content if content
          end
        end
        spec_dir = File.join(project.root_path, "spec")
        if cur_query_path.starts_with?(Utils.directory_prefix(spec_dir)) && Dir.exists?(spec_dir)
          Dir.glob(Path[spec_dir, "**", "*.cr"]).sort.each do |path|
            next unless File.file?(path)
            content = @open_buffers[path]? || @reference_index.read_disk_source(path)
            files[path] = content if content
          end
        end
        project.watched_sources_snapshot.each do |path|
          next if files.has_key?(path) || !File.file?(path)
          content = @open_buffers[path]? || @reference_index.read_disk_source(path)
          files[path] = content if content
        end
        @open_buffers.each do |path, source|
          files[path] = source if project.workspace_source?(path)
        end
        (@snapshot.try(&.dependencies) || project.dependencies).each do |path|
          next if files.has_key?(path)
          next unless path.starts_with?(root_prefix) && !path.starts_with?(lib_prefix)
          next unless File.file?(path)
          content = @open_buffers[path]? || @reference_index.read_disk_source(path)
          files[path] = content if content
        end
      end

      cur_path = Utils.uri_to_path(@file_uri)
      files[cur_path] ||= @source
      @open_buffers.each do |path, src|
        files[path] = src if files.has_key?(path) || path == cur_path
      end
      files
    end

    private def has_unsaved_buffers? : Bool
      return true if @has_unsaved
      cur = Utils.uri_to_path(@file_uri)
      if File.file?(cur)
        disk = File.read(cur) rescue nil
        return true if disk && disk != @source
      end
      false
    end

    # ========================================================================
    # Instance & Class Variables (@x, @@x)
    # ========================================================================

    private def var_references_for(var_name : String, start_index : Int32, query : Query, owner : String? = nil, *, backing = false) : Array(LSP::Location)
      is_cvar = Resolver.class_var_name?(var_name)
      owner ||= Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename).try(&.current_type_name)
      if !backing && !is_cvar && owner && (entry = @reference_index.parsed_file(Utils.uri_to_path(@file_uri), @source))
        cursor = Crystal::Location.new(Utils.uri_to_path(@file_uri), @line_number + 1, start_index + 1)
        if loc = Definitions.record_field_at(entry.ast, var_name, cursor).try(&.location)
          accessors = query.accessors_at(owner, loc)
          return method_references_for(accessors, query) unless accessors.empty?
        end
      end
      owners = owner ? query.var_owner_family(owner, var_name, class_var: is_cvar) : nil

      decl_spans = [] of DetachedSpan
      assign_spans = [] of DetachedSpan
      use_spans = [] of DetachedSpan
      shorthand_coords = Set({String, Int32, Int32}).new

      workspace_files.each do |path, content|
        check_cancelled!
        next unless content.includes?(var_name)
        next unless entry = @reference_index.parsed_file(path, content)

        collector = VarRefCollector.new(path, var_name, is_cvar, owners, entry.lines)
        entry.ast.accept(collector)
        decl_spans.concat(collector.decls)
        assign_spans.concat(collector.assigns)
        use_spans.concat(collector.uses)
        shorthand_coords.concat(collector.shorthand_coords)
      end

      # Promote first assignment to declaration only when no explicit decl or shorthand exists
      if !backing && decl_spans.empty? && !assign_spans.empty?
        first_assign = assign_spans.shift
        decl_spans << first_assign
      end
      use_spans.concat(assign_spans)

      result = {} of SpanKey => LSP::Location
      use_spans.each do |sp|
        next if shorthand_coords.includes?({sp.file, sp.start_line, sp.start_col})
        add_span(result, sp)
      end
      if @include_declaration
        decl_spans.each { |sp| add_span(result, sp) }
      end
      sort_locations(result)
    end

    class VarRefCollector < Crystal::Visitor
      getter decls = [] of DetachedSpan
      getter assigns = [] of DetachedSpan
      getter uses = [] of DetachedSpan
      getter shorthand_coords = Set({String, Int32, Int32}).new

      @namespace_stack = [] of String

      def initialize(
        @file : String,
        @var_name : String,
        @is_cvar : Bool,
        @owners : Set(String)?,
        @lines : Array(String),
      )
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::ClassDef, Crystal::ModuleDef
          qual = qualify(node.name.to_s, node.name.global?)
          @namespace_stack.push(qual)
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::Call
          if owner = Lightweight.record_owner(node, @namespace_stack.last?)
            @namespace_stack.push(owner)
            node.block.try(&.accept(self))
            @namespace_stack.pop
            return false
          end
        when Crystal::Def
          return true unless matching_owner?
          # Detect shorthand ivar/cvar parameters (`def initialize(@host : String)`)
          node.args.each do |arg|
            if (loc = arg.location) && arg_matches_var?(loc)
              span = span_at(loc, @var_name.size)
              @decls << span
              @shorthand_coords << {span.file, span.start_line, span.start_col}
            end
          end
          node.body.accept(self)
          return false
        when Crystal::TypeDeclaration
          if matches_var_node?(node.var) && matching_owner?
            if loc = node.var.location
              @decls << span_at(loc, @var_name.size)
            end
          end
          node.value.try(&.accept(self))
          return false
        when Crystal::Assign, Crystal::OpAssign
          if matches_var_node?(node.target) && matching_owner?
            if loc = node.target.location
              sp = span_at(loc, @var_name.size)
              unless @shorthand_coords.includes?({sp.file, sp.start_line, sp.start_col})
                @assigns << sp
              end
            end
            node.value.accept(self)
            return false
          end
        when Crystal::MultiAssign
          if matching_owner?
            node.targets.each do |t|
              if matches_var_node?(t) && (loc = t.location)
                sp = span_at(loc, @var_name.size)
                @assigns << sp unless @shorthand_coords.includes?({sp.file, sp.start_line, sp.start_col})
              else
                t.accept(self)
              end
            end
            node.values.each(&.accept(self))
            return false
          end
        when Crystal::InstanceVar
          if !@is_cvar && node.name == @var_name && matching_owner?
            if loc = node.location
              @uses << span_at(loc, @var_name.size)
            end
          end
        when Crystal::ClassVar
          if @is_cvar && node.name == @var_name && matching_owner?
            if loc = node.location
              @uses << span_at(loc, @var_name.size)
            end
          end
        end
        true
      end

      private def arg_matches_var?(loc : Crystal::Location) : Bool
        line = @lines[loc.line_number - 1]? || return false
        col0 = loc.column_number - 1
        return false if col0 < 0 || col0 >= line.size
        line[col0..].starts_with?(@var_name) && !line[col0 + @var_name.size]?.try { |c| c.alphanumeric? || c == '_' }
      end

      private def matches_var_node?(node : Crystal::ASTNode) : Bool
        if @is_cvar
          node.is_a?(Crystal::ClassVar) && node.name == @var_name
        else
          node.is_a?(Crystal::InstanceVar) && node.name == @var_name
        end
      end

      private def matching_owner? : Bool
        owners = @owners
        return true unless owners
        cur = @namespace_stack.last?
        cur ? owners.includes?(TypeUtils.lexical_namespace(cur)) : false
      end

      private def span_at(loc : Crystal::Location, size : Int32) : DetachedSpan
        DetachedSpan.new(@file, loc.line_number - 1, loc.column_number - 1, loc.line_number - 1, loc.column_number - 1 + size)
      end

      private def qualify(name : String, global : Bool) : String
        return name.lchop("::") if global
        if parent = @namespace_stack.last?
          "#{parent}::#{name}"
        else
          name
        end
      end
    end

    # ========================================================================
    # Types, Modules, Aliases & Constants
    # ========================================================================

    private def type_references_for(short_name : String, end_index : Int32, query : Query) : Array(LSP::Location)
      path = Utils.uri_to_path(@file_uri)
      entry = @reference_index.parsed_file(path, @source)
      return [] of LSP::Location unless entry

      if binding = TypeParameterBinding.at(entry.ast, entry.lines, short_name, @line_number, end_index - short_name.size)
        binding.shift unless @include_declaration
        return binding.map { |loc| LSP::Location.new(uri: @file_uri.to_s, range: Utils.lsp_range(entry.lines, loc, short_name.size)) }
          .sort_by { |loc| {loc.range.start.line, loc.range.start.character} }
      end

      target : String? = nil
      entry.ast.accept(TypeRefCollector.new(path, short_name, query, entry.lines) do |name, span, _|
        if span.start_line == @line_number && span.end_col == end_index
          target = name
        end
      end)
      return [] of LSP::Location unless selected = target

      result = {} of SpanKey => LSP::Location
      declarations = Set({String, Int32}).new
      indexed_declarations = query.type_declarations(selected, @scope)
      files = workspace_files
      if project = @project
        root = Utils.directory_prefix(project.root_path)
        lib_prefix = Utils.directory_prefix(project.default_lib_path)
        indexed_declarations.try &.each do |entry|
          if (file = entry.location.original_filename) && file.starts_with?(root) && !file.starts_with?(lib_prefix) && !files.has_key?(file)
            content = @open_buffers[file]? || @reference_index.read_disk_source(file)
            files[file] = content if content
          end
        end
      end
      files.each do |file, content|
        check_cancelled!
        next unless content.includes?(short_name)
        next unless parsed = @reference_index.parsed_file(file, content)

        parsed.ast.accept(TypeRefCollector.new(file, short_name, query, parsed.lines) do |name, span, declaration|
          if name == selected
            declarations << {span.file, span.start_line} if declaration
            add_span(result, span) if !declaration || @include_declaration
          end
        end)
      end

      if @include_declaration
        lib_prefix = @project.try { |p| Utils.directory_prefix(p.default_lib_path) }
        indexed_declarations.try &.each do |entry|
          loc = entry.name_location || entry.location
          if lib_prefix && (fname = loc.original_filename) && fname.starts_with?(lib_prefix)
            next
          end
          if span = DetachedSpan.from_location(loc, short_name.size)
            add_span(result, span) unless declarations.includes?({span.file, span.start_line})
          end
        end
      end
      sort_locations(result)
    end

    private class TypeRefCollector < Crystal::Visitor
      @namespace : String?
      @type_vars = [] of Array(String)

      def initialize(@file : String, @short_name : String, @query : Query, @lines : Array(String), &@on_match : String, DetachedSpan, Bool ->)
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::ClassDef, Crystal::ModuleDef
          name, owner = declaration(node.name)
          if node.is_a?(Crystal::ClassDef)
            in_scope(owner, node.type_vars) { node.superclass.try(&.accept(self)) }
          end
          in_scope(name, node.type_vars) { node.body.accept(self) }
        when Crystal::LibDef
          name, _ = declaration(node.name)
          in_scope(name) { node.body.accept(self) }
        when Crystal::EnumDef
          name, owner = declaration(node.name)
          in_scope(owner) { node.base_type.try(&.accept(self)) }
          in_scope(name) do
            node.members.each do |member|
              case member
              when Crystal::Arg
                if (loc = member.location) && member.name == @short_name
                  add_match(qualify(@namespace, member.name), member.name, loc.line_number - 1, loc.column_number - 1, declaration: true)
                end
                member.default_value.try(&.accept(self))
              when Crystal::Path
                declaration(member)
              else
                member.accept(self)
              end
            end
          end
        when Crystal::TypeDef
          if loc = node.name_location
            add_match(qualify(@namespace, node.name), node.name, loc.line_number - 1, loc.column_number - 1, declaration: true)
          end
          node.type_spec.accept(self)
        when Crystal::Alias
          _, owner = declaration(node.name)
          in_scope(owner) { node.value.accept(self) }
        when Crystal::AnnotationDef
          declaration(node.name)
        when Crystal::Assign
          return true unless (path = node.target).is_a?(Crystal::Path)
          _, owner = declaration(path)
          in_scope(owner) { node.value.accept(self) }
        when Crystal::TypeDeclaration
          return true unless (path = node.var).is_a?(Crystal::Path)
          _, owner = declaration(path)
          in_scope(owner) do
            node.declared_type.accept(self)
            node.value.try(&.accept(self))
          end
        when Crystal::Def
          return true unless free_vars = node.free_vars
          in_scope(@namespace, free_vars) { node.accept_children(self) }
        when Crystal::Call
          return true unless node.obj.nil? && node.name == "record" && (first = node.args.first?)
          path = first.is_a?(Crystal::Generic) ? first.name : first
          return true unless path.is_a?(Crystal::Path)
          declaration(path)
          first.as?(Crystal::Generic).try(&.type_vars.each(&.accept(self)))
          node.args.each_with_index { |arg, index| arg.accept(self) unless index == 0 }
          node.named_args.try(&.each(&.accept(self)))
          node.block.try(&.accept(self))
          node.block_arg.try(&.accept(self))
        when Crystal::Path
          visit_path(node)
        else
          return true
        end
        false
      end

      private def in_scope(namespace : String?, type_vars : Array(String)? = nil, &)
        previous = @namespace
        @namespace = namespace
        @type_vars << type_vars if type_vars
        yield
      ensure
        @namespace = previous
        @type_vars.pop if type_vars
      end

      private def declaration(path : Crystal::Path) : {String, String?}
        owner = path.global? ? nil : @namespace
        each_segment(path) do |segment, index, line, col|
          if index == path.names.size - 1
            name = qualify(owner, segment)
            add_match(name, segment, line, col, declaration: true)
            return {name, owner}
          end
          if resolved = @query.reference_path_item(segment, owner, lexical: false, lookup_self: index == 0 && !path.global?)
            owner = resolved
            add_match(resolved, segment, line, col)
          else
            owner = qualify(owner, segment)
          end
        end
        {qualify(owner, path.names.last), owner}
      end

      private def visit_path(path : Crystal::Path)
        return unless path.names.includes?(@short_name)
        return if !path.global? && @type_vars.any?(&.includes?(path.names.first))

        owner = path.global? ? nil : @namespace
        each_segment(path) do |segment, index, line, col|
          break unless resolved = @query.reference_path_item(segment, owner, lexical: index == 0 && !path.global?)
          add_match(resolved, segment, line, col)
          owner = resolved
        end
      end

      private def each_segment(path : Crystal::Path, &)
        return unless loc = path.location
        line = loc.line_number - 1
        col = loc.column_number - 1
        path.names.each_with_index do |segment, index|
          if path.global? || index > 0
            return unless @lines[line]?.try(&.[col, 2]?) == "::"
            col += 2
            while text = @lines[line]?
              if ch = text[col]?
                break unless ch.ascii_whitespace?
                col += 1
              else
                line += 1
                col = 0
              end
            end
          end
          return unless @lines[line]?.try(&.[col, segment.size]?) == segment
          yield segment, index, line, col
          col += segment.size
        end
      end

      private def qualify(owner : String?, name : String) : String
        owner ? "#{owner}::#{name}" : name
      end

      private def add_match(name : String, segment : String, line : Int32, col : Int32, *, declaration : Bool = false)
        return unless segment == @short_name
        if name.includes?('(')
          name = TypeUtils.split_top_level(name, ':').map(&.partition('(').first).join("::")
        end
        @on_match.call(name, DetachedSpan.new(@file, line, col, line, col + segment.size), declaration)
      end
    end

    # ========================================================================
    # Methods, Constructors, Super & Setters
    # ========================================================================

    private def resolve_method_targets(receiver : String, method_name : String, analysis_column : Int32, query : Query) : Array(MethodInfo)
      type_names, class_method, call, inference = Resolver.receiver_call(@source, @line_number, analysis_column, receiver, query, filename: @filename)
      return [] of MethodInfo if type_names.empty?

      if call && class_method && (macros = query.callable_macros(type_names.first, call))
        return macros
      end
      method_name = Resolver.call_name(method_name, call)
      exact_types = class_method ? Set(String).new : Resolver.exact_receiver_types(receiver, method_name, call, inference, query)
      enclosing_name = receiver == "self" ? inference.try(&.current_def).try(&.name) : nil

      results = [] of MethodInfo
      type_names.each do |type_name|
        virtual = !exact_types.includes?(type_name)
        found = query.dispatch_methods(
          type_name,
          method_name,
          class_method: class_method,
          virtual: virtual,
          enclosing_def_name: enclosing_name,
        ) do |candidates, owner|
          call && inference && call.name == method_name ? inference.applicable_methods(candidates, owner, call) : candidates
        end
        if found.empty? && !method_name.ends_with?("=")
          found = query.dispatch_methods(
            type_name,
            "#{method_name}=",
            class_method: class_method,
            virtual: virtual,
            enclosing_def_name: enclosing_name,
          ) { |candidates, _| candidates }
        end
        found.each { |m| results << m unless results.includes?(m) }
      end
      results
    end

    private def resolve_def_header(token : String, start_index : Int32, query : Query) : Array(MethodInfo)?
      # Check if cursor sits on a `def` header declaration
      if entry = @reference_index.parsed_file(Utils.uri_to_path(@file_uri), @source)
        def_finder = DefAtCursor.new(@line_number + 1, start_index + 1, token)
        entry.ast.accept(def_finder)
        if (owner = def_finder.field_owner) && (loc = def_finder.field_location)
          return query.accessors_at(owner, loc)
        end
        if found_def = def_finder.found_def
          owner = def_finder.owner || "::"
          owner = query.find_type(owner).try(&.name) || owner unless owner == "::"
          unless found_def.is_a?(Crystal::Def)
            candidates = owner == "::" ? query.top_level_methods(include_macros: true) : query.methods_named(owner, token, class_method: true, include_macros: true)
            return candidates.select { |item| item.name == token && item.name_location == found_def.name_location }
          end
          class_method = !found_def.receiver.nil?
          id = DetachedSymbolId.for_def(found_def, owner, class_method)
          candidates = owner == "::" ? query.top_level_methods.select { |m| m.name == token } : query.methods_named(owner, token, class_method: class_method)
          matched = candidates.select { |method| id && query.reference_id(method) == id }
          return matched unless matched.empty?
          # Fallback MethodInfo synthesized directly from AST def
          return [MethodInfo.new(
            name: token,
            owner: owner,
            declaration_id: id,
            args: Index.arguments_for(found_def),
            return_type: found_def.return_type.try(&.to_s),
            class_method: class_method,
            location: found_def.location,
            name_location: found_def.name_location || found_def.location,
            name_size: token.size,
          )]
        end
      end
    end

    private def resolve_self_call(token : String, start_index : Int32, query : Query) : Array(MethodInfo)?
      # Otherwise check self-call or top-level call
      if entry = @reference_index.parsed_file(Utils.uri_to_path(@file_uri), @source)
        context = Inference.new(@source, @line_number + 1, start_index + 1, query, @filename)
        found = context.self_call_declarations(token, entry.ast, virtual: false)
        return found unless found.empty?
      end

      top = query.top_level_methods.select { |m| m.name == token }
      if !top.empty? && entry && (inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, ast: entry.ast))
        if call = Resolver.call_at(inference, @line_number + 1, start_index + 1)
          top = inference.applicable_methods(top.select(&.accepts?(call)), "::", call)
        end
      end
      top.empty? ? nil : top
    end

    private class DefAtCursor < Crystal::Visitor
      getter found_def : Crystal::Def | Crystal::FunDef | Crystal::Macro | Nil
      getter owner : String? = nil
      getter field_owner : String?
      getter field_location : Crystal::Location?
      @namespace_stack = [] of String

      def initialize(@line : Int32, @col : Int32, @token : String)
      end

      def visit(node : Crystal::ASTNode)
        return false if @found_def || @field_location
        return false if (start = node.location) && start.line_number > @line
        return false if (finish = node.end_location) && finish.line_number < @line
        case node
        when Crystal::Call
          if Lightweight.accessor_call?(node)
            record_owner = Lightweight.record_owner(node, @namespace_stack.last?)
            node.args.each do |arg|
              next unless field = Lightweight.field_token(arg)
              name, loc = field
              next unless name == @token && loc.line_number == @line && loc.column_number == @col
              @field_owner = record_owner || @namespace_stack.last?
              @field_location = loc
              return false
            end
            if record_owner
              @namespace_stack.push(record_owner)
              node.block.try(&.accept(self))
              @namespace_stack.pop
              return false
            end
          end
        when Crystal::ClassDef, Crystal::ModuleDef
          parent_ns = @namespace_stack.last?.try { |p| TypeUtils.lexical_namespace(p) }
          base = if node.name.global?
                   node.name.to_s.lchop("::")
                 elsif parent_ns
                   "#{parent_ns}::#{node.name}"
                 else
                   node.name.to_s
                 end
          qual = if (tv = node.type_vars) && !tv.empty?
                   "#{base}(#{tv.join(", ")})"
                 else
                   base
                 end
          @namespace_stack.push(qual)
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::LibDef
          @namespace_stack.push(node.name.global? ? node.name.to_s.lchop("::") : qualify(node.name.to_s))
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::Def, Crystal::FunDef, Crystal::Macro
          loc = node.name_location || node.location
          if loc && loc.line_number == @line && @col >= loc.column_number && @col < loc.column_number + node.name.size && node.name == @token
            @found_def = node
            @owner = if node.is_a?(Crystal::Def) && (rec = node.receiver)
                       rec.to_s == "self" ? (@namespace_stack.last? || "::") : qualify(rec.to_s)
                     else
                       @namespace_stack.last? || "::"
                     end
            return false
          end
        end
        true
      end

      private def qualify(name : String) : String
        return name.lchop("::") if name.starts_with?("::")
        p = @namespace_stack.last?.try { |ns| TypeUtils.lexical_namespace(ns) }
        p ? "#{p}::#{name}" : name
      end
    end

    private def compiled_edges
      @snapshot.try(&.compiled_edges) unless has_unsaved_buffers? || @project.try(&.library_mode?)
    end

    private def call_references_for(token, column, query, &)
      compiled = compiled_edges
      if compiled && (actual = @reference_index.targets_at(compiled, Utils.uri_to_path(@file_uri), @line_number, column))
        if !token.in?("initialize", "new") && actual.all? { |id| id.name == token && !id.class_method }
          return collect_method_references(query, actual.to_set, Set{token}, compiled, nil)
        end
      end
      methods = yield
      methods ? method_references_for(methods, query, compiled, actual) : [] of LSP::Location
    end

    private def method_references_for(methods : Array(MethodInfo), query : Query, compiled = compiled_edges, actual = nil) : Array(LSP::Location)
      return [] of LSP::Location if methods.empty?

      target_keys = methods.compact_map { |method| query.reference_id(method) }.to_set
      search_names = methods.map(&.name.rchop('=')).to_set
      target_keys.to_a.each do |id|
        # The compiler's synthetic class-side new is physically authored
        # as an instance-side initialize. Explicit new methods stay distinct.
        if id.name == "initialize"
          search_names << "new"
          target_keys << id.copy_with(name: "new", class_method: true)
        end
      end

      # A clean call can select just one of several applicable overloads, or
      # several definitions across instantiations of the same authored site.
      if actual
        selected = actual.select { |id| search_names.includes?(id.name.rchop('=')) }.to_set
        unless selected.empty?
          target_keys.select! do |id|
            selected.includes?(id) || (id.name == "initialize" && selected.includes?(id.copy_with(name: "new", class_method: true)))
          end
          target_keys.concat(selected)
        end
      end
      return [] of LSP::Location if target_keys.empty?
      collect_method_references(query, target_keys, search_names, compiled, allowed_class_method_receivers(methods, query))
    end

    private def collect_method_references(query, target_keys, search_names, compiled, allowed_receivers)
      result = {} of SpanKey => LSP::Location
      # Expand after compiled overload selection so declaration and callsite
      # requests see the same contract, including all its implementations.
      contracts = false
      fields = Set({String, String}).new
      target_keys.to_a.each do |id|
        next unless id.kind.method? && id.owner != "::"
        if method = query.declaration_for(id)
          if method.origin.accessor?
            if loc = method.name_location
              query.accessors_at(method.owner, loc).each do |accessor|
                query.reference_id(accessor).try { |key| target_keys << key }
                search_names << accessor.name.rchop('=')
              end
              var_name = (method.class_method ? "@@" : "@") + method.name.rchop('=').rchop('?')
              fields << {method.owner, var_name}
            end
          elsif family = query.contract_family(method)
            contracts = true
            family.each { |m| query.reference_id(m).try { |key| target_keys << key } }
          end
        end
      end
      fields.each do |owner, var_name|
        var_references_for(var_name, 0, query, owner, backing: true).each { |loc| add_unique_location(result, loc) }
      end
      decl_spans = target_keys.map(&.name_span).uniq

      # Seed with compiled DetachedSnapshot edges when buffer & saved state are clean,
      # then supplement via cached lightweight scan so uncompiled methods, macro
      # expansions, and sibling binaries are never omitted.
      compiled_coords = Set({String, Int32, Int32}).new
      if compiled
        compiled_edges = @reference_index.edges_for_targets(target_keys, compiled)
        compiled_edges.each do |edge|
          @provenance.try { |read| read.source = :compiled_snapshot }
          next if decl_spans.any? { |d| d.file == edge.from_file && d.start_line == edge.from_span.start_line && d.start_col == edge.from_span.start_col }
          add_span(result, edge.from_span)
          compiled_coords << {edge.from_file, edge.from_span.start_line, edge.from_span.start_col}
        end
      end

      # Live lightweight verification across workspace files mentioning any target call name
      search_list = search_names.to_a
      include_super = contracts || search_names.includes?("new") || search_names.includes?("initialize")
      if !include_super && search_list.size == 1 && search_list.first.matches?(/\A[a-zA-Z_]\w*\z/)
        identifier = Regex.new("(?<![a-zA-Z0-9_])#{Regex.escape(search_list.first)}(?![a-zA-Z0-9_])")
      end
      workspace_files.each do |path, content|
        check_cancelled!
        next unless search_list.any? { |nm| content.includes?(nm) } || (include_super && content.includes?("super"))
        next if identifier && !content.matches?(identifier)
        next unless entry = @reference_index.parsed_file(path, content)

        collector = CallCandidateCollector.new(search_names, include_super, entry.lines, allowed_receivers)
        entry.ast.accept(collector)

        definitions = nil
        steps = 0
        collector.candidates.each do |cand|
          steps += 1
          check_cancelled! if (steps & 15) == 0

          next if decl_spans.any? { |d| d.file == path && d.start_line == cand.line0 && d.start_col == cand.col0 }
          next if compiled_coords.includes?({path, cand.line0, cand.col0})

          next unless line = entry.lines[cand.line0]?
          definitions ||= Definitions.new(content, Utils.parse_file_uri(File.expand_path(path)), query, @scope, path, lines: entry.lines, parsed_ast: entry.ast)
          utf16_col = PositionUtils.char_to_utf16_index(line, cand.col0)
          resolved = compiled.try { |edges| @reference_index.targets_at(edges, path, cand.line0, cand.col0) } ||
                     definitions.method_targets_at(cand.line0, utf16_col)
          if resolved.any? { |id| target_keys.includes?(id) }
            @lines_cache[path] ||= entry.lines
            add_span(result, DetachedSpan.new(path, cand.line0, cand.col0, cand.line0, cand.col0 + cand.len))
          end
        end
      end

      if @include_declaration
        decl_spans.each { |sp| add_span(result, sp) }
      end
      sort_locations(result)
    end

    private def allowed_class_method_receivers(methods : Array(MethodInfo), query : Query) : Set(String)?
      return nil unless methods.all?(&.class_method)

      owners = methods.map { |m| m.owner.partition('(').first }.reject(&.empty?)
      return nil if owners.empty? || owners.any? { |o| o == "::" || o == "Class" || Query::NON_VIRTUAL_ROOT_TYPES.includes?(o) }

      query.class_method_receiver_short_names(owners)
    end

    private record CallCandidate, line0 : Int32, col0 : Int32, len : Int32

    private class CallCandidateCollector < Crystal::Visitor
      getter candidates = [] of CallCandidate

      def initialize(
        @names : Set(String),
        @include_super : Bool,
        @lines : Array(String),
        @allowed_receivers : Set(String)? = nil,
      )
      end

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::Call
          base = node.name.rchop('=')
          if @names.includes?(node.name) || @names.includes?(base) || (@include_super && node.obj.nil? && node.name == "super")
            if allowed = @allowed_receivers
              if obj = node.obj
                obj_leaf = case obj
                           when Crystal::Path
                             obj.names.last?
                           when Crystal::Generic
                             obj.name.as?(Crystal::Path).try(&.names.last?)
                           end
                return true if obj_leaf && !allowed.includes?(obj_leaf)
              end
            end
            if loc = node.name_location || node.location
              line0 = loc.line_number - 1
              col0 = loc.column_number - 1
              len = compute_len(node.name, line0, col0)
              @candidates << CallCandidate.new(line0, col0, len)
            end
          end
        end
        true
      end

      private def compute_len(name : String, line0 : Int32, col0 : Int32) : Int32
        if name.ends_with?('=')
          if ln = @lines[line0]?
            return name.size - 1 unless col0 >= 0 && ln[col0..]?.try(&.starts_with?(name))
          end
        end
        name.size > 0 ? name.size : 1
      end
    end
  end
end

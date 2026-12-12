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
    )
      @lines_cache = {} of String => Array(String)
      @lines_cache[@file_uri.decoded_path] = @source.lines(chomp: false)
    end

    def find_all : Array(LSP::Location)
      check_cancelled!
      lines = @lines_cache[@file_uri.decoded_path]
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

      # 2. Method call after `.`
      if start_index > 0 && line[start_index - 1] == '.' && !(start_index > 1 && line[start_index - 2] == '.')
        line_prefix = line[0, start_index - 1]
        receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line_prefix)
        methods = resolve_method_targets(receiver, token, start_index - 1, query)
        return method_references_for(methods, query)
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
        if def_target = resolve_def_header_or_self_call(token, start_index, lines, query)
          return method_references_for(def_target, query)
        end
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
        root_prefix = project.root_uri.decoded_path
        root_prefix = "#{root_prefix}/" unless root_prefix.ends_with?('/')
        ridx = ref_index
        src_dir = Path[project.root_uri.decoded_path, "src"]
        if Dir.exists?(src_dir)
          Dir.glob(Path[src_dir, "**", "*.cr"]).sort.each do |path|
            next unless File.file?(path)
            content = @open_buffers[path]? || ridx.read_disk_source(path)
            files[path] = content if content
          end
        end
        project.dependencies.each do |path|
          next if files.has_key?(path)
          next unless path.starts_with?(root_prefix) && !path.starts_with?("#{root_prefix}lib/")
          next unless File.file?(path)
          content = @open_buffers[path]? || ridx.read_disk_source(path)
          files[path] = content if content
        end
      end

      cur_path = @file_uri.decoded_path
      files[cur_path] ||= @source
      @open_buffers.each do |path, src|
        files[path] = src if files.has_key?(path) || path == cur_path
      end
      files
    end

    private def has_unsaved_buffers? : Bool
      return true if @has_unsaved
      cur = @file_uri.decoded_path
      if File.file?(cur)
        disk = File.read(cur) rescue nil
        return true if disk && disk != @source
      end
      false
    end

    private def ref_index : ReferenceIndex
      @project.try(&.reference_index) || ReferenceIndex.new
    end

    # ========================================================================
    # Instance & Class Variables (@x, @@x)
    # ========================================================================

    private def var_references_for(var_name : String, start_index : Int32, query : Query) : Array(LSP::Location)
      is_cvar = Resolver.class_var_name?(var_name)
      inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename)
      owner = inference.try(&.current_type_name).try(&.partition('(').first)
      owners = owner ? collect_owner_family(owner, var_name, is_cvar, query) : nil

      decl_spans = [] of DetachedSpan
      assign_spans = [] of DetachedSpan
      use_spans = [] of DetachedSpan
      shorthand_coords = Set({String, Int32, Int32}).new

      ridx = ref_index
      workspace_files.each do |path, content|
        check_cancelled!
        next unless content.includes?(var_name)
        next unless entry = ridx.parsed_file(path, content)

        collector = VarRefCollector.new(path, var_name, is_cvar, owners, entry.lines)
        entry.ast.accept(collector)
        decl_spans.concat(collector.decls)
        assign_spans.concat(collector.assigns)
        use_spans.concat(collector.uses)
        shorthand_coords.concat(collector.shorthand_coords)
      end

      # Promote first assignment to declaration only when no explicit decl or shorthand exists
      if decl_spans.empty? && !assign_spans.empty?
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

    private def collect_owner_family(owner : String, var_name : String, is_cvar : Bool, query : Query) : Set(String)
      family = Set(String).new
      family << owner
      query.type_hierarchy_depths(owner).each_key { |anc| family << anc.partition('(').first }
      owner_is_module = query.find_type(owner).try(&.kind.module?) || false

      queue = [owner]
      while current = queue.shift?
        query.inheritance_subtypes(current).each do |sub|
          bare = sub.partition('(').first
          next if bare.empty?
          if family.add?(bare)
            queue << bare
            query.type_hierarchy_depths(bare).each_key do |anc|
              anc_bare = anc.partition('(').first
              next if anc_bare.empty? || family.includes?(anc_bare)
              next if anc_bare == "Object" || anc_bare == "Reference" || anc_bare == "Struct" || anc_bare == "Value" || anc_bare == "Class"
              anc_info = query.find_type(anc_bare)
              if anc_info && anc_info.kind.module?
                family << anc_bare
              elsif owner_is_module && anc_info && type_defines_var?(anc_info, var_name, is_cvar)
                family << anc_bare
                queue << anc_bare
              end
            end
          end
        end
      end
      family
    end

    private def type_defines_var?(info : TypeInfo, var_name : String, is_cvar : Bool) : Bool
      if is_cvar
        info.class_vars.has_key?(var_name) ||
          info.unverified_ivars.try(&.includes?(var_name)) == true ||
          info.methods.any? { |m| m.class_method && m.backing_ivar == var_name }
      else
        info.ivars.has_key?(var_name) ||
          info.shorthand_ivars.try(&.has_key?(var_name)) == true ||
          info.declared_ivars.try(&.has_key?(var_name)) == true ||
          info.unverified_ivars.try(&.includes?(var_name)) == true ||
          info.methods.any? { |m| !m.class_method && m.backing_ivar == var_name }
      end
    end

    private class VarRefCollector < Crystal::Visitor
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
        stripped = @var_name.lchop("@@").lchop('@')
        line = @lines[loc.line_number - 1]? || return false
        col0 = loc.column_number - 1
        return false if col0 < 0 || col0 >= line.size
        line[col0..].starts_with?(@var_name)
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
        cur ? owners.includes?(cur) : false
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
      path = @file_uri.decoded_path
      ridx = ref_index
      entry = ridx.parsed_file(path, @source)
      return [] of LSP::Location unless entry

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
        root = project.root_uri.decoded_path.rstrip('/') + "/"
        lib_prefix = "#{root}lib/"
        indexed_declarations.try &.each do |entry|
          if (file = entry.location.original_filename) && file.starts_with?(root) && !file.starts_with?(lib_prefix) && !files.has_key?(file)
            content = @open_buffers[file]? || ridx.read_disk_source(file)
            files[file] = content if content
          end
        end
      end
      files.each do |file, content|
        check_cancelled!
        next unless content.includes?(short_name)
        next unless parsed = ridx.parsed_file(file, content)

        parsed.ast.accept(TypeRefCollector.new(file, short_name, query, parsed.lines) do |name, span, declaration|
          if name == selected
            declarations << {span.file, span.start_line} if declaration
            add_span(result, span) if !declaration || @include_declaration
          end
        end)
      end

      if @include_declaration
        lib_prefix = @project.try { |p| "#{p.root_uri.decoded_path.rstrip('/')}/lib/" }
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

    private def resolve_def_header_or_self_call(token : String, start_index : Int32, lines : Array(String), query : Query) : Array(MethodInfo)?
      # Check if cursor sits on a `def` header declaration
      if entry = ref_index.parsed_file(@file_uri.decoded_path, @source)
        def_finder = DefAtCursor.new(@line_number + 1, start_index + 1, token)
        entry.ast.accept(def_finder)
        if found_def = def_finder.found_def
          owner = def_finder.owner || "::"
          class_method = !found_def.receiver.nil?
          def_line = (found_def.name_location || found_def.location).try(&.line_number)
          candidates = owner == "::" ? query.top_level_methods.select { |m| m.name == token } : query.methods_named(owner, token, class_method: class_method)
          matched = candidates.select do |m|
            loc = m.name_location || m.location
            loc && Utils.definition_origin(loc).try(&.line_number) == def_line
          end
          if token == "initialize" && matched.empty?
            new_cands = query.methods_named(owner, "new", class_method: true)
            matched = new_cands.select do |m|
              loc = m.name_location || m.location
              loc && Utils.definition_origin(loc).try(&.line_number) == def_line
            end
          end
          return matched unless matched.empty?
          if !candidates.empty?
            return candidates
          end
          # Fallback MethodInfo synthesized directly from AST def
          return [MethodInfo.new(
            name: token,
            owner: owner,
            args: Index.arguments_for(found_def),
            return_type: found_def.return_type.try(&.to_s),
            class_method: class_method,
            location: found_def.location,
            name_location: found_def.name_location || found_def.location,
            name_size: token.size,
          )]
        end
      end

      # Otherwise check self-call or top-level call
      if inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename)
        type_names, class_method = inference.self_types
        unless type_names.empty?
          enclosing_name = inference.current_def.try(&.name)
          found = type_names.flat_map do |type_name|
            query.dispatch_methods(type_name, token, class_method: class_method, virtual: false, enclosing_def_name: enclosing_name) { |c, _| c }
          end
          return found unless found.empty?
        end
      end

      top = query.top_level_methods.select { |m| m.name == token }
      top.empty? ? nil : top
    end

    private class DefAtCursor < Crystal::Visitor
      getter found_def : Crystal::Def? = nil
      getter owner : String? = nil
      @namespace_stack = [] of String

      def initialize(@line : Int32, @col : Int32, @token : String)
      end

      def visit(node : Crystal::ASTNode)
        return false if @found_def
        case node
        when Crystal::ClassDef, Crystal::ModuleDef
          qual = if node.name.global?
                   node.name.to_s.lchop("::")
                 elsif p = @namespace_stack.last?
                   "#{p}::#{node.name}"
                 else
                   node.name.to_s
                 end
          @namespace_stack.push(qual)
          node.body.accept(self)
          @namespace_stack.pop
          return false
        when Crystal::Def
          loc = node.name_location || node.location
          if loc && loc.line_number == @line && @col >= loc.column_number && @col < loc.column_number + node.name.size && node.name == @token
            @found_def = node
            @owner = if rec = node.receiver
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
        p = @namespace_stack.last?
        p ? "#{p}::#{name}" : name
      end
    end

    private def method_references_for(methods : Array(MethodInfo), query : Query) : Array(LSP::Location)
      return [] of LSP::Location if methods.empty?

      decl_spans = [] of DetachedSpan
      target_keys = Set({String, Int32}).new
      search_names = Set(String).new

      methods.each do |method|
        search_names << method.name.rchop('=')
        search_names << "new" if method.name == "initialize"
        loc = method.name_location || method.location
        origin = Utils.definition_origin(loc) || Utils.definition_origin(method.location)
        if origin && (file = origin.filename.as?(String))
          target_keys << {file, origin.line_number - 1}
          name_len = method.name_size > 0 ? method.name_size : method.name.size
          if sp = DetachedSpan.from_location(loc, name_len)
            decl_spans << sp
          end
        end
        # Also include underlying `location` line if different (Crystal synthesized `new` vs `initialize`)
        if raw_orig = Utils.definition_origin(method.location)
          if rfile = raw_orig.filename.as?(String)
            target_keys << {rfile, raw_orig.line_number - 1}
          end
        end
      end

      return [] of LSP::Location if target_keys.empty?

      ridx = ref_index
      result = {} of SpanKey => LSP::Location
      decl_line_keys = decl_spans.map { |d| {d.file, d.start_line} }.to_set

      # Seed with compiled DetachedSnapshot edges when buffer & saved state are clean,
      # then supplement via cached lightweight scan so uncompiled methods, macro
      # expansions, and sibling binaries are never omitted.
      compiled_coords = Set({String, Int32, Int32}).new
      use_compiled_fast_path = !has_unsaved_buffers? && !@project.try(&.library_mode?) && !@project.try(&.detached_snapshot).nil?
      if use_compiled_fast_path
        compiled_edges = ridx.edges_for_targets(target_keys, SymbolKind::Method)
        compiled_edges.each do |edge|
          next if decl_spans.any? { |d| d.file == edge.from_file && d.start_line == edge.from_span.start_line && d.start_col == edge.from_span.start_col }
          add_span(result, edge.from_span)
          compiled_coords << {edge.from_file, edge.from_span.start_line, edge.from_span.start_col}
        end
      end

      # Live lightweight verification across workspace files mentioning any target call name
      target_names = methods.map(&.name).to_set
      search_list = search_names.to_a
      allowed_receivers = allowed_class_method_receivers(methods, query)
      workspace_files.each do |path, content|
        check_cancelled!
        next unless search_list.any? { |nm| content.includes?(nm) } || (target_names.any? { |n| n == "initialize" || n == "new" } && content.includes?("super"))
        next unless entry = ridx.parsed_file(path, content)

        collector = CallCandidateCollector.new(search_names, methods.any? { |m| m.name == "new" || m.name == "initialize" }, entry.lines, allowed_receivers)
        entry.ast.accept(collector)

        file_uri = URI.parse("file://#{URI.encode_path(File.expand_path(path))}")
        steps = 0
        collector.candidates.each do |cand|
          steps += 1
          check_cancelled! if (steps & 15) == 0

          next if decl_spans.any? { |d| d.file == path && d.start_line == cand.line0 && d.start_col == cand.col0 }
          next if compiled_coords.includes?({path, cand.line0, cand.col0})

          resolved = resolve_candidate_call(content, file_uri, cand, path, query)
          if resolved.any? { |loc| target_keys.includes?({uri_decoded_path(loc.uri), loc.range.start.line}) }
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

      owners = methods.map { |m| m.owner.partition('(').first }.reject(&.empty?).uniq
      return nil if owners.empty? || owners.any? { |o| o == "::" || o == "Object" || o == "Reference" || o == "Struct" || o == "Value" || o == "Class" }

      allowed = query.class_method_receiver_short_names(owners)
      allowed.empty? ? nil : allowed
    end

    private record CallCandidate, line0 : Int32, col0 : Int32, len : Int32, operator : Bool = false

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
              @candidates << CallCandidate.new(line0, col0, len, Lightweight.binary_operator?(node.name) || node.name.starts_with?("[]"))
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

    private def uri_decoded_path(uri_str : String) : String
      URI.parse(uri_str).decoded_path
    rescue
      ""
    end

    private def resolve_candidate_call(source : String, file_uri : URI, cand : CallCandidate, path : String, query : Query) : Array(LSP::Location)
      line = @lines_cache[path]?.try(&.[cand.line0]?) || source.lines(chomp: false)[cand.line0]?
      return [] of LSP::Location unless line
      utf16_col = PositionUtils.char_to_utf16_index(line, cand.col0)
      locs, _ = Definitions.definitions_and_reason(source, file_uri, cand.line0, utf16_col, query, @scope, filename: path)
      locs || [] of LSP::Location
    end
  end
end

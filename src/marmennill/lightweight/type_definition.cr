require "lsp/server"
require "../source_mask"
require "../position_utils"
require "../utils"
require "./document_facts"
require "./type_evidence"
require "./query"
require "./resolver"
require "./occurrences"

module Marmennill::Lightweight
  class TypeDefinition
    def self.type_definitions(
      source : String,
      file_uri : URI,
      line_number : Int32,
      column_number : Int32,
      query : Query?,
      scope : Proc(Set(String))? = nil,
      *,
      filename : String? = nil,
      read_source : Proc(String, String?)? = nil,
    ) : Array(LSP::Location)?
      type_definitions_and_reason(source, file_uri, line_number, column_number, query, scope, filename: filename, read_source: read_source)[0]
    end

    def self.type_definitions_and_reason(
      source : String,
      file_uri : URI,
      line_number : Int32,
      column_number : Int32,
      query : Query?,
      scope : Proc(Set(String))? = nil,
      *,
      filename : String? = nil,
      read_source : Proc(String, String?)? = nil,
    ) : {Array(LSP::Location)?, String}
      new(source, file_uri, line_number, column_number, query, scope, filename, read_source).resolve
    end

    def initialize(
      @source : String,
      @file_uri : URI,
      @line_number : Int32,
      @column_number : Int32,
      @query : Query?,
      @scope : Proc(Set(String))? = nil,
      @filename : String? = nil,
      @read_source : Proc(String, String?)? = nil,
    )
    end

    def resolve : {Array(LSP::Location)?, String}
      lines = @source.lines(chomp: false)
      line = lines[@line_number]?
      return {nil, "no line at cursor"} unless line

      char_col = PositionUtils.utf16_to_char_index(line, @column_number)
      mask = SourceMask.new(@source)
      if mask.comment_or_string?(@line_number, char_col.clamp(0, Math.max(0, line.size - 1)))
        return {[] of LSP::Location, "comment or string literal"}
      end

      query = @query
      span = DocumentFacts.token_span(line, @column_number)

      if query && (op_result = Resolver.binary_operator_at_cursor(@source, line, @line_number, @column_number, query, mask, allow_preceding: span.nil?, filename: @filename, read_source: @read_source))
        return type_defs_for_binary_operator(op_result[0], op_result[1], query)
      end

      unless span
        if query && (lit_type = literal_type_at(char_col))
          locs = locations_for_type_names([lit_type], query, expand_aliases: true)
          return {locs || [] of LSP::Location, "literal typeDefinition"}
        end
        return {[] of LSP::Location, "no token at cursor"}
      end

      start_index, end_index = span
      token = line[start_index, end_index - start_index]?
      return {nil, "empty token"} unless token && !token.empty?
      return {nil, "missing query"} unless query

      # Method call after `.` (including constructor `Foo.new`)
      if start_index > 0 && line[start_index - 1] == '.' && !(start_index > 1 && line[start_index - 2] == '.')
        line_prefix = line[0, start_index - 1]
        receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line_prefix)
        locs = locations_for_method_return(receiver, token, start_index - 1, query)
        return {locs, locs ? "resolved method typeDefinition" : "unresolved method return"}
      end

      # `self`
      if token == "self"
        if inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, read_source: @read_source)
          type_names, _ = inference.self_types
          unless type_names.empty?
            locs = locations_for_type_names(type_names, query, namespace: inference.current_type_name, expand_aliases: true)
            return {locs, locs ? "resolved self typeDefinition" : "no self type declarations"}
          end
        end
        return {nil, "unresolved self"}
      end

      # `super`
      if token == "super"
        if method = Resolver.super_at(@source, @line_number, start_index, query, filename: @filename)
          return_type = method.return_type
          if return_type
            locs = locations_for_type_names([return_type], query, namespace: method.original_owner || method.owner, expand_aliases: true)
            return {locs, locs ? "resolved super typeDefinition" : "unresolved super return"}
          end
        end
        return {nil, "unresolved super"}
      end

      # Written type / alias / constant name (or clicked prefix of A::B::C)
      type_token = token.rchop('?')
      if Resolver.type_name?(type_token.lchop("::"))
        return resolve_type_or_constant(type_token, start_index, query)
      end

      # Literal token (`42`, `true`, `false`, `nil`, `:sym`)
      if lit_type = literal_type_for_token(token, char_col)
        locs = locations_for_type_names([lit_type], query, expand_aliases: true)
        return {locs || [] of LSP::Location, "resolved literal typeDefinition"}
      end

      # Instance var or class var
      class_var = Resolver.class_var_name?(token)
      if class_var || Resolver.instance_var_name?(token)
        if inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, read_source: @read_source)
          type_names = inference.field_types_at_cursor(token)
          if class_var
            namespace = inference.current_type_name
          else
            type_names = type_names.reject { |type| inference.type_parameter?(type) }
          end
          unless type_names.empty?
            locs = locations_for_type_names(type_names, query, namespace: namespace)
            return {locs, locs ? "resolved ivar typeDefinition" : "no ivar type declarations"}
          end
        end
        return {nil, "unresolved ivar"}
      end

      # Local, parameter, self-call, or top-level call
      if Resolver.local_name?(token)
        if inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, read_source: @read_source)
          if local_types = inference.local_at_cursor(token)
            if local_types.empty?
              return {nil, "unresolved parameter"} unless Occurrences.positional_rest_at?(inference.current_def, token, @line_number + 1, start_index + 1)
              local_types = ["::Tuple"]
            end
            locs = locations_for_type_names(local_types, query, namespace: inference.current_type_name, free_vars: inference.current_def.try(&.free_vars))
            return {locs, locs ? "resolved local typeDefinition" : "no local type declarations"}
          end
        end
        if locs = locations_for_method_return("self", token, start_index - 1, query)
          return {locs, "resolved self-call typeDefinition"}
        end
        top_types = top_level_return_types(token, query)
        if !top_types.empty?
          locs = locations_for_type_names(top_types, query, expand_aliases: true)
          return {locs, locs ? "resolved top-level call typeDefinition" : "no top-level return declarations"}
        end
        return {nil, "unresolved local or call"}
      end

      {[] of LSP::Location, "unknown symbol"}
    end

    private def resolve_type_or_constant(type_token : String, start_index : Int32, query : Query) : {Array(LSP::Location)?, String}
      inference = Inference.for(@source, @line_number + 1, start_index + 1, query, filename: @filename, read_source: @read_source)
      namespace = inference.try(&.current_type_name)
      resolved = query.resolve_type_name(type_token, namespace: namespace, free_vars: inference.try(&.current_def).try(&.free_vars))
      return {nil, "unknown type '#{type_token}'"} unless resolved

      type_info = query.find_type(resolved)
      return {nil, "missing TypeInfo '#{resolved}'"} unless type_info

      case type_info.kind
      when TypeKind::Alias
        # Resolve a written alias name to its lexical declaration.
        locs = declarations_for_exact_type(resolved, type_info, query)
        {locs, locs ? "resolved alias declaration" : "missing alias locations"}
      when TypeKind::Constant
        parents = query.parent_types_for(type_info.name)
        val_types = if !parents.empty?
                      parents
                    elsif inference
                      inference.types_for(type_token.lchop("::"))
                    else
                      [] of String
                    end
        if !val_types.empty?
          ns = type_info.name.includes?("::") ? type_info.name.rpartition("::").first : nil
          locs = locations_for_type_names(val_types, query, namespace: ns, expand_aliases: true)
          {locs, locs ? "resolved constant value typeDefinition" : "no constant type declarations"}
        else
          {nil, "unresolved constant value type"}
        end
      else
        locs = declarations_for_exact_type(resolved, type_info, query)
        {locs, locs ? "resolved type declaration" : "missing type locations"}
      end
    end

    private def locations_for_method_return(receiver : String, method_name : String, analysis_column : Int32, query : Query) : Array(LSP::Location)?
      type_names, class_method, call, inference = Resolver.receiver_call(@source, @line_number, analysis_column, receiver, query, filename: @filename, read_source: @read_source)
      method_name = Resolver.call_name(method_name, call)
      block_call = call && call.name == method_name && (call.block || call.block_arg)
      type_names = ["::"] if call && call.name == method_name && !call.obj && (call.global? || type_names.empty?)
      return nil if type_names.empty?

      if block_call && call && inference && type_names.size > 1
        types = inference.union_block_return_types(type_names, call, class_method)
        return locations_for_type_names(types, query, namespace: inference.current_type_name, expand_aliases: true)
      end

      collected = [] of String
      exact_types = class_method ? Set(String).new : Resolver.exact_receiver_types(receiver, method_name, call, inference, query)
      enclosing_name = receiver == "self" ? inference.try(&.current_def).try(&.name) : nil

      type_names.each do |type_name|
        methods = if block_call && call && inference
                    query.applicable_block_methods(type_name, call, class_method: class_method) { |arg| inference.infer_types(arg) }
                  elsif type_name == "::"
                    found = query.top_level_methods.select { |m| m.name == method_name }
                    call && inference && call.name == method_name ? inference.applicable_methods(found, type_name, call) : found
                  else
                    if call && inference && call.name == method_name && query.abstract_or_module?(type_name)
                      declarations = query.methods_named(type_name, method_name, class_method: class_method).select(&.accepts?(call))
                      if declarations.size == 1 && declarations.first.abstract_def && declarations.first.return_type.nil?
                        collect_method_return_types(collected, declarations, type_name, call, inference, query)
                        next
                      end
                    end
                    virtual = !exact_types.includes?(type_name.lchop("::"))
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
                      found = query.dispatch_methods(type_name, "#{method_name}=", class_method: class_method, virtual: virtual, enclosing_def_name: enclosing_name) { |c, _| c }
                    end
                    found
                  end

        active_call = call if call && call.name == method_name
        arm = [] of String
        collect_method_return_types(arm, methods, type_name, active_call, inference, query, include_untyped_new: true)
        return if arm.empty?
        collected |= arm
      end

      return nil if collected.empty?
      ns = inference.try(&.current_type_name)
      locations_for_type_names(collected, query, namespace: ns, expand_aliases: true)
    end

    private def collect_method_return_types(
      collected : Array(String),
      methods : Array(MethodInfo),
      receiver_type : String,
      call : Crystal::Call?,
      inference : Inference?,
      query : Query,
      *,
      include_untyped_new : Bool = false,
    ) : Nil
      methods.each do |method|
        if include_untyped_new && method.name == "new" && method.class_method && method.return_type.nil?
          collected << receiver_type unless collected.includes?(receiver_type)
          next
        end
        inferred = if call && inference
                     inference.call_site_return_types(method, call, receiver_type, @read_source, single_method: methods.size == 1)
                   else
                     [] of String
                   end
        if !inferred.empty?
          inferred.each { |type_name| collected << type_name unless collected.includes?(type_name) }
        elsif return_type = method.return_type
          ns = method.original_owner || method.owner
          TypeUtils.expand_type_names(return_type).each do |part|
            resolved_part = part == "self" ? receiver_type : query.resolve_type_name_deep(part, ns, method.free_vars, preserve_root: true)
            next if query.type_parameter?(resolved_part, ns, method.free_vars)
            collected << resolved_part unless collected.includes?(resolved_part)
          end
        end
      end
    end

    private def top_level_return_types(method_name : String, query : Query) : Array(String)
      types = [] of String
      query.top_level_methods.each do |m|
        next unless m.name == method_name && (rt = m.return_type)
        TypeUtils.expand_type_names(rt).each { |t| types << t unless types.includes?(t) }
      end
      types
    end

    private def type_defs_for_binary_operator(op_call : Resolver::OperatorCall, matches : Array({String, Array(MethodInfo)}), query : Query) : {Array(LSP::Location)?, String}
      collected = [] of String
      inference = op_call.inference
      call = op_call.index_call || Crystal::Call.new(op_call.receiver, op_call.name, [op_call.argument]).at(op_call.location)
      matches.each do |receiver_type, methods|
        collect_method_return_types(collected, methods, receiver_type, call, inference, query)
      end
      return {nil, "unresolved binary operator return"} if collected.empty?
      ns = inference.try(&.current_type_name)
      locs = locations_for_type_names(collected, query, namespace: ns, expand_aliases: true)
      {locs, locs ? "resolved operator typeDefinition" : "no operator return declarations"}
    end

    private def locations_for_type_names(
      raw_names : Array(String),
      query : Query,
      *,
      namespace : String? = nil,
      expand_aliases : Bool = true,
      free_vars : Array(String)? = nil,
    ) : Array(LSP::Location)?
      arms = [] of String
      visited_aliases = Set(String).new

      raw_names.each do |raw|
        collect_expanded_arms(raw, query, namespace, expand_aliases, visited_aliases, arms, free_vars)
      end
      return nil if arms.empty?

      non_nil = arms.reject { |t| t == "Nil" || t == "::Nil" }
      target_arms = non_nil.empty? ? arms : non_nil

      locations = [] of LSP::Location
      seen_keys = Set({String, Int32, Int32, Int32, Int32}).new
      lines_cache = {} of String => Array(String)

      target_arms.each do |arm|
        next if arm.empty? || arm == "Void" || arm == "NoReturn" || arm == "_"
        resolved = query.resolve_type_name(arm, namespace: namespace) || arm.lchop("::")
        if (type_info = query.find_type(resolved)) && !type_info.kind.constant?
          append_type_locations(resolved, type_info, query, locations, seen_keys, lines_cache)
        end
        bare = resolved.partition('(').first
        if bare != resolved && (bare_info = query.find_type(bare)) && !bare_info.kind.constant?
          append_type_locations(bare, bare_info, query, locations, seen_keys, lines_cache)
        end
      end

      locations.empty? ? nil : locations
    end

    private def collect_expanded_arms(
      raw : String,
      query : Query,
      namespace : String?,
      expand_aliases : Bool,
      visited_aliases : Set(String),
      out_arms : Array(String),
      free_vars : Array(String)? = nil,
    ) : Nil
      TypeUtils.split_top_level(raw.strip, '|').each do |part|
        item = part.strip
        next if item.empty?
        if item.ends_with?('?') && !item.starts_with?("?")
          item = item.rchop('?')
          out_arms << "Nil" unless out_arms.includes?("Nil")
        end
        item = TypeUtils.lookup_name(item).rchop(".class")
        item = item.rchop(":Module") if item.ends_with?(":Module")
        item = item.strip
        next if item.empty? || query.type_parameter?(item, namespace, free_vars)

        if expand_aliases
          resolved = query.resolve_type_name(item, namespace: namespace)
          if resolved && (info = query.find_type(resolved)) && info.kind == TypeKind::Alias && visited_aliases.add?(resolved)
            parents = query.parent_types_for(info.name)
            if !parents.empty?
              alias_ns = info.name.includes?("::") ? info.name.rpartition("::").first : nil
              parents.each do |p|
                collect_expanded_arms(p, query, alias_ns, true, visited_aliases, out_arms)
              end
              next
            end
          end
        end

        out_arms << item unless out_arms.includes?(item)
      end
    end

    private def declarations_for_exact_type(resolved : String, type_info : TypeInfo, query : Query) : Array(LSP::Location)?
      locations = [] of LSP::Location
      seen_keys = Set({String, Int32, Int32, Int32, Int32}).new
      lines_cache = {} of String => Array(String)
      append_type_locations(resolved, type_info, query, locations, seen_keys, lines_cache)
      locations.empty? ? nil : locations
    end

    private def append_type_locations(
      resolved : String,
      type_info : TypeInfo,
      query : Query,
      locations : Array(LSP::Location),
      seen_keys : Set({String, Int32, Int32, Int32, Int32}),
      lines_cache : Hash(String, Array(String)),
    ) : Nil
      name_size = resolved.partition('(').first.rpartition("::").last.size
      spans = [] of DetachedSpan
      if declarations = query.type_declarations(resolved, @scope)
        declarations.each do |entry|
          if span = DetachedSpan.from_locations(entry.name_location || entry.location, entry.name_end_location, name_size)
            spans << span
          end
        end
      end
      if span = DetachedSpan.from_location(type_info.name_location || type_info.location, name_size)
        # A scoped reopening can be reachable without the generic head
        # appearing in the scoped declaration list. Keep both full ranges.
        spans << span unless spans.includes?(span)
      end
      spans.each do |span|
        unless lines_cache.has_key?(span.file)
          source = span.file == Utils.uri_to_path(@file_uri) ? @source : @read_source.try(&.call(span.file))
          if source
            lines_cache[span.file] = source.lines
          elsif !File.file?(span.file)
            next
          end
        end
        loc = span.to_lsp_location(lines_cache)
        key = {loc.uri, loc.range.start.line, loc.range.start.character, loc.range.end.line, loc.range.end.character}
        next unless seen_keys.add?(key)
        locations << loc
      end
    end

    private def literal_type_for_token(token : String, char_col : Int32) : String?
      return "Bool" if token == "true" || token == "false"
      return "Nil" if token == "nil"
      return "Symbol" if token.starts_with?(':') && !token.starts_with?("::") && token.size > 1
      if token[0]?.try(&.ascii_number?)
        return ast_literal_type_at(char_col) || "Int32"
      end
      nil
    end

    private def literal_type_at(char_col : Int32) : String?
      ast_literal_type_at(char_col)
    end

    private def ast_literal_type_at(char_col : Int32) : String?
      parser = Crystal::Parser.new(@source)
      parser.wants_doc = false
      ast = parser.parse
      finder = LiteralFinder.new(@line_number + 1, char_col + 1)
      ast.accept(finder)
      finder.result
    rescue Crystal::SyntaxException
      nil
    end

    private class LiteralFinder < Crystal::Visitor
      getter result : String? = nil

      def initialize(@line : Int32, @col : Int32)
      end

      def visit(node : Crystal::ASTNode)
        return false if @result
        return true unless contains?(node)

        case node
        when Crystal::NumberLiteral
          if leaf_contains?(node)
            @result = Lightweight.number_kind_name(node.kind)
            return false
          end
        when Crystal::BoolLiteral
          if leaf_contains?(node)
            @result = "Bool"
            return false
          end
        when Crystal::CharLiteral
          if leaf_contains?(node)
            @result = "Char"
            return false
          end
        when Crystal::SymbolLiteral
          if leaf_contains?(node)
            @result = "Symbol"
            return false
          end
        when Crystal::NilLiteral
          if leaf_contains?(node)
            @result = "Nil"
            return false
          end
        end
        true
      end

      private def leaf_contains?(node : Crystal::ASTNode) : Bool
        s = node.location
        return false unless s
        if e = node.end_location
          return false if @line < s.line_number || @line > e.line_number
          return false if @line == s.line_number && @col < s.column_number
          return false if @line == e.line_number && @col > e.column_number
          return true
        end
        @line == s.line_number && @col >= s.column_number && @col < s.column_number + leaf_len(node)
      end

      private def leaf_len(node : Crystal::ASTNode) : Int32
        case node
        when Crystal::NumberLiteral
          node.value.size + 4
        when Crystal::BoolLiteral
          node.value ? 4 : 5
        when Crystal::NilLiteral
          3
        when Crystal::CharLiteral
          4
        when Crystal::SymbolLiteral
          node.value.size + 1
        else
          1
        end
      end

      private def contains?(node : Crystal::ASTNode) : Bool
        s = node.location
        e = node.end_location
        return true unless s
        return false if @line < s.line_number || (e && @line > e.line_number)
        return false if @line == s.line_number && @col < s.column_number
        return false if e && @line == e.line_number && @col > e.column_number
        true
      end
    end
  end
end

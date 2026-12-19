require "./hover"
require "./compiled_site_index"

module Marmennill::Lightweight
  class Query
    def implementation_methods(owner : String, name : String, class_method : Bool)
      direct_type_methods(owner, replace_overlaid: true).select do |method|
        method.name == name && method.class_method == class_method && !method.macro && !method.generated_new &&
          (!method.original_owner || method.original_owner == owner)
      end
    end

    # Includes preserve the instance side. An extension switches to the
    # class side, which is inherited by subclasses of the extender.
    def each_implementation(owner : TypeInfo, class_method : Bool, &)
      return if owner.kind.module? && class_method
      root = owner.name.partition('(').first
      extensions = implementation_extensions if owner.kind.module?
      queue = [{root, class_method}]
      seen = Set({String, Bool}).new
      while entry = queue.shift?
        name, side = entry
        next unless seen.add?(entry)
        base = name.partition('(').first
        current = owner
        if base != root
          next unless current = find_type_info(name)
          yield current, side
        end
        if !side || current.kind.class? || current.kind.struct?
          hierarchy.subtypes[base]?.try &.each do |child|
            # The shared hierarchy can retain an edge removed in an overlay.
            if type_overlaid?(child)
              next unless parent_types_for(child).any? { |parent| hierarchy_parent_base(parent, child, hierarchy.bases, alias_overlay: @overlay) == base }
            end
            queue << {child, side}
          end
        end
        extensions.try(&.[base]?).try &.each { |child| queue << {child, true} } unless side
      end
    end

    def extends_self?(owner : TypeInfo) : Bool
      root = owner.name.partition('(').first
      type_parents(owner.name, true)[0].any? do |parent|
        parent == "self" || hierarchy_parent_base(parent, owner.name, hierarchy.bases, alias_overlay: @overlay) == root
      end
    end

    private def implementation_extensions
      extensions = {} of String => Array(String)
      seen = Set(String).new
      {@overlay, @index, secondary_for_inheritance}.each do |layer|
        next unless layer
        layer.types.each do |name, type|
          next if type.extended_modules.empty?
          next unless seen.add?(name)
          type_parents(name, true)[0].each do |parent|
            base = hierarchy_parent_base(parent, name, hierarchy.bases, alias_overlay: @overlay)
            (extensions[base] ||= [] of String) << name
          end
        end
      end
      extensions
    end
  end

  class Implementation
    def self.implementations(source : String, file_uri : URI, line : Int32, column : Int32, query : Query?,
                             *, filename : String? = nil, read_source : Proc(String, String?)? = nil,
                             ast : Crystal::ASTNode? = nil, token : CursorToken? = nil,
                             receivers : Array(CompiledSiteIndex::Receiver)? = nil) : Array(LSP::Location)
      return [] of LSP::Location unless query && line >= 0 && column >= 0
      token ||= DocumentFacts.new(file_uri.to_s, source).authored_token_at(line, column)
      return [] of LSP::Location unless token && !token.role.comment_or_string? && column < token.span.end_utf16
      start = token.span.start_char
      inference = Inference.for(source, line + 1, start + 1, query, filename: filename, read_source: read_source, ast: ast)
      return [] of LSP::Location unless inference
      new(query, inference, source, file_uri, read_source).resolve(token, receivers)
    end

    @spans = Set(DetachedSpan).new
    @lines = {} of String => Array(String)
    @path : String

    def initialize(@query : Query, @inference : Inference, source : String, file_uri : URI, @read_source : Proc(String, String?)?)
      @path = Utils.uri_to_path(file_uri)
      @lines[@path] = source.lines
    end

    def resolve(token, receivers)
      name = token.text.rchop('?')
      line = token.span.line + 1
      column = token.span.start_char + 1
      if Resolver.type_name?(name)
        context = Hover::PathContext.new(line, column)
        @inference.ast.try(&.accept(context))
        namespace = context.found? ? context.namespace : @inference.current_type_name
        if resolved = @query.resolve_type_name(name, namespace, free_vars: context.free_vars)
          collect_types(resolved)
        end
      elsif (definition = @inference.current_def) && (site = MethodSite.for(definition, @path)) && site.line == line && site.column == column
        owner = @inference.current_type_name
        if receiver = definition.receiver.as?(Crystal::Path)
          owner = @query.resolve_type_name(receiver.to_s, owner)
        end
        if owner
          side = @inference.class_method_context?
          targets = @query.implementation_methods(owner, definition.name, side).select { |method| MethodSite.for(method) == site }
          collect_methods(owner, side, targets)
        end
      elsif call = Resolver.call_at(@inference, line, column)
        collect_call(call, receivers)
      end
      locations
    end

    private def canonical_type(name)
      name = TypeUtils.lookup_name(name).lchop("::")
      if target = @query.resolve_alias_target(name)
        name = @query.resolve_type_name(target[0], target[1]) || return
      end
      @query.find_type_info(name)
    end

    private def collect_types(name)
      owner = canonical_type(name) || return
      @query.each_implementation(owner, false) do |type, _|
        next if type.abstract_type || !(type.kind.class? || type.kind.struct? || type.kind.enum?)
        size = type.name.partition('(').first.rpartition("::").last.size
        @query.type_declarations(type.name).try &.each do |entry|
          if span = DetachedSpan.from_locations(entry.name_location, entry.name_end_location, size)
            @spans << span
          end
        end
      end
    end

    private def collect_call(call, receivers)
      return if call.global? || call.name == "initialize"
      obj = call.obj
      if !obj || obj.as?(Crystal::Var).try(&.name) == "self"
        if owner = @inference.current_type_name
          collect_receiver(owner, @inference.class_method_context?, call)
        end
      elsif obj.is_a?(Crystal::Var) && (declared = parameter_type(obj.name))
        # A compiled body may be specialized for just one caller. Navigation
        # from a restricted parameter covers the entire declared contract.
        collect_receiver(declared.rchop(".class"), declared.ends_with?(".class"), call)
      elsif receivers && !receivers.empty?
        receivers.each { |receiver| collect_receiver(receiver.name, receiver.class_method, call) }
      else
        types, side = TypeUtils.dispatch_receiver(@inference.receiver_types(obj), @inference.class_receiver?(obj.single_expression))
        types.each { |type| collect_receiver(type, side, call) }
      end
    end

    private def parameter_type(name)
      definition = @inference.current_def || return
      restriction = definition.args.find(&.name.==(name)).try(&.restriction) || return
      @query.resolve_type_name(restriction.to_s, @inference.current_type_name, free_vars: definition.free_vars)
    end

    private def collect_receiver(name, side, call)
      owner = canonical_type(name) || return
      return if (side || !call.obj) && @query.callable_macros(owner.name, call)
      targets = @query.methods_named(owner.name, call.name, class_method: side).select(&.accepts?(call))
      if side && owner.kind.module? && @query.extends_self?(owner)
        targets = targets.reject(&.class_method)
        side = false
      end
      collect_methods(owner.name, side, targets, call)
    end

    private def collect_methods(owner, side, targets, call = nil)
      targets = targets.reject { |method| method.generated_new || method.macro || method.name == "initialize" }
      return if targets.empty?
      type = @query.find_type_info(owner) || return
      @query.each_implementation(type, side) do |child, on_class|
        @query.implementation_methods(child.name, targets.first.name, on_class).each do |candidate|
          next if candidate.abstract_def || (call && !candidate.accepts?(call))
          next unless targets.any? { |target| compatible?(candidate, target) }
          if span = @query.reference_id(candidate).try(&.name_span)
            @spans << span
          end
        end
      end
    end

    private def compatible?(candidate, target)
      return false if candidate.name_location == target.name_location || candidate.yields != target.yields
      min, max = arity(candidate)
      required, limit = arity(target)
      min <= limit && required <= max
    end

    private def arity(method)
      min = max = 0
      method.args.each do |arg|
        return {min, arg.name.empty? ? max : Int32::MAX} if arg.splat
        min += 1 unless arg.optional
        max += 1
      end
      {min, max}
    end

    private def locations
      @spans.to_a.sort_by! { |s| {s.file, s.start_line, s.start_col, s.end_line, s.end_col} }.compact_map do |span|
        unless @lines.has_key?(span.file)
          if source = @read_source.try(&.call(span.file))
            @lines[span.file] = source.lines
          elsif !File.file?(span.file)
            next
          end
        end
        span.to_lsp_location(@lines)
      end
    end
  end
end

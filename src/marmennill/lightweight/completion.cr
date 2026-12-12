require "lsp/server"
require "../broken_source_fixer"
require "../completion_context"
require "../source_mask"
require "./inference"
require "./compiled_site_index"
require "./query"
require "./resolver"

module Marmennill::Lightweight
  class Completion
    def self.complete(source : String, line_number : Int32, context : Marmennill::CompletionContext, query : Query) : Array(LSP::CompletionItem)?
      complete_and_reason(source, line_number, context, query)[0]
    end

    def self.diagnose(source : String, line_number : Int32, context : Marmennill::CompletionContext, query : Query) : String
      complete_and_reason(source, line_number, context, query)[1]
    end

    # Computes the completion items and their miss reason in a single pass,
    # so that workspace logging does not double the cost of a miss.
    def self.complete_and_reason(source : String, line_number : Int32, context : Marmennill::CompletionContext, query : Query, *, filename : String? = nil, ast : Crystal::ASTNode? = nil, compiled : CompiledSiteIndex::Context? = nil) : {Array(LSP::CompletionItem)?, String}
      new(source, line_number, context, query, filename, ast, compiled).complete_or_reason
    end

    def initialize(@source : String, @line_number : Int32, @context : Marmennill::CompletionContext, @query : Query, @filename : String? = nil, @parsed_ast : Crystal::ASTNode? = nil, @compiled : CompiledSiteIndex::Context? = nil)
    end

    def complete_or_reason : {Array(LSP::CompletionItem)?, String}
      if SourceMask.new(@source).comment_or_string?(@line_number, @context.analysis_column)
        return {nil, "cursor inside comment or string"}
      end

      case @context.trigger_character
      when "."
        items = complete_methods
        if items
          {items, items.empty? ? "no matching lightweight methods for receiver '#{receiver_expression}'" : "resolved"}
        else
          {nil, "could not resolve method receiver '#{receiver_expression}'"}
        end
      else
        items = complete_context_items
        if items
          {items, items.empty? ? "no matching context completions" : "resolved"}
        else
          {nil, "could not build context completions"}
        end
      end
    end

    private def complete_methods : Array(LSP::CompletionItem)?
      if compiled = @compiled
        items = [] of LSP::CompletionItem
        seen = Set({String, MethodInfo::Signature}).new
        ranks = method_ranks(compiled.receivers.map(&.name))
        resolved = false
        compiled.receivers.each do |receiver|
          next unless @query.find_type_info(receiver.name)
          resolved = true
          methods = @query.methods_for(receiver.name, class_method: receiver.class_method, include_macros: true)
          if !receiver.exact && Query.subtype_fallback_type?(receiver.name)
            methods = methods + @query.subtype_methods_for(receiver.name, class_method: receiver.class_method, include_macros: true)
          end
          methods.each do |method|
            next unless method.name.starts_with?(@context.typed_fragment)
            next unless seen.add?({method.owner, method.signature_key})
            items << method_completion_item(method, hierarchy_rank: ranks[method.owner]?)
          end
        end
        return items if resolved
      end
      receiver = receiver_expression

      type_names, class_method = Resolver.receiver_call(@source, @line_number, @context.analysis_column, receiver, @query, filename: @filename, ast: @parsed_ast)
      return if type_names.empty?

      items = [] of LSP::CompletionItem
      seen = Set({String, MethodInfo::Signature}).new
      # One BFS per receiver type, then per-method hash lookups: ranking
      # per method with its own BFS made completion O(methods × scan).
      effective_types = class_method ? type_names : type_names.map { |t| @query.unique_concrete_subclass(t) || t }.uniq
      ranks = method_ranks(effective_types)

      effective_types.each do |type_name|
        methods = @query.methods_for(type_name, class_method: class_method)
        if Marmennill::Lightweight::Query.subtype_fallback_type?(type_name)
          # Hierarchy roots list the full surface of their subtypes so
          # `node.`-style completions on compiler AST bases offer the
          # accessors the base itself does not declare.
          methods = methods + @query.subtype_methods_for(type_name, class_method: class_method, include_macros: false)
        end
        methods.each do |method|
          next unless seen.add?({method.owner, method.signature_key})
          items << method_completion_item(method, hierarchy_rank: ranks[method.owner]?)
        end
      end

      items
    end

    private def complete_context_items : Array(LSP::CompletionItem)?
      fragment = current_fragment
      items = [] of LSP::CompletionItem
      seen = Set(String).new

      if @context.trigger_character == "@"
        return complete_fields(fragment)
      end

      if @context.trigger_character == ":" || fragment[0]?.try(&.ascii_uppercase?)
        if @context.trigger_character == ":"
          # The fixer may have appended a placeholder name after the `::`;
          # the user has not typed it, so match as if the fragment were empty.
          fragment = "" if fragment == "Placeholder"
          receiver = Resolver.receiver_from_prefix(@context.analysis_prefix).rchop("::")
          verified = @compiled.try(&.receivers.map(&.name).uniq)
          resolved = @query.find_type(receiver) || @query.resolve_type_name(receiver, namespace: nil)
          if verified && !verified.empty?
            verified.each do |owner|
              pending = @query.subtypes_for(owner)
              until pending.empty?
                name = pending.pop
                next unless seen.add?(name)
                pending.concat(@query.subtypes_for(name))
                relative = name.lchop("#{owner}::")
                next unless relative.starts_with?(fragment)
                if type = @query.find_type(name)
                  items << type_completion_item(type, scoped: true, relative: relative)
                end
              end
            end
            return items
          end
          if resolved
            resolved_name = resolved.is_a?(String) ? resolved : resolved.name
            @query.subtypes_for(resolved_name).each do |type_name|
              short_name = type_name.split("::").last
              next unless short_name.starts_with?(fragment)
              next if seen.includes?(type_name)
              seen << type_name
              if type = @query.find_type(type_name)
                items << type_completion_item(type, scoped: true)
              else
                # Enum members and other constants are subtypes without
                # their own TypeInfo: offer a plain constant item.
                items << LSP::CompletionItem.new(
                  label: short_name,
                  kind: LSP::CompletionItemKind::EnumMember,
                  detail: resolved_name,
                  insert_text: short_name,
                )
              end
            end
            return items
          end
        end

        @query.all_types.each do |type|
          next unless type.name.split("::").last.starts_with?(fragment) || type.name.starts_with?(fragment)
          next if seen.includes?(type.name)
          seen << type.name
          items << type_completion_item(type)
        end
        return items
      end

      inference = Inference.for(@source, @line_number + 1, @context.analysis_column + 1, @query, filename: @filename, ast: @parsed_ast, eager_args: true)

      if compiled = @compiled
        compiled.locals.each do |name, types|
          next unless name.starts_with?(fragment) && seen.add?(name)
          items << variable_completion_item(name, detail: "#{name} : #{types.join(" | ")}")
        end
      end

      if fragment.empty? || "self".starts_with?(fragment)
        items << variable_completion_item("self", kind: LSP::CompletionItemKind::Variable, detail: self_completion_detail(inference), insert_text: "self")
        seen << "self"
      end

      if inference
        inference.local_types.each do |name, type_names|
          next unless name.starts_with?(fragment)
          next if seen.includes?(name)
          seen << name
          items << variable_completion_item(name, detail: "#{name} : #{type_names.uniq.join(" | ")}")
        end
      end

      # A bare identifier in a def body can also be a self-call.
      owners = @compiled.try(&.owners) || [] of CompiledSiteIndex::Receiver
      if owners.empty? && inference && (current = inference.current_type_name)
        owners = [CompiledSiteIndex::Receiver.new(current, inference.class_method_context?, true)]
      end
      ranks = method_ranks(owners.map(&.name))
      owners.each do |owner|
        @query.methods_for(owner.name, class_method: owner.class_method, include_macros: !@compiled.nil?).each do |method|
          next unless method.name.starts_with?(fragment)
          args_signature = method.args.map { |arg| "#{arg.name}:#{arg.restriction}" }.join(",")
          key = "#{method.owner}:#{method.class_method}:#{method.name}(#{args_signature})"
          next unless seen.add?(key)
          items << method_completion_item(method, hierarchy_rank: ranks[method.owner]?)
        end
      end

      @query.top_level_methods.each do |method|
        next unless method.name.starts_with?(fragment)
        next if seen.includes?(method.name)
        seen << method.name
        items << method_completion_item(method)
      end

      items
    end

    private def receiver_expression : String
      # The receiver may span lines: walk back over the whole source when
      # the single-line receiver suggests a block closer or a continuation
      # (see Resolver.receiver_from_line_prefix).
      Resolver.receiver_from_line_prefix(@source, @line_number, @context.analysis_prefix)
    end

    private def method_completion_item(method : MethodInfo, *, hierarchy_rank : Int32? = nil) : LSP::CompletionItem
      LSP::CompletionItem.new(
        label: format_method(method),
        insert_text: method.name,
        filter_text: method.name,
        detail: format_method(method, include_owner: true),
        kind: method.class_method ? LSP::CompletionItemKind::Function : LSP::CompletionItemKind::Method,
        # Closest-type-first: the hierarchy rank (0 = the receiver's own
        # methods) dominates, alphabetical order within the same rank.
        sort_text: hierarchy_rank ? "#{hierarchy_rank.to_s.rjust(3, '0')}:#{method.name}" : method.name,
        text_edit: LSP::TextEdit.new(
          range: @context.completion_range(@line_number),
          new_text: method.name,
        ),
        documentation: method.doc.try { |doc|
          LSP::MarkupContent.new(
            kind: LSP::MarkupKind::MarkDown,
            value: doc,
          )
        },
      )
    end

    # Owner ranks across the receiver types (min distance): own methods
    # rank 0, direct parents 1, and so on; owners that are not ancestors
    # (e.g. subtype-fallback surfaces) stay unranked so they keep the
    # plain-name sort_text and sort after the ranked hierarchy.
    private def method_ranks(type_names : Array(String)) : Hash(String, Int32)
      ranks = {} of String => Int32
      type_names.each do |type_name|
        @query.type_hierarchy_depths(type_name).each do |owner, depth|
          if (existing = ranks[owner]?).nil? || depth < existing
            ranks[owner] = depth
          end
        end
      end
      ranks
    end

    private def variable_completion_item(name : String, *, kind = LSP::CompletionItemKind::Variable, detail : String? = nil, insert_text : String = name) : LSP::CompletionItem
      LSP::CompletionItem.new(
        label: detail || name,
        insert_text: insert_text,
        filter_text: name,
        detail: detail,
        kind: kind,
        sort_text: name,
        text_edit: LSP::TextEdit.new(
          range: @context.completion_range(@line_number, include_suffix: !@compiled.nil?),
          new_text: insert_text,
        ),
      )
    end

    private def type_completion_item(type : TypeInfo, *, scoped : Bool = false, relative : String? = nil) : LSP::CompletionItem
      insert = relative || (scoped ? type.name.split("::").last : type.name)
      LSP::CompletionItem.new(
        label: type.name,
        insert_text: insert,
        filter_text: insert,
        detail: type.kind.to_s,
        kind: type_completion_kind(type.kind),
        sort_text: insert,
        text_edit: LSP::TextEdit.new(
          range: @context.completion_range(@line_number),
          new_text: insert,
        ),
        documentation: type.doc.try { |doc|
          LSP::MarkupContent.new(
            kind: LSP::MarkupKind::MarkDown,
            value: doc,
          )
        },
      )
    end

    private def self_completion_detail(inference : Inference?) : String?
      return unless inference

      type_names, class_method = inference.self_types
      return if type_names.empty?

      class_method ? "self : #{type_names.uniq.join(" | ")}.class" : "self : #{type_names.uniq.join(" | ")}"
    end

    private def complete_fields(raw_fragment : String) : Array(LSP::CompletionItem)
      class_var_only = raw_fragment.starts_with?("@@")
      fragment = raw_fragment.lchop('@').lchop('@')
      if (compiled = @compiled) && !compiled.owners.empty?
        fields = {} of String => Array(String)
        compiled.owners.each do |owner|
          {false, true}.each do |class_var|
            next if !class_var && (class_var_only || owner.class_method)
            @query.visible_fields_for(owner.name, class_var: class_var).each do |name, types|
              (fields[name] ||= [] of String).concat(types).uniq!
            end
          end
        end
        return field_items(fields, fragment, !class_var_only)
      end
      inference = Inference.for(@source, @line_number + 1, @context.analysis_column + 1, @query, filename: @filename, ast: @parsed_ast)
      unless inference
        lines = @source.lines(chomp: false)
        line = lines[@line_number]? || return [] of LSP::CompletionItem
        prefix = lines.first(@line_number).join + line[0...@context.replace_start] + (class_var_only ? "@@placeholder" : "@placeholder")
        fixed_prefix = Marmennill::BrokenSourceFixer.fix(prefix, cursor_line: @line_number)
        inference = Inference.for(fixed_prefix, @line_number + 1, @context.analysis_column + 1, @query, filename: @filename)
      end
      return [] of LSP::CompletionItem unless inference

      include_ivars = !class_var_only && !inference.class_method_context?
      owner = inference.current_type_name
      if path = inference.current_def.try(&.receiver).as?(Crystal::Path)
        owner = @query.resolve_type_name(path.to_s, namespace: owner) || path.to_s.lchop("::")
      end

      fields = {} of String => Array(String)
      if owner
        fields.merge!(@query.visible_fields_for(owner, class_var: false)) if include_ivars
        fields.merge!(@query.visible_fields_for(owner, class_var: true))
      end
      if owner == inference.current_type_name
        if include_ivars
          inference.instance_var_types.each do |name, types|
            fields[name] = types unless types.empty? && fields.has_key?(name)
          end
        end
        inference.class_var_types.each do |name, types|
          fields[name] = types unless types.empty? && fields.has_key?(name)
        end
      end

      field_items(fields, fragment, include_ivars)
    end

    private def field_items(fields, fragment, include_ivars)
      fields.compact_map do |name, types|
        next unless name.starts_with?("@@") || include_ivars
        next unless name.lchop('@').lchop('@').starts_with?(fragment)
        normalized = types.flat_map { |type| TypeUtils.expand_type_names(type) }.map(&.lchop("::")).uniq
        detail = normalized.empty? ? name : "#{name} : #{normalized.join(" | ")}"
        variable_completion_item(name, kind: LSP::CompletionItemKind::Field, detail: detail, insert_text: name)
      end
    end

    private def current_fragment : String
      return @context.typed_fragment if @compiled
      line = @source.lines(chomp: false)[@line_number]? || ""
      line[@context.replace_start...@context.replace_end]? || ""
    end

    private def format_method(method : MethodInfo, *, include_owner = false) : String
      args = method.args.map do |arg|
        prefix = arg.splat ? "*" : ""
        label = arg.external_name ? "#{arg.external_name} #{arg.name}" : arg.name
        if restriction = arg.restriction
          "#{prefix}#{label} : #{restriction}"
        else
          "#{prefix}#{label}"
        end
      end
      if method.yields
        args << (method.block_restriction.try { |type| "& : #{type}" } || "&")
      end

      signature = String.build do |str|
        if include_owner
          str << (method.original_owner || method.owner)
          str << (method.class_method ? "." : "#")
        end

        str << method.name
        str << "(#{args.join(", ")})"
        str << " : #{method.return_type}" if method.return_type
      end

      signature
    end

    private def type_completion_kind(kind : TypeKind)
      case kind
      when .class?
        LSP::CompletionItemKind::Class
      when .module?
        LSP::CompletionItemKind::Module
      when .struct?
        LSP::CompletionItemKind::Struct
      when .enum?
        LSP::CompletionItemKind::Enum
      else
        LSP::CompletionItemKind::Class
      end
    end
  end
end

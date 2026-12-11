require "uri"
require "./document_facts"
require "./type_evidence"
require "./definitions"
require "./hover"

module Marmennill::Lightweight
  # Unified cursor resolution seam shared by Hover, Definitions, and Phase 2
  # TypeDefinition / References.
  class Resolution
    getter facts : DocumentFacts

    def initialize(
      @source : String,
      @file_uri : URI,
      @query : Query?,
      @scope : Proc(Set(String))? = nil,
      @filename : String? = nil,
      document_facts : DocumentFacts? = nil,
    )
      @facts = document_facts || DocumentFacts.new(@file_uri.to_s, @source)
    end

    def resolve_cursor(line_number : Int32, utf16_column : Int32) : ResolvedSymbol?
      token = @facts.token_at(line_number, utf16_column)
      return nil unless token
      return nil if token.role == CursorRole::CommentOrString

      if prefix = token.path_prefix
        return resolve_type_token(prefix.prefix, token.span.start_char, line_number, token.role)
      end

      text = token.text
      start_char = token.span.start_char

      if token.role == CursorRole::Call
        return resolve_method_call(line_number, start_char, text)
      end

      if text == "self"
        return resolve_self(line_number, start_char)
      end

      type_candidate = text.rchop('?')
      if Resolver.type_name?(type_candidate.lchop("::"))
        return resolve_type_token(type_candidate, start_char, line_number, token.role)
      end

      if Resolver.instance_var_name?(text) || Resolver.class_var_name?(text)
        return resolve_var_token(text, line_number, start_char)
      end

      if Resolver.local_name?(text)
        return resolve_local_or_self_call(text, line_number, start_char)
      end

      nil
    end

    private def resolve_type_token(type_name : String, start_char : Int32, line_number : Int32, role : CursorRole) : ResolvedSymbol?
      query = @query
      return nil unless query

      inference = Inference.for(@source, line_number + 1, start_char + 1, query, filename: @filename)
      namespace = inference.try(&.current_type_name)
      resolved = query.resolve_type_name(type_name, namespace: namespace) || return nil
      type_info = query.find_type(resolved) || return nil

      spans = type_declaration_spans(resolved, type_info, query)
      kind = case type_info.kind
             when TypeKind::Module   then SymbolKind::Module
             when TypeKind::Alias    then SymbolKind::Alias
             when TypeKind::Constant then SymbolKind::Constant
             else                         SymbolKind::Type
             end

      arms = if kind == SymbolKind::Alias
               parents = query.parent_types_for(type_info.name)
               parents.empty? ? [type_info.name] : parents
             else
               [type_info.name]
             end

      evidence = TypeEvidence.from_type_names(
        arms,
        provenance: EvidenceProvenance::DeclarationContract,
        alias_name: kind == SymbolKind::Alias ? type_info.name : nil,
        module_type: kind == SymbolKind::Module,
      )

      ResolvedSymbol.new(
        symbol_id: DetachedSymbolId.new(kind: kind, owner: enclosing_owner(type_info.name), name: short_name(type_info.name)),
        role: role,
        targets: spans,
        value_type: evidence,
        selected_declaration: !spans.empty?,
        provenance: EvidenceProvenance::DeclarationContract,
        receiver_exact: true,
        doc: type_info.doc,
      )
    end

    private def resolve_method_call(line_number : Int32, start_char : Int32, method_name : String) : ResolvedSymbol?
      query = @query
      return nil unless query

      line = @facts.lines[line_number]? || return nil
      line_prefix = line[0, start_char - 1]
      receiver = Resolver.receiver_from_line_prefix(@source, line_number, line_prefix)
      type_names, class_method, call, inference = Resolver.receiver_call(@source, line_number, start_char - 1, receiver, query, filename: @filename)
      return nil if type_names.empty?

      exact_types = class_method ? Set(String).new : Resolver.exact_receiver_types(receiver, method_name, call, inference, query)
      enclosing_name = receiver == "self" ? inference.try(&.current_def.try(&.name)) : nil
      matches = [] of MethodInfo
      return_arms = [] of String
      provenance = EvidenceProvenance::DeclarationContract
      any_virtual = false

      type_names.each do |type_name|
        virtual = !exact_types.includes?(type_name)
        any_virtual ||= virtual
        found = query.dispatch_methods(
          type_name,
          method_name,
          class_method: class_method,
          virtual: virtual,
          enclosing_def_name: enclosing_name,
        ) do |candidates, owner|
          call && inference && call.name == method_name ? inference.applicable_methods(candidates, owner, call) : candidates
        end
        found.each do |method|
          matches << method unless matches.includes?(method)
          body_hit = call && inference ? inference.method_return_types(method, call, type_name) : nil
          if body_hit && !body_hit.empty?
            provenance = EvidenceProvenance::CompiledBody if @query.try(&.summary?)
            body_hit.each { |t| return_arms << t unless return_arms.includes?(t) }
          elsif rt = method.return_type
            return_arms << rt unless return_arms.includes?(rt)
          end
        end
      end

      return nil if matches.empty?

      primary = matches.first
      spans = matches.compact_map do |method|
        loc = method.name_location || method.location
        DetachedSpan.from_location(loc, method.name_size > 0 ? method.name_size : method.name.size)
      end

      value_type = return_arms.empty? ? nil : TypeEvidence.from_type_names(return_arms, provenance: provenance)
      ResolvedSymbol.new(
        symbol_id: DetachedSymbolId.new(
          kind: primary.macro ? SymbolKind::Macro : SymbolKind::Method,
          owner: primary.owner,
          name: primary.name,
          class_method: primary.class_method,
          file: spans.first?.try(&.file) || "",
          line: spans.first?.try(&.start_line) || 0,
        ),
        role: CursorRole::Call,
        targets: spans,
        value_type: value_type,
        selected_declaration: true,
        provenance: provenance,
        receiver_exact: !any_virtual,
        doc: primary.doc,
      )
    end

    private def resolve_var_token(name : String, line_number : Int32, start_char : Int32) : ResolvedSymbol?
      is_cvar = Resolver.class_var_name?(name)
      kind = is_cvar ? SymbolKind::ClassVar : SymbolKind::InstanceVar
      inference = @query.try { |q| Inference.for(@source, line_number + 1, start_char + 1, q, filename: @filename) }
      owner = inference.try(&.current_type_name) || ""
      raw_types = if inference
                    is_cvar ? inference.types_for_class_var(name) : inference.types_for_instance_var(name)
                  else
                    [] of String
                  end

      provenance = if !raw_types.empty?
                     @query.try(&.summary?) ? EvidenceProvenance::CompiledBody : EvidenceProvenance::DeclarationContract
                   else
                     EvidenceProvenance::Unknown
                   end

      ResolvedSymbol.new(
        symbol_id: DetachedSymbolId.new(kind: kind, owner: owner, name: name),
        role: CursorRole::Read,
        targets: [] of DetachedSpan,
        value_type: raw_types.empty? ? nil : TypeEvidence.from_type_names(raw_types, provenance: provenance),
        selected_declaration: true,
        provenance: provenance,
      )
    end

    private def resolve_local_or_self_call(name : String, line_number : Int32, start_char : Int32) : ResolvedSymbol?
      if query = @query
        if inference = Inference.for(@source, line_number + 1, start_char + 1, query, filename: @filename)
          types = inference.types_for(name, at_cursor: true)
          if !types.empty?
            provenance = if inference.from_caller_witness?(name)
                           EvidenceProvenance::CallerWitness
                         elsif query.summary?
                           EvidenceProvenance::CompiledBody
                         else
                           EvidenceProvenance::LocalFlow
                         end
            return ResolvedSymbol.new(
              symbol_id: DetachedSymbolId.new(kind: SymbolKind::Local, owner: inference.current_type_name || "", name: name),
              role: CursorRole::Read,
              targets: [] of DetachedSpan,
              value_type: TypeEvidence.from_type_names(types, provenance: provenance),
              selected_declaration: true,
              provenance: provenance,
            )
          end
        end
      end
      nil
    end

    private def resolve_self(line_number : Int32, start_char : Int32) : ResolvedSymbol?
      query = @query || return nil
      inference = Inference.for(@source, line_number + 1, start_char + 1, query, filename: @filename) || return nil
      type_names, class_method = inference.self_types
      return nil if type_names.empty?

      names = class_method ? type_names.map { |t| "#{t}.class" } : type_names
      evidence = TypeEvidence.from_type_names(names, provenance: EvidenceProvenance::DeclarationContract)
      ResolvedSymbol.new(
        symbol_id: DetachedSymbolId.new(kind: SymbolKind::Type, owner: type_names.first, name: "self", class_method: class_method),
        role: CursorRole::Read,
        targets: [] of DetachedSpan,
        value_type: evidence,
        selected_declaration: true,
        provenance: EvidenceProvenance::DeclarationContract,
      )
    end

    private def type_declaration_spans(resolved : String, type_info : TypeInfo, query : Query) : Array(DetachedSpan)
      name_size = resolved.partition('(').first.rpartition("::").last.size
      if declarations = query.type_declarations(resolved, @scope)
        spans = declarations.compact_map do |entry|
          DetachedSpan.from_locations(entry.name_location || entry.location, entry.name_end_location, name_size)
        end
        return spans unless spans.empty?
      end
      if span = DetachedSpan.from_location(type_info.name_location || type_info.location, name_size)
        return [span]
      end
      [] of DetachedSpan
    end

    private def enclosing_owner(full_name : String) : String
      full_name.includes?("::") ? full_name.rpartition("::").first : "::"
    end

    private def short_name(full_name : String) : String
      full_name.partition('(').first.rpartition("::").last
    end
  end
end

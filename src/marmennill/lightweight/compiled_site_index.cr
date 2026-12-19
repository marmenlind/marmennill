require "./detached_snapshot"
require "./hover_format"

module Marmennill::Lightweight
  # The only compiler-facing part is Extractor. All coordinates in these
  # tables are half-open UTF-16, computed once from the consumed source.
  class CompiledSiteIndex
    enum Role
      Def
      Macro
      Call
      Path
      Var
      InstanceVar
      ClassVar
      Expression
      Require
      Union
      Expansion
      Parameter
    end

    record Span, file_id : UInt32, start_line : UInt32, start_col : UInt32, end_line : UInt32, end_col : UInt32 do
      def range
        LSP::Range.new(start: LSP::Position.new(line: start_line.to_i, character: start_col.to_i),
          end: LSP::Position.new(line: end_line.to_i, character: end_col.to_i))
      end

      def contains?(line, col)
        {start_line, start_col} <= {line, col} && {line, col} < {end_line, end_col}
      end
    end

    # Zero is the absent string/type. An empty array of targets, in
    # contrast to nil, is an authoritative negative answer.
    record TypeFact, spelling : UInt32, doc : UInt32, declarations : Array(Span), written_alias : Bool
    record VariantData(T), role : Role, name : UInt32, type_id : UInt32,
      owner : UInt32, class_method : Bool, signature : UInt32, parameters : UInt32,
      substitution : UInt32, receiver : UInt32, receiver_exact : Bool,
      macro_origin : Span?, expanded : UInt32, doc : UInt32,
      definitions : T?
    alias Variant = VariantData(Array(Span))
    record Site, span : Span, offset : UInt32, count : UInt32
    record Binding, name : UInt32, type_id : UInt32, declaration : Span
    record Scope, span : Span, owner : UInt32, class_method : Bool, bindings : Array(Binding)

    record Receiver, name : String, class_method : Bool, exact : Bool
    record Context, receivers : Array(Receiver), locals : Hash(String, Array(String)), owners : Array(Receiver)

    # A request owns its aggregate. No mutable view into a published
    # variant slice, target list or scope escapes the index.
    record Match, span : Span, variants : Array(Variant), type_names : Array(String),
      definitions : Array(LSP::Location)?, type_definitions : Array(LSP::Location)? do
      def ambiguous?
        variants.map(&.type_id).uniq.size > 1 || variants.map(&.definitions).uniq.size > 1
      end
    end

    def initialize(@strings = {} of UInt32 => String, @files = {} of String => UInt32,
                   @types = [] of TypeFact, @sites = {} of UInt32 => Array(Site),
                   @variants = [] of Variant, @scopes = {} of UInt32 => Array(Scope))
    end

    def size
      @sites.sum { |_, sites| sites.size }
    end

    def variant_count
      @variants.size
    end

    def string(id : UInt32)
      @strings[id]?
    end

    private def type_names(id)
      return [] of String if id.zero?
      TypeUtils.expand_type_names(@strings[@types[id - 1].spelling])
    end

    def variant_types(variant : Variant)
      type_names(variant.type_id)
    end

    private def locations(spans)
      spans.uniq.map do |span|
        LSP::Location.new(uri: Utils.path_to_uri(@strings[span.file_id]), range: span.range)
      end
    end

    # Most lookups are exact name/prefix spans. Only tokens on this
    # line need be examined for punctuation and require-string anchors.
    def lookup(file : String, line : Int32, col : Int32, token : CursorToken? = nil) : Match?
      return if line < 0 || col < 0
      return unless id = @files[file]?
      return unless sites = @sites[id]?
      i = sites.bsearch_index { |site| site.span.start_line >= line } || return
      selected = nil
      while (site = sites[i]?) && site.span.start_line == line
        span = site.span
        if token && span.start_col == token.span.start_utf16 && span.end_col == token.span.end_utf16
          selected = site
          break
        end
        break if span.start_col > col
        if span.contains?(line, col)
          selected = site if !selected || span.end_col <= selected.span.end_col
        end
        i += 1
      end
      return unless selected
      variants = @variants[selected.offset, selected.count].map { |v| v.copy_with(definitions: v.definitions.try(&.dup)) }
      # Do not let a containing expression or expansion swallow an
      # unrelated authored name (for instance a raw macro argument).
      if token
        variants.select! do |v|
          v.role.require? || (v.role.union? && token.text == "|") ||
            (selected.span.start_col == token.span.start_utf16 &&
              (selected.span.end_col == token.span.end_utf16 || token.text.rchop('?') == string(v.name)))
        end
      end
      return if variants.empty?
      defs = variants.compact_map(&.definitions)
      types = variants.map(&.type_id).reject(&.zero?).uniq
      names = types.flat_map { |type| type_names(type) }.uniq
      # Treat a Nil-only specialization like a Nil arm in a union.
      if types.size > 1
        types.reject! { |type| @strings[@types[type - 1].spelling] == "Nil" }
      end
      decls = types.flat_map { |type| @types[type - 1].declarations }
      Match.new(selected.span, variants, names, defs.empty? ? nil : locations(defs.flatten),
        types.empty? ? nil : locations(decls))
    end

    def hover(match : Match) : LSP::Hover?
      names = match.type_names
      aggregate_call = names.size > 1 && match.variants.size > 1
      entries = [] of {String?, String}
      docs = [] of String
      match.variants.each do |variant|
        name = string(variant.name)
        signature = string(variant.signature)
        # Written aliases have separate type and value position rules in Hover.
        return if variant.role.path? && !variant.type_id.zero? && @types[variant.type_id - 1].written_alias
        if variant.role.def? || variant.role.macro?
          if signature
            owner = string(variant.owner)
            entries << {owner && owner != "::" ? owner : nil, signature}
          end
        elsif expansion = string(variant.expanded)
          entries << {nil, expansion}
        elsif !names.empty?
          result = names.join(" | ")
          if variant.role.call? && (owner = string(variant.owner)) && name
            if aggregate_call
              entries << {nil, "#{name} : #{result}"}
              # record_call can store the whole call's union on every target.
              # Only a single variant type identifies an individual result.
              types = variant_types(variant)
              result = types.size == 1 ? types.first : nil
            end
            entries << {owner == "::" ? nil : owner, call_signature(variant, name, signature, result)}
          elsif variant.role.parameter? && name
            # Present declarations as writable Crystal type restrictions.
            # Keep virtual dispatch information on the same hover as well
            # as in the structured receiver and the parameter's read sites.
            restriction = names.map { |type| TypeUtils.lookup_name(type) }.uniq.join(" | ")
            entries << {nil, "#{name} : #{restriction}"}
            docs << "Dispatch type `#{result}`" if restriction != result
          elsif variant.role.path? || !name
            entries << {nil, result}
          else
            entries << {nil, "#{name} : #{result}"}
          end
        elsif variant.role.call? && signature
          owner = string(variant.owner)
          entries << {owner && owner != "::" ? owner : nil, signature}
        end
        doc = string(variant.doc)
        if !doc && !variant.type_id.zero? && variant.role.path?
          doc = string(@types[variant.type_id - 1].doc)
        end
        docs << doc if doc
      end
      return if entries.empty?
      text = "```crystal\n#{Lightweight.format_hover_entries(entries).join('\n')}\n```"
      text += "\n----------\n#{docs.uniq.join("\n\n")}" unless docs.empty?
      LSP::Hover.new(contents: LSP::MarkupContent.new(kind: LSP::MarkupKind::MarkDown, value: text))
    end

    private def call_signature(variant, name, signature, result)
      return signature if !result && signature
      args = string(variant.parameters) || "()"
      free_vars = signature.try(&.match(/ forall ([\w, ]+)\z/)).try(&.[1])
      Lightweight.format_hover_method(
        name, args, class_method: variant.class_method, return_type: result, free_vars: free_vars
      )
    end

    private def receivers(type_id)
      type_names(type_id).map do |name|
        side = name.ends_with?(".class") || name.ends_with?(":Module")
        base = name.rchop(".class").rchop(":Module")
        Receiver.new(base.rchop('+'), side, !base.ends_with?('+'))
      end
    end

    def call_receivers(match : Match) : Array(Receiver)
      result = [] of Receiver
      match.variants.each do |variant|
        next unless variant.role.call?
        if variant.receiver.zero?
          if owner = string(variant.owner)
            result << Receiver.new(owner, variant.class_method, variant.receiver_exact)
          end
        else
          result.concat(receivers(variant.receiver))
        end
      end
      result.uniq!
    end

    def context(file : String, facts : DocumentFacts, line : Int32, context : CompletionContext) : Context?
      return unless id = @files[file]?
      col = facts.text_span(line, context.analysis_column, context.analysis_column).start_utf16
      types = [] of Receiver
      locals = {} of String => Array(String)
      owners = [] of Receiver
      if context.trigger_character.in?(".", ":") && col > 0
        # The call carries the actual receiver even for a closing bracket,
        # chained method, parenthesized expression or multiline receiver.
        if context.trigger_character == "."
          start = context.completion_range(line).start.character
          lookup(file, line, start).try &.variants.each do |variant|
            types.concat(receivers(variant.receiver)) if variant.role.call?
          end
        end
        if types.empty?
          token = facts.token_at(line, col - 1)
          lookup(file, line, col - 1, token).try &.variants.each do |variant|
            types.concat(receivers(variant.type_id))
          end
        end
        return if types.empty?
      else
        scopes = @scopes[id]?.try(&.select(&.span.contains?(line, col))) || return
        scopes.reject!(&.owner.zero?) if scopes.any? { |scope| !scope.owner.zero? }
        scopes.each do |scope|
          if owner = string(scope.owner)
            owners << Receiver.new(owner, scope.class_method, true)
          end
          scope.bindings.each do |binding|
            next if {binding.declaration.start_line, binding.declaration.start_col} > {line, col}
            name = @strings[binding.name]
            (locals[name] ||= [] of String).concat(type_names(binding.type_id)).uniq!
          end
        end
        return if locals.empty? && owners.empty?
      end
      Context.new(types.uniq, locals, owners.uniq)
    end
  end
end

require "./line_delta_remapper"
require "./project_snapshot"
require "../text_document"

module Marmennill::Lightweight
  record BufferStamp, path : String, open_token : UInt64, version : Int32?, sha256 : String do
    def self.capture(document)
      new(document.path, document.open_token, document.version?, document.content_sha256)
    end
  end

  # Ordinals include reopenings and overloads. They are meaningful only after
  # equality of the complete ordered surface, never as a nearest-name search.
  record DefKey, path : String, ordinal : Int32, receiver : Crystal::ASTNode?, name : String
  record DefInterfaceDigest, key : DefKey, header : Crystal::Def, visibility : Crystal::Visibility,
    free_vars : Array(String)?, uses_block : Bool, calls_super : Bool, calls_previous : Bool
  record DefBodySpanMap, key : DefKey, declaration : Crystal::Def, doc : String?

  # Syntax only. Keep the actual comparison keys alongside their hashes:
  # neither a hash collision nor Crystal::Def#== alone is a certificate.
  class FileStructuralDigest < Crystal::Visitor
    getter facts : DocumentFacts
    getter surface : Crystal::ASTNode
    getter interfaces = [] of DefInterfaceDigest
    getter bodies = [] of DefBodySpanMap
    getter docs = {} of String => Array(Tuple(Int32, String))
    @declaration_order = 0
    getter interface_hash = 0_u64
    getter sensitive = [] of Tuple(Int32, Int32, Int32, Int32)
    getter unsafe_bodies = Set(Int32).new
    @inside : Int32?

    def initialize(@facts, @macros : Set(String), ast : Crystal::ASTNode? = nil, *, @verified_macros : Bool = false)
      tree = ast || begin
        parser = Crystal::Parser.new(@facts.source)
        parser.filename = @facts.uri
        parser.wants_doc = true
        parser.parse
      end
      @surface = ordered_surface(tree)
      tree.accept(self)
      # Def#hash omits visibility and forall. The record includes both,
      # and retains the actual fields for an exact comparison on a hash hit.
      @interface_hash = @interfaces.hash
      # In an ordinary expression the parser has already replaced __LINE__
      # with a NumberLiteral. Do not mistake its relocation for a leaf edit.
      if @facts.source.includes?("__LINE__") || @facts.source.includes?("__END_LINE__")
        @facts.lines.each_with_index do |line, row|
          if line.includes?("__LINE__") || line.includes?("__END_LINE__")
            @sensitive << {row, 0, row, 0}
          end
        end
      end
    end

    # Shallow-copy only the declaration spine. All other syntax, including
    # foreign declarations, annotations and macro arms, compares in full.
    private def ordered_surface(node : Crystal::ASTNode) : Crystal::ASTNode
      case node
      when Crystal::Expressions
        node.dup.tap { |copy| copy.expressions = node.expressions.map { |child| ordered_surface(child) } }
      when Crystal::ModuleDef, Crystal::ClassDef
        node.dup.tap { |copy| copy.body = ordered_surface(node.body) }
      when Crystal::VisibilityModifier
        node.dup.tap { |copy| copy.exp = ordered_surface(node.exp) }
      when Crystal::Def
        node.dup.tap { |copy| copy.body = Crystal::Nop.new }
      else
        node
      end
    end

    def visit(node : Crystal::ASTNode)
      if node.is_a?(Crystal::Def)
        ordinal = @interfaces.size
        key = DefKey.new(@facts.uri, ordinal, node.receiver, node.name)
        header = node.dup
        header.body = Crystal::Nop.new
        @interfaces << DefInterfaceDigest.new(key, header, node.visibility, node.free_vars,
          node.uses_block_arg?, node.calls_super?, node.calls_previous_def?)
        @bodies << DefBodySpanMap.new(key, node, node.doc)
        parent = @inside
        @unsafe_bodies << parent if parent
        @inside = ordinal
        node.accept_children(self)
        @inside = parent
        return false
      end

      # Include the occurrence. Moving identical prose from one reopening
      # or generated property to another must still invalidate its hover.
      @declaration_order += 1 unless @inside
      if doc = node.doc
        name = case node
               when Crystal::Macro then node.name
               when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::LibDef, Crystal::Alias
                 node.name.to_s
               when Crystal::Assign then node.target.to_s
               else                      "*"
               end
        (@docs[name.rpartition("::").last] ||= [] of Tuple(Int32, String)) << {@declaration_order, doc}
      end

      macro_syntax = case node
                     when Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor, Crystal::Macro
                       true
                     when Crystal::Call
                       @macros.includes?(node.name)
                     else
                       false
                     end
      magic_line = node.is_a?(Crystal::MagicConstant) && (node.name.magic_line? || node.name.magic_end_line?)
      sensitive = magic_line || (!@verified_macros && macro_syntax)
      if sensitive
        first, last = node.location, node.end_location
        @sensitive << {first.try(&.line_number) || 0, first.try(&.column_number) || 0,
                       last.try(&.line_number) || 0, last.try(&.column_number) || 0}
      end
      if (ordinal = @inside) && (magic_line || macro_syntax || node.is_a?(Crystal::Yield | Crystal::Block | Crystal::ProcLiteral))
        @unsafe_bodies << ordinal
      end
      true
    end
  end

  # A deliberately small proof language. Unrecognized syntax, even under
  # a Nil return annotation, is never evidence that callers are unaffected.
  private module LocalEffects
    extend self

    def invariant?(old : Crystal::Def, live : Crystal::Def) : Bool
      return false if old.macro_def? || old.abstract? || old.calls_super? || old.calls_previous_def?
      return false if old.block_arity || old.uses_block_arg? || old.assigns_special_var? || live.assigns_special_var?
      left, right = statements(old.body), statements(live.body)
      # A fresh dead local can't contribute to a later call, return or
      # field write. Restrict its initializer to a primitive leaf.
      a = without_dead_locals(left, old)
      b = without_dead_locals(right, live)
      if nil_return?(old) && a.all? { |node| primitive?(node) } && b.all? { |node| primitive?(node) }
        return true
      end
      return false unless a.size == b.size
      a.zip(b).all? { |x, y| same_effect?(x, y) }
    end

    private def statements(node)
      return node.expressions if node.is_a?(Crystal::Expressions) && node.keyword.none?
      node.is_a?(Crystal::Nop) ? [] of Crystal::ASTNode : [node] of Crystal::ASTNode
    end

    private def nil_return?(definition)
      definition.return_type.as?(Crystal::Path).try(&.single?("Nil"))
    end

    private def without_dead_locals(nodes, definition)
      # A discarded read of a local neither runs user code nor escapes.
      # Keep the final read if it determines the actual return type.
      kept = nodes.map_with_index do |node, i|
        next node if i == nodes.size - 1 && !nil_return?(definition)
        node unless node.is_a?(Crystal::Var) && !node.special_var?
      end.compact
      names = LocalNames.new
      definition.args.each(&.accept(names))
      kept.each(&.accept(names))
      # Extracting a call into a fresh local and immediately returning it
      # preserves both dispatch and exit type. Compare the original call,
      # never discard a new call just because its result is unused.
      if kept.size >= 2 && (result = kept.last.as?(Crystal::Var)) &&
         (assignment = kept[-2].as?(Crystal::Assign)) && assignment.target == result &&
         !result.special_var? && names.counts[result.name] == 2 && assignment.value.is_a?(Crystal::Call)
        kept.pop
        kept[-1] = assignment.value
      end
      kept.map_with_index do |node, i|
        next node if i == kept.size - 1 && !nil_return?(definition)
        if node.is_a?(Crystal::Assign) && (var = node.target.as?(Crystal::Var))
          next if !var.special_var? && names.counts[var.name] == 1 && primitive?(node.value)
        end
        node
      end.compact
    end

    private class LocalNames < Crystal::Visitor
      getter counts = Hash(String, Int32).new(0)

      def visit(node : Crystal::ASTNode)
        case node
        when Crystal::Arg, Crystal::Var
          @counts[node.name] += 1
        end
        true
      end
    end

    private def primitive?(node)
      case node
      when Crystal::NumberLiteral, Crystal::BoolLiteral, Crystal::CharLiteral, Crystal::StringLiteral, Crystal::SymbolLiteral
        true
      else
        false
      end
    end

    private def same_effect?(a : Crystal::ASTNode, b : Crystal::ASTNode) : Bool
      return false unless a.class == b.class
      case a
      when Crystal::Assign
        other = b.as(Crystal::Assign)
        return false unless a.target == other.target
        case a.target
        when Crystal::Var
          same_effect?(a.value, other.value)
        when Crystal::InstanceVar, Crystal::ClassVar
          a.value == other.value && (primitive?(a.value) || a.value.is_a?(Crystal::Var))
        else
          false
        end
      when Crystal::Call
        other = b.as(Crystal::Call)
        return false if a.named_args || other.named_args || a.block_arg || other.block_arg
        return false unless a.name == other.name && a.global? == other.global? && a.obj == other.obj
        return false unless !a.obj || a.obj.is_a?(Crystal::Var | Crystal::Path | Crystal::InstanceVar | Crystal::ClassVar)
        return false if a.name.ends_with?('=') || a.name.in?("super", "previous_def")
        return false unless a.args.size == other.args.size
        return a.args == other.args if a.name.in?("[]", "[]?", "dig", "dig?")
        a.args.zip(other.args).all? { |x, y| same_argument?(x, y) }
      when Crystal::Return
        x, y = a.exp, b.as(Crystal::Return).exp
        x && y ? same_effect?(x, y) : !x && !y
      when Crystal::NumberLiteral
        primitive?(a) && a.kind == b.as(Crystal::NumberLiteral).kind
      when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar, Crystal::NilLiteral
        a == b
      else
        primitive?(a)
      end
    end

    private def same_argument?(a, b)
      # Symbols can convert to enum members by name. Numeric auto-casts
      # depend on representability in the candidate integer restrictions.
      return a == b if a.is_a?(Crystal::SymbolLiteral)
      if a.is_a?(Crystal::NumberLiteral) && b.is_a?(Crystal::NumberLiteral)
        return true if a.value == b.value && a.kind == b.kind
        return true if a.kind == b.kind && !a.kind.i32?
        return false unless a.kind.i32? && b.kind.i32?
        return {-32768, -128, 0, 128, 256, 32768, 65536}.all? do |limit|
          (a.integer_value < limit) == (b.integer_value < limit)
        end
      end
      return false unless primitive?(a) || a.is_a?(Crystal::Var | Crystal::InstanceVar | Crystal::ClassVar | Crystal::NilLiteral)
      same_effect?(a, b)
    end
  end

  class DirtySnapshotReuse
    record Proof, map : LineDeltaRemapper? = nil, reason : Symbol? = nil,
      changed_docs : Set(String) = Set(String).new, local_edit : Bool = false,
      seed : CompilerBodySeed::Alignment? = nil

    # Only the last live version per baseline is retained. Eviction and close
    # release both source trees, without retaining a compiler or publication.
    private record Entry, baseline : FileStructuralDigest, stamp : BufferStamp, proof : Proof
    @files = {} of Tuple(UInt64, String, Bool) => Entry
    @lock = Mutex.new

    def close(path)
      @lock.synchronize { @files.reject! { |(_, file, _), _| file == path } }
    end

    def classify(snapshot, document : TextDocument, stamp : BufferStamp, *, verified_macros : Bool = false) : Proof
      path = stamp.path
      return Proof.new(reason: :syntax) if document.syntax_error?
      return Proof.new(reason: :macro_input) unless snapshot.includes?(path)
      expected = snapshot.generation.source_digest(path)
      return Proof.new(reason: :baseline) unless expected && document.saved_sha256 == expected
      saved = document.saved_contents || return Proof.new(reason: :baseline)
      key = {snapshot.id, path, verified_macros}
      source, ast = document.contents, document.parsed_ast
      return Proof.new(reason: :expired) unless stamp == BufferStamp.capture(document)
      cached = @lock.synchronize do
        @files.reject! { |(sid, _, _), _| sid != snapshot.id }
        @files[key]?
      end
      return cached.proof if cached && cached.stamp == stamp
      macros = snapshot.index.macro_sources.try(&.keys.to_set) || Set(String).new
      base = cached.try(&.baseline) || FileStructuralDigest.new(DocumentFacts.new(path, saved), macros, verified_macros: verified_macros)
      facts = DocumentFacts.new(path, source, stamp.version || 0)
      live = FileStructuralDigest.new(facts, macros, ast, verified_macros: verified_macros)
      proof = compare(base, live)
      @lock.synchronize do
        @files.reject! { |(sid, _, _), _| sid != snapshot.id }
        @files.delete(key)
        @files.shift if @files.size >= 6
        @files[key] = Entry.new(base, stamp, proof)
      end
      proof
    rescue Crystal::SyntaxException
      Proof.new(reason: :syntax)
    rescue error
      LSP::Log.debug { "[read-view] proof unavailable (#{error.class})" }
      Proof.new(reason: :unproved)
    end

    def compare(base : FileStructuralDigest, live : FileStructuralDigest) : Proof
      if base.facts.source.includes?("#<loc:") || live.facts.source.includes?("#<loc:")
        return Proof.new(reason: :pragma)
      end
      unless base.interface_hash == live.interface_hash && base.interfaces == live.interfaces && base.surface == live.surface
        return Proof.new(reason: :surface)
      end
      return Proof.new(reason: :line_sensitive) unless base.sensitive == live.sensitive
      effects = false
      changed = [] of Tuple(Crystal::Def, Crystal::Def)
      docs = Set(String).new
      (base.docs.keys | live.docs.keys).each { |name| docs << name unless base.docs[name]? == live.docs[name]? }
      base.bodies.each_with_index do |body, i|
        other = live.bodies[i]
        docs << body.key.name unless body.doc == other.doc
        old, current = body.declaration, other.declaration
        next if old.body == current.body
        if base.unsafe_bodies.includes?(i) || live.unsafe_bodies.includes?(i) || !LocalEffects.invariant?(old, current)
          effects = true
        end
        changed << {old, current}
      end
      map = LineDeltaRemapper.new(base.facts, live.facts, changed)
      return Proof.new(reason: :tokens) unless map.trivia?
      # A changed return or new call vetoes site reuse. An isolated body
      # can still start from the same inputs, never from its old result.
      if changed.size == 1
        old, current = changed.first
        if site = MethodSite.for(current, live.facts.uri)
          candidate = CompilerBodySeed::Alignment.new(map, site, old, current)
          seed = candidate if candidate.saved_site(site) == MethodSite.for(old, base.facts.uri)
        end
      end
      Proof.new(effects ? nil : map, effects ? :effects : nil, docs, !changed.empty?, seed)
    end
  end

  # Per request only. Never put this on a shared clean query or cached proof.
  class ReadProvenance
    property source = :lightweight_fallback
    property? stale = false

    def seeded?
      source == :compiler_seeded_body
    end
  end

  # A capability for ONE feature, never a project-wide "compiled" bit.
  class ReadView
    property provenance : ReadProvenance?
    getter operation : Symbol
    getter snapshot_id : UInt64?
    getter epoch : UInt64?
    getter stamps : Array(BufferStamp)
    getter vetoes = Set(Symbol).new
    getter maps = {} of String => LineDeltaRemapper
    getter hits = 0
    property seed_alignment : CompilerBodySeed::Alignment?
    property proof_us = 0_i64
    getter classification = :clean
    getter? dirty = false
    @docs = Set(String).new
    @sites : CompiledSiteIndex?
    @index : Index?

    def initialize(@operation, @snapshot_id, @epoch, @stamps)
    end

    def reason
      @vetoes.first?
    end

    def veto(reason : Symbol) : Nil
      @vetoes << reason
    end

    def mark_dirty
      @dirty = true
      @classification = :dirty
    end

    def include_proof(path, proof)
      if map = proof.map
        @maps[path] = map
        @docs.concat(proof.changed_docs)
        @classification = :trivia if @classification == :dirty
        @classification = :local if proof.local_edit
      else
        veto(proof.reason || :unproved)
      end
    end

    def authorize(snapshot)
      @sites = snapshot.compiled_sites if @vetoes.empty?
      @index = snapshot.index if @sites
    end

    def eligible?
      !@sites.nil?
    end

    def owner(id)
      @sites.try(&.string(id))
    end

    private def miss(reason)
      veto(reason)
      nil
    end

    def lookup(path : String, line : Int32, col : Int32, token : CursorToken?) : CompiledSiteIndex::Match?
      sites = @sites || return
      if @operation != :inlay_hint && token && (token.role.named_tuple_key? || token.text.in?("super", "select"))
        return miss(:special_token)
      end
      if @dirty
        return miss(:unindexed_token) unless token && !token.role.comment_or_string?
        if map = @maps[path]?
          line, col, token = map.verified_token(line, col, token) || return miss(:unmapped_token)
        end
      end
      match = sites.lookup(path, line, col, token) || return miss(:unindexed_token)
      if map
        span = map.saved_to_current(match.span.range) || return miss(:unmapped_origin)
        match = match.copy_with(span: CompiledSiteIndex::Span.new(match.span.file_id,
          span.start.line.to_u32, span.start.character.to_u32, span.end.line.to_u32, span.end.character.to_u32))
      end
      if @operation == :hover && !@docs.empty?
        match.variants.each do |variant|
          next unless variant.role.call? || variant.role.def? || variant.role.macro? || variant.role.path?
          name = sites.string(variant.name)
          if @docs.includes?("*") || (name && (@docs.includes?(name) || @docs.includes?(name.rpartition("::").last)))
            return miss(:documentation)
          end
        end
      end
      if @operation.in?(:definition, :type_definition)
        targets = (@operation == :definition ? match.definitions : match.type_definitions) || return miss(:feature)
        if @dirty
          return miss(:negative) if targets.empty?
          projected = targets.map do |location|
            if target = @maps[Utils.uri_to_path(URI.parse(location.uri))]?
              range = target.verified_target(location.range) || return miss(:unmapped_target)
              LSP::Location.new(uri: location.uri, range: range)
            else
              location
            end
          end
          match = @operation == :definition ? match.copy_with(definitions: projected) : match.copy_with(type_definitions: projected)
        end
      end
      @hits += 1 unless @operation == :hover
      match
    end

    def hover(path, position, token)
      match = lookup(path, position.line, position.character, token) || return
      variant = match.variants.first
      if variant.role.var? && (scope = owner(variant.owner)) && scope.includes?('(') && (index = @index)
        roots = Query.new(index).generic_bindings_for(scope).keys.to_h { |name| {name, "::#{name}"} }
        match.type_names.map! { |type| TypeUtils.substitute_generic_params(type, roots) }
      end
      hover = @sites.try(&.hover(match)) || return miss(:feature)
      @hits += 1
      hover
    end

    def signature_seeds(snapshot, site)
      return unless eligible? && snapshot && site
      if map = @maps[site.filename]?
        line = map.current.lines[site.line - 1]? || return
        col = PositionUtils.char_to_utf16_index(line, site.column - 1)
        token = map.current.authored_token_at(site.line - 1, col) || return
        row, _, saved = map.verified_token(site.line - 1, col, token) || return
        site = MethodSite.new(site.filename, row + 1, saved.span.start_char + 1, site.name)
      end
      seeds = snapshot.summary.body_seeds(site) || return
      @hits += 1
      seeds
    end

    # Keep each overload's owner, return type and target together.
    def each_call_target(match, &)
      sites = @sites || return
      match.variants.each do |variant|
        next unless variant.role.call? && (spans = variant.definitions)
        spans.each do |span|
          path = sites.string(span.file_id) || next
          range = span.range
          if map = @maps[path]?
            range = map.verified_target(range) || next
          end
          yield sites.string(variant.owner), variant.class_method, path, range.start.line, sites.variant_types(variant)
        end
      end
    end
  end
end

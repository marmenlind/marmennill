require "./call_result"
require "./document_facts"
require "./type_utils"
require "./query"
require "../source_mask"
require "../position_utils"

module Marmennill::Lightweight
  module Resolver
    extend self

    SAFE_TRY_SEGMENT = "__lightweight_try__"
    INDEX_SEGMENT    = "__lightweight_index__"
    RANGE_SEGMENT    = "__lightweight_range__"
    CAST_SEGMENT     = "__lightweight_cast__"

    private class CallAtPosition < Crystal::Visitor
      getter call : Crystal::Call?
      getter? in_block = false
      @depth = 0

      def visit(node : Crystal::Block)
        @depth += 1
        node.accept_children(self)
        @depth -= 1
        false
      end

      def initialize(@line : Int32, @column : Int32)
      end

      def visit_any(node)
        !@call && !((start = node.location) && start.line_number > @line) &&
          (node.is_a?(Crystal::When) || !((finish = node.end_location) && finish.line_number < @line))
      end

      def visit(node : Crystal::Call)
        if (location = node.name_location) && location.line_number == @line && location.column_number == @column
          @call = node
          @in_block = @depth > 0
        end
        !@call
      end

      def visit(node)
        true
      end
    end

    def find_call(ast, line, column)
      finder = CallAtPosition.new(line, column)
      ast.accept(finder)
      finder
    end

    def call_at(inference : Inference?, line : Int32, column : Int32) : Crystal::Call?
      return unless ast = inference.try(&.ast)
      find_call(ast, line, column).call
    end

    def call_name(token : String, call : Crystal::Call?) : String
      call && !token.ends_with?('=') && call.name == "#{token}=" ? call.name : token
    end

    def super_at(source : String, line : Int32, column : Int32, query : Query, *, filename : String? = nil, ast : Crystal::ASTNode? = nil) : MethodInfo?
      return unless inference = Inference.for(source, line + 1, column + 1, query, filename: filename, ast: ast)
      call_at(inference, line + 1, column + 1).try { |call| inference.super_method(call) }
    end

    def receiver_call(source : String, line : Int32, column : Int32, receiver : String, query : Query, *, filename : String? = nil, read_source : Proc(String, String?)? = nil, ast : Crystal::ASTNode? = nil)
      inference = Inference.for(source, line + 1, column + 2, query, filename: filename, ast: ast, read_source: read_source)
      call = call_at(inference, line + 1, column + 2)
      if receiver == "self" && call && !call.obj && !call.global? && (scope = inference.try(&.block_scope))
        name = scope.rchop(".class")
        side = scope.ends_with?(".class")
        if query.methods_named(name, call.name, class_method: side).any?(&.accepts?(call))
          return {[name], side, call, inference}
        end
      end
      if receiver == "self" && call && inference && (implementations = inference.contract_implementations(call))
        return {implementations.map(&.[0]), false, call, inference}
      end
      if inference && call && (obj = call.obj)
        if obj.location.nil? || receiver.empty? || (obj.is_a?(Crystal::Var) && (obj.name.starts_with?("__arg") || call.block || call.block_arg)) ||
           obj.is_a?(Crystal::Call | Crystal::Expressions | Crystal::Cast | Crystal::NilableCast | Crystal::NumberLiteral | Crystal::ArrayLiteral | Crystal::HashLiteral | Crystal::TupleLiteral | Crystal::NamedTupleLiteral)
          inferred = inference.receiver_types(obj)
          dispatch = TypeUtils.dispatch_receiver(inferred, inference.class_receiver?(obj.single_expression)) unless inferred.empty?
        end
      end
      types, class_method = dispatch || receiver_types(source, line, column, receiver, query, inference)
      if types.empty? && read_source && inference && (receiver_node = call.try(&.obj).as?(Crystal::Call))
        inferred = inference.source_receiver_types(receiver_node, read_source)
        types, class_method = TypeUtils.dispatch_receiver(query.receiver_arms(inferred))
      end
      if types.size > 1 && inference && call && (call.block || call.block_arg)
        types.each do |type|
          return {[] of String, class_method, call, inference} unless inference.union_block_method(type, call, class_method)
        end
      end
      {types, class_method, call, inference}
    end

    def exact_receiver_types(receiver : String, method_name : String, call : Crystal::Call?, inference : Inference?, query : Query) : Set(String)
      if inference && call && (obj = call.obj) && (call.name == method_name || call.name == "#{method_name}=")
        return inference.exact_receiver_types(obj)
      end

      trimmed = receiver.lchop('!')
      return Set{"Nil"} if trimmed == "nil"
      return Set{"Bool"} if trimmed == "true" || trimmed == "false"
      return Set{"Int32"} if trimmed =~ /\A-?\d+_\d+\z/ || trimmed =~ /\A-?\d+\z/
      return Set{"Float64"} if trimmed =~ /\A-?\d+\.\d+\z/ || trimmed =~ /\A-?\d+[eE][+-]?\d+\z/
      return Set{"String"} if trimmed =~ /\A"[^"]*"\z/
      return Set{"Char"} if trimmed =~ /\A'[^']*'\z/

      if inference && local_name?(trimmed)
        return inference.exact_types_for(trimmed)
      end

      if trimmed.ends_with?(".new")
        base = trimmed.rchop(".new")
        if type_name?(base) || generic_type_name?(base)
          if resolved = query.resolve_type_name(base, namespace: inference.try(&.current_type_name))
            if !query.abstract_or_module?(resolved) && query.find_type(resolved)
              found = query.methods_named(resolved, "new", class_method: true)
              return Set{resolved} if found.empty? || found.all?(&.generated_new)
            end
          end
        end
      end

      Set(String).new
    end

    def receiver_types(source : String, line_number : Int32, analysis_column : Int32, receiver : String, query : Query, inference : Inference? = nil) : {Array(String), Bool}
      # A quoted-string root (`"= #{a.b}".colorize`) contains dots inside
      # the interpolation: split on dots only outside quotes so the root
      # stays the whole literal.
      segments = [] of String
      if receiver.starts_with?('"')
        start = 0
        in_quote = false
        receiver.each_char_with_index do |char, index|
          if char == '"'
            in_quote = !in_quote
          elsif char == '.' && !in_quote
            segments << receiver[start...index]
            start = index + 1
          end
        end
        tail = receiver[start..]
        segments << tail unless tail.empty?
      else
        segments = TypeUtils.split_top_level(receiver, '.')
      end
      return {[] of String, false} if segments.empty?

      type_names, class_method = root_receiver_types(source, line_number, analysis_column, segments.shift, query, inference)
      type_names, class_method = TypeUtils.dispatch_receiver(query.receiver_arms(type_names), class_method)
      return {[] of String, class_method} if type_names.empty?

      index = 0
      while index < segments.size
        segment = segments[index]
        if segment == SAFE_TRY_SEGMENT
          safe_method = segments[index + 1]?
          unless safe_method
            safe_receiver_types = type_names.reject(&.==("Nil")).uniq
            return {safe_receiver_types, false}
          end

          # `x.try(&.foo[1]?)` — the nilable index after the try.
          safe_method = "[]" if safe_method == INDEX_SEGMENT
          safe_method = "[]?" if safe_method == "#{INDEX_SEGMENT}?"
          type_names, class_method = safe_chained_call_types(type_names, class_method, safe_method, query)
          return {[] of String, class_method} if type_names.empty?
          index += 2
        else
          segment = "[]" if segment == INDEX_SEGMENT
          # `types[type_name]?` — a nilable index — normalizes to the
          # index segment with a `?` suffix: resolve it like `[]?`.
          segment = "[]?" if segment == "#{INDEX_SEGMENT}?"
          if segment == RANGE_SEGMENT
            # `arr[1..]` / `arr[1...]` — a range index returns the
            # array itself (a slice), not an element: keep the receiver
            # types flowing through the chain.
            type_names = type_names.reject(&.==("Nil")).uniq
            class_method = false
          elsif segment == "#{RANGE_SEGMENT}?"
            # `arr[1..]?` — the nilable slice: the array or nil.
            type_names = (type_names.reject(&.==("Nil")).uniq + ["Nil"]).uniq
            class_method = false
          elsif segment == "as" || segment == "as?"
            # `as`/`as?` casts are compiler specials: this segment is the
            # method-name half of a preserved cast call, and the cast-target
            # segment that follows overrides the receiver types.
          elsif segment.starts_with?(CAST_SEGMENT)
            # `as`/`as?` casts are compiler specials, not indexed methods:
            # the normalizer kept the target type in this segment, and the
            # target names the cast result.
            if target = segment[CAST_SEGMENT.size + 1..]?
              target = target.rchop(')')
              type_names = [target]
              class_method = false
            else
              return {[] of String, class_method}
            end
          else
            # A call segment with args (`Crystal::Parser.new(text)` splits
            # on '.' into `Crystal::Parser` + `new(text)`): the args group
            # is not part of the method name.
            segment = segment.split('(').first? || segment
            type_names, class_method = chained_call_types(type_names, class_method, segment, query)
            type_names, class_method = TypeUtils.dispatch_receiver(query.receiver_arms(type_names), class_method)
            return {[] of String, class_method} if type_names.empty?
          end
          index += 1
        end
      end

      {type_names, class_method}
    end

    def receiver_from_prefix(prefix : String) : String
      # `rstrip` also clears trailing whitespace: a chain continuation
      # (`greeter\n    .method`) leaves only whitespace between the
      # previous line's receiver and the trigger dot, and without the
      # strip the walk-back stops at the whitespace, producing an empty
      # receiver (or one that drags the whitespace along).
      normalized_prefix = normalize_receiver_prefix(prefix).rstrip('.').rstrip

      start = scan_receiver_start(normalized_prefix, normalized_prefix.size)

      # A quoted-string receiver (`"✅ #{project_name}".colorize`): the
      # closing quote stops the expression-char scan, so extend back to
      # the opening quote (the last one before it). Applies both when the
      # prefix ends at the quote (first hop) and mid-chain (`"x".foo.bar`:
      # the scan stops at the quote after the leading dot).
      if start > 0 && normalized_prefix[start - 1] == '"'
        if open_quote = normalized_prefix.rindex('"', start - 2)
          start = open_quote
        end
      end

      # A `do ... end` block tail (`flat_map do |x| ... end.uniq`, with
      # the `end` possibly followed by a chain suffix: `... end.flatten.`):
      # the trailing call's receiver starts at the block's `end`, so cut
      # the block text at the matching `do` and keep any suffix.
      receiver = normalized_prefix[start..]? || ""
      if receiver.size >= 3 && receiver.starts_with?("end") && (receiver.size == 3 || receiver[3]? == '.')
        # Scan backward from just before the closer: the closer itself is
        # the anchor and must not be counted (its matching `do` is the one
        # that brings the depth back to zero).
        # `String#[](index : Int)` is O(n) (a character-index scan), so
        # index the char array instead of the raw string.
        chars = normalized_prefix.chars
        depth = 1
        index = start - 1
        do_index = -1
        # An `end` followed (going back) by `else`/`elsif` closes an
        # `if`/`case`, not a `do` block: undo its depth contribution.
        else_seen = false
        while index >= 0 && depth > 0
          if DocumentFacts.token_char?(chars[index])
            token_end = index + 1
            token_start = index
            while token_start > 0 && DocumentFacts.token_char?(chars[token_start - 1])
              token_start -= 1
            end
            # `String#[](start, count)` is O(start): build the token from
            # the char array (the same reason the loops index `chars`).
            token = String.build(token_end - token_start) do |io|
              (token_start...token_end).each { |i| io << chars[i] }
            end
            if token == "end"
              depth += 1
              else_seen = false
            elsif token == "do"
              depth -= 1
              do_index = token_start if depth == 0
            elsif (token == "else" || token == "elsif") && !else_seen
              depth -= 1
              else_seen = true
            end
            index = token_start - 1
          else
            index -= 1
          end
        end
        if do_index >= 0
          suffix = normalized_prefix[start + 3..]? || ""
          normalized_prefix = normalized_prefix[0, do_index].rstrip + suffix
          start = scan_receiver_start(normalized_prefix, normalized_prefix.size)
        end
      end

      receiver = normalized_prefix[start..]? || ""
      # A range operator inside the receiver (`range.start.line..range.end`)
      # is not a method call: the receiver of the trailing call is the
      # part after the last `..` (`a..b.foo` parses as `a..(b.foo)`, so
      # `foo`'s receiver is `b`). Skipped when a quote is present (a
      # `..` inside a string literal must stay intact).
      if !receiver.includes?('"') && !receiver.includes?('\'') && (range_index = receiver.rindex(".."))
        receiver = receiver[range_index + 2..]? || ""
      end

      receiver
    end

    # The receiver may span lines (`... end.uniq` with the `end` on its
    # own line after a do-block): walk back over the whole source up to
    # the cursor when the single-line receiver suggests a block closer
    # (`end...`) or a continuation (`.foo` on its own line); otherwise
    # the current line's prefix is enough.
    def receiver_from_line_prefix(source : String, line_number : Int32, prefix : String) : String
      single = receiver_from_prefix(prefix)
      if single.empty? || (single.starts_with?("end") && (single.size == 3 || single[3]? == '.')) || single.starts_with?('.')
        full_prefix = String.build do |io|
          source.lines(chomp: false)[0...line_number].each { |l| io << l }
          io << prefix
        end
        receiver_from_prefix(full_prefix)
      else
        single
      end
    end

    def receiver_expression_char?(char : Char)
      DocumentFacts.token_char?(char) || char == '.'
    end

    private def scan_receiver_start(text : String, from : Int32) : Int32
      start = from
      while start > 0
        char = text[start - 1]
        if receiver_expression_char?(char)
          start -= 1
        elsif char == ')'
          open = matching_open_paren(text, start - 1)
          break unless open && (generic_type_before?(text, open) || text[0, open].ends_with?(".#{CAST_SEGMENT}"))
          start = open
        else
          break
        end
      end
      start
    end

    private def matching_open_paren(text : String, close_index : Int32) : Int32?
      depth = 0
      index = close_index
      while index >= 0
        char = text[index]
        depth += 1 if char == ')'
        depth -= 1 if char == '('
        return index if depth == 0
        index -= 1
      end
      nil
    end

    private def generic_type_before?(text : String, open_index : Int32) : Bool
      name_start = open_index
      while name_start > 0 && DocumentFacts.token_char?(text[name_start - 1])
        name_start -= 1
      end
      return false if name_start == open_index
      type_name?(text[name_start...open_index])
    end

    private def normalize_receiver_prefix(prefix : String) : String
      normalized_prefix = prefix
        # `try(&.x)` / `try &.x` / mid-edit `try(&` — the `&.`-form block
        # is not a parseable group, so it gets a dedicated segment (the
        # block receiver of try is the call's own receiver).
        .gsub(/\.try\s*(?:\(\s*)?&\s*\./, ".#{SAFE_TRY_SEGMENT}.")
        .gsub(/\.try\s*(?:\(\s*)?&\s*$/, ".#{SAFE_TRY_SEGMENT}.")
        .gsub(/[ \t]+\(/, "(")

      result = String.build do |str|
        # `String#[](index : Int)` is O(n) (a character-index scan), so
        # indexing the raw string inside these loops would be quadratic
        # on multi-line prefixes: index the char array instead.
        chars = normalized_prefix.chars
        index = 0
        quote = nil.as(Char?)
        while index < chars.size
          char = chars[index]
          if quote
            # Inside a string: copy verbatim — a paren or bracket in the
            # text (`"Array(#{...})"`) is not code and must not open a group.
            str << char
            if char == '\\'
              if escaped = chars[index + 1]?
                str << escaped
                index += 2
                next
              end
            elsif char == quote
              quote = nil
            end
            index += 1
          elsif char.in?('"', '\'')
            quote = char
            str << char
            index += 1
          elsif char == '#'
            # A comment is not code: copy it verbatim so a paren or
            # bracket inside it (e.g. `(only the body's effects`) never
            # opens a group that swallows the rest of the prefix.
            comment_start = index
            index += 1
            while index < chars.size && chars[index] != '\n'
              index += 1
            end
            str << normalized_prefix[comment_start...index]
          elsif char == '['
            group_start = index
            depth = 1
            quote = nil.as(Char?)
            index += 1
            while index < chars.size && depth > 0
              current = chars[index]
              if quote
                if current == '\\'
                  index += 2
                  next
                elsif current == quote
                  quote = nil
                end
              elsif current.in?('"', '\'')
                quote = current
              elsif current == '['
                depth += 1
              elsif current == ']'
                depth -= 1
              elsif current == '#'
                # Skip comment text inside the group (e.g. a `# [note`
                # between call args): it must not affect group balance.
                # Strings are handled by the quote branch above, so an
                # interpolation `#{...}` never reaches here.
                index += 1
                while index < chars.size && chars[index] != '\n'
                  index += 1
                end
              end
              index += 1
            end
            if depth > 0
              # Unclosed bracket (mid-edit, e.g. `@local_types[target.`):
              # keep the remainder (the `[` stops the receiver walk-back)
              # so the receiver inside the brackets is still found.
              (group_start...chars.size).each { |i| str << chars[i] }
              index = chars.size
            else
              # `arr[1..]` / `arr[i..j]` — a range index slices the
              # array, so the chain continues on the array itself (the
              # resolver treats the range segment as identity). String
              # literals inside the brackets (`arr[".."]`) are not ranges.
              inner = String.build(index - group_start - 2) do |io|
                (group_start + 1...index - 1).each { |i| io << chars[i] }
              end
              str << if inner.gsub(/"[^"]*"|'[^']*'/, "").includes?("..")
                ".#{RANGE_SEGMENT}"
              else
                ".#{INDEX_SEGMENT}"
              end
              # `[] of String` — an array literal's of-clause: consume it
              # so the walk-back lands on the index segment (the receiver
              # root resolves it to `Array(T)`), not on the element type.
              if chars[index]? == ' ' && chars[index + 1]? == 'o' && chars[index + 2]? == 'f' && (chars[index + 3]? == ' ' || chars[index + 3]? == nil)
                index += 3
                while chars[index]? == ' '
                  index += 1
                end
                while chars[index]? && DocumentFacts.token_char?(chars[index])
                  index += 1
                end
              end
            end
          elsif char == '('
            # Call arguments are dropped from the receiver expression so that
            # chains like `factory.build("hi").sh` resolve through `build`.
            # `as`/`as?` casts are the exception: the target type names the
            # result, so it survives in a special segment.
            group_start = index
            depth = 1
            index += 1
            quote = nil.as(Char?)
            while index < chars.size && depth > 0
              current = chars[index]
              if quote
                if current == '\\'
                  index += 2
                  next
                elsif current == quote
                  quote = nil
                end
              elsif current.in?('"', '\'')
                quote = current
              elsif current == '#'
                # Skip comment text inside the group: an apostrophe in a
                # comment (e.g. `(only the body's effects`) must not be
                # mistaken for a quote that swallows the rest of the file.
                index += 1
                while index < chars.size && chars[index] != '\n'
                  index += 1
                end
              elsif current == '('
                depth += 1
              elsif current == ')'
                depth -= 1
              end
              index += 1
            end
            if depth > 0
              # Unclosed group (mid-edit, e.g. `unless (x = foo.b`): keep
              # the remainder so the receiver inside the parens is still found.
              (group_start...chars.size).each { |i| str << chars[i] }
              index = chars.size
            else
              method_end = group_start
              method_start = method_end
              while method_start > 0 && DocumentFacts.token_char?(chars[method_start - 1])
                method_start -= 1
              end
              # `String#[](start, count)` is O(start) (a character-index
              # scan), so a slice near the end of a multi-line prefix
              # would be quadratic across all groups: build from chars.
              method_name = String.build(method_end - method_start) do |io|
                (method_start...method_end).each { |i| io << chars[i] }
              end
              if method_name == "as" || method_name == "as?"
                target = String.build(index - group_start - 2) do |io|
                  (group_start + 1...index - 1).each { |i| io << chars[i] }
                end
                str << ".#{CAST_SEGMENT}(#{target})"
              elsif type_name?(method_name)
                (group_start...index).each { |i| str << chars[i] }
              elsif method_name.empty? || method_name.in?("if", "unless", "while", "until", "return", "case", "?") || method_name.ends_with?(':')
                # A parenthesized expression as receiver — `(expr).m`, or
                # `(expr).try(&.m)` where the parens group the try receiver
                # itself, or a control-flow condition `if (x = y).m` (the
                # keyword is not a call, so the group is not its args):
                # keep the inner expression so the chain still resolves.
                # A bare `?` is the ternary operator (`x ? (a || b).m : c`)
                # and a trailing `:` a keyword-arg label (`sort_text:
                # (nesting + 1).chr`): neither is a call, so the group is
                # the value, not call arguments.
                # For a multi-expression inner (`a || b`) the walk-back
                # keeps its last sub-expression, the usual approximation.
                # The inner may itself contain groups and brackets
                # (`(a || b[1]?).try(&.x)`): normalize it recursively so
                # the walk-back does not stop at a raw `[`/`(`.
                inner = String.build(index - group_start - 2) do |io|
                  (group_start + 1...index - 1).each { |i| io << chars[i] }
                end
                str << normalize_receiver_prefix(inner)
              end
            end
          elsif char == ')'
            # A stray closer left by the `try(&.x)` rewrite above (it
            # consumes the opening paren but not its match): a `)` that
            # reaches the top level is never part of a receiver.
            index += 1
          else
            str << char
            index += 1
          end
        end
      end

      result
    end

    OPERATOR_CHARS = {'<', '>', '=', '!', '+', '-', '*', '/', '%', '&', '|', '^', '~'}

    record OperatorCall, receiver : Crystal::ASTNode, name : String, argument : Crystal::ASTNode, location : Crystal::Location, index_call : Crystal::Call? = nil, inference : Inference? = nil

    class OperatorCallFinder < Crystal::Visitor
      getter call : OperatorCall?

      def initialize(@line : Int32, @column : Int32)
      end

      def visit(node : Crystal::Call)
        if !@call && (receiver = Lightweight.call_receiver(node)) && node.args.size == 1 && node.named_args.nil? &&
           Lightweight.binary_operator?(node.name) && (location = node.name_location) &&
           location.line_number == @line && @column >= location.column_number && @column < location.column_number + node.name.size
          @call = OperatorCall.new(receiver, node.name, node.args.first, location)
        elsif node.name.in?("[]", "[]?", "[]=") && (obj = node.obj) && (arg = node.args.first?) &&
              (location = node.name_location) && location.line_number == @line && location.column_number == @column
          @call = OperatorCall.new(obj, node.name, arg, location, node)
        end
        !@call
      end

      def visit(node : Crystal::OpAssign)
        if !@call && Lightweight.binary_operator?(node.op) && (location = node.name_location) &&
           location.line_number == @line && @column >= location.column_number && @column < location.column_number + node.op.size + 1
          @call = OperatorCall.new(node.target, node.op, node.value, location)
        end
        !@call
      end

      def visit(node : Crystal::ASTNode)
        !@call
      end
    end

    def binary_operator_at_cursor(source : String, line : String, line_number : Int32, column_number : Int32, query : Query, mask : SourceMask, *, allow_preceding : Bool = false, filename : String? = nil, ast : Crystal::ASTNode? = nil, read_source : Proc(String, String?)? = nil) : {OperatorCall, Array({String, Array(MethodInfo)})}?
      return if line.empty?
      index = PositionUtils.utf16_to_char_index(line, column_number)
      op_index = if line[index]? == '[' || line[index]?.try(&.in?(OPERATOR_CHARS))
                   index
                 elsif allow_preceding && index > 0 && line[index - 1]?.try(&.in?(OPERATOR_CHARS))
                   index - 1
                 end
      return unless op_index && !mask.comment_or_string?(line_number, op_index)

      inference = Inference.for(source, line_number + 1, op_index + 1, query, filename: filename, ast: ast, read_source: read_source)
      return unless inference && (ast = inference.ast)

      finder = OperatorCallFinder.new(line_number + 1, op_index + 1)
      ast.accept(finder)
      return unless found_call = finder.call
      op_call = OperatorCall.new(found_call.receiver, found_call.name, found_call.argument, found_call.location, found_call.index_call, inference)

      types = inference.infer_types(op_call.receiver)
      receiver_types, class_method = TypeUtils.dispatch_receiver(types, inference.class_receiver?(op_call.receiver))
      matches = [] of {String, Array(MethodInfo)}
      unless receiver_types.empty?
        arg_types = inference.infer_types(op_call.argument)
        receiver_types.each do |type_name|
          methods = if call = op_call.index_call
                      found = query.methods_named(type_name, call.name, class_method: class_method)
                      inference.applicable_methods(found, type_name, call)
                    else
                      query.match_binary_operator(type_name, op_call.name, arg_types, class_method: class_method)
                    end
          matches << {type_name, methods} unless methods.empty?
        end
      end

      {op_call, matches}
    end

    # The token span around the cursor column (character-based), or nil
    # when the cursor is not on a token.
    def token_span(line : String, column_number : Int32) : {Int32, Int32}?
      DocumentFacts.token_span(line, column_number)
    end

    def instance_var_name?(name : String)
      !!(name =~ /\A@[a-zA-Z_][a-zA-Z0-9_?!]*\z/)
    end

    def class_var_name?(name : String)
      !!(name =~ /\A@@[a-zA-Z_][a-zA-Z0-9_?!]*\z/)
    end

    def local_name?(name : String)
      !!(name =~ /\A[a-z_][a-zA-Z0-9_?!]*\z/)
    end

    def type_name?(name : String)
      !!(name =~ /\A(?:::)?[A-Z][a-zA-Z0-9_]*(?:::[A-Z][a-zA-Z0-9_]*)*\z/)
    end

    def generic_type_name?(name : String) : Bool
      return false unless (open = name.index('(')) && name.ends_with?(')')
      return false unless type_name?(name[0, open])
      depth = 0
      name[open...].each_char_with_index do |char, offset|
        depth += 1 if char == '('
        depth -= 1 if char == ')'
        return false if depth < 0
        return false if depth == 0 && open + offset < name.size - 1
      end
      depth == 0
    end

    private def root_receiver_types(source : String, line_number : Int32, analysis_column : Int32, receiver : String, query : Query, inference : Inference? = nil) : {Array(String), Bool}
      # A negation receiver (`!@cache_entries`) resolves like the operand.
      receiver = receiver.lchop('!')

      if receiver == "__lightweight_index__" || receiver == "[]"
        # An array literal receiver (`[a, b].compact_map`): the normalizer
        # turned the bracket group into the index segment. The element
        # type is not recoverable from the string, so fall back to the
        # generic array — the chain still flows through `Array(T)`.
        return {["Array(T)"], false}
      end

      if receiver == "nil"
        return {["Nil"], false}
      end

      # Literal receivers (`120.seconds`, `"x".size`, `'c'.ord`, `true`):
      # type them from the literal form so stdlib methods resolve.
      if receiver == "true" || receiver == "false"
        return {["Bool"], false}
      end
      if receiver =~ /\A-?\d+_\d+\z/ || receiver =~ /\A-?\d+\z/
        return {["Int32"], false}
      end
      if receiver =~ /\A-?\d+\.\d+\z/ || receiver =~ /\A-?\d+[eE][+-]?\d+\z/
        return {["Float64"], false}
      end
      if receiver =~ /\A"[^"]*"\z/
        return {["String"], false}
      end
      if receiver =~ /\A'[^']*'\z/
        return {["Char"], false}
      end

      inference ||= Inference.for(
        source,
        line_number + 1,
        analysis_column + 1,
        query,
      )

      if type_name?(receiver) || generic_type_name?(receiver)
        resolved_name = query.resolve_type_name(receiver, namespace: inference.try(&.current_type_name), free_vars: inference.try(&.current_def).try(&.free_vars))
        if resolved_name
          # A compiled constant (`LSP::Log = ::Log.for(self)`) is recorded
          # as a Constant-kind shell whose parent is the value's type: the
          # constant holds an instance, so its methods are the value type's
          # instance methods (`LSP::Log.info`).
          if constant_types = query.constant_types(resolved_name)
            return {constant_types, false}
          end
          # The compiled index records constants (`CAST_SEGMENT = "..."`)
          # as bare type entries with no methods and no parents: a
          # capitalized receiver resolving to such a shell is a constant
          # value, not a type — fall through to the constant-type path.
          return {[resolved_name], true} unless constant_shell_type?(resolved_name, query)
        end
        # A capitalized name can also be a constant
        # (`CAST_SEGMENT = "__lightweight_cast__"`): when it is not a
        # type, fall back to the recorded constant type.
        if inference
          constant_types = inference.types_for(receiver).select { |type_name| receiver_type_known?(type_name, query) }
          return {constant_types, false} unless constant_types.empty?
        end
        return {[] of String, true}
      end

      if receiver == "self"
        return inference.try(&.self_types) || {[] of String, false}
      end

      if instance_var_name?(receiver) || class_var_name?(receiver)
        return {[] of String, false} unless inference
        types = receiver.starts_with?("@@") ? inference.types_for_class_var(receiver) : inference.instance_var_types_for(receiver)
        known = types.select { |type| !inference.type_parameter?(type) && receiver_type_known?(type, query) }
        return {known, false}
      end

      return {[] of String, false} unless local_name?(receiver)

      if inference
        namespace = inference.current_type_name
        local_types = inference.types_for(receiver).flat_map { |type_name|
          next [] of String if inference.type_parameter?(type_name)
          if receiver_type_known?(type_name, query)
            [type_name]
          elsif resolved = query.resolve_type_name(type_name, namespace: namespace)
            [resolved]
          else
            [] of String
          end
        }.uniq
        return {local_types, false} if !local_types.empty? || inference.local_types.has_key?(receiver) || inference.parameter?(receiver)
      end

      # The receiver may be a self-call (e.g. a `getter!` used without an
      # explicit receiver): resolve the method on the enclosing type. The
      # return type is resolved against that type's namespace, so a bare
      # `Workspace` in `Marmennill::Controller` picks the project type even
      # when another `::Workspace` exists elsewhere.
      if inference
        if self_type_names = inference.self_types[0]?
          return_types = self_type_names.flat_map do |type_name|
            query.methods_for(type_name, class_method: inference.class_method_context?).select(&.name.==(receiver)).flat_map { |method|
              return_type_names(method.return_type, query, namespace: type_name)
            }
          end.uniq
          return {return_types, false} unless return_types.empty?
        end
      end

      {
        query.top_level_methods.select { |method| method.name == receiver }.flat_map { |method|
          return_type_names(method.return_type, query)
        }.uniq,
        false,
      }
    end

    private def safe_chained_call_types(type_names : Array(String), class_method : Bool, method_name : String, query : Query) : {Array(String), Bool}
      non_nil_types = type_names.reject(&.==("Nil")).uniq
      return {type_names.includes?("Nil") ? ["Nil"] : [] of String, false} if non_nil_types.empty?

      resolved_types, _ = chained_call_types(non_nil_types, class_method, method_name, query)
      resolved_types = (resolved_types + ["Nil"]).uniq if type_names.includes?("Nil")
      {resolved_types, false}
    end

    private def chained_call_types(type_names : Array(String), class_method : Bool, method_name : String, query : Query) : {Array(String), Bool}
      if class_method
        valid_types = type_names.select { |type_name| receiver_type_known?(type_name, query) }.uniq
        return {valid_types, false} if method_name == "new"
        return {valid_types, true} if method_name == "class"
      elsif method_name == "class"
        return {type_names.select { |type_name| receiver_type_known?(type_name, query) }.uniq, true}
      elsif projected = TypeUtils.tuple_projection(type_names, method_name)
        return {resolve_types(projected, type_names.first, query), false}
      end

      special_types = type_names.flat_map { |type_name| special_return_type_names(type_name, method_name, query, class_method: class_method) }.uniq
      return {special_types, false} unless special_types.empty?

      return_types = type_names.flat_map do |type_name|
        query.methods_named(type_name, method_name, class_method: class_method).flat_map do |method|
          # `Array(T)#+` returns `Array(T)`: substitute the receiver's
          # concrete element types for the free vars so the chain keeps
          # `Array(X)` instead of an unresolvable `T`.
          return_type = TypeUtils.substitute_free_vars(method.return_type, method.free_vars, type_name)
          return_type_names(return_type, query, namespace: method.owner, self_type: type_name)
        end
      end

      # Compiler-semantic accessors (`ASTNode#type?`, base
      # `Type#parents`/`types?`/`remove_alias`) carry no usable indexed
      # return: apply the known compiler signature so chains through them
      # keep resolving (`n.type?.to_s`, `type.parents.try &.each`).
      if (return_types.empty? || return_types.all?(&.==("Nil"))) && type_names.any? { |t| t.starts_with?("Crystal::") }
        if semantic_return = TypeUtils.semantic_accessor_return(method_name)
          return_types = TypeUtils.expand_type_names(semantic_return)
        end
      end

      {return_types.uniq, false}
    end

    private def receiver_type_known?(type_name : String, query : Query) : Bool
      type_name = type_name.rchop(".class")
      # find_type_info falls back to the first generic specialization
      # (`Dispatcher` → `Dispatcher(T)`), so generic-class receivers like
      # `LSP::RequestMessage` resolve even though the index keys them
      # with their type vars.
      query.find_type_info(type_name) != nil ||
        TypeUtils.array_element_types(type_name) != nil ||
        TypeUtils.hash_value_types(type_name) != nil ||
        TypeUtils.tuple_element_types(type_name) != nil ||
        TypeUtils.named_tuple_type?(type_name)
    end

    # A recorded type entry that carries no methods and no parents is a
    # constant shell (the compiled index stores constants that way), not
    # a real type.
    private def constant_shell_type?(resolved_name : String, query : Query) : Bool
      type = query.find_type_info(resolved_name)
      return false unless type
      type.kind.constant? && type.methods.empty? && type.parent_types.empty?
    end

    # Container element/value types can be bare names (`Array(ArgInfo)`):
    # resolve them against the receiver's namespace so the chain keeps
    # fully-qualified entries. Bare elements from compiler generics
    # (`Array(Arg)` → `Arg`) fail the ambiguous-name tie-break, so fall
    # back to the `Crystal::`-prefixed name when it exists.
    private def resolve_types(types : Array(String), type_name : String, query : Query) : Array(String)
      types.map do |t|
        query.resolve_type_name(t, namespace: type_name) ||
          (query.find_type_info("Crystal::#{t}") ? "Crystal::#{t}" : nil) ||
          t
      end
    end

    private def special_return_type_names(type_name : String, method_name : String, query : Query, *, class_method : Bool = false) : Array(String)
      unless class_method
        case method_name
        when "not_nil!"
          return TypeUtils.expand_type_names(type_name).reject(&.==("Nil"))
        when "tap", "each", "each_with_index", "select", "reject", "reverse_each"
          return [type_name]
        when "merge", "reverse_merge"
          return ["NamedTuple"] if type_name == "NamedTuple" || TypeUtils.named_tuple_type?(type_name)
        when "compact_map"
          return [type_name] if TypeUtils.array_element_types(type_name)
        when "flat_map"
          if element_types = TypeUtils.enumerable_element_types(type_name)
            return ["Array(#{resolve_types(element_types, type_name, query).join(" | ")})"]
          end
        when "flatten"
          if TypeUtils.array_element_types(type_name)
            return [type_name]
          elsif elements = TypeUtils.enumerable_element_types(type_name)
            return [] of String if elements.empty?
            return ["Array(#{resolve_types(elements, type_name, query).join(" | ")})"]
          end
        when "first", "last", "[]", "find!", "reduce"
          if element_types = TypeUtils.array_element_types(type_name)
            return resolve_types(element_types, type_name, query).select { |item| receiver_type_known?(item, query) || query.find_type(item) != nil }
          elsif elements = TypeUtils.enumerable_element_types(type_name)
            return resolve_types(elements, type_name, query)
          elsif value_types = TypeUtils.hash_value_types(type_name)
            return resolve_types(value_types, type_name, query).select { |item| receiver_type_known?(item, query) || query.find_type(item) != nil }
          end
        when "first?", "last?", "[]?", "find", "dig"
          if element_types = TypeUtils.array_element_types(type_name)
            return (resolve_types(element_types, type_name, query) + ["Nil"]).uniq
          elsif elements = TypeUtils.enumerable_element_types(type_name)
            return [] of String if elements.empty?
            return (resolve_types(elements, type_name, query) + ["Nil"]).uniq
          elsif value_types = TypeUtils.hash_value_types(type_name)
            return (resolve_types(value_types, type_name, query) + ["Nil"]).uniq
          elsif value_types = TypeUtils.named_tuple_all_value_types(type_name)
            return (resolve_types(value_types, type_name, query) + ["Nil"]).uniq
          end
        when "fetch"
          if value_types = TypeUtils.hash_value_types(type_name)
            return resolve_types(value_types, type_name, query)
          end
        else
          if value_types = TypeUtils.named_tuple_value_types(type_name, method_name)
            return resolve_types(value_types, type_name, query).select { |item| receiver_type_known?(item, query) || query.find_type(item) != nil }
          end
        end
      end

      if contracts = query.method_contracts_for(type_name, method_name, class_method: class_method)
        contract_types = [] of String
        contracts.each do |contract|
          case contract.kind
          when .preserve_receiver?
            contract_types.concat(contract.types)
          when .return_element?, .return_value?
            contract_types.concat(contract.types)
          when .return_element_or_nil?, .return_value_or_nil?
            contract_types.concat(contract.types)
            contract_types << "Nil"
          end
        end
        contract_types = contract_types.uniq
        unless contract_types.empty?
          # A Nil-only contract on a compiler accessor (`Crystal::Type#parents`
          # returns nil on the base class) is not the real signature: fall
          # through so chained_call_types applies the semantic one.
          unless contract_types.all?(&.==("Nil")) && type_name.starts_with?("Crystal::") && TypeUtils.semantic_accessor_return(method_name)
            # Contracts come from the compiled program, whose return types
            # are bare (e.g. `ASTNode`): resolve them against the receiver's
            # namespace before returning.
            return contract_types.flat_map { |contract_type| return_type_names(contract_type, query, namespace: type_name) }.uniq
          end
        end
      end

      [] of String
    end

    private def return_type_names(return_type : String?, query : Query, namespace : String? = nil, self_type : String? = nil) : Array(String)
      return [] of String unless return_type

      TypeUtils.expand_type_names(return_type).compact_map do |type_name|
        if type_name == "self"
          next self_type || namespace
        end
        resolved = query.resolve_type_name(type_name, namespace) || type_name
        next unless receiver_type_known?(resolved, query)
        resolved
      end
    end
  end
end

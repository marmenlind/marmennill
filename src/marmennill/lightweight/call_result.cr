require "./inference"

module Marmennill::Lightweight
  private class CallResultLookup
    MAX_STEPS = 384
    MAX_FILES =   5

    @steps = 0
    @deadline = Time.instant + 25.milliseconds
    @sources = {} of String => Crystal::ASTNode?
    @definitions = {} of MethodSite => Crystal::Def?
    getter active = Set({MethodSite, String}).new

    def initialize(filename : String?, ast : Crystal::ASTNode?, @read_source : Proc(String, String?)?)
      @sources[filename || ""] = ast
    end

    def available? : Bool
      @steps < MAX_STEPS && Time.instant < @deadline
    end

    def step? : Bool
      @steps += 1
      available?
    end

    def definition(site : MethodSite, expanded_source : String?) : Crystal::Def?
      @definitions.fetch(site) do
        if expanded_source
          return @definitions[site] = parse(expanded_source).as?(Crystal::Def)
        end
        ast = @sources.fetch(site.filename) do
          return if @sources.size >= MAX_FILES || !available?
          @sources[site.filename] = parse_source(site.filename)
        end
        @definitions[site] = ast.try { |root| site.definition_in(root) }
      end
    end

    private def parse_source(filename)
      return unless source = @read_source.try(&.call(filename))
      return if source.bytesize > Inference::MAX_CALL_SOURCE_BYTES
      parse(source)
    rescue File::Error
      nil
    end

    private def parse(source)
      parser = Crystal::Parser.new(source)
      parser.wants_doc = false
      parser.parse
    rescue Crystal::SyntaxException
      nil
    end
  end

  class Inference
    MAX_CALL_SOURCE_BYTES = 256 * 1024
    private MAX_RESULT_BYTES      = 8192

    @call_result_lookup : CallResultLookup?
    @result_self_type : String?
    @result_yield_types : Array(String)?

    def source_call_return_types(method : MethodInfo, call : Crystal::Call, receiver : String, read_source : Proc(String, String?)?) : Array(String)
      return [] of String if method.return_type || !method.accepts?(call) || method.name != call.name
      started = Time.instant
      lookup = @call_result_lookup ||= CallResultLookup.new(@filename, @ast, read_source)
      return [] of String unless lookup.available? && ResultEffects.safe?(call, checking_writes: false)
      types = instantiate_source_result(method, call, receiver)
      result = types && lookup.available? ? nil_last(types) : [] of String
      LSP::Log.info { "[hover] call result #{method.owner}##{method.name}: #{(Time.instant - started).total_milliseconds.round(2)} ms, #{!result.empty?}" }
      result
    end

    private def instantiate_source_result(method : MethodInfo, call : Crystal::Call, receiver : String) : Array(String)?
      return if method.macro || method.abstract_def || method.double_splat || method.args.any? { |arg| arg.splat && !arg.name.empty? }
      return if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
      return unless (lookup = @call_result_lookup) && lookup.step? && (site = MethodSite.for(method))
      receiver = "::" if method.owner == "::"
      key = {site, receiver}
      return unless lookup.active.add?(key)
      begin
        expanded_source = method.expanded_source unless @query.overlay?
        return unless definition = lookup.definition(site, expanded_source)
        return if definition.return_type || definition.abstract? || definition.body.is_a?(Crystal::Nop)
        bindings = @query.generic_bindings_for(method.owner)
        unless method.free_vars.empty?
          free = infer_free_var_bindings(method, call, method.free_vars)
          bindings = bindings.reject { |name, _| method.free_vars.includes?(name) }.merge(free)
        end
        child = Inference.new("", Int32::MAX, Int32::MAX, @query)
        child.infer_instantiated_body(lookup, definition, method, receiver, bindings,
          result_arguments(method, call), result_block_types(method, call, receiver))
      ensure
        lookup.active.delete(key)
      end
    end

    private def result_arguments(method, call)
      arguments = {} of String => Array(String)
      call.args.each_with_index do |arg, i|
        if formal = method.argument_for(i, nil)
          arguments[formal.name] = normalized_types(infer_types(arg))
        end
      end
      call.named_args.try &.each do |actual|
        if formal = method.argument_for(0, actual.name)
          arguments[formal.name] = normalized_types(infer_types(actual.value))
        end
      end
      arguments
    end

    private def result_block_types(method, call, receiver) : Array(String)?
      return unless call.block || call.block_arg
      if block = call.block
        state = current_state
        begin
          seed_block_arg_types(call, block, [receiver], method)
          return unless ResultEffects.safe?(block.body)
          return result_expression(block.body, [] of String)
        ensure
          restore_state(state)
        end
      elsif arg = call.block_arg.as?(Crystal::Var)
        if instantiated_block?(arg) && @result_yield_types
          return @result_yield_types
        end
        outputs = block_output_types(call, receiver, method)
        return outputs unless outputs.empty? || outputs.includes?("_")
      end
      nil
    end

    private def instantiated_block?(arg : Crystal::Var) : Bool
      arg.name == @current_def.try(&.block_arg.try(&.name)) && !@local_types.has_key?(arg.name)
    end

    protected def infer_instantiated_body(lookup, @current_def : Crystal::Def, method : MethodInfo, receiver : String, bindings, arguments, @result_yield_types) : Array(String)?
      @call_result_lookup = lookup
      @current_type_name = method.owner unless method.owner == "::"
      @result_self_type = receiver unless receiver == "::"
      @class_method_context = method.class_method
      unless bindings.empty?
        @method_body = Summary::MethodBody.new.tap { |body| body.bindings << bindings }
      end
      seed_indexed_ivar_types
      if @method_body
        @instance_var_types.transform_values! { |types| types.flat_map { |type| specialized_body_types(type) || [type] }.uniq }
      end
      @current_def.not_nil!.args.each do |arg|
        next if arg.name.empty?
        types = arguments[arg.name]? || arg.default_value.try { |value| result_expression(value, [] of String) }
        set_local_types(arg.name, types || [] of String)
      end

      returns = [] of String
      tail = result_expression(@current_def.not_nil!.body, returns) || return
      types = (returns | tail).reject(&.==("NoReturn"))
      types.empty? ? ["NoReturn"] : types
    end

    private def result_expression(node : Crystal::ASTNode, returns : Array(String), *, used = true) : Array(String)?
      return unless @call_result_lookup.try(&.step?)
      result = case node
               when Crystal::Expressions
                 types = ["Nil"]
                 last = node.expressions.size - 1
                 node.expressions.each_with_index do |expression, i|
                   types = result_expression(expression, returns, used: used && i == last) || return
                   break if types == ["NoReturn"]
                 end
                 types
               when Crystal::Return
                 types = node.exp ? (result_expression(node.exp.not_nil!, returns) || return) : ["Nil"]
                 returns.concat(types.reject(&.==("NoReturn")))
                 ["NoReturn"]
               when Crystal::If, Crystal::Unless
                 result_conditional(node, returns, used)
               when Crystal::Assign
                 result_assignment(node, returns, used)
               when Crystal::MultiAssign
                 result_multi_assignment(node, returns, used)
               when Crystal::Yield
                 used ? @result_yield_types : [] of String
               when Crystal::While, Crystal::Until, Crystal::Case, Crystal::Select, Crystal::ExceptionHandler, Crystal::OpAssign, Crystal::MacroIf, Crystal::MacroFor
                 nil
               when Crystal::Call
                 if used || node.name == "raise"
                   result_call(node, returns)
                 elsif ResultEffects.safe?(node)
                   [] of String
                 end
               else
                 if used
                   result_leaf(node, returns)
                 elsif ResultEffects.safe?(node)
                   [] of String
                 end
               end
      result if result && result.sum(&.bytesize) <= MAX_RESULT_BYTES
    end

    private def result_conditional(node, returns, used) : Array(String)?
      cond = node.cond.single_expression
      condition = result_expression(cond, returns, used: false) || return
      return condition if condition == ["NoReturn"]
      then_truthy = node.is_a?(Crystal::If)

      base = current_state
      refine_result_condition(cond, then_truthy)
      left = result_expression(node.then, returns, used: used) || return
      left_state = current_state
      restore_state(base)
      refine_result_condition(cond, !then_truthy)
      right = result_expression(node.else, returns, used: used) || return
      return right if left == ["NoReturn"]
      if right == ["NoReturn"]
        restore_state(left_state)
        return left
      end

      @local_types = merge_result_locals(left_state[0], @local_types)
      @instance_var_types = merge_result_locals(left_state[1], @instance_var_types)
      @class_var_types = merge_result_locals(left_state[2], @class_var_types)
      @exact_locals.clear
      left | right
    end

    private def refine_result_condition(cond, truthy)
      if cond.is_a?(Crystal::Assign)
        refine_truthiness(cond.target, truthy: truthy)
      else
        apply_condition_refinement(cond, truthy: truthy)
      end
    end

    private def merge_result_locals(left, right)
      (left.keys | right.keys).to_h do |name|
        a = left[name]? || ["Nil"]
        b = right[name]? || ["Nil"]
        {name, a.empty? || b.empty? ? [] of String : a | b}
      end
    end

    private def result_assignment(node, returns, used) : Array(String)?
      return unless ResultEffects.safe?(node.value, checking_writes: false)
      types = result_expression(node.value, returns)
      return types if types == ["NoReturn"]
      case target = node.target
      when Crystal::Var
        set_local_types(target.name, types || [] of String)
      when Crystal::InstanceVar
        @instance_var_types[target.name] = types || [] of String
      when Crystal::ClassVar
        @class_var_types[target.name] = types || [] of String
      else
        return unless ResultEffects.safe?(node.target)
      end
      used ? types : [] of String
    end

    private def result_multi_assignment(node, returns, used) : Array(String)?
      return if used || !node.values.all? { |value| ResultEffects.safe?(value, checking_writes: false) }
      if node.values.size == 1 && node.targets.size > 1
        whole = result_expression(node.values.first, returns)
        return whole if whole == ["NoReturn"]
        values = TypeUtils.tuple_element_types(whole.first) if whole && whole.size == 1
      elsif node.values.size == node.targets.size
        values = node.values.map { |value| result_expression(value, returns) || [] of String }
        return ["NoReturn"] if values.includes?(["NoReturn"])
      end
      node.targets.each_with_index do |target, i|
        return unless target.is_a?(Crystal::Var)
        set_local_types(target.name, values.try(&.[i]?) || [] of String)
      end
      [] of String
    end

    private def result_leaf(node, returns) : Array(String)?
      case node
      when Crystal::NamedTupleLiteral
        parts = [] of String
        node.entries.each do |entry|
          types = result_expression(entry.value, returns) || return
          return types if types == ["NoReturn"]
          parts << "#{entry.key}: #{nil_last(types).join(" | ")}"
        end
        ["NamedTuple(#{parts.join(", ")})"]
      when Crystal::TupleLiteral
        parts = [] of String
        node.elements.each do |element|
          types = result_expression(element, returns) || return
          return types if types == ["NoReturn"]
          parts << join_union_types(types)
        end
        ["Tuple(#{parts.join(", ")})"]
      when Crystal::Var
        types = node.name == "self" ? self_types[0] : types_for(node.name)
        types unless types.empty?
      when Crystal::InstanceVar
        types = @instance_var_types[node.name]? || @current_type_name.try { |name| @query.instance_var_types_for(name, node.name) }
        normalized_types(types) if types && !types.empty?
      when Crystal::ClassVar
        types = @class_var_types[node.name]? || @current_type_name.try { |name| @query.class_var_types_for(name, node.name) }
        normalized_types(types) if types && !types.empty?
      when Crystal::Not, Crystal::IsA, Crystal::RespondsTo
        ["Bool"]
      when Crystal::Self, Crystal::Path, Crystal::Generic,
           Crystal::NilLiteral, Crystal::Nop, Crystal::BoolLiteral, Crystal::NumberLiteral,
           Crystal::CharLiteral, Crystal::StringLiteral, Crystal::StringInterpolation,
           Crystal::SymbolLiteral, Crystal::RegexLiteral, Crystal::Cast, Crystal::NilableCast
        types = normalized_types(infer_types(node))
        types unless types.empty?
      end
    end

    private def result_call(call, returns) : Array(String)?
      return unless ResultEffects.safe?(call, checking_writes: false)
      if call.name == "call" && (block = call.obj.as?(Crystal::Var)) && instantiated_block?(block)
        return @result_yield_types
      end
      if call.name == "nil?" && call.obj && call.args.empty? && !call.block && !call.block_arg
        return ["Bool"]
      end
      obj = Lightweight.call_receiver(call)
      receivers = if obj
                    result_expression(obj, returns)
                  elsif call.global? || self_types[0].empty?
                    ["::"]
                  else
                    self_types[0]
                  end
      return unless receivers
      return receivers if receivers == ["NoReturn"]
      class_method = class_receiver?(obj)
      result = [] of String
      receivers.each do |receiver|
        matches = result_methods(receiver, class_method, call, returns)
        if matches.empty? && !obj && receiver != "::"
          matches = result_methods("::", false, call, returns)
          receiver = "::"
        end
        return unless matches.size == 1
        method = matches.first
        types = if method.returns_block
                  result_block_types(method, call, receiver)
                elsif method.return_type
                  method_return_types(method, call, receiver)
                else
                  instantiate_source_result(method, call, receiver)
                end
        return if !types || types.empty?
        result |= types
      end
      result.reject!(&.==("NoReturn")) if result.size > 1
      result
    end

    private def result_methods(receiver, class_method, call, returns)
      candidates = if receiver == "::"
                     @query.top_level_methods.select { |method| method.name == call.name }
                   else
                     @query.methods_named(receiver, call.name, class_method: class_method, include_macros: false)
                   end
      matches = candidates.select(&.accepts?(call))
      return matches if matches.size <= 1
      @query.applicable_methods(matches, receiver, call, strict: true) do |arg|
        types = result_expression(arg, returns) || [] of String
        class_receiver?(arg.single_expression) ? types.map { |name| "#{name}.class" } : types
      end
    end

    private def nil_last(types)
      types.includes?("Nil") && types.size > 1 ? types.reject(&.==("Nil")) + ["Nil"] : types
    end

    private class ResultEffects < Crystal::Visitor
      getter? safe = true

      def self.safe?(node, *, checking_writes = true)
        visitor = new(checking_writes)
        node.accept(visitor)
        visitor.safe?
      end

      def initialize(@checking_writes : Bool)
        @remaining = 384
      end

      def visit_any(node)
        @remaining -= 1
        @safe = false if @remaining < 0
        @safe
      end

      def visit(node : Crystal::Def | Crystal::ProcLiteral)
        false
      end

      def visit(node : Crystal::Return | Crystal::Break | Crystal::MacroExpression | Crystal::MacroIf | Crystal::MacroFor)
        @safe = false
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign | Crystal::MultiAssign | Crystal::TypeDeclaration | Crystal::Next)
        @safe = false if @checking_writes
        @safe
      end

      def visit(node : Crystal::ASTNode)
        @safe
      end
    end
  end
end

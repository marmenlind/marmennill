require "compiler/crystal/syntax"

module Marmennill::Lightweight::YieldBody
  extend self

  def capture(definition : Crystal::Def) : String?
    return if definition.double_splat
    return if (splat = definition.splat_index) && definition.args[splat].restriction
    return unless body = extract_body(definition.body)
    Crystal::Def.new(definition.name, definition.args, body, splat_index: definition.splat_index).to_s
  end

  private def extract_body(node : Crystal::ASTNode) : Crystal::ASTNode?
    case node
    when Crystal::Expressions
      kept = [] of Crystal::ASTNode
      last_yield_index = nil
      unsupported_after_yield = false
      node.expressions.each do |statement|
        if sub = extract_body(statement)
          return nil if unsupported_after_yield
          kept << sub
          last_yield_index = kept.size - 1
        elsif contains_yield?(statement)
          return nil
        elsif statement.is_a?(Crystal::Assign) && statement.target.is_a?(Crystal::Var) &&
              (simple_value?(statement.value) || forwards_rest?(statement.value))
          kept << statement
        elsif statement.is_a?(Crystal::OpAssign) && statement.op == "||" && statement.target.is_a?(Crystal::Var) && simple_value?(statement.value)
          kept << statement
        elsif statement.is_a?(Crystal::Assign) && statement.target.is_a?(Crystal::Var) &&
              (eh = statement.value.as?(Crystal::ExceptionHandler)) &&
              (unwrapped = unwrap_exception_handler(eh)) && simple_value?(unwrapped)
          kept << Crystal::Assign.new(statement.target, unwrapped)
        elsif guard_statement?(statement)
          kept << statement
        elsif discarded_value?(statement)
          next
        else
          return nil if last_yield_index.nil?
          unsupported_after_yield = true
        end
      end
      return nil unless last_yield_index
      slice = kept[0..last_yield_index]
      slice.size == 1 ? slice.first : Crystal::Expressions.new(slice)
    when Crystal::If, Crystal::Unless
      return nil unless simple_condition?(node.cond)
      then_body = extract_body(node.then)
      return nil if then_body.nil? && contains_yield?(node.then)
      else_body = extract_body(node.else)
      return nil if else_body.nil? && contains_yield?(node.else)
      return nil unless then_body || else_body
      node.is_a?(Crystal::If) ? Crystal::If.new(node.cond, then_body || Crystal::Nop.new, else_body || Crystal::Nop.new) : Crystal::Unless.new(node.cond, then_body || Crystal::Nop.new, else_body || Crystal::Nop.new)
    when Crystal::Yield
      yield_site?(node) ? node : nil
    when Crystal::Assign
      node if node.target.is_a?(Crystal::Var) && yield_site?(node.value)
    when Crystal::TupleLiteral
      return unless node.elements.all? { |part| yield_site?(part) || simple_value?(part) }
      sites = node.elements.select(Crystal::Yield)
      Crystal::Expressions.from(sites.map(&.as(Crystal::ASTNode))) unless sites.empty?
    when Crystal::While, Crystal::Until
      return unless simple_value?(node.cond) && node.body.is_a?(Crystal::Call | Crystal::Yield)
      extract_body(node.body)
    when Crystal::Return
      value = node.exp.try(&.single_expression)
      node if value && yield_site?(value)
    when Crystal::ExceptionHandler
      if inner = unwrap_exception_handler(node)
        return extract_body(inner)
      end
      return if node.else || node.ensure
      body = extract_body(node.body) || return
      rescues = [] of Crystal::Rescue
      node.rescues.try &.each do |branch|
        other = extract_body(branch.body) || return
        rescues << Crystal::Rescue.new(other, branch.types, branch.name)
      end
      Crystal::ExceptionHandler.new(body, rescues)
    when Crystal::Call
      block = node.block
      return nil unless block && !block.unpacks && !block.splat_index && simple_call_arguments?(node)
      inner = extract_body(block.body)
      return nil unless inner
      cloned = node.clone
      cloned.block.not_nil!.body = inner
      cloned
    else
      nil
    end
  end

  private class YieldDetector < Crystal::Visitor
    getter? found = false

    def visit(node : Crystal::Yield)
      @found = true; false
    end

    def visit(node : Crystal::Def | Crystal::Macro | Crystal::ClassDef | Crystal::ModuleDef)
      false
    end

    def visit(node : Crystal::ASTNode)
      !@found
    end
  end

  private def contains_yield?(node : Crystal::ASTNode) : Bool
    return false if node.is_a?(Crystal::Nop)
    detector = YieldDetector.new
    node.accept(detector)
    detector.found?
  end

  private def simple_condition?(node : Crystal::ASTNode) : Bool
    case node = node.single_expression
    when Crystal::Assign           then node.target.is_a?(Crystal::Var) && simple_value?(node.value)
    when Crystal::Not              then simple_condition?(node.exp)
    when Crystal::IsA              then simple_value?(node.obj)
    when Crystal::And, Crystal::Or then simple_condition?(node.left) && simple_condition?(node.right)
    else                                simple_value?(node)
    end
  end

  private def unwrap_exception_handler(node : Crystal::ExceptionHandler) : Crystal::ASTNode?
    return nil if node.else || node.ensure.try { |cleanup| contains_yield?(cleanup) }
    if rescues = node.rescues
      return nil unless rescues.all? { |r| !contains_yield?(r.body) && exit_statement?(r.body) }
    end
    node.body
  end

  private def guard_statement?(node : Crystal::ASTNode) : Bool
    return false unless node.is_a?(Crystal::If | Crystal::Unless)
    return false unless simple_condition?(node.cond)
    (exit_statement?(node.then) && discarded_value?(node.else)) ||
      (discarded_value?(node.then) && exit_statement?(node.else))
  end

  private def exit_statement?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::Return, Crystal::Next, Crystal::Break
      true
    when Crystal::Call
      !node.obj && node.name == "raise"
    when Crystal::Expressions
      !node.expressions.empty? && exit_statement?(node.expressions.last)
    when Crystal::If, Crystal::Unless
      exit_statement?(node.then) && exit_statement?(node.else)
    else
      false
    end
  end

  private def discarded_value?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::If, Crystal::Unless
      simple_value?(node.cond) && discarded_value?(node.then) && discarded_value?(node.else)
    when Crystal::Nop
      true
    else
      simple_value?(node)
    end
  end

  private def yield_site?(node : Crystal::ASTNode) : Bool
    return false unless node.is_a?(Crystal::Yield)
    return false if node.scope.try { |scope| !simple_value?(scope) }
    return false unless node.scope || !node.exps.empty?
    node.exps.all? do |exp|
      simple_value?(exp) || (exp.is_a?(Crystal::Assign) && exp.target.is_a?(Crystal::InstanceVar) && simple_value?(exp.value))
    end
  end

  private def simple_value?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::Var, Crystal::InstanceVar, Crystal::Path, Crystal::Generic,
         Crystal::StringLiteral, Crystal::NumberLiteral, Crystal::CharLiteral,
         Crystal::SymbolLiteral, Crystal::BoolLiteral, Crystal::NilLiteral
      true
    when Crystal::StringInterpolation
      node.expressions.all? { |expr| simple_value?(expr) }
    when Crystal::TupleLiteral
      node.elements.all? { |part| simple_value?(part) }
    when Crystal::Call
      simple_call_arguments?(node) && (!node.block || !contains_yield?(node.block.not_nil!.body))
    else
      false
    end
  end

  private def simple_call_arguments?(call : Crystal::Call) : Bool
    !call.block_arg && (!call.obj || simple_value?(call.obj.not_nil!)) &&
      call.args.all? { |arg| simple_value?(arg) } &&
      !call.named_args.try(&.any? { |arg| !simple_value?(arg.value) })
  end

  private def forwards_rest?(value)
    value.is_a?(Crystal::Call) && !value.obj && !value.global? && !value.block && !value.block_arg &&
      value.args.size == 1 && value.args.first.as?(Crystal::Splat).try(&.exp).is_a?(Crystal::Var) &&
      !value.named_args.try(&.any? { |arg| !simple_value?(arg.value) })
  end
end

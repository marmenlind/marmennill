require "compiler/crystal/syntax"

module Marmennill::Lightweight::YieldBody
  extend self

  def capture(definition : Crystal::Def) : String?
    return if definition.double_splat
    if splat = definition.splat_index
      return unless definition.args[splat].name.empty?
    end
    body = definition.body
    if body.is_a?(Crystal::ExceptionHandler)
      return if body.rescues || body.else || body.ensure.try { |cleanup| contains_yield?(cleanup) }
      body = body.body
    end
    return unless body = extract_body(body)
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
        elsif statement.is_a?(Crystal::Assign) && statement.target.is_a?(Crystal::Var) && simple_value?(statement.value)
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
    def visit(node : Crystal::Yield); @found = true; false; end
    def visit(node : Crystal::Def | Crystal::Macro | Crystal::ClassDef | Crystal::ModuleDef); false; end
    def visit(node : Crystal::ASTNode); !@found; end
  end

  private def contains_yield?(node : Crystal::ASTNode) : Bool
    return false if node.is_a?(Crystal::Nop)
    detector = YieldDetector.new
    node.accept(detector)
    detector.found?
  end

  private def simple_condition?(node : Crystal::ASTNode) : Bool
    case node = node.single_expression
    when Crystal::Assign          then node.target.is_a?(Crystal::Var) && simple_value?(node.value)
    when Crystal::Not             then simple_condition?(node.exp)
    when Crystal::IsA             then simple_value?(node.obj)
    when Crystal::And, Crystal::Or then simple_condition?(node.left) && simple_condition?(node.right)
    else                               simple_value?(node)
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
    node.is_a?(Crystal::Yield) && !node.scope && !node.exps.empty? && node.exps.all? { |exp| simple_value?(exp) }
  end

  private def simple_value?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::Var, Crystal::InstanceVar, Crystal::Path, Crystal::Generic,
         Crystal::StringLiteral, Crystal::NumberLiteral, Crystal::CharLiteral,
         Crystal::SymbolLiteral, Crystal::BoolLiteral, Crystal::NilLiteral
      true
    when Crystal::StringInterpolation
      node.expressions.all? { |expr| simple_value?(expr) }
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
end

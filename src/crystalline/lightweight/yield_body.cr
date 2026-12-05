require "compiler/crystal/syntax"

module Crystalline::Lightweight::YieldBody
  extend self

  def capture(definition : Crystal::Def) : String?
    return if definition.double_splat
    if splat = definition.splat_index
      return unless definition.args[splat].name.empty?
    end
    body = definition.body
    statements = body.is_a?(Crystal::Expressions) ? body.expressions : [body]
    site = nil
    statements.each_with_index do |statement, index|
      if yield_site?(statement)
        return if site
        site = index
      elsif statement.is_a?(Crystal::Assign)
        return unless statement.target.is_a?(Crystal::Var) && simple_value?(statement.value)
      else
        return unless simple_value?(statement)
      end
    end
    return unless site
    Crystal::Def.new(definition.name, definition.args, statements[0..site], splat_index: definition.splat_index).to_s
  end

  private def yield_site?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::Yield
      !node.scope && !node.exps.empty? && node.exps.all? { |exp| simple_value?(exp) }
    when Crystal::Call
      block = node.block
      !!(block && !block.unpacks && !block.splat_index && block.body.is_a?(Crystal::Yield) &&
        yield_site?(block.body) && simple_call_arguments?(node))
    else
      false
    end
  end

  private def simple_value?(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::Var, Crystal::InstanceVar, Crystal::Path, Crystal::Generic,
         Crystal::StringLiteral, Crystal::NumberLiteral, Crystal::CharLiteral,
         Crystal::SymbolLiteral, Crystal::BoolLiteral, Crystal::NilLiteral
      true
    when Crystal::Call
      !node.block && simple_call_arguments?(node)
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

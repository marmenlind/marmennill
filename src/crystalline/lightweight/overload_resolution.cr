module Crystalline::Lightweight
  struct MethodInfo
    def accepts?(call : Crystal::Call) : Bool
      return false unless yields == !!(call.block || call.block_arg)
      return true if call.args.any? { |arg| arg.is_a?(Crystal::Splat) || arg.is_a?(Crystal::DoubleSplat) }
      splat = args.index(&.splat)
      count = call.args.size
      limit = splat || args.size
      return false if count > limit && !(splat && !args[splat].name.empty?)
      if splat && (restriction = args[splat].restriction) && !restriction.starts_with?('*') && count <= splat
        return false
      end
      positional = Math.min(count, limit)
      named = call.named_args
      named.try &.each do |actual|
        if index = args.index { |arg| arg.keyword == actual.name }
          return false if index == splat || index < positional
        elsif !double_splat
          return false
        end
      end
      if (restriction = double_splat.try(&.restriction)) && !restriction.starts_with?("**")
        return false unless named.try(&.any? { |actual| args.none? { |arg| arg.keyword == actual.name } })
      end
      args.each_with_index.all? do |arg, i|
        arg.splat || arg.optional || i < positional || named.try(&.any? { |actual| actual.name == arg.keyword })
      end
    end

    def argument_for(index : Int32, name : String?)
      if name
        args.find { |arg| arg.keyword == name } || double_splat
      elsif splat = args.index(&.splat)
        args[Math.min(splat, index)]
      else
        args[index]?
      end
    end
  end

  class Query
    def applicable_methods(methods : Array(MethodInfo), receiver : String, call : Crystal::Call, *, require_signature = false, &infer : Crystal::ASTNode -> Array(String)) : Array(MethodInfo)
      matches = methods.select(&.accepts?(call))
      return require_signature ? matches : methods if matches.empty?
      return matches if matches.size == 1
      arguments = call.args.map_with_index { |arg, i| {i, nil.as(String?), infer.call(arg)} }
      call.named_args.try &.each { |arg| arguments << {0, arg.name, infer.call(arg.value)} }
      return matches unless arguments.all? { |_, _, types| types.size == 1 }

      depths = arguments.map { |_, _, types| type_hierarchy_depths(types.first) }
      scores = matches.map do |method|
        score = 0
        arguments.each_with_index do |(i, name, types), position|
          restriction = method.argument_for(i, name).try(&.restriction)
          type = types.first
          rank = arg_specificity(type, depths[position], method, receiver, restriction)
          break score = -1 unless rank
          score += rank
        end
        score
      end
      first = scores.index { |score| score >= 0 }
      return matches unless first
      owner = matches[first].owner
      candidates = matches.zip(scores).select { |method, score| method.owner == owner && score >= 0 }
      best = candidates.max_of(&.[1])
      candidates.compact_map { |method, score| method if score == best }
    end
  end
end

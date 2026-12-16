module Marmennill::Lightweight
  class MethodInfo
    def accepts?(call : Crystal::Call) : Bool
      return false unless yields == !!(call.block || call.block_arg)
      if call.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
        return true if double_splat
        return !call.named_args.try(&.any? { |actual| args.none? { |arg| !arg.splat && arg.keyword == actual.name } })
      end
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

    def each_actual(call : Crystal::Call, &)
      call.args.each_with_index { |arg, i| yield argument_for(i, nil), arg }
      call.named_args.try &.each { |arg| yield argument_for(0, arg.name), arg.value }
    end

    def bound_arguments(call, &)
      arguments = {} of String => Array(String)
      each_actual(call) { |formal, actual| arguments[formal.name] = yield actual if formal }
      arguments
    end

    def returns_argument? : Bool
      !!returned_arg && (return_type.nil? || origin.accessor?)
    end

    def returned_argument(call : Crystal::Call) : Crystal::ASTNode?
      return unless param = returned_arg
      call.named_args.try &.each do |arg|
        return arg.value if argument_for(0, arg.name).try(&.name) == param
      end
      call.args.each_with_index do |arg, i|
        break if arg.is_a?(Crystal::Splat) || arg.is_a?(Crystal::DoubleSplat)
        return arg if argument_for(i, nil).try(&.name) == param
      end
      nil
    end
  end

  class Query
    MAX_ARGUMENT_COMBINATIONS = 64

    def accepts_argument_types?(method : MethodInfo, receiver : String, restriction : String, types : Array(String)) : Bool
      types.all? { |type| arg_specificity(type, type_hierarchy_depths(type), method, receiver, restriction, strict: true) }
    end

    def accepts_call_arguments?(method : MethodInfo, receiver : String, call : Crystal::Call, & : Crystal::ASTNode -> Array(String)) : Bool
      method.each_actual(call) do |formal, actual|
        next unless restriction = formal.try(&.restriction)
        types = yield actual
        return false if types.empty? || !accepts_argument_types?(method, receiver, restriction, types)
      end
      true
    end

    def match_super(receiver : String, name : String, class_method : Bool, call : Crystal::Call, &infer : Crystal::ASTNode -> Array(String)) : MethodInfo?
      matches = match_receiver_methods(receiver, call, class_method: class_method, super_name: name, &infer)
      matches.first if matches.size == 1
    end

    def match_receiver_methods(receiver : String, call : Crystal::Call, *, class_method : Bool, super_name : String? = nil, &infer : Crystal::ASTNode -> Array(String)) : Array(MethodInfo)
      name = super_name || call.name
      candidates = [] of MethodInfo
      return candidates unless entry = resolve_type_entry(receiver)
      yields = !!(call.block || call.block_arg)
      root = {receiver, class_method}
      pending = super_name ? method_parents(receiver, entry, class_method).reverse! : [root]
      visited = Set(typeof(root)).new
      visited << root if super_name
      found_declaration = false
      while ancestor = pending.pop?
        next unless visited.add?(ancestor)
        parent, on_class = ancestor
        next unless entry = resolve_type_entry(parent)
        _, owner, mapping = entry
        direct = direct_type_methods(owner, replace_overlaid: true).select do |method|
          method.name == name && method.class_method == on_class && method.yields == yields && !method.macro
        end
        unless direct.empty?
          pending.clear if super_name && !found_declaration
          found_declaration = true
          candidates.concat(specialize_methods(direct.reject(&.abstract_def), parent, mapping))
          break if name == "initialize"
        end
        pending.concat(method_parents(parent, entry, on_class).reverse!)
      end
      applicable_methods(candidates, receiver, call, strict: true, &infer)
    end

    private def method_parents(receiver, entry, class_method)
      _, owner, mapping = entry
      mixins, superclass = type_parents(owner, class_method)
      parents = specialize_parents(mixins, mapping).map do |mixin|
        {mixin == "self" ? receiver : resolve_parent_name(mixin, receiver), false}
      end
      if superclass
        name = mapping ? substitute_type_vars(superclass, mapping).not_nil! : superclass
        parents << {resolve_parent_name(name, receiver), class_method}
      end
      parents
    end

    def instantiated_super_return(receiver : String, class_method : Bool, method : MethodInfo, call : Crystal::Call, &infer : Crystal::ASTNode -> Array(String)) : String?
      return unless method.location && (summary = @summary.try(&.type(receiver)))
      return if call.block || call.block_arg || @overlay.try(&.source_files.includes?(method.location.try(&.original_filename)))
      arguments = method.bound_arguments(call, &infer)
      return unless arguments.size == call.args.size + (call.named_args.try(&.size) || 0)
      types = summary.methods_named(method.name).compact_map do |instance|
        next unless instance.location == method.location && instance.class_method == class_method
        next unless instance.args.size == arguments.size
        same_arguments = arguments.all? do |name, actual|
          actual.size == 1 && instance.args.find(&.name.==(name)).try(&.restriction.try(&.lchop("::"))) == actual.first
        end
        instance.return_type if same_arguments
      end.uniq
      types.first if types.size == 1
    end

    def applicable_methods(methods : Array(MethodInfo), receiver : String, call : Crystal::Call, *, require_signature = false, strict = false, &infer : Crystal::ASTNode -> Array(String)) : Array(MethodInfo)
      matches = methods.select(&.accepts?(call))
      return (require_signature || strict) ? matches : methods if matches.empty?
      return matches if matches.size == 1 && !strict
      return matches if strict && call.args.any? { |arg| arg.is_a?(Crystal::Splat) || arg.is_a?(Crystal::DoubleSplat) }
      arguments = call.args.map_with_index { |arg, i| {i, nil.as(String?), infer.call(arg)} }
      call.named_args.try &.each { |arg| arguments << {0, arg.name, infer.call(arg.value)} }
      domains = arguments.map(&.[2])
      if domains.any?(&.empty?)
        return matches if strict || domains.all?(&.empty?)
        known_depths = domains.flatten.uniq.to_h { |type| {type, type_hierarchy_depths(type)} }
        pruned = matches.select do |method|
          arguments.all? do |i, name, types|
            next true if types.empty?
            restriction = method.argument_for(i, name).try(&.restriction)
            types.any? { |type| arg_specificity(type, known_depths[type], method, receiver, restriction) }
          end
        end
        return pruned.empty? ? matches : pruned
      end
      if domains.all? { |types| types.size == 1 }
        return rank_overloads(matches, receiver, arguments, domains.map(&.first), strict, fallback: !strict)
      end
      return matches if strict

      depths = domains.flatten.uniq.to_h { |type| {type, type_hierarchy_depths(type)} }
      viable = matches.select do |method|
        arguments.all? do |i, name, types|
          restriction = method.argument_for(i, name).try(&.restriction)
          types.any? { |type| arg_specificity(type, depths[type], method, receiver, restriction) }
        end
      end
      return matches if viable.empty?
      return viable if viable.size == 1

      combinations = 1
      domains.each do |types|
        return viable if types.size > MAX_ARGUMENT_COMBINATIONS // combinations
        combinations *= types.size
      end
      selected = [] of MethodInfo
      Indexable.each_cartesian(domains, reuse: true) do |members|
        selected |= rank_overloads(viable, receiver, arguments, members, false, fallback: false, cached_depths: depths)
        break if selected.size == viable.size
      end
      selected.empty? ? viable : selected
    end

    private def rank_overloads(matches, receiver, arguments, members, strict, *, fallback, cached_depths : Hash(String, Hash(String, Int32))? = nil)
      depths = members.map { |member| cached_depths ? cached_depths[member] : type_hierarchy_depths(member) }
      scores = matches.map do |method|
        score = 0
        arguments.each_with_index do |(i, name, _), position|
          restriction = method.argument_for(i, name).try(&.restriction)
          type = members[position]
          rank = arg_specificity(type, depths[position], method, strict ? method.owner : receiver, restriction, strict: strict)
          break score = -1 unless rank
          score += rank
        end
        score
      end
      first = scores.index { |score| score >= 0 }
      return fallback ? matches : [] of MethodInfo unless first
      owner = matches[first].owner
      candidates = matches.zip(scores).select { |method, score| method.owner == owner && score >= 0 }
      if strict && candidates.size > 1
        compatible = candidates.map(&.[0])
        compatible.reject!(&.double_splat) if compatible.any? { |method| !method.double_splat }
        compatible.reject!(&.args.any?(&.splat)) if compatible.any? { |method| method.args.none?(&.splat) }
        return compatible.select do |method|
          compatible.all? do |other|
            arguments.all? do |i, name, _|
              narrower_restriction?(method.argument_for(i, name).try(&.restriction), other.argument_for(i, name).try(&.restriction), method, other)
            end
          end
        end
      end
      best = candidates.max_of(&.[1])
      best_methods = candidates.compact_map { |method, score| method if score == best }
      if best_methods.size > 1
        best_methods.reject!(&.double_splat) if best_methods.any? { |method| !method.double_splat }
        best_methods.reject!(&.args.any?(&.splat)) if best_methods.any? { |method| method.args.none?(&.splat) }
      end
      best_methods
    end

    private def narrower_restriction?(restriction : String?, other_restriction : String?, method : MethodInfo, other : MethodInfo) : Bool
      return true if restriction == other_restriction || other_restriction.nil? || other_restriction == "_"
      return false unless restriction
      TypeUtils.expand_type_names(restriction).all? do |part|
        type = part == "self" ? method.owner : (resolve_type_name(part, namespace: method.owner) || part)
        arg_specificity(type, type_hierarchy_depths(type), other, other.owner, other_restriction, strict: true)
      end
    end
  end
end

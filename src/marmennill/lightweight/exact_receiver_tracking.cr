module Marmennill::Lightweight
  module ExactReceiverTracking
    @exact_locals = {} of String => Set(String)

    def exact_types_for(name : String) : Set(String)
      if exact = @exact_locals[name]?
        exact.map(&.lchop("::")).to_set
      else
        Set(String).new
      end
    end

    def exact_receiver_types(node : Crystal::ASTNode) : Set(String)
      exact_types(node).map(&.lchop("::")).to_set
    end

    private def exact_types(node : Crystal::ASTNode) : Set(String)
      case node
      when Crystal::Expressions
        node.expressions.last?.try { |last| exact_expression_result_types(last) } || Set(String).new
      when Crystal::ExceptionHandler
        exact_expression_result_types(node.body)
      when Crystal::Var
        node.name == "self" ? Set(String).new : exact_types_for(node.name)
      when Crystal::Path, Crystal::Generic
        if (type = type_expression_name(node)) && (info = @query.find_type(type)) && (info.kind.class? || info.kind.struct?)
          return Set{"#{type}.class"}
        end
        Set(String).new
      when Crystal::Assign, Crystal::OpAssign
        exact_types(node.value)
      when Crystal::NilLiteral
        Set{"Nil"}
      when Crystal::BoolLiteral
        Set{"Bool"}
      when Crystal::CharLiteral
        Set{"Char"}
      when Crystal::StringLiteral, Crystal::StringInterpolation
        Set{"String"}
      when Crystal::SymbolLiteral
        Set{"Symbol"}
      when Crystal::RegexLiteral
        Set{"Regex"}
      when Crystal::NumberLiteral
        Set{Lightweight.number_kind_name(node.kind)}
      when Crystal::ArrayLiteral, Crystal::HashLiteral
        if name = node.name
          type_name = type_expression_name(name)
          return Set(String).new unless type_name && !@query.abstract_or_module?(type_name)
          return Set(String).new if name.is_a?(Crystal::Path) && type_name.includes?('(')
          exact_constructor_types(Crystal::Call.new(name, "new"))
        else
          normalized_types(infer_types(node)).to_set
        end
      when Crystal::NamedTupleLiteral, Crystal::TupleLiteral, Crystal::ProcLiteral
        normalized_types(infer_types(node)).to_set
      when Crystal::Call
        exact_call_types(node)
      when Crystal::If, Crystal::Unless
        then_exact = exact_expression_result_types(node.then)
        else_exact = exact_expression_result_types(node.else)
        return Set(String).new if then_exact.empty? && else_exact.empty?
        merge_exact_types(infer_expression_result_types(node.then), then_exact,
          infer_expression_result_types(node.else), else_exact)
      when Crystal::Case
        branches = node.whens.map(&.body)
        if else_branch = node.else
          branches << else_branch
        end
        merged_types = [] of String
        merged_exact = Set(String).new
        branches.each_with_index do |branch, index|
          exact = exact_expression_result_types(branch)
          types = infer_expression_result_types(branch)
          merged_exact = index.zero? ? exact : merge_exact_types(merged_types, merged_exact, types, exact)
          merged_types = (merged_types + normalized_types(types)).uniq
        end
        merged_exact
      when Crystal::Or
        left_exact = exact_types(node.left).reject(&.==("Nil")).to_set
        right_exact = exact_types(node.right)
        return Set(String).new if left_exact.empty? && right_exact.empty?
        left_types = infer_types(node.left).reject(&.==("Nil"))
        right_types = infer_types(node.right)
        merge_exact_types(left_types, left_exact, right_types, right_exact)
      when Crystal::And
        right_exact = exact_types(node.right)
        return Set(String).new if right_exact.empty?
        left_types = infer_types(node.left)
        left_types.includes?("Nil") ? (right_exact | Set{"Nil"}) : right_exact
      else
        Set(String).new
      end
    end

    private def exact_expression_result_types(node : Crystal::ASTNode) : Set(String)
      return exact_types(node) unless node.is_a?(Crystal::Expressions)
      return Set(String).new unless last = node.expressions.last?
      return exact_types(last) if node.expressions.size == 1

      saved_state = current_state
      begin
        node.expressions[0...-1].each do |expression|
          process_node(expression, apply_cursor_bounds: false)
        end
        exact_types(last)
      ensure
        restore_state(saved_state)
      end
    end

    private def exact_call_types(node : Crystal::Call) : Set(String)
      return Set(String).new if node.super?
      return exact_constructor_types(node) if node.name == "new"
      if node.name == "allocate" && (object = node.obj) && (target_type = type_expression_name(object))
        return Set{target_type} if !@query.abstract_or_module?(target_type) && @query.find_type(target_type)
      end
      if object = node.obj
        return exact_types(object).reject(&.==("Nil")).to_set if node.name == "not_nil!"
        return exact_types(object) if node.name == "tap"
        object_exact = exact_types(object)
        return Set(String).new if object_exact.empty?
        preserved = Set(String).new
        object_exact.each do |type_name|
          found = @query.methods_named(type_name, node.name, class_method: false)
          applicable = applicable_methods(found, type_name, node)
          if !applicable.empty? && applicable.all? { |method| method.return_type == "self" }
            preserved << type_name
          end
        end
        return preserved
      end
      if (def_node = find_same_file_def(node)) && def_node.return_type.nil?
        if (body = def_node.body.as?(Crystal::Expressions)) && (last = body.expressions.last?) && last.simple_literal?
          return exact_types(last)
        end
        return same_file_def_result(def_node) { |body| exact_expression_result_types(body) } || Set(String).new
      end
      Set(String).new
    end

    private def exact_constructor_types(node : Crystal::Call) : Set(String)
      target_type = if object = node.obj
                      if object.is_a?(Crystal::Var) && (exact = @exact_locals[object.name]?) && exact.size == 1 && exact.first.ends_with?(".class")
                        exact.first.rchop(".class")
                      else
                        type_expression_name(object)
                      end
                    elsif class_method_context?
                      @yield_receiver || @current_type_name
                    end
      return Set(String).new unless target_type && !@query.abstract_or_module?(target_type) && @query.find_type(target_type)
      found = @query.methods_named(target_type, "new", class_method: true)
      return Set{target_type} if found.empty?
      applicable = applicable_methods(found, target_type, node)
      return Set(String).new if applicable.empty? || !applicable.all?(&.generated_new)
      types = applicable.flat_map { |method| method_return_types(method, node, target_type) }.uniq
      (types.empty? ? [target_type] : normalized_types(types)).to_set
    end

    private def merge_exact_types(types_a : Array(String), exact_a : Set(String)?, types_b : Array(String), exact_b : Set(String)?) : Set(String)
      return Set(String).new if (!exact_a || exact_a.empty?) && (!exact_b || exact_b.empty?)

      norm_a = normalized_types(types_a)
      norm_b = normalized_types(types_b)
      merged = norm_a | norm_b
      exact = merged.each_with_object(Set(String).new) do |type_name, result|
        next if norm_a.includes?(type_name) && !exact_a.try(&.includes?(type_name))
        next if norm_b.includes?(type_name) && !exact_b.try(&.includes?(type_name))
        result << type_name
      end
      remove_exact_ancestors!(merged, exact)
      exact
    end

    private def remove_exact_ancestors!(types : Array(String), exact : Set(String)) : Nil
      return if types.size < 2 || exact.empty?

      types.each do |ancestor|
        if exact.includes?(ancestor) && types.any? { |candidate| @query.subtype_of?(candidate, ancestor) }
          exact.delete(ancestor)
        end
      end
    end

    private def merge_branch_exact_types(
      base_types : Hash(String, Array(String)),
      left_types : Hash(String, Array(String)),
      right_types : Hash(String, Array(String)),
      base_exact : Hash(String, Set(String)),
      left_exact : Hash(String, Set(String)),
      right_exact : Hash(String, Set(String)),
    ) : Hash(String, Set(String))
      merged = {} of String => Set(String)
      (base_exact.keys | left_exact.keys | right_exact.keys).each do |name|
        l_types = left_types[name]?
        r_types = right_types[name]?
        l_exact = (l_types ? left_exact : base_exact)[name]?
        r_exact = (r_types ? right_exact : base_exact)[name]?
        combined = merge_exact_types(l_types || base_types[name]? || [] of String, l_exact,
          r_types || base_types[name]? || [] of String, r_exact)
        merged[name] = combined unless combined.empty?
      end
      merged
    end
  end
end

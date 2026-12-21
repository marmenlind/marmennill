module Marmennill::Lightweight
  class Inference
    private def case_assignment(subject : Crystal::ASTNode?)
      while subject.is_a?(Crystal::Call)
        subject = subject.obj.try(&.single_expression)
      end
      subject.as?(Crystal::Assign)
    end

    private def case_target(subject : Crystal::ASTNode?)
      target = subject.is_a?(Crystal::Assign) ? subject.target : subject
      target.as?(Crystal::Var | Crystal::InstanceVar | Crystal::ClassVar)
    end

    private def process_case(node : Crystal::Case, *, apply_cursor_bounds : Bool)
      subject = node.cond
      selected = nil
      if apply_cursor_bounds
        if subject && contains_cursor?(subject)
          process_node(subject)
          return
        end
        node.whens.each do |arm|
          if cond = arm.conds.find { |c| contains_cursor?(c) }
            @implicit_obj_types = subject.try { |obj| infer_types(obj) }
            process_node(cond)
            return
          end
          selected = arm.body if !selected && contains_cursor?(arm.body)
        end
        selected = node.else if node.else.try { |branch| contains_cursor?(branch) }
      end

      subject = subject.try(&.single_expression)
      if evaluated = @call_replay ? subject : case_assignment(subject)
        process_node(evaluated, apply_cursor_bounds: false)
        return if pending_calls_resolved?
      end
      base = current_state
      if var = case_target(subject).as?(Crystal::Var)
        incoming = types_for(var.name)
        remaining = incoming unless incoming.empty?
        exact = base[3][var.name]?
      end
      merged = base
      each_case_branch(node) do |conds, body|
        break if remaining.try(&.empty?)
        next unless body
        active = !selected || selected.same?(body)
        if var && conds && (remaining || active)
          patterns = conds.map { |cond| case_pattern(cond) }
          narrowed, remaining = split_case_types(remaining, patterns, exact, narrow: active)
        else
          narrowed = remaining
        end
        next unless active
        if narrowed.try(&.empty?)
          @unreachable = true if selected && @compiler_seed
          return if selected
          next
        end

        restore_state(base)
        if @call_replay && conds
          conds.each { |cond| process_node(cond, apply_cursor_bounds: false) }
          return if pending_calls_resolved?
        end
        set_reference_types(var, narrowed) if var && narrowed
        process_node(body, apply_cursor_bounds: apply_cursor_bounds)
        return if selected || pending_calls_resolved?
        merged = merge_branch_states(base, merged, current_state)
      end

      if selected
        @unreachable = true if @compiler_seed
        return
      end
      adopt_state(merged)
      if var && incoming.try(&.empty?)
        @local_types.delete(var.name)
        @exact_locals.delete(var.name)
      end
    end

    private def each_case_branch(node : Crystal::Case, &)
      node.whens.each { |arm| yield arm.conds, arm.body }
      yield nil, node.else if node.else || !node.exhaustive?
    end

    private def split_case_types(current, patterns, exact, *, narrow = true)
      known = patterns.compact
      if !narrow || known.size != patterns.size
        remaining = current.try &.reject { |type| known.any? { |pattern| matches_case_type?(type, *pattern) } }
        return {current, remaining}
      end
      return {known.map(&.first).uniq, nil} unless current

      covered = [] of String
      narrowed = [] of String
      known.each do |name, bare|
        current.each do |type|
          if matches_case_type?(type, name, bare)
            covered << type
            narrowed << type
          elsif !exact.try(&.includes?(type)) && possible_case_subtype?(name, type)
            narrowed << name
          end
        end
      end
      {narrowed.uniq!, current - covered}
    end

    private def possible_case_subtype?(name, type) : Bool
      return true if matches_case_type?(name, type)
      kind = @query.find_type_info(type).try(&.kind)
      !kind || kind.module? || kind.alias? || !!@query.find_type_info(name).try(&.kind.module?)
    end

    private def case_pattern(cond : Crystal::ASTNode) : {String, Bool}?
      return {"Nil", false} if cond.is_a?(Crystal::NilLiteral)
      return unless cond.is_a?(Crystal::Path | Crystal::Generic)
      return unless name = @query.resolve_type_name(cond.to_s, namespace: @current_type_name)
      return unless (info = @query.find_type_info(name)) && !info.kind.constant?
      if info.kind.alias?
        return unless target = @query.resolve_alias_target(name)
        return unless resolved = @query.resolve_type_name(target[0], namespace: target[1])
        return {resolved, false}
      end
      {name, cond.is_a?(Crystal::Path)}
    end

    private def matches_case_type?(type, name, bare = false) : Bool
      return name == "Object" if type_parameter?(type)
      type = type.lchop("::")
      name = TypeUtils.lookup_name(name).lchop("::")
      return true if type == name || name == "Object"
      ancestors = @query.type_hierarchy_depths(type)
      return true if ancestors.has_key?(name)
      bare && name.includes?('(') && ancestors.any? { |ancestor, _| ancestor.partition('(').first == name.partition('(').first }
    end
  end
end

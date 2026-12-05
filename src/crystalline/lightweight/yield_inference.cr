module Crystalline::Lightweight
  class Inference
    @yield_receiver : String?
    alias YieldSite = Tuple(Crystal::Location?, String)
    @active_yield_bodies : Set(YieldSite)?

    private def inferred_yield_inputs(body : String, receiver : String, method : MethodInfo, call : Crystal::Call, class_method : Bool) : Array(Array(String))
      active = @active_yield_bodies ||= Set(YieldSite).new
      return [] of Array(String) unless active.add?(site = {method.location, body})
      begin
        definition = Crystal::Parser.parse(body).as(Crystal::Def)
        frame = Inference.new("", 0, 0, @query)
        frame.evaluate_yield(definition, receiver, method, active, class_method, call) { |arg| yield_value_types(arg) }
      rescue Crystal::SyntaxException
        [] of Array(String)
      ensure
        active.delete(site)
      end
    end

    protected def evaluate_yield(definition : Crystal::Def, receiver : String, method : MethodInfo, active : Set(YieldSite), class_method : Bool, call : Crystal::Call, &infer : Crystal::ASTNode -> Array(String)) : Array(Array(String))
      @current_def = definition
      @current_type_name = method.owner
      @yield_receiver = receiver
      @class_method_context = class_method
      @active_yield_bodies = active
      definition.args.each_with_index do |formal, i|
        actual = call.args[i]? || call.named_args.try(&.find { |a| a.name == formal.external_name }).try(&.value)
        @local_types[formal.name] = if actual
                                      infer.call(actual)
                                    elsif default = formal.default_value
                                      yield_value_types(default)
                                    else
                                      [] of String
                                    end
      end

      site = definition.body
      if site.is_a?(Crystal::Expressions)
        site.expressions[0...-1].each do |statement|
          if statement.is_a?(Crystal::Assign) && (var = statement.target.as?(Crystal::Var))
            @local_types[var.name] = yield_value_types(statement.value)
          end
        end
        site = site.expressions.last
      end
      if site.is_a?(Crystal::Call) && (block = site.block)
        seed_block_arg_types(site, block)
        site = block.body
      end
      site.as(Crystal::Yield).exps.map { |exp| yield_value_types(exp) }
    end

    private def yield_value_types(value : Crystal::ASTNode) : Array(String)
      return [] of String if class_receiver?(value)
      return types_for(value.name) if value.is_a?(Crystal::Var) && value.name != "self"
      infer_types(value)
    end
  end
end

require "./inference"

module Marmennill::Lightweight
  class MemberBindings
    record Scope, file : String, source : String, owner : String?, definition : Crystal::Def?

    alias Bodies = Hash(MethodSite, Summary::MethodBody)

    getter bodies = Bodies.new
    getter required : Set(String)
    @factory_instances = {} of String => Array(String)

    def initialize(@sources : MemberSources, @required : Set(String), @query : Query)
      @computed = Set(String).new
    end

    def for(definition : Crystal::Def, filename : String, owner : String)
      template = @query.find_type_info(owner)
      return unless @sources.files.has_key?(filename) && template && template.name.includes?('(') && !definition.receiver
      return unless site = MethodSite.for(definition, filename)
      prepare(template)
      @bodies[site]?
    end

    def prepare(template : TypeInfo)
      return unless @computed.add?(template.name)
      uses = ReceiverUses.new(template, @sources, @required, @query)
      @bodies.merge!(uses.run)
      if instances = uses.factory_instances
        @factory_instances[template.name] = instances
      end
    end

    def module_instances(owner : String, enclosing : String)
      @query.module_instances(owner, enclosing, @required) do |template|
        prepare(template)
        @factory_instances[template.name]?
      end
    end

    def declared_field_types(owner : String, name : String)
      return unless info = @query.find_type(owner)
      return unless info.declared_ivars.try(&.has_key?(name)) || info.shorthand_ivars.try(&.has_key?(name))
      @query.backing_ivar_types(owner, name)
    end

    def contract_callers(file : String, method : MethodInfo)
      return unless contract = @query.abstract_signature(method)
      names = {method.owner, contract.owner}.map { |name| name.partition('(').first.rpartition("::").last }
      callers = {} of String => String
      @sources.files.each do |path, data|
        next if path == file || !@required.includes?(path) || !data.calls.includes?(method.name)
        next unless names.any? { |name| data.names.includes?(name) }
        callers[path] = data.source
      end
      callers
    end

    private class ReceiverUses < Crystal::Visitor
      @found = {} of MethodSite => Set(String)
      @scope : Scope
      @parent : Crystal::ASTNode?
      @root : Crystal::ASTNode = Crystal::Nop.new
      @local_allocations = {} of String => Array({Crystal::ASTNode, Crystal::Var, Crystal::Assign})
      @implicit = Set(UInt64).new
      @factory_names = Set(String).new
      @factory_calls = Set(UInt64).new
      @possible = Set(String).new
      @module_allocations = Set(String).new
      getter factory_instances : Array(String)?
      @subclasses = {} of String => String
      @escaped = Set(String).new
      @factories = Set(MethodSite).new
      @instantiated_factories = Set(MethodSite).new
      @templates = {} of MethodSite => Crystal::Def
      @roots = {} of String => {Scope, Crystal::ASTNode}
      @field_calls = [] of {Scope, Crystal::Call}
      @functions = {} of String => Array({Scope, Crystal::Def})
      @macros = {} of String => Array(Crystal::Macro)
      @active_helpers = Set(UInt64).new
      @invalid = false
      @initializer_escapes = false

      def initialize(@template : TypeInfo, @sources : MemberSources, @required : Set(String), @query : Query)
        @base, _, params = @template.name.partition('(')
        @params = TypeUtils.split_top_level(params.rchop(')'), ',')
        @short = @base.split("::").last
        @scope = Scope.new("", "", nil, nil)
      end

      def run
        @sources.files.each do |file, data|
          next unless @required.includes?(file)
          next unless data.names.includes?(@short)
          load_file(file, data)
        end
        loop do
          previous = @roots.size
          helpers = @roots.keys.flat_map { |file| @sources.files[file].functions.to_a }.to_set
          calls = @roots.keys.flat_map { |file| @sources.files[file].bare_calls.to_a }.to_set
          @sources.files.each do |file, data|
            next if @roots.has_key?(file) || !@required.includes?(file)
            if data.bare_calls.intersects?(helpers) || data.functions.intersects?(calls) || data.calls.intersects?(@factory_names) ||
               @subclasses.each_key.any? { |name| data.names.includes?(name.rpartition("::").last) }
              load_file(file, data)
            end
          end
          break if previous == @roots.size
        end
        unless @factories.empty?
          calls = Calls.new(@factory_names)
          @roots.each_value { |_, root| root.accept(calls) }
          @factory_calls.concat(calls.nodes.map(&.object_id))
        end
        @roots.each_value do |scope, root|
          state = Inference.new(scope.source, Int32::MAX, Int32::MAX, @query)
          replay(root, state)
        end
        record_inherited_initializers if @possible.size == 1
        record_module_allocations unless @module_allocations.empty?
        instantiated = @found.keys.to_set
        dispatch_field_calls unless @possible.empty?
        result = Bodies.new
        return result if @invalid || !@implicit.empty? || !@factory_calls.empty? || !@factories.subset_of?(@instantiated_factories)
        return result if !@factories.empty? && !@escaped.empty?
        fields = {} of String => Summary::FieldTypes
        @found.each do |site, receivers|
          next if @templates[site].free_vars.try(&.any? { |param| @params.includes?(param) })
          next unless (@possible - receivers).all? { |type| confined?(type) }
          body = result[site] = Summary::MethodBody.new
          receivers.each do |type|
            body.bindings << @query.generic_bindings_for(type)
            if instantiated.includes?(site)
              body.fields << (fields[type] ||= @query.instance_vars_for(type))
            end
          end
        end
        @factory_instances = @module_allocations.to_a if !@module_allocations.empty? && @possible == @module_allocations
        result
      rescue Crystal::SyntaxException
        Bodies.new
      end

      private def record_inherited_initializers
        @subclasses.each do |child, ancestor|
          @query.methods_named(child, "new", class_method: true).each do |method|
            if (site = initializer_site(method)) && @templates.has_key?(site)
              (@found[site] ||= Set(String).new) << ancestor
            end
          end
        end
      end

      private def record_module_allocations
        @template.methods.each do |method|
          next if method.class_method || method.abstract_def || method.macro
          next unless (site = MethodSite.for(method)) && @templates.has_key?(site)
          next unless @query.abstract_signature(method)
          (@found[site] ||= Set(String).new).concat(@module_allocations)
        end
      end

      private def dispatch_field_calls
        @field_calls.each do |scope, call|
          next unless (owner = scope.owner) && (obj = call.obj.as?(Crystal::InstanceVar))
          types = @query.backing_ivar_types(owner, obj.name)
          next unless types.size == 1 && @possible.includes?(types.first)
          if (state = inference(scope, call)) && state.infer_types(obj) == types
            dispatch(call, types.first, state)
          end
        end
      end

      private def load_file(file, data)
        parser = Crystal::Parser.new(data.source)
        parser.filename = file
        @root = root = parser.parse
        @scope = Scope.new(file, data.source, nil, nil)
        root.accept(self)
        @roots[file] = {@scope, root}
      end

      def visit(node : Crystal::ClassDef)
        if parent = node.superclass
          parent.accept(self)
          if parent.is_a?(Crystal::Generic) && family_name?(parent) && !node.type_vars && !node.abstract?
            child = @query.resolve_type_name_deep(node.name.to_s, @scope.owner)
            ancestor = @query.resolve_type_name_deep(parent.to_s, @scope.owner)
            if @possible.includes?(ancestor) && @query.subtype_of?(child, ancestor)
              @subclasses[child] = ancestor
            end
          end
        end
        visit_type(node)
      end

      def visit(node : Crystal::ModuleDef)
        visit_type(node)
      end

      private def visit_type(node)
        old = @scope
        name = @query.resolve_type_name_deep(node.name.to_s, old.owner)
        @scope = Scope.new(old.file, old.source, name, nil)
        node.body.accept(self)
        @scope = old
        false
      end

      def visit(node : Crystal::Def)
        old = @scope
        @scope = Scope.new(old.file, old.source, old.owner, node)
        if old.owner == @template.name && (site = MethodSite.for(node))
          @templates[site] = node
          if node.name == "initialize"
            uses = LocalUses.new("self", nil, [] of String)
            node.body.accept(uses)
            @initializer_escapes ||= !uses.safe? || !uses.reads.empty?
          end
        elsif old.owner.nil?
          (@functions[node.name] ||= [] of {Scope, Crystal::Def}) << {@scope, node}
        end
        node.accept_children(self)
        @scope = old
        false
      end

      def visit(node : Crystal::Macro)
        @invalid = true if node.body.to_s.includes?(@short)
        (@macros[node.name] ||= [] of Crystal::Macro) << node unless @scope.owner
        false
      end

      def visit(node : Crystal::Call)
        obj = node.obj
        if obj.is_a?(Crystal::Path) && family_name?(obj) && node.name == "new"
          @invalid = true if @scope.definition || @scope.owner
          @implicit << node.object_id
        elsif obj.is_a?(Crystal::InstanceVar) && @scope.owner != @template.name && @template.methods_named(node.name).any?
          @field_calls << {@scope, node}
        end
        visit_children(node)
      end

      def visit(node : Crystal::MacroLiteral | Crystal::StringLiteral)
        @invalid = true if node.value.includes?(@short) && (node.is_a?(Crystal::MacroLiteral) || node.value.ends_with?(@short) || node.value.includes?('('))
        false
      end

      def visit(node : Crystal::Path)
        if family_name?(node)
          parent = @parent
          @invalid = true unless (parent.is_a?(Crystal::Generic) && parent.name.same?(node)) ||
                                 (parent.is_a?(Crystal::Call) && parent.obj.same?(node) && parent.name == "new")
        end
        false
      end

      def visit(node : Crystal::Generic)
        return visit_children(node) unless family_name?(node)
        return false if (handler = @parent.as?(Crystal::Rescue)) && !handler.body.same?(node)
        type = @query.resolve_type_name_deep(node.to_s, @scope.owner, @scope.definition.try(&.free_vars))
        args = TypeUtils.generic_type_arguments(type, @base, @params.size)
        if args && args.all? { |arg| bound_type?(arg) }
          @possible << type
          if (call = @parent.as?(Crystal::Call)) && call.name == "new" && call.obj.same?(node) &&
             (assign = @allocation_assignment) && assign.value.same?(call) && (var = assign.target.as?(Crystal::Var))
            scope = @scope.definition.try(&.body) || @root
            statements = scope.as?(Crystal::Expressions).try(&.expressions)
            if statements.try(&.any?(&.same?(assign))) && !(@scope.definition && statements.try(&.last?.same?(assign)))
              (@local_allocations[type] ||= [] of {Crystal::ASTNode, Crystal::Var, Crystal::Assign}) << {scope, var, assign}
            else
              @escaped << type
            end
          else
            @escaped << type
          end
        elsif !(args == @params && @scope.owner == @template.name)
          defn = @scope.definition
          return visit_children(node) if defn && module_allocation?(defn, node)
          if defn && (body = defn.body.as?(Crystal::Call)) && body.name == "new" && body.obj.try(&.to_s) == node.to_s &&
             defn.return_type.try(&.to_s) == node.to_s && (node.same?(defn.return_type) || node.same?(body.obj)) && (site = MethodSite.for(defn))
            @factories << site
            @factory_names << site.name
          else
            @invalid = true
          end
        end
        visit_children(node)
      end

      private def module_allocation?(definition, node)
        return false unless (owner = @scope.owner) && owner.includes?('(') && !definition.receiver
        return false unless (call = definition.body.single_expression.as?(Crystal::Call)) && call.name == "new" && call.obj.same?(node)
        return false unless call.args.size == 1 && call.args.first.as?(Crystal::Var).try(&.name) == "self"
        return false if call.named_args || call.block || call.block_arg || definition.free_vars.try(&.any?)
        instances = @query.module_instances(owner, definition.name, @required) { nil }
        return false unless instances
        allocations = instances.map do |receiver, parent|
          bindings = @query.generic_bindings_for(parent)
          type = @query.resolve_type_name_deep(node.to_s, owner, bindings: bindings)
          return false unless @query.bound_type?(type, owner)
          constructors = @query.methods_named(type, "new", class_method: true)
          selected = @query.applicable_methods(constructors, type, call, strict: true) { [receiver] }
          return false unless selected.size == 1 && selected.first.generated_new
          type
        end
        @possible.concat(allocations)
        @module_allocations.concat(allocations)
        true
      end

      @allocation_assignment : Crystal::Assign?

      def visit(node : Crystal::Assign)
        old = @allocation_assignment
        @allocation_assignment = node
        visit_children(node)
        @allocation_assignment = old
        false
      end

      def visit(node : Crystal::ASTNode)
        visit_children(node)
      end

      private def visit_children(node)
        old = @parent
        @parent = node
        node.accept_children(self)
        @parent = old
        false
      end

      private def family_name?(obj)
        name = obj.is_a?(Crystal::Generic) ? obj.name.to_s : obj.to_s
        name.split("::").last == @short && @query.resolve_type_name_deep(name, @scope.owner).partition('(').first == @base
      end

      private def instance?(type)
        return true if @subclasses.has_key?(type)
        args = TypeUtils.generic_type_arguments(type, @base, @params.size)
        args && args.all? { |arg| bound_type?(arg) }
      end

      private def bound_type?(name : String) : Bool
        @query.bound_type?(name, @scope.owner, @scope.definition.try(&.free_vars))
      end

      private def inference(scope, node)
        return unless loc = node.location
        Inference.for(scope.source, loc.line_number, loc.column_number, @query, ast: @roots[scope.file][1])
      end

      private def dispatch(call, type, state, *, root = false)
        methods = @query.match_receiver_methods(type, call, class_method: false) { |arg| state.infer_types(arg) }
        return unless methods.size == 1
        methods.each do |method|
          next unless site = MethodSite.for(method)
          record(site, type)
          if @factories.includes?(site)
            results = state.method_return_types(method, call, type)
            if results.all? { |value| instance?(value) } && !results.empty?
              @instantiated_factories << site
              @factory_calls.delete(call.object_id) if root
              results.each { |value| constructor(@templates[site].body.as(Crystal::Call), value, state) }
            end
          end
        end
      end

      private def record(site, type)
        return unless defn = @templates[site]?
        receiver = @subclasses[type]? || type
        return unless (@found[site] ||= Set(String).new).add?(receiver)
        calls = Calls.new
        defn.body.accept(calls)
        calls.nodes.each do |call|
          next unless @template.methods_named(call.name).any?
          scope = Scope.new(site.filename, @sources.files[site.filename].source, @template.name, defn)
          if state = inference(scope, call)
            dispatch(call, type, state)
          end
        end
      end

      private class Calls < Crystal::Visitor
        def initialize(@names : Set(String)? = nil)
        end

        getter nodes = [] of Crystal::Call

        def visit(node : Crystal::Call)
          if names = @names
            @nodes << node if names.includes?(node.name)
          elsif !node.obj || node.obj.as?(Crystal::Var).try(&.name.==("self"))
            @nodes << node
          end
          true
        end

        def visit(node : Crystal::ASTNode)
          true
        end
      end

      private def initializer_site(method)
        if method.generated_new && (loc = method.name_location) && (file = loc.filename.as?(String))
          MethodSite.new(file, loc.line_number, loc.column_number, "initialize")
        end
      end

      private def constructor(call, type, state)
        @possible << (@subclasses[type]? || type)
        @implicit.delete(call.object_id)
        methods = @query.methods_named(type, "new", class_method: true)
        @query.applicable_methods(methods, type, call, require_signature: true) { |arg| state.infer_types(arg) }.each do |method|
          if site = initializer_site(method)
            record(site, type)
          end
        end
      end

      private def confined?(type)
        return false if @initializer_escapes || @template.superclass || @escaped.includes?(type)
        return false unless allocations = @local_allocations[type]?
        allocations.all? do |scope, var, assignment|
          uses = LocalUses.new(var.name, assignment, @macros.keys)
          scope.accept(uses)
          uses.safe? && uses.reads.all? do |name|
            methods = @query.methods_named(type, name, class_method: false)
            !methods.empty? && methods.all? do |method|
              (site = MethodSite.for(method)) && @templates[site]?.try(&.body.is_a?(Crystal::InstanceVar)) &&
                (result = method.return_type) && !result.includes?(@short)
            end
          end
        end
      end

      private class LocalUses < Crystal::Visitor
        getter? safe = true
        getter reads = Set(String).new

        def initialize(@name : String, @assignment : Crystal::Assign?, @macros : Array(String))
        end

        def visit(node : Crystal::Assign)
          !node.same?(@assignment)
        end

        def visit(node : Crystal::Call)
          @safe = false if !node.obj && (@name == "self" || @macros.includes?(node.name))
          if (var = node.obj.as?(Crystal::Var)) && var.name == @name && !node.has_any_args? && !node.block
            @reads << node.name
            return false
          end
          true
        end

        def visit(node : Crystal::MacroExpression | Crystal::MacroIf | Crystal::MacroFor)
          @safe = false
        end

        def visit(node : Crystal::Def | Crystal::Macro | Crystal::ClassDef | Crystal::ModuleDef)
          false
        end

        def visit(node : Crystal::Var)
          @safe = false if node.name == @name
          false
        end

        def visit(node : Crystal::ASTNode)
          @safe
        end
      end

      private def replay_helper(definition, body, state)
        unless @active_helpers.add?(definition.object_id)
          @invalid = true
          return
        end
        begin
          replay(body, state)
        ensure
          @active_helpers.delete(definition.object_id)
        end
      end

      private def replay(node, state) : Nil
        case node
        when Crystal::Expressions
          node.expressions.each { |exp| replay(exp, state) }
        when Crystal::Assign
          replay(node.value, state)
          if target = node.target.as?(Crystal::Var)
            state.local_types[target.name] = state.infer_types(node.value)
          end
        when Crystal::Call
          obj = node.obj
          if obj
            replay(obj, state)
            if node.name == "new"
              state.infer_types(node).each { |type| constructor(node, type, state) if instance?(type) }
            else
              state.infer_types(obj).each { |type| dispatch(node, type, state, root: @active_helpers.empty?) if instance?(type) }
            end
          end
          node.args.each { |arg| replay(arg, state) }
          if (block = node.block) && !block.args.empty?
            state.with_block_arguments(node, block) { replay(block.body, state) }
          end
          passed = node.args.map { |arg| state.infer_types(arg) }
          tracked = passed.flatten.select { |type| instance?(type) }
          if !obj && (functions = @functions[node.name]?) && functions.size == 1 && !@macros.has_key?(node.name)
            callee_scope, defn = functions.first
            if defn.args.size == passed.size
              callee = Inference.new(callee_scope.source, Int32::MAX, Int32::MAX, @query)
              defn.args.zip(passed) { |arg, types| callee.local_types[arg.name] = types }
              replay_helper(defn, defn.body, callee)
            else
              @escaped.concat(tracked)
            end
          elsif !obj && (macros = @macros[node.name]?) && macros.size == 1 && !@functions.has_key?(node.name)
            if expanded = MacroSource.expand_call(macros.first, node, state.local_types.keys)
              replay_helper(macros.first, expanded, state)
            else
              state.local_types.each_value { |types| @escaped.concat(types.select { |type| instance?(type) }) }
            end
          else
            @escaped.concat(tracked)
          end
        end
      end
    end
  end
end

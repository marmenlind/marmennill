require "./diagnostics"

class Marmennill::ProjectCallDiagnostics
  private LITERAL_TYPES = %w(String Char Bool Symbol Nil)
  MAX_SOURCE_BYTES = 128 * 1024
  private MAX_CALLS = 32
  private MAX_OVERLOADS = 16
  private MAX_ARGUMENTS = 16

  record Result, diagnostics : Array(LSP::Diagnostic), checked : Set({Int32, Int32})

  private record Declaration, file : String, line : Int32, column : Int32 do
    def self.of(definition : Crystal::Def) : self?
      return unless location = definition.location
      return unless file = location.filename.as?(String)
      new(file, location.line_number, location.column_number)
    end
  end

  @methods = {} of String => Set(String)
  @global_defs = {} of String => Array(Declaration?)
  @inherited_defs = Set(String).new
  @private_defs = {} of String => Set(String)
  @macros = Set(String).new
  @private_types = {} of String => Set(String)
  @no_number_autocast : Bool
  @top_level_hooks : Bool

  def initialize(program : Crystal::Program)
    type_names = LITERAL_TYPES + Crystal::NumberKind.values.map { |kind| program.type_from_literal_kind(kind).to_s }
    type_names.each do |name|
      type = program.types[name].as(Crystal::Type)
      next if type.lookup_method_missing
      names = Set(String).new
      collect_methods(type, names, Set(Crystal::Type).new)
      @methods[name] = names
    end
    program.defs.try &.each do |name, entries|
      @global_defs[name] = entries.map { |entry| Declaration.of(entry.def) }
    end
    visited = Set(Crystal::Type).new
    program.parents.each { |parent| collect_methods(parent, @inherited_defs, visited) }
    collect_macros(program, Set(Crystal::Type).new)
    collect_macros(program.object, Set(Crystal::Type).new)
    program.file_modules.each do |file, scope|
      scope.macros.try &.each_key { |name| @macros.add(name) }
      scope.defs.try { |defs| @private_defs[file] = defs.keys.to_set }
      @private_types[file] = scope.types.keys.to_set unless scope.types.empty?
    end
    @no_number_autocast = program.has_flag?("no_number_autocast")
    @top_level_hooks = !!program.hooks.try(&.any?(&.kind.method_added?)) ||
                       program.finished_hooks.any? { |hook| hook.scope.same?(program) }
  end

  private def collect_methods(type, names, seen)
    return unless seen.add?(type)
    type.defs.try &.each_key { |name| names.add(name) }
    type.parents.try &.each { |parent| collect_methods(parent, names, seen) }
  end

  private def collect_macros(type, seen)
    return unless seen.add?(type)
    type.metaclass.macros.try &.each_key { |name| @macros.add(name) }
    type.parents.try &.each { |parent| collect_macros(parent, seen) }
  end

  private class Source
    getter calls = [] of Crystal::Call
    getter definitions = {} of String => Array(Crystal::Def)
    @context = [] of Crystal::ASTNode

    def initialize(ast : Crystal::ASTNode, macros : Set(String))
      nodes = ast.is_a?(Crystal::Expressions) ? ast.expressions : [ast]
      nodes.each do |node|
        case node
        when Crystal::Def
          if node.receiver.nil? && !node.macro_def? && !macros.includes?(node.name)
            (@definitions[node.name] ||= [] of Crystal::Def) << node
            next
          end
        when Crystal::Call
          if simple_call?(node, macros)
            @calls << node
            next
          end
        when Crystal::Assign
          next if node.target.is_a?(Crystal::Var) && node.value.simple_literal?
        when Crystal::Nop
          next
        end
        @context << node
      end
    end

    def same_context?(other : Source)
      @context.size == other.@context.size && @context.each_with_index.all? do |node, index|
        node.to_s == other.@context[index].to_s
      end
    end

    def changed_definitions(other : Source, changed : Set(String))
      @definitions.each do |name, definitions|
        changed.add(name) if definitions.map(&.to_s) != other.definitions[name]?.try(&.map(&.to_s))
      end
      other.definitions.each_key { |name| changed.add(name) unless @definitions.has_key?(name) }
    end

    private def simple_call?(node, macros)
      return false if node.block || node.block_arg || node.named_args || node.super? || node.previous_def?
      return false if node.args.size > MAX_ARGUMENTS
      return false unless node.args.all?(&.simple_literal?)
      if obj = node.obj
        obj.simple_literal?
      else
        !macros.includes?(node.name)
      end
    end
  end

  def check(
    file : String,
    ast : Crystal::ASTNode,
    saved : String,
    siblings : Array({String, String, String?}),
  ) : Result?
    current = Source.new(ast, @macros)
    return if current.calls.empty? || current.calls.size > MAX_CALLS || saved.bytesize > MAX_SOURCE_BYTES
    original = source(file, saved)
    return unless current.same_context?(original)

    changed_names = Set(String).new
    current.changed_definitions(original, changed_names) if @top_level_hooks
    return if siblings.size > 8
    remaining = MAX_SOURCE_BYTES
    siblings.each do |path, text, saved_text|
      return unless saved_text
      remaining -= text.bytesize + saved_text.bytesize
      return if remaining < 0
      before = source(path, saved_text)
      after = source(path, text)
      return unless before.same_context?(after)
      before.changed_definitions(after, changed_names)
    end
    return if @top_level_hooks && !changed_names.empty?

    program = Crystal::Program.new
    program.flags << "no_number_autocast" if @no_number_autocast
    visitor = Crystal::MainVisitor.new(program)
    registered = Set(String).new
    checked = Set({Int32, Int32}).new
    diagnostics = Diagnostics.new.init_value("file://#{file}")
    current.calls.each do |call|
      if obj = call.obj
        receiver = obj.clone
        receiver.accept(visitor)
        methods = @methods[receiver.type.to_s]?
        next unless methods && !methods.includes?(call.name)
      else
        next if changed_names.includes?(call.name)
        next unless definitions = current.definitions[call.name]?
        next unless local_overloads?(call.name, file, original)
        next unless definitions.size <= MAX_OVERLOADS && definitions.all? { |definition| supported?(definition, file) }
        if registered.add?(call.name)
          definitions.each do |definition|
            stub = Crystal::Def.new(definition.name, args: definition.args.clone).at(definition)
            stub.visibility = definition.visibility
            program.add_def(stub)
          end
        end
      end
      mark_checked(call, checked)
      call.args.each { |arg| mark_checked(arg, checked) }
      check_call(call, visitor, diagnostics)
    end
    Result.new(diagnostics["file://#{file}"], checked)
  rescue Crystal::SyntaxException
    nil
  end

  private def source(file, text)
    parser = Crystal::Parser.new(text)
    parser.filename = file
    Source.new(parser.parse, @macros)
  end

  private def local_overloads?(name, file, source)
    return false if @inherited_defs.includes?(name) || @macros.includes?("method_missing")
    return false if @private_defs[file]?.try(&.includes?(name))
    return true unless locations = @global_defs[name]?
    return false unless definitions = source.definitions[name]?
    original = definitions.compact_map { |definition| Declaration.of(definition) }
    locations.all? { |location| original.includes?(location) }
  end

  private def supported?(definition, file)
    return false if definition.abstract? || definition.block_arg || definition.block_arity ||
                    definition.splat_index || definition.double_splat || definition.free_vars
    definition.args.all? do |arg|
      next false if arg.default_value
      restriction = arg.restriction
      next true unless restriction
      next false unless restriction.is_a?(Crystal::Path) && restriction.names.size == 1
      name = restriction.names.first
      @methods.has_key?(name) && (restriction.global? || !@private_types[file]?.try(&.includes?(name)))
    end
  end

  private def check_call(call, visitor, diagnostics)
    call.clone.accept(visitor)
  rescue error : Crystal::TypeException
    diagnostics.append_from_exception(error)
  end

  private def mark_checked(node, checked)
    if location = node.name_location || node.location
      checked.add({location.line_number - 1, location.column_number - 1})
    end
  end
end

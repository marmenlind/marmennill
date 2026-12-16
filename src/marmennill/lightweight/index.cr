require "compiler/crystal/syntax"
require "./type_utils"
require "./type_evidence"
require "./yield_body"
require "./macro_source"
require "./source_accessors"
require "./member_sources"
require "./snapshot_deferred"
require "../require_graph"
require "../utils"

module Marmennill::Lightweight
  def self.source_location(location : Crystal::Location?) : Crystal::Location?
    if location && location.filename.is_a?(Crystal::VirtualFile)
      Utils.definition_origin(location)
    else
      location
    end
  end

  BINARY_OPERATORS = Set{
    "<", "<=", ">", ">=", "<=>",
    "==", "!=", "=~", "!~", "===",
    "|", "^", "&",
    "<<", ">>",
    "+", "-", "&+", "&-",
    "*", "/", "//", "%", "&*",
    "**", "&**",
  }

  COMPARISON_OPERATORS = Set{"<=", "<", "!=", "==", "===", ">", ">="}

  def self.binary_operator?(name : String) : Bool
    BINARY_OPERATORS.includes?(name)
  end

  def self.comparison_operator?(name : String) : Bool
    COMPARISON_OPERATORS.includes?(name)
  end

  def self.number_kind_name(kind : Crystal::NumberKind) : String
    case kind
    when .i8?   then "Int8"
    when .i16?  then "Int16"
    when .i32?  then "Int32"
    when .i64?  then "Int64"
    when .i128? then "Int128"
    when .u8?   then "UInt8"
    when .u16?  then "UInt16"
    when .u32?  then "UInt32"
    when .u64?  then "UInt64"
    when .u128? then "UInt128"
    when .f32?  then "Float32"
    when .f64?  then "Float64"
    else             "Int32"
    end
  end

  def self.call_receiver(node : Crystal::Call) : Crystal::ASTNode?
    obj = node.obj
    if obj && comparison_operator?(node.name) && (prev = obj.as?(Crystal::Call)) &&
       comparison_operator?(prev.name) && (middle = prev.args.first?)
      middle
    else
      obj
    end
  end

  def self.stdlib_source?(filename : String?, basename : String) : Bool
    {% if flag?(:win32) %}
      basename = basename.gsub('/', '\\')
    {% end %}
    return false unless filename && filename.ends_with?(basename)
    Crystal::CrystalPath.expanded_paths(include_lib: false).any? do |path|
      filename == File.join(path, basename)
    end
  end

  def self.stdlib_raise_source?(filename : String?) : Bool
    stdlib_source?(filename, "raise.cr")
  end

  # Default-argument wrappers keep the location of their source def, but
  # lose its name location and sometimes append named arguments to its name.
  def self.authored_def(definition : Crystal::Def) : Crystal::Def?
    return unless location = definition.location
    owner = definition.original_owner? || definition.owner?
    name = definition.name.partition(':').first
    owner.try(&.defs).try(&.[name]?).try(&.find { |item| item.def.location == location && item.def.name_location }).try(&.def)
  end

  def self.method_name_origin(definition : Crystal::Def | Crystal::Macro) : {Crystal::Location?, Int32, MethodOrigin}
    if definition.is_a?(Crystal::Def) && !definition.name_location && (original = authored_def(definition))
      definition = original
    end
    location = definition.location
    name = definition.name
    if location && (file = location.filename.as?(Crystal::VirtualFile)) && (origin = location.expanded_location)
      if loop = file.macro.body.as?(Crystal::MacroFor)
        if source_origin = MacroSource.method_name_origin(loop, name.to_s)
          return {source_origin, name.size, MethodOrigin::Definition}
        end
      end
      macro_def = file.macro
      if stdlib_source?(macro_def.location.try(&.original_filename), "object/properties.cr")
        field = name.rchop('=').rchop('?')
        expansion = file
        loop do
          if (loc = expansion.field_locations.try(&.[field]?)) && loc.line_number == origin.line_number
            return {loc, field.size, MethodOrigin::Accessor}
          end
          parent = expansion.expanded_location.try(&.filename).as?(Crystal::VirtualFile)
          break unless parent && parent.macro.name == "record"
          expansion = parent
        end
        name = macro_def.name if origin.same?(file.expanded_location)
        return {origin, name.size, MethodOrigin::Accessor}
      end
      return {origin, name.size, MethodOrigin::Definition}
    end
    {source_location(definition.name_location), name.size, MethodOrigin::Definition}
  end

  enum TypeKind
    Class
    Module
    Struct
    Enum
    Annotation
    Alias
    Lib
    Constant
    Unknown
  end

  record ArgInfo,
    name : String,
    restriction : String?,
    # True for a splat argument (`*args`).
    splat : Bool = false,
    optional : Bool = false,
    external_name : String? = nil,
    default_value : String? = nil do
    def keyword
      external_name || name
    end

    def label(type = restriction)
      String.build do |str|
        str << external_name << ' ' if external_name
        str << name
        str << " : " << type if type
        str << " = " << default_value if default_value
      end
    end
  end

  enum MethodOrigin : UInt8
    Definition   = 0
    GeneratedNew = 1
    Accessor     = 2
  end

  enum BlockResult : UInt8
    Unknown   = 0
    Forwarded = 1
    Nilable   = 2

    def apply(types : Array(String)) : Array(String)
      nilable? && !types.empty? ? types | ["Nil"] : types
    end
  end

  class MethodInfo
    getter name : String
    getter owner : String
    getter args : Array(ArgInfo)
    getter return_type : String?
    getter class_method : Bool
    getter macro : Bool
    getter doc : String?
    getter location : Crystal::Location?
    getter name_location : Crystal::Location?
    getter name_size : Int32
    getter free_vars : Array(String)
    getter block_restriction : String?
    # `**args` and `&block` arguments, which `Def#args` does not include.
    getter double_splat : ArgInfo?
    getter block_arg : ArgInfo?
    getter yields : Bool
    getter block_result : BlockResult
    getter origin : MethodOrigin
    getter yield_body : String?
    getter original_owner : String?
    getter macro_origin : DetachedSpan?
    getter declaration_id : DetachedSymbolId?
    getter returned_arg : String?
    getter visibility : Crystal::Visibility
    getter instantiated : Bool
    getter abstract_def : Bool
    getter backing_ivar : String?
    getter backing_non_nil : Bool
    getter expanded_source : String?
    getter name_end_location : Crystal::Location?

    def initialize(
      @name : String,
      @owner : String,
      @args : Array(ArgInfo),
      @return_type : String?,
      @class_method : Bool = false,
      @macro : Bool = false,
      @doc : String? = nil,
      @location : Crystal::Location? = nil,
      @name_location : Crystal::Location? = nil,
      @name_size : Int32 = 0,
      @free_vars : Array(String) = [] of String,
      @block_restriction : String? = nil,
      @double_splat : ArgInfo? = nil,
      @block_arg : ArgInfo? = nil,
      @yields : Bool = false,
      @block_result : BlockResult = BlockResult::Unknown,
      @origin : MethodOrigin = MethodOrigin::Definition,
      @yield_body : String? = nil,
      @original_owner : String? = nil,
      @returned_arg : String? = nil,
      @abstract_def : Bool = false,
      @backing_ivar : String? = nil,
      @backing_non_nil : Bool = false,
      @expanded_source : String? = nil,
      @macro_origin : DetachedSpan? = nil,
      @declaration_id : DetachedSymbolId? = nil,
      @name_end_location : Crystal::Location? = nil,
      @visibility : Crystal::Visibility = Crystal::Visibility::Public,
      @instantiated : Bool = false,
    )
    end

    def each_parameter(&)
      args.each { |arg| yield arg, arg.splat ? "*" : "" }
      double_splat.try { |arg| yield arg, "**" }
      if arg = block_arg
        type = (block_restriction || arg.restriction).try { |restriction| TypeUtils.unwrap_outer_parens(restriction) }
        yield arg.copy_with(restriction: type), "&"
      elsif yields
        yield ArgInfo.new("", block_restriction), "&"
      end
    end

    def generated_new : Bool
      origin.generated_new?
    end

    def infer_return_from_body? : Bool
      return false if self.macro || abstract_def || backing_ivar
      !origin.accessor? || !expanded_source.nil?
    end

    def_clone

    def ==(other : self) : Bool
      return true if same?(other)

      {% for field in @type.instance_vars %}
        return false unless @{{field.name}} == other.@{{field.name}}
      {% end %}
      true
    end

    def hash(hasher)
      {% for field in @type.instance_vars %}
        hasher = @{{field.name}}.hash(hasher)
      {% end %}
      hasher
    end

    def copy_with(**overrides) : self
      values = {{ ("{" + @type.instance_vars.map { |field| "#{field.name}: @#{field.name}" }.join(", ") + "}").id }}
      self.class.new(**values.merge(overrides))
    end

    alias Signature = Tuple(String, Bool, Bool, Array(ArgInfo), ArgInfo?)

    def signature_key : Signature
      {name, class_method, yields, args, double_splat}
    end

    def preferred_over?(current : MethodInfo) : Bool
      return !origin.accessor? if origin.accessor? != current.origin.accessor?
      return true if current.return_type.nil? && return_type
      return false unless restriction = block_restriction
      previous = current.block_restriction
      !restriction.includes?('_') && (previous.nil? || previous.includes?('_'))
    end

    def same_source_signature?(other : MethodInfo) : Bool
      return false unless name == other.name && owner == other.owner && class_method == other.class_method && self.macro == other.macro
      return false unless yields == other.yields && free_vars == other.free_vars && args.size == other.args.size
      return false unless !!double_splat == !!other.double_splat && double_splat.try(&.restriction) == other.double_splat.try(&.restriction)

      named_start = args.size
      args.each_with_index.all? do |arg, i|
        previous = other.args[i]
        if i >= named_start && arg.keyword != previous.keyword
          index = other.args.index(named_start) { |param| param.keyword == arg.keyword }
          return false unless index
          previous = other.args[index]
        end
        named_start = i + 1 if arg.splat
        {arg.restriction, arg.optional, arg.splat, arg.name.empty?} == {previous.restriction, previous.optional, previous.splat, previous.name.empty?}
      end
    end
  end

  record TypeLocation, location : Crystal::Location, name_location : Crystal::Location, name_end_location : Crystal::Location? = nil
  record IvarInitializer, type_name : String, in_initialize : Bool, positional : Int32? = nil, keywords : Array(String)? = nil

  module NamedMethods
    @methods = [] of MethodInfo
    @deferred_methods : SnapshotCodec::Deferred(Array(MethodInfo))?
    @methods_by_name : Hash(String, Array(MethodInfo))? = nil

    def methods
      return @methods unless pending = @deferred_methods
      pending.get { |list| @methods_by_name = list.group_by(&.name) unless list.empty? }
    end

    def prepare_method_lookup : Nil
      @methods_by_name = methods.group_by(&.name) unless methods.empty?
    end

    def methods_named(name : String) : Array(MethodInfo)
      list = methods
      return [] of MethodInfo if list.empty?
      (@methods_by_name ||= list.group_by(&.name))[name]? || [] of MethodInfo
    end
  end

  class TypeInfo
    include NamedMethods

    getter name : String
    property kind : TypeKind
    getter doc : String?
    getter subtypes = [] of String
    property superclass : String?
    getter parent_types = [] of String
    getter extended_modules = [] of String

    getter location : Crystal::Location?
    getter name_location : Crystal::Location?
    getter declaration_locations = [] of TypeLocation
    getter ivars = {} of String => Array(String)
    getter class_vars = {} of String => Array(String)
    getter declared_ivars : Hash(String, Array(String))? = nil
    getter shorthand_ivars : Hash(String, Array(String))? = nil
    getter ivar_initializers : Hash(String, Array(IvarInitializer))? = nil
    getter initializer_readers : Hash(String, {String, String})? = nil
    getter unverified_ivars : Set(String)? = nil
    property constant_factory : {String, String}?
    property abstract_type : Bool = false
    property private_type : Bool = false
    getter delegates = {} of String => String
    # `forward_missing_to @array` — every unknown method delegates.
    property forward_missing_to : String?

    def initialize(@name : String, @kind : TypeKind, @doc : String? = nil, @location : Crystal::Location? = nil, @name_location : Crystal::Location? = nil)
      @location = Lightweight.source_location(@location)
      @name_location = Lightweight.source_location(@name_location)
      add_declaration(@location, @name_location) if @location && @name_location
    end

    def dup : self
      copy = super
      copy.duplicate_collections!
      copy
    end

    protected def duplicate_collections!
      @methods = methods.dup
      @deferred_methods = nil
      @methods_by_name = nil
      @subtypes = @subtypes.dup
      @parent_types = @parent_types.dup
      @extended_modules = @extended_modules.dup
      @declaration_locations = @declaration_locations.dup
      @ivars = @ivars.transform_values(&.dup)
      @class_vars = @class_vars.transform_values(&.dup)
      @declared_ivars = @declared_ivars.try(&.transform_values(&.dup))
      @shorthand_ivars = @shorthand_ivars.try(&.transform_values(&.dup))
      @ivar_initializers = @ivar_initializers.try(&.transform_values(&.dup))
      @initializer_readers = @initializer_readers.try(&.dup)
      @unverified_ivars = @unverified_ivars.try(&.dup)
      @delegates = @delegates.dup
    end

    def add_var(name : String, type_name : String? = nil) : Nil
      append_unique_var(name.starts_with?("@@") ? @class_vars : @ivars, name, type_name)
    end

    def add_declared_ivar(name : String, type_name : String) : Nil
      append_unique_var(@declared_ivars ||= {} of String => Array(String), name, type_name)
    end

    def add_shorthand_ivar(name : String, type_name : String) : Nil
      append_unique_var(@shorthand_ivars ||= {} of String => Array(String), name, type_name)
    end

    def add_ivar_initializer(name : String, initializer : IvarInitializer) : Nil
      initializers = @ivar_initializers ||= {} of String => Array(IvarInitializer)
      list = initializers[name] ||= [] of IvarInitializer
      list << initializer unless list.includes?(initializer)
    end

    def add_initializer_reader(name : String, reader : {String, String})
      readers = @initializer_readers ||= {} of String => {String, String}
      mark_unverified_ivar(name) if readers.has_key?(name)
      readers[name] = reader
      add_var(name)
    end

    private def append_unique_var(map : Hash(String, Array(String)), name : String, type_name : String?) : Nil
      list = map[name] ||= [] of String
      list << type_name if type_name && !list.includes?(type_name)
    end

    def mark_unverified_ivar(name : String) : Nil
      (@unverified_ivars ||= Set(String).new) << name
    end

    def each_defined_var(*, class_var : Bool, & : String ->) : Nil
      (class_var ? @class_vars : @ivars).each_key { |name| yield name }
      {@declared_ivars, @shorthand_ivars}.each do |map|
        map.try(&.each_key { |name| yield name if name.starts_with?("@@") == class_var })
      end
      @ivar_initializers.try(&.each_key { |name| yield name }) unless class_var
      @unverified_ivars.try(&.each { |name| yield name if name.starts_with?("@@") == class_var })
    end

    def defines_var?(var_name : String, *, class_var : Bool) : Bool
      each_defined_var(class_var: class_var) do |name|
        return true if name == var_name
      end
      methods.any? do |method|
        method.origin.accessor? && method.class_method == class_var && method.backing_ivar == var_name
      end
    end

    def add_declaration(location : Crystal::Location?, name_location : Crystal::Location?, name_end_location : Crystal::Location? = nil)
      return unless location = Lightweight.source_location(location)
      return unless name_location = Lightweight.source_location(name_location)
      @location ||= location
      @name_location ||= name_location
      entry = TypeLocation.new(location, name_location, Lightweight.source_location(name_end_location))
      @declaration_locations << entry unless @declaration_locations.includes?(entry)
    end

    def default_superclass : String?
      TypeInfo.default_superclass(name, kind)
    end

    def self.default_superclass(name : String, kind = TypeKind::Unknown) : String?
      case name
      when "Object"             then nil
      when "Reference", "Value" then "Object"
      when "Struct"             then "Value"
      else
        return "Reference" if kind.class?
        return "Struct" if kind.struct?
        nil
      end
    end
  end

  class Index
    include TypeLookup
    getter source_files = Set(String).new
    property compiled_files : Set(String)?
    property imports : Hash(String, Array(String))?
    getter types = {} of String => TypeInfo
    getter top_level_methods = [] of MethodInfo
    getter macro_sources : Hash(String, Set(String?))? = nil
    # Word-list constants (`COLORS = %w(...)`) that `{% for name in COLORS %}`
    # loops iterate: filled while walking this index's own source.
    @constant_word_lists = {} of String => Array(String)
    @declaration_source_lines = {} of String => Array(String)?

    # Merges several indexes into one (e.g. the project's source files).
    # A type defined in several indexes (e.g. `Crystal::ASTNode` split
    # across compiler files) keeps the union of its methods, parents,
    # subtypes and ivars instead of letting the last definition win.
    def self.merge(indexes : Array(Index)) : Index
      merged = Index.new
      indexes.each do |index|
        merged.source_files.concat(index.source_files)
        index.types.each do |name, type|
          if existing = merged.types[name]?
            type.methods.reverse_each do |method|
              if existing_index = existing.methods.index { |m| same_method?(m, method) }
                current = existing.methods[existing_index]
                if method.preferred_over?(current)
                  existing.methods[existing_index] = method
                end
              else
                existing.methods.unshift(method)
              end
            end
            existing.kind = type.kind if existing.kind.unknown?
            existing.superclass ||= type.superclass
            existing.abstract_type ||= type.abstract_type
            existing.private_type ||= type.private_type
            existing.constant_factory ||= type.constant_factory
            type.declaration_locations.each { |entry| existing.add_declaration(entry.location, entry.name_location, entry.name_end_location) }
            unless type.parent_types.empty?
              existing.parent_types.replace((type.parent_types - existing.parent_types) + existing.parent_types)
            end
            unless type.extended_modules.empty?
              existing.extended_modules.replace((type.extended_modules - existing.extended_modules) + existing.extended_modules)
            end
            type.subtypes.each { |s| existing.subtypes << s unless existing.subtypes.includes?(s) }
            type.ivars.each { |k, v| (existing.ivars[k] ||= [] of String).concat(v).uniq! }
            type.class_vars.each { |k, v| (existing.class_vars[k] ||= [] of String).concat(v).uniq! }
            type.declared_ivars.try(&.each { |k, v| v.each { |t| existing.add_declared_ivar(k, t) } })
            type.shorthand_ivars.try(&.each { |k, v| v.each { |t| existing.add_shorthand_ivar(k, t) } })
            type.ivar_initializers.try(&.each { |k, v| v.each { |initializer| existing.add_ivar_initializer(k, initializer) } })
            type.initializer_readers.try(&.each { |name, reader| existing.add_initializer_reader(name, reader) })
            type.unverified_ivars.try(&.each { |k| existing.mark_unverified_ivar(k) })
            type.delegates.each { |k, v| existing.delegates[k] = v unless existing.delegates.has_key?(k) }
            existing.forward_missing_to ||= type.forward_missing_to
          else
            merged.types[name] = type.dup
          end
        end
        merged.top_level_methods.concat(index.top_level_methods)
        index.macro_sources.try &.each do |name, sources|
          sources.each { |file| merged.add_macro_source(name, file) }
        end
      end
      merged.prepare_lookup_tables
      merged.prepare_method_lookup
      merged
    end

    # True when two method infos share the same name, owner and signature,
    # so an overlay redefinition can be matched against an indexed one.
    # The location is deliberately not compared: a same-signature method
    # from a newer source wins when its location differs.
    def self.same_method?(left : MethodInfo, right : MethodInfo) : Bool
      return left.same_source_signature?(right) if left.origin.accessor? || right.origin.accessor?
      left.owner == right.owner && left.macro == right.macro && left.signature_key == right.signature_key
    end

    def prepare_method_lookup : Nil
      @types.each_value.with_index do |t, i|
        t.prepare_method_lookup
        Fiber.yield if (i & 255) == 255
      end
    end

    def add_macro_source(name : String, file : String?) : Nil
      sources = @macro_sources ||= {} of String => Set(String?)
      (sources[name] ||= Set(String?).new) << file
    end

    protected def index_macro_sources(type : Crystal::Type, *, top_level = false)
      type.macros.try &.each_value do |definitions|
        definitions.each do |definition|
          add_macro_source(definition.name, definition.location.try(&.original_filename))
          if top_level && definition.visibility.public?
            @top_level_methods << method_info_for(definition, owner: "::", is_macro: true)
          end
        end
      end
    end

    def self.from_program(program : Crystal::Program, *, prepare_lookups : Bool = true) : self
      new.tap do |index|
        index.compiled_files = program.requires.dup
        program.file_overrides.try &.each { |file, source| index.declaration_lines(file, source) }
        index.index_macro_sources(program.metaclass, top_level: true)
        program.file_modules.each_value { |file| index.index_macro_sources(file.metaclass) }
        program.types.each_value do |type|
          index.index_type(type)
        end

        if defs = program.defs
          defs.each_value do |items|
            items.each do |item|
              index.top_level_methods << index.method_info_for(item.def, owner: "::")
            end
          end
        end
        # These lines are extraction scratch space, never published source scopes.
        index.clear_declaration_lines
        if prepare_lookups
          index.prepare_lookup_tables
          index.prepare_method_lookup
        end
      end
    end

    def self.from_source(source : String, filename : String? = nil, requires : Array(String)? = nil, flags : Set(String)? = nil, members : MemberSources? = nil, *, ast : Crystal::ASTNode? = nil) : self?
      ast ||= begin
        parser = Crystal::Parser.new(source)
        parser.wants_doc = true
        parser.filename = filename if filename
        parser.parse
      end
      members.try(&.add(filename, source, ast)) if filename

      new.tap do |index|
        index.source_files << filename if filename
        SourceImports.collect(ast, requires, flags) if requires
        index.index_source(ast)
        index.index_stdlib_raise(ast) if Lightweight.stdlib_raise_source?(filename)
        index.index_stdlib_primitives(ast) if Lightweight.stdlib_source?(filename, "primitives.cr")
        index.prepare_method_lookup
      end
    rescue Crystal::SyntaxException
      nil
    end

    protected def index_source(ast : Crystal::ASTNode)
      index_syntax_node(ast)
    ensure
      @member_macros = nil
    end

    protected def index_stdlib_raise(ast : Crystal::ASTNode)
      return unless ast.is_a?(Crystal::Expressions)
      ast.expressions.each do |node|
        next unless node.is_a?(Crystal::MacroIf) && node.cond.to_s == "flag?(:wasm32)"
        definition = Crystal::Parser.parse(MacroSource.new(node.then).text)
        next unless definition.is_a?(Crystal::Def) && definition.name == "raise"
        definition.location = definition.name_location = node.location
        index_syntax_node(definition)
      end
    rescue Crystal::SyntaxException
    end

    protected def index_stdlib_primitives(ast : Crystal::ASTNode)
      return unless ast.is_a?(Crystal::Expressions)
      macro_loc = ast.expressions.find { |node| node.is_a?(Crystal::MacroIf) && node.cond.is_a?(Crystal::BoolLiteral) }.try(&.location)
      return unless macro_loc

      ints = %w(Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128)
      floats = %w(Float32 Float64)
      nums = ints + floats
      cmp_ops = %w(== != < <= > >=)
      int_ops = %w(+ - * &+ &- &* | & ^ unsafe_shl unsafe_shr unsafe_div unsafe_mod)
      float_ops = %w(+ - *)
      conversions = {
        "to_i" => "Int32", "to_u" => "UInt32", "to_f" => "Float64",
        "to_i8" => "Int8", "to_i16" => "Int16", "to_i32" => "Int32", "to_i64" => "Int64", "to_i128" => "Int128",
        "to_u8" => "UInt8", "to_u16" => "UInt16", "to_u32" => "UInt32", "to_u64" => "UInt64", "to_u128" => "UInt128",
        "to_f32" => "Float32", "to_f64" => "Float64",
      }

      nums.each do |num|
        type_info = (@types[num] ||= TypeInfo.new(num, TypeKind::Struct))
        type_info.add_declaration(macro_loc, macro_loc)
        conversions.each do |conv_name, target|
          type_info.methods << MethodInfo.new(conv_name, num, [] of ArgInfo, target, location: macro_loc, name_location: macro_loc, name_size: conv_name.size)
          unchecked = "#{conv_name}!"
          type_info.methods << MethodInfo.new(unchecked, num, [] of ArgInfo, target, location: macro_loc, name_location: macro_loc, name_size: unchecked.size)
        end
        nums.each do |other|
          cmp_ops.each do |op|
            type_info.methods << MethodInfo.new(op, num, [ArgInfo.new("other", other)], "Bool", location: macro_loc, name_location: macro_loc, name_size: op.size)
          end
        end
        if ints.includes?(num)
          ints.each do |other|
            int_ops.each do |op|
              type_info.methods << MethodInfo.new(op, num, [ArgInfo.new("other", other)], "self", location: macro_loc, name_location: macro_loc, name_size: op.size)
            end
          end
          floats.each do |other|
            float_ops.each do |op|
              type_info.methods << MethodInfo.new(op, num, [ArgInfo.new("other", other)], other, location: macro_loc, name_location: macro_loc, name_size: op.size)
            end
          end
        else
          nums.each do |other|
            float_ops.each do |op|
              type_info.methods << MethodInfo.new(op, num, [ArgInfo.new("other", other)], "self", location: macro_loc, name_location: macro_loc, name_size: op.size)
            end
          end
          floats.each do |other|
            type_info.methods << MethodInfo.new("/", num, [ArgInfo.new("other", other)], other, location: macro_loc, name_location: macro_loc, name_size: 1)
          end
        end
      end
    end

    protected def index_syntax_node(node : Crystal::ASTNode, namespace : String? = nil, visibility = Crystal::Visibility::Public)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_syntax_node(expression, namespace) }
      when Crystal::Assign
        index_constant(node, namespace, visibility)
        # `COLORS = %w(...)` — a top-level word-list constant that macro
        # loops iterate (`{% for name in COLORS %}`).
        index_constant_word_list(node)
      when Crystal::VisibilityModifier
        if assign = node.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
        end
        index_syntax_node(node.exp, namespace, node.modifier)
      when Crystal::ClassDef
        type_name = qualify_type_name(TypeUtils.generic_type_name(node), namespace)
        kind = node.struct? ? TypeKind::Struct : TypeKind::Class
        type_info = source_type(type_name, kind, node, visibility)
        type_info.superclass ||= node.superclass.try(&.to_s)
        type_info.abstract_type = true if node.abstract?
        index_syntax_type_body(type_info, node.body, type_name)
        # `new` is compiler-synthesized from `initialize`: synthesize a
        # class method so `Class.` completion and hovers offer it.
        index_new_method(type_info)
      when Crystal::ModuleDef
        type_name = qualify_type_name(TypeUtils.generic_type_name(node), namespace)
        type_info = source_type(type_name, TypeKind::Module, node, visibility)
        index_syntax_type_body(type_info, node.body, type_name)
      when Crystal::EnumDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Enum, node, visibility)
        # An enum without an explicit superclass implicitly extends Enum
        # (and thus Value/Object): record it so `to_s`, `try`, ... resolve.
        type_info.parent_types << "Enum" unless type_info.parent_types.includes?("Enum")
        enum_base = node.base_type.try(&.to_s) || "Int32"
        unless type_info.methods.any? { |m| m.name == "value" && !m.class_method && m.args.empty? }
          type_info.methods << MethodInfo.new(
            name: "value",
            owner: type_name,
            args: [] of ArgInfo,
            return_type: enum_base,
          )
        end
        # Enum members are constants: record them as subtypes so
        # `Enum::` completion offers the members. Crystal's `enum` macro
        # also generates a `member?` predicate for every member (e.g.
        # `DelimiterStart` -> `delimiter_start?`): synthesize them too,
        # since macro-generated defs never appear in the source walk.
        node.members.each do |member|
          member_name = case member
                        when Crystal::Arg
                          member.name
                        when Crystal::Path
                          member.to_s
                        when Crystal::Assign
                          member.target.is_a?(Crystal::Path) ? member.target.to_s : nil
                        end
          next unless member_name
          type_info.subtypes << member_name unless type_info.subtypes.includes?(member_name)
          member_location = member.is_a?(Crystal::Assign) ? member.target.location : member.location
          member_full_name = "#{type_name}::#{member_name}"
          member_info = (@types[member_full_name] ||= TypeInfo.new(member_full_name, TypeKind::Constant, member.doc, member_location, member_location))
          member_info.parent_types << type_name unless member_info.parent_types.includes?(type_name)

          predicate = "#{member_name.underscore}?"
          next if type_info.methods.any? { |m| m.name == predicate }
          type_info.methods << MethodInfo.new(
            name: predicate,
            owner: type_name,
            args: [] of ArgInfo,
            return_type: "Bool",
          )
        end
      when Crystal::AnnotationDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Annotation, node, visibility)
      when Crystal::Alias
        # An alias is a first-class type name: methods resolve through the
        # aliased type (its parent), so `Alias.` completes like the target.
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Alias, node, visibility)
        aliased_name = node.value.to_s
        type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
      when Crystal::LibDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Lib, node, visibility)
        index_lib_body(node.body, type_info, type_name)
      when Crystal::Def
        if receiver = node.receiver.as?(Crystal::Path)
          index_source_method(source_def_owner(receiver, namespace), node, visibility)
        elsif node.receiver.nil?
          @top_level_methods << method_info_for(node, owner: "::", visibility: visibility)
        end
      when Crystal::Macro
        register_member_macro(node, namespace, visibility)
        # `macro finished` bodies (the LSP shard's request classes)
        # expand at compile time into real classes under the current
        # namespace. The body is raw macro text (MacroLiterals):
        # re-parse each literal and index whatever parses cleanly, so
        # those classes and their accessors (`property params`) resolve
        # before the first compile.
        index_macro_body(node.body, namespace)
      when Crystal::Call
        # A top-level `record Foo, ...` parses as a call.
        index_record_call(node, namespace, visibility)
      end
    end

    private def source_type(name, kind, node, visibility)
      type = @types[name] ||= TypeInfo.new(name, kind, node.doc)
      type.kind = kind if type.kind.unknown?
      type.private_type ||= visibility.private?
      name_loc = node.name_location || (node.name.is_a?(Crystal::Path) ? node.name.location : nil) || node.location
      if (path = node.name.as?(Crystal::Path)) && (path.names.size > 1 || path.global?)
        name_loc = Lightweight.path_identifier(path) || name_loc
      end
      type.add_declaration(node.location, name_loc, macro_name_end(name_loc))
      type
    end

    private def index_lib_body(node : Crystal::ASTNode, parent : TypeInfo, namespace : String)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_lib_body(expression, parent, namespace) }
      when Crystal::EnumDef
        index_syntax_node(node, namespace)
      when Crystal::CStructOrUnionDef
        type_name = qualify_type_name(node.name, namespace)
        name_location = declared_name_location(node.location, type_name)
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Struct, node.doc, node.location, name_location))
        type_info.add_declaration(node.location, name_location)
        parent.subtypes << type_name unless parent.subtypes.includes?(type_name)
        index_lib_body(node.body, type_info, type_name)
      when Crystal::TypeDeclaration
        return unless parent.kind.struct? && (field = node.var.as?(Crystal::Var))
        type = node.declared_type.to_s
        {false, true}.each do |writer|
          parent.methods << MethodInfo.new(
            name: writer ? "#{field.name}=" : field.name,
            owner: namespace,
            args: writer ? [ArgInfo.new("value", type)] : [] of ArgInfo,
            return_type: type,
            origin: :accessor,
            doc: field.doc,
            location: node.location,
            name_location: field.location,
            name_size: field.name.size,
          )
        end
      when Crystal::TypeDef
        type_name = qualify_type_name(node.name, namespace)
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Alias, node.doc, node.location, node.name_location || node.location))
        type_info.add_declaration(node.location, node.name_location || node.location)
        parent.subtypes << type_name unless parent.subtypes.includes?(type_name)
      when Crystal::Alias
        type_name = qualify_type_name(node.name.to_s, namespace)
        name_loc = node.name_location || node.name.location || node.location
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Alias, node.doc, node.location, name_loc))
        type_info.add_declaration(node.location, name_loc)
        parent.subtypes << type_name unless parent.subtypes.includes?(type_name)
      when Crystal::FunDef
        args = Index.foreign_arguments(node)
        parent.methods << MethodInfo.new(node.name, namespace, args, node.return_type.try(&.to_s), class_method: true, location: node.location, name_location: node.name_location || node.location, name_size: node.name.size)
      end
    end

    protected def index_macro_body(node : Crystal::ASTNode, namespace : String?)
      return unless node.is_a?(Crystal::Expressions)
      index_macro_source(node) { |ast| index_syntax_node(ast, namespace) }
    rescue Crystal::SyntaxException
      # Spliced interpolations (`{{ ... }}`) may not parse on their
      # own: skip macros that do not parse cleanly.
    end

    # Macro control-flow branches (`{% if ... %}` / `{% for ... %}`)
    # parse as raw MacroLiteral text: re-parse it and index it as
    # type-body code, so class vars, ivars and defs inside the branch
    # resolve before the first compile.
    protected def index_macro_branch(node : Crystal::ASTNode, type_info : TypeInfo, type_name : String)
      index_macro_source(node) { |ast| index_syntax_type_body(type_info, ast, type_name) }
    rescue Crystal::SyntaxException
    end

    @macro_source : MacroSource?
    @member_macros : Hash(String, Hash(String?, Array(Crystal::Macro)))?

    private def index_macro_source(body, variable = nil, word = nil, &)
      previous = @macro_source
      source = MacroSource.new(body, variable, word)
      @macro_source = source
      yield source.parse unless source.text.blank?
    ensure
      @macro_source = previous
    end

    private def macro_name_end(location)
      @macro_source.try(&.name_ends[location]?) if location
    end

    private def register_member_macro(definition : Crystal::Macro, owner : String?, visibility)
      add_macro_source(definition.name, definition.location.try(&.original_filename))
      return if @macro_source || %w(finished included extended inherited method_added).includes?(definition.name)
      if definition.visibility.public?
        info = method_info_for(definition, owner: owner || "::", class_method: !!owner, is_macro: true, visibility: visibility)
        if owner
          @types[owner]?.try(&.methods.push(info))
        else
          @top_level_methods << info
        end
      end
      macros = @member_macros ||= {} of String => Hash(String?, Array(Crystal::Macro))
      owners = macros[definition.name] ||= {} of String? => Array(Crystal::Macro)
      overloads = owners[owner] ||= [] of Crystal::Macro
      if previous = overloads.index { |macro_def| definition.overrides?(macro_def) }
        overloads[previous] = definition
      else
        overloads << definition
      end
    end

    private def index_member_macro_call(call : Crystal::Call, type : TypeInfo)
      return unless owners = @member_macros.try(&.[call.name]?)
      return if @macro_source || call.obj || call.block || call.block_arg
      return unless definition = select_member_macro(call, type, owners)
      return if definition.splat_index || definition.double_splat || definition.block_arg
      bindings = MacroSource::Bindings.new
      definition.args.each_with_index do |arg, i|
        value = call.args[i]? || call.named_args.try(&.find { |named| named.name == arg.external_name }).try(&.value) || arg.default_value
        return unless value && (value.is_a?(Crystal::Path | Crystal::Generic | Crystal::CharLiteral | Crystal::StringLiteral | Crystal::SymbolLiteral | Crystal::NumberLiteral | Crystal::BoolLiteral | Crystal::NilLiteral) || value.is_a?(Crystal::Call) && value.obj.nil? && value.args.empty? && !value.named_args && !value.block && !value.block_arg)
        bindings[arg.name] = value
      end
      MacroSource.expand_members(definition, bindings, call.location).try &.each do |member|
        index_syntax_type_body(type, member, type.name)
      end
    end

    private def select_member_macro(call, type, owners) : Crystal::Macro?
      unless call.global?
        candidate = find_member_macro(call, type, owners)
        if candidate.nil? && type.kind.module? && (object = @types["Object"]?)
          candidate = find_member_macro(call, object, owners, class_method: false)
        end
        return candidate.as?(Crystal::Macro) unless candidate.nil?
      end
      owners[nil]?.try &.find { |macro_def| macro_def.matches?(call.args, call.named_args) }
    end

    private def find_member_macro(call, type, owners, visited = Set(String).new, *, class_method = true) : Crystal::Macro | Bool | Nil
      return unless visited.add?(type.name)
      if definition = owners[type.name]?.try(&.find { |macro_def| macro_def.matches?(call.args, call.named_args) })
        return definition
      end
      return false if type.methods.any? { |method| method.class_method == class_method && method.name == call.name }
      type.parent_types.each do |parent|
        return false unless info = find_source_type(parent, type.name)
        found = find_member_macro(call, info, owners, visited, class_method: class_method)
        return found unless found.nil?
      end
      if superclass = type.superclass
        return false unless info = find_source_type(superclass, type.name.rpartition("::").first)
        return find_member_macro(call, info, owners, visited, class_method: class_method)
      end
      parent = type.default_superclass
      while parent
        if info = @types[parent]?
          return find_member_macro(call, info, owners, visited, class_method: class_method)
        end
        parent = TypeInfo.default_superclass(parent)
      end
      nil
    end

    # `{% for name in %w(...) %}` loops over literal word lists generate
    # one body per iteration (`class {{name.id}}; include ExpandableNode; end`):
    # expand the interpolation per word and index each generated body, so
    # loop-generated reopenings merge into the real types (the raw body
    # cannot re-parse with the interpolation intact).
    protected def index_macro_for(node : Crystal::MacroFor, type_info : TypeInfo, type_name : String)
      words = macro_for_words(node.exp)
      if !words.empty? && node.vars.size == 1
        body = node.body
        parts = body.is_a?(Crystal::Expressions) ? body.expressions : {body}
        if parts.any? { |part| part.is_a?(Crystal::MacroExpression) && !part.output? && part.exp.is_a?(Crystal::Assign) }
          definition = Crystal::Macro.new("for", body: body).at(node)
        end
        variable = node.vars.first.name
        words.each do |word|
          if definition
            bindings = MacroSource::Bindings{variable => Crystal::StringLiteral.new(word)}
            members = MacroSource.expand_members(definition, bindings, node.location)
          end
          if members
            members.each { |member| index_syntax_type_body(type_info, member, type_name) }
          else
            index_macro_source(body, variable, word) do |template|
              index_syntax_type_body(type_info, template, type_name)
            end
          end
        end
      else
        index_macro_branch(node.body, type_info, type_name)
      end
    rescue Crystal::SyntaxException
      # An iteration may not parse on its own: skip the loop.
    end

    # The word list of `{% for x in %w(a b c) %}`: parses as an array
    # literal of strings, or as raw macro text in macro context. The
    # collection may also name a constant (`{% for name in COLORS %}`)
    # whose `%w(...)` value was registered by index_constant_word_list.
    private def macro_for_words(node : Crystal::ASTNode?) : Array(String)
      return [] of String unless node
      case node
      when Crystal::ArrayLiteral
        node.elements.compact_map { |element| element.as?(Crystal::StringLiteral).try(&.value) }
      when Crystal::MacroLiteral
        if match = node.value.match(/^\s*%w\(([^)]*)\)/)
          match[1].split
        elsif words = @constant_word_lists[node.value.strip]?
          words
        else
          [] of String
        end
      when Crystal::Path
        @constant_word_lists[node.to_s]? || [] of String
      when Crystal::Call
        # `{% for mode in Mode.constants.reject {...} %}` — the enum's
        # member names (recorded as subtypes by index_syntax_node) are the
        # words; the stdlib's All/None sentinels never appear as members.
        collection = node
        collection = collection.obj if collection.name == "reject" && collection.obj
        if collection.is_a?(Crystal::Call) && collection.name == "constants"
          if enum_path = collection.obj.as?(Crystal::Path)
            enum_name = @types.keys.find { |key| key == enum_path.to_s || key.ends_with?("::#{enum_path}") }
            if enum_name && (enum_type = @types[enum_name]?)
              return enum_type.subtypes
            end
          end
        end
        [] of String
      else
        [] of String
      end
    end

    # `COLORS = %w(default red ...)` — records the word list under the
    # constant name so `{% for name in COLORS %}` loops (the stdlib's
    # Colorize styles, terminal ANSI names, ...) expand per word.
    private def index_constant_word_list(node : Crystal::Assign)
      return unless node.target.is_a?(Crystal::Path)
      words = case value = node.value
              when Crystal::ArrayLiteral
                value.elements.compact_map { |element| element.as?(Crystal::StringLiteral).try(&.value) }
              when Crystal::MacroLiteral
                value.value.match(/^\s*%w\(([^)]*)\)/).try(&.[1].split) || [] of String
              else
                [] of String
              end
      @constant_word_lists[node.target.to_s] = words unless words.empty?
    end

    private def find_source_type(name : String, namespace : String?) : TypeInfo?
      return @types[name.lchop("::")]? if name.starts_with?("::")
      while namespace && !namespace.empty?
        type = @types["#{namespace}::#{name}"]?
        return type if type
        namespace = namespace.rpartition("::").first
      end
      @types[name]?
    end

    private def source_def_owner(receiver : Crystal::Path, namespace : String?) : TypeInfo
      name = receiver.to_s
      type = find_source_type(name, namespace)
      return type if type
      owner = receiver.global? ? name.lchop("::") : qualify_type_name(name, namespace)
      @types[owner] ||= TypeInfo.new(owner, TypeKind::Unknown)
    end

    private def index_source_method(type : TypeInfo, node : Crystal::Def, visibility = node.visibility)
      method = method_info_for(node, owner: type.name, class_method: !node.receiver.nil?, visibility: visibility)
      type.methods.reject! do |previous|
        (!@macro_source || previous.origin.accessor?) && method.same_source_signature?(previous)
      end
      type.methods << method
    end

    protected def index_syntax_type_body(type_info : TypeInfo, node : Crystal::ASTNode, type_name : String, visibility = Crystal::Visibility::Public)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_syntax_type_body(type_info, expression, type_name) }
      when Crystal::Def
        owner = node.receiver.as?(Crystal::Path).try { |path| source_def_owner(path, type_name) } || type_info
        index_source_method(owner, node, visibility)
        index_def_ivar_assignments(node, owner)
      when Crystal::VisibilityModifier
        if assign = node.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
        end
        index_syntax_type_body(type_info, node.exp, type_name, node.modifier)
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::AnnotationDef, Crystal::Alias, Crystal::LibDef
        index_nested_type(node, type_info, type_name, visibility)
      when Crystal::Call
        index_accessor_call(node, type_info, visibility)
        index_record_call(node, type_name, visibility)
        index_delegate_call(node, type_info)
        index_member_macro_call(node, type_info)
      when Crystal::Include, Crystal::Extend
        index_include(node, type_info)
      when Crystal::Macro
        register_member_macro(node, type_name, visibility)
        index_macro_body(node.body, type_name)
      when Crystal::MacroIf
        index_macro_branch(node.then, type_info, type_name)
        node.else.try { |e| index_macro_branch(e, type_info, type_name) }
      when Crystal::MacroFor
        index_macro_for(node, type_info, type_name)
      when Crystal::TypeDeclaration
        index_ivar_declaration(node, type_info)
      when Crystal::Assign
        index_constant(node, type_name, visibility)
        index_ivar_assignment(node, type_info, initializer: true)
      end
    end

    private def index_constant(node : Crystal::Assign, namespace : String?, visibility)
      return unless target = node.target.as?(Crystal::Path)
      name = target.to_s
      name = if name.starts_with?("::")
               name.lchop("::")
             elsif namespace
               "#{namespace}::#{name}"
             else
               name
             end
      type_info = (@types[name] ||= TypeInfo.new(name, TypeKind::Constant, node.doc, target.location, target.location))
      type_info.private_type ||= visibility.private?
      if namespace && (parent = @types[namespace]?)
        parent.subtypes << name unless parent.subtypes.includes?(name)
      end
      index_constant_factory(type_info, node.value)
      if (value_type = constant_value_type_name(node.value)) && !type_info.parent_types.includes?(value_type)
        type_info.parent_types << value_type
      end
    end

    private def index_constant_factory(type : TypeInfo, value : Crystal::ASTNode)
      if value.is_a?(Crystal::Call) && (receiver = value.obj.as?(Crystal::Path)) && !value.block && !value.block_arg
        type.constant_factory = {receiver.to_s, value.name}
      end
    end

    private def constant_value_type_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::NumberLiteral then Lightweight.number_kind_name(node.kind)
      when Crystal::StringLiteral then "String"
      when Crystal::CharLiteral   then "Char"
      when Crystal::BoolLiteral   then "Bool"
      when Crystal::RegexLiteral  then "Regex"
      when Crystal::SymbolLiteral then "Symbol"
      when Crystal::Call
        if node.name == "new" && (obj = node.obj)
          obj.to_s if obj.is_a?(Crystal::Path) || obj.is_a?(Crystal::Generic)
        end
      end
    end

    # Records class-level ivar declarations (`@x : T`), so receivers resolve
    # from the very first keystroke, before any compile.
    private def index_ivar_declaration(node : Crystal::TypeDeclaration, type_info : TypeInfo)
      var = node.var
      return unless var.is_a?(Crystal::InstanceVar) || var.is_a?(Crystal::ClassVar)
      type_name = node.declared_type.to_s
      type_info.add_var(var.name, type_name)
      type_info.add_declared_ivar(var.name, type_name)
    end

    # Records class-level ivar assignments (`@x = value`), which are the only
    # declaration form for ivars without a type restriction. `||=` counts too
    # (`@cache ||= {} of ...`).
    protected def index_ivar_assignment(node : Crystal::Assign | Crystal::OpAssign, type_info : TypeInfo, *, initializer = false, in_initialize = false)
      target = node.target
      return unless target.is_a?(Crystal::InstanceVar) || target.is_a?(Crystal::ClassVar)
      name = target.name
      value = node.value
      if initializer && node.is_a?(Crystal::Assign) && target.is_a?(Crystal::InstanceVar)
        if fact = ivar_initializer(value, in_initialize)
          type_info.add_ivar_initializer(name, fact)
        elsif in_initialize && (call = value.as?(Crystal::Call)) && !call.has_any_args? && !call.block && !call.block_arg &&
              (field = call.obj.as?(Crystal::InstanceVar)) && type_info.shorthand_ivars.try(&.has_key?(field.name))
          type_info.add_initializer_reader(name, {field.name, call.name})
        else
          type_info.mark_unverified_ivar(name)
        end
      else
        type_info.mark_unverified_ivar(name)
      end
      return unless (value_type = syntax_value_type_name(value))
      type_info.add_var(name, value_type)
    end

    private def collection_literal_type(node : Crystal::ArrayLiteral | Crystal::HashLiteral) : String?
      case node
      when Crystal::ArrayLiteral
        node.of.try { |of| "Array(#{of})" }
      when Crystal::HashLiteral
        node.of.try { |entry| "Hash(#{entry.key}, #{entry.value})" }
      end
    end

    protected def ivar_initializer(value : Crystal::ASTNode, in_initialize : Bool) : IvarInitializer?
      type_name = case value
                  when Crystal::NumberLiteral
                    Lightweight.number_kind_name(value.kind)
                  when Crystal::ArrayLiteral, Crystal::HashLiteral
                    collection_literal_type(value) unless value.name
                  when Crystal::Call
                    constant_value_type_name(value)
                  end
      return unless type_name
      if value.is_a?(Crystal::Call)
        return if value.block || value.block_arg || value.args.any? { |arg| arg.is_a?(Crystal::Splat | Crystal::DoubleSplat) }
        IvarInitializer.new(type_name, in_initialize, value.args.size, value.named_args.try(&.map(&.name)))
      else
        IvarInitializer.new("::#{type_name}", in_initialize)
      end
    end

    # Best-effort type name for a class-level ivar initializer (`Mutex.new` →
    # `Mutex`, `"str"` → `String`); the query resolves it against the merged
    # index afterwards.
    private def syntax_value_type_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Call
        node.obj.try { |obj| syntax_value_type_name(obj) }
      when Crystal::Path
        node.to_s
      when Crystal::Generic
        # `Hash(String, {Crystal::Type?, Crystal::Location?}).new`
        node.to_s
      when Crystal::StringLiteral then "String"
      when Crystal::BoolLiteral   then "Bool"
      when Crystal::NumberLiteral then Lightweight.number_kind_name(node.kind)
      when Crystal::NilLiteral    then "Nil"
      when Crystal::ArrayLiteral
        collection_literal_type(node) || "Array"
      when Crystal::HashLiteral
        collection_literal_type(node) || "Hash"
      when Crystal::TupleLiteral      then "Tuple"
      when Crystal::NamedTupleLiteral then "NamedTuple"
      when Crystal::RangeLiteral      then "Range"
      when Crystal::RegexLiteral      then "Regex"
      when Crystal::SymbolLiteral     then "Symbol"
      end
    end

    # Collects ivar assignments inside method bodies (`@x = value`), so ivars
    # initialized in a method resolve as receivers from any other method too.
    private class IvarWrites < Crystal::Visitor
      getter? interrupted_initializer = false

      def initialize(@index : Index, @type : TypeInfo, @definition : Crystal::Def)
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign)
        @index.index_ivar_assignment(node, @type)
        if node.is_a?(Crystal::OpAssign) && (call = node.target.as?(Crystal::Call)) && call.name == "[]"
          record_indexed_write(call.obj)
        end
        true
      end

      def visit(node : Crystal::Call)
        record_indexed_write(node.obj) if node.name == "[]="
        true
      end

      def visit(node : Crystal::MultiAssign)
        node.targets.each { |target| mark(target) } unless verified_swap?(node)
        true
      end

      private def verified_swap?(node)
        return false unless node.targets.size == 2 && node.values.size == 2
        field, local = node.targets
        return false unless field.is_a?(Crystal::InstanceVar) && local.is_a?(Crystal::Var)
        return false unless node.values[0] == local && node.values[1] == field
        return false unless (known = @type.ivar_initializers.try(&.[field.name]?)) && known.size == 1
        return false unless body = @definition.body.as?(Crystal::Expressions)
        writes = LocalWrites.for(body, local.name)
        return false unless writes.size == 2 && writes.last.same?(node)
        assignment = writes.first.as?(Crystal::Assign) || return false
        body.expressions.any?(&.same?(assignment)) && @index.ivar_initializer(assignment.value, known.first.in_initialize) == known.first
      end

      def visit(node : Crystal::Out)
        mark(node.exp)
        true
      end

      def visit(node : Crystal::UninitializedVar)
        mark(node.var)
        true
      end

      def visit(node : Crystal::TypeDeclaration)
        mark(node.var)
        true
      end

      def visit(node : Crystal::Return)
        @interrupted_initializer = true
        true
      end

      def visit(node : Crystal::Var)
        @interrupted_initializer = true if node.name == "self"
        false
      end

      def visit(node : Crystal::Def | Crystal::Macro | Crystal::ClassDef | Crystal::ModuleDef)
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      private def mark(target)
        if target.is_a?(Crystal::InstanceVar) || target.is_a?(Crystal::ClassVar)
          @type.mark_unverified_ivar(target.name)
        end
      end

      private def record_indexed_write(target)
        if target.is_a?(Crystal::InstanceVar) || target.is_a?(Crystal::ClassVar)
          @type.add_var(target.name)
        end
      end
    end

    # `include Foo` / `extend Foo` make the module's methods available on
    # the type: record it as a parent so methods_for walks into it
    # (e.g. `process_result` from `Crystal::TypedDefProcessor`).
    private def index_include(node : Crystal::Include | Crystal::Extend, type_info : TypeInfo)
      name = node.name.to_s
      parents = node.is_a?(Crystal::Extend) ? type_info.extended_modules : type_info.parent_types
      parents.unshift(name) unless parents.includes?(name)
    end

    # `new` is compiler-synthesized from `initialize`: synthesize a class
    # method so `Class.` completion and hovers offer it. Args come from
    # the class's own `initialize` when present, otherwise `new` is bare.
    private def index_new_method(type_info : TypeInfo)
      type_name = type_info.name
      initializers = type_info.methods.select { |m| !m.class_method && !m.macro && m.name == "initialize" }
      if initializers.empty?
        return if type_info.methods.any? { |m| m.class_method && m.name == "new" }
        type_info.methods << MethodInfo.new(
          name: "new",
          owner: type_name,
          args: [] of ArgInfo,
          return_type: type_name,
          class_method: true,
          origin: MethodOrigin::GeneratedNew,
        )
        return
      end

      initializers.each do |init|
        method = MethodInfo.new(
          name: "new",
          owner: type_name,
          args: init.args,
          return_type: type_name,
          class_method: true,
          doc: init.doc,
          location: init.location,
          name_location: init.name_location,
          name_size: init.name_size,
          name_end_location: init.name_end_location,
          free_vars: init.free_vars,
          block_restriction: init.block_restriction,
          double_splat: init.double_splat,
          block_arg: init.block_arg,
          yields: init.yields,
          origin: MethodOrigin::GeneratedNew,
        )
        next if type_info.methods.any? { |existing| Index.same_method?(existing, method) }
        type_info.methods << method
      end
    end

    # A `delegate` macro-expanded def is a passthrough
    # (`def shift(*args, **kwargs); @array.shift(*args, **kwargs); end`):
    # the target ivar names it so the query resolves the delegated method
    # through the target's typed methods. Requires the call name to match
    # the def name, an ivar receiver, no block, and every argument to be a
    # bare splat var — anything else is a real method body.
    private def delegate_passthrough_target(definition : Crystal::Def) : String?
      return unless call = definition.body.single_expression.as?(Crystal::Call)
      return unless call.name == definition.name.to_s
      return if call.block
      obj = call.obj
      return unless obj.is_a?(Crystal::InstanceVar)
      return unless call.args.all? do |arg|
                      # `*args` / `**options` parse as Splat/DoubleSplat wrappers around
                      # the vars (the semantic def's arg list drops the double-splat
                      # arg, so only the bareness is checked here); plain args must be
                      # bare vars matching a def arg (setter-style passthroughs).
                      case arg
                      when Crystal::Splat, Crystal::DoubleSplat
                        exp = arg.is_a?(Crystal::Splat) ? arg.exp : arg.as(Crystal::DoubleSplat).exp
                        exp.is_a?(Crystal::Var)
                      when Crystal::Var
                        definition.args.any? { |definition_arg| definition_arg.name == arg.name }
                      else
                        false
                      end
                    end
      "@#{obj.name.lchop('@')}"
    end

    # Synthesize delegate records for `delegate foo, bar, to: @array` and
    # `forward_missing_to @array`: the macro-generated passthrough methods
    # never appear in the source parse, so the query resolves them against
    # the target's indexed type (e.g. Priority::Queue's `first?`/`shift`
    # delegating to `@array : Array(Item(V))`).
    protected def index_delegate_call(call : Crystal::Call, type_info : TypeInfo)
      return if call.obj
      case call.name.to_s
      when "delegate"
        target = call.named_args.try(&.find { |named| named.name == "to" }).try(&.value.to_s)
        return unless target
        call.args.each do |arg|
          name = case arg
                 when Crystal::Call then arg.name.to_s
                 when Crystal::Var  then arg.name
                 else                    nil
                 end
          next unless name
          next if name.empty? || name == "to"
          type_info.delegates[name] = target unless type_info.delegates.has_key?(name)
        end
      when "forward_missing_to"
        if target = call.args.first?.try(&.to_s)
          type_info.forward_missing_to = target
        end
      end
    end

    private def index_def_ivar_assignments(definition : Crystal::Def, type_info : TypeInfo)
      body = definition.body
      args = definition.args
      writes = IvarWrites.new(self, type_info, definition)
      args.each { |arg| arg.default_value.try(&.accept(writes)) }
      initializer = !definition.receiver && definition.name == "initialize"
      expressions = body.is_a?(Crystal::Expressions) ? body.expressions : {body}
      prefix = true
      expressions.each do |expression|
        if prefix && (assign = expression.as?(Crystal::Assign)) && index_shorthand_ivar_assign(assign, args, type_info, initializer)
          next
        end
        prefix = false
        if initializer && !writes.interrupted_initializer? && expression.is_a?(Crystal::Assign)
          index_ivar_assignment(expression, type_info, initializer: true, in_initialize: true)
          expression.value.accept(writes)
          expression.target.accept(writes)
        else
          expression.accept(writes)
        end
      end
    end

    private def index_shorthand_ivar_assign(assign : Crystal::Assign, args : Array(Crystal::Arg), type_info : TypeInfo, initializer : Bool) : Bool
      return false unless (value = assign.value.as?(Crystal::Var)) &&
                          ((target = assign.target).is_a?(Crystal::InstanceVar) || target.is_a?(Crystal::ClassVar))
      is_cvar = target.is_a?(Crystal::ClassVar)
      prefix = is_cvar ? "@@" : "@"
      target_name = target.name
      arg = args.find do |candidate|
        name = candidate.name
        !name.empty? && name == value.name && target.location == candidate.location &&
          target_name.bytesize == prefix.bytesize + name.bytesize &&
          target_name.starts_with?(prefix) && target_name.ends_with?(name)
      end || return false

      if restriction = arg.restriction
        name = restriction.to_s
        type_info.add_var(target_name, name)
        type_info.add_shorthand_ivar(target_name, name)
      elsif initializer && !is_cvar && (default = arg.default_value) && (fact = ivar_initializer(default, true))
        type_info.add_ivar_initializer(target_name, fact)
      else
        type_info.mark_unverified_ivar(target_name)
      end
      true
    end

    protected def index_nested_type(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::AnnotationDef | Crystal::Alias | Crystal::LibDef, type_info : TypeInfo, type_name : String, visibility)
      namespace = TypeUtils.lexical_namespace(type_name)
      nested_name = qualify_type_name(node.name.to_s, namespace)
      type_info.subtypes << nested_name unless type_info.subtypes.includes?(nested_name)
      index_syntax_node(node, namespace, visibility)
    end

    protected def qualify_type_name(name : String, namespace : String?)
      return name.lchop("::") if name.starts_with?("::")
      return name if namespace.nil? || name.includes?("::")
      "#{namespace}::#{name}"
    end

    protected def index_type(type : Crystal::NamedType)
      type_name = type.to_s
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, kind_for(type), type.doc))
      type_info.private_type ||= type.private?
      type.locations.try &.each do |location|
        source = Lightweight.source_location(location)
        type_info.add_declaration(source, declared_name_location(source, type_name))
      end

      if defs = type.defs
        defs.each_value do |items|
          items.each do |item|
            info = method_info_for(item.def, owner: type_name)
            if type.is_a?(Crystal::EnumType) && info.return_type.nil? && info.args.empty? &&
               (predicate = item.def.body.as?(Crystal::Call)) && predicate.name.in?("==", "includes?") &&
               predicate.obj.as?(Crystal::Var).try(&.name) == "self" &&
               (member = predicate.args.first?.as?(Crystal::Path)) && member.location == item.def.location &&
               info.name == "#{member.to_s.underscore}?"
              info = info.copy_with(return_type: "Bool")
            end
            type_info.methods << info
            # `delegate` macro-expanded defs are passthroughs
            # (`def shift(*args, **kwargs); @array.shift(*args, **kwargs); end`)
            # carrying no return type: record them as delegates so the
            # query resolves the target's typed methods instead.
            if type_info.delegates[item.def.name.to_s]?.nil?
              if target = delegate_passthrough_target(item.def)
                type_info.delegates[item.def.name.to_s] = target
              end
            end
          end
        end
      end

      if type.is_a?(Crystal::ModuleType)
        if macros = type.macros
          macros.each_value do |items|
            items.each do |macro_def|
              type_info.methods << method_info_for(macro_def, owner: type_name, is_macro: true)
            end
          end
        end
      end

      if metaclass = type.metaclass
        index_macro_sources(metaclass)
        metaclass.macros.try &.each_value do |definitions|
          definitions.each do |definition|
            type_info.methods << method_info_for(definition, owner: type_name, class_method: true, is_macro: true)
          end
        end
        metaclass.parents.try &.each do |parent|
          type_info.extended_modules << parent.to_s if parent.module?
        end
        if defs = metaclass.defs
          defs.each_value do |items|
            items.each do |item|
              type_info.methods << method_info_for(item.def, owner: type_name, class_method: true)
            end
          end
        end
      end

      type_info.superclass = type.superclass.try(&.to_s)
      type_info.abstract_type = true if type.is_a?(Crystal::ClassType) && type.abstract?
      type.parents.try &.each do |parent_type|
        parent_name = parent_type.to_s
        # Crystal prints the tuple's Indexable(Union(*T)) as Indexable(*T).
        # Preserve its single element type when specializing a mixed tuple.
        if type.is_a?(Crystal::TupleType) && parent_name == "Indexable(*T)"
          parent_name = "Indexable(Union(*T))"
        end
        next if parent_name == type_info.superclass
        type_info.parent_types << parent_name unless type_info.parent_types.includes?(parent_name)
      end
      if (parent = type_info.superclass) && !parent.includes?('(')
        type.each_namespace do |scope|
          if scope.types?.try(&.has_key?(parent.partition("::").first))
            type_info.superclass = "::#{parent}"
            break
          end
        end
      end

      # An alias (`alias Mutex = Sync::Mutex`) carries no defs of its own:
      # method lookups resolve through the aliased type, so record it as the
      # single parent for the hierarchy walk.
      if type.is_a?(Crystal::AliasType)
        if aliased = type.remove_alias
          aliased_name = TypeUtils.semantic_type_name(aliased)
          type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
        end
      end

      if nested_types = type.types?
        nested_types.each_value do |nested_type|
          type_info.subtypes << nested_type.to_s unless type_info.subtypes.includes?(nested_type.to_s)
          index_type(nested_type)
        end
      end

      # A constant (`LSP::Log = ::Log.for(self)`) holds an instance of its
      # value's type: record that type as the single parent so the resolver
      # resolves `LSP::Log.info` through the value type's instance methods
      # instead of the class-method view on the empty shell.
      if type.is_a?(Crystal::Const)
        index_constant_factory(type_info, type.value)
        if value_type_name = type.value.try(&.type?).try(&.to_s) || type.value.try { |value| constant_value_type_name(value) }
          type_info.parent_types << value_type_name unless type_info.parent_types.includes?(value_type_name)
        end
      end
    end

    protected def declaration_lines(file, source)
      @declaration_source_lines[file] = source.lines
    end

    protected def clear_declaration_lines
      @declaration_source_lines.clear
    end

    private def declared_name_location(location : Crystal::Location?, type_name : String) : Crystal::Location?
      return unless location
      filename = location.original_filename
      return unless filename
      lines = if @declaration_source_lines.has_key?(filename)
                @declaration_source_lines[filename]
              else
                @declaration_source_lines[filename] = File.read_lines(filename) if File.file?(filename)
              end
      line = lines.try(&.[location.line_number - 1]?)
      return unless line
      start_col0 = location.column_number - 1
      declaration = line[start_col0..-1]? || line
      match = declaration.match(/\A\s*(?:(?:private|protected|abstract)\s+)*(?:class|struct|union|module|enum|annotation|alias|lib|type|record)\b/)
      return location unless match
      short_name = type_name.partition('(').first.rpartition("::").last
      offset = line.index(short_name, start_col0 + match.end(0))
      return unless offset
      Crystal::Location.new(filename, location.line_number, offset + 1)
    rescue
      nil
    end

    def self.foreign_arguments(fun_def : Crystal::FunDef)
      fun_def.args.map_with_index do |arg, i|
        ArgInfo.new(arg.name.empty? ? "arg#{i}" : arg.name, arg.restriction.try(&.to_s))
      end
    end

    def self.arguments_for(definition : Crystal::Def | Crystal::Macro)
      if definition.is_a?(Crystal::External) && (fun_def = definition.fun_def?)
        return foreign_arguments(fun_def)
      end
      definition.args.map_with_index do |arg, index|
        ArgInfo.new(
          name: arg.name.to_s,
          restriction: arg.restriction.try(&.to_s),
          splat: definition.splat_index == index,
          optional: !!arg.default_value,
          default_value: arg.default_value.try(&.to_s),
          external_name: arg.external_name == arg.name ? nil : arg.external_name,
        )
      end
    end

    protected def method_info_for(definition : Crystal::Def | Crystal::Macro, *, owner : String, class_method = false, is_macro = false, visibility = definition.visibility)
      args = Index.arguments_for(definition)

      double_splat = definition.double_splat.try { |arg| arg_info_for(arg) }
      block_arg = definition.block_arg.try { |arg| arg_info_for(arg) }

      generated_new = class_method && definition.is_a?(Crystal::Def) && definition.new?
      return_type = definition.responds_to?(:return_type) ? definition.return_type.try(&.to_s) : nil
      yields = definition.is_a?(Crystal::Def) ? !!definition.block_arity : !!block_arg
      backing_ivar = nil.as(String?)
      backing_non_nil = false
      if definition.is_a?(Crystal::Def) && args.empty? && !yields && !definition.abstract?
        backing_ivar, backing_non_nil = simple_backing_ivar_body(definition.body)
      end
      if definition.is_a?(Crystal::External) && (fun_def = definition.fun_def?)
        return_type ||= fun_def.return_type.try(&.to_s)
      elsif generated_new
        return_type ||= owner
      elsif return_type.nil? && !backing_ivar && definition.is_a?(Crystal::Def)
        return_type = syntax_return_type_name(definition.body, ivars_for(owner), class_method)
        if !return_type && owner == "Int" && !class_method && args.size == 1 &&
           definition.name.in?("//", "%", "tdiv", "remainder", "<<", ">>") &&
           Lightweight.stdlib_source?(definition.location.try(&.original_filename), "int.cr")
          return_type = "self"
        end
        if !return_type && (value = returned_local_value(definition.body))
          if value.is_a?(Crystal::Var)
            returned_arg = value.name if args.any? { |arg| !arg.splat && arg.name == value.name }
          else
            return_type = syntax_return_type_name(value, ivars_for(owner), class_method)
          end
        end
      end

      free_vars = definition.responds_to?(:free_vars) ? (definition.free_vars || [] of String).map(&.to_s) : [] of String
      block_restriction = block_arg.try(&.restriction)

      name_location, name_size, origin = Lightweight.method_name_origin(definition)
      block_result = if yields && !return_type && definition.is_a?(Crystal::Def) && !definition.uses_block_arg?
                       block_result_for(definition.body)
                     else
                       BlockResult::Unknown
                     end

      if return_type.nil? && definition.is_a?(Crystal::Def) && definition.location.try(&.filename).is_a?(Crystal::VirtualFile)
        source = definition.to_s
        expanded_source = source if source.bytesize <= 4096
      end
      MethodInfo.new(
        name: definition.name.to_s,
        owner: owner,
        args: args,
        return_type: return_type,
        class_method: class_method,
        macro: is_macro,
        doc: definition.doc,
        visibility: visibility,
        location: Lightweight.source_location(definition.location),
        name_location: name_location,
        name_size: name_size,
        name_end_location: macro_name_end(name_location),
        free_vars: free_vars,
        block_restriction: block_restriction,
        double_splat: double_splat,
        block_arg: block_arg,
        yields: yields,
        yield_body: definition.is_a?(Crystal::Def) && yields && !block_restriction ? YieldBody.capture(definition) : nil,
        block_result: block_result,
        origin: generated_new ? MethodOrigin::GeneratedNew : origin,
        returned_arg: returned_arg,
        abstract_def: definition.is_a?(Crystal::Def) && definition.abstract?,
        backing_ivar: backing_ivar,
        backing_non_nil: backing_non_nil,
        expanded_source: expanded_source,
        macro_origin: DetachedSymbolId.macro_span(definition),
      )
    end

    private def simple_backing_ivar_body(body : Crystal::ASTNode) : {String?, Bool}
      case node = body.single_expression
      when Crystal::InstanceVar, Crystal::ClassVar
        {node.name, false}
      when Crystal::If
        cond = node.cond
        if cond.is_a?(Crystal::Call) && cond.name == "nil?" && cond.args.empty?
          inner = cond.obj.try(&.single_expression)
          if inner.is_a?(Crystal::Assign) && (val = inner.value) && (val.is_a?(Crystal::InstanceVar) || val.is_a?(Crystal::ClassVar)) &&
             node.else.is_a?(Crystal::Var) && inner.target.is_a?(Crystal::Var) &&
             node.else.as(Crystal::Var).name == inner.target.as(Crystal::Var).name &&
             node.then.as?(Crystal::Call).try(&.name) == "raise"
            return {val.name, true}
          end
        end
        {nil, false}
      else
        {nil, false}
      end
    end

    private def nil_return_guard?(node : Crystal::ASTNode) : Bool
      return false unless node.is_a?(Crystal::If | Crystal::Unless) && node.else.is_a?(Crystal::Nop)
      return false unless exit = node.then.as?(Crystal::Return)
      exit.exp.nil? || exit.exp.is_a?(Crystal::NilLiteral)
    end

    private def returned_local_value(body : Crystal::ASTNode) : Crystal::ASTNode?
      expressions = body.as?(Crystal::Expressions).try(&.expressions)
      last = expressions.try(&.last?) || body
      last = last.value if last.is_a?(Crystal::Assign)
      return unless last.is_a?(Crystal::Var)
      value = last.as(Crystal::ASTNode)
      if expressions
        (expressions.size - 2).downto(0) do |i|
          assignment = expressions[i].as?(Crystal::Assign) || return
          rhs = assignment.value
          return unless rhs.simple_literal? || rhs.is_a?(Crystal::Var)
          if value.is_a?(Crystal::Var) && (target = assignment.target).is_a?(Crystal::Var) && target.name == value.name
            value = rhs
          end
        end
      end
      value
    end

    # `**kwargs` / `&block` arguments, which live outside `Def#args`.
    private def arg_info_for(arg : Crystal::Arg) : ArgInfo
      ArgInfo.new(name: arg.name.to_s, restriction: arg.restriction.try(&.to_s))
    end

    private class LocalWrites < Crystal::Visitor
      getter writes = [] of Crystal::ASTNode

      def self.for(body, name)
        visitor = new(name)
        body.accept(visitor)
        visitor.writes
      end

      def initialize(@name : String)
      end

      def visit(node : Crystal::Assign | Crystal::OpAssign)
        record(node, node.target)
      end

      def visit(node : Crystal::MultiAssign)
        node.targets.each { |target| record(node, target) }
        true
      end

      def visit(node : Crystal::Out)
        record(node, node.exp)
      end

      def visit(node : Crystal::UninitializedVar | Crystal::TypeDeclaration)
        record(node, node.var)
      end

      private def record(node, target)
        @writes << node if target.as?(Crystal::Var).try(&.name) == @name
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    private def block_result_for(body : Crystal::ASTNode) : BlockResult
      value = body
      result = BlockResult::Forwarded
      loop do
        case value
        when Crystal::Expressions
          last = value.expressions.last? || return BlockResult::Unknown
          if last.is_a?(Crystal::Var)
            result = yielded_local_result(LocalWrites.for(body, last.name), value)
            return result if result.unknown?
            break
          end
          value = last
        when Crystal::ExceptionHandler
          return BlockResult::Unknown if value.rescues || value.else
          value = value.body
        when Crystal::Yield
          break
        else
          return BlockResult::Unknown
        end
      end
      finder = Crystal::ReturnGatherer.new
      body.accept(finder)
      finder.returns.empty? ? result : BlockResult::Unknown
    end

    private def yielded_local_result(writes, body)
      first = writes.first? || return BlockResult::Unknown
      return BlockResult::Unknown unless body.expressions.any?(&.same?(first))
      if first.is_a?(Crystal::UninitializedVar)
        declared = first.declared_type.as?(Crystal::TypeOf) || return BlockResult::Unknown
        return BlockResult::Unknown unless declared.expressions.size == 1 && declared.expressions.first.is_a?(Crystal::Yield)
        writes.shift
      elsif first.is_a?(Crystal::Assign) && first.value.is_a?(Crystal::NilLiteral)
        writes.shift
        nilable = writes.none? { |write| body.expressions.any?(&.same?(write)) }
      end
      return BlockResult::Unknown if writes.empty? || !writes.all? { |write| write.is_a?(Crystal::Assign) && write.value.is_a?(Crystal::Yield) }
      nilable ? BlockResult::Nilable : BlockResult::Forwarded
    end

    private def ivars_for(type_name : String) : Hash(String, Array(String))
      @types[type_name]?.try(&.ivars) || {} of String => Array(String)
    end

    # Best-effort return type of an untyped def, from the body's last
    # expression. Conservative by design: anything it cannot type returns
    # nil, and the caller keeps no return type at all.
    private def syntax_return_type_name(node : Crystal::ASTNode, ivars : Hash(String, Array(String)), class_method : Bool = false) : String?
      case node
      when Crystal::Expressions
        return unless last = node.expressions.last?
        return unless result = syntax_return_type_name(last, ivars, class_method)
        gatherer = Crystal::ReturnGatherer.new
        nil_guard = false
        node.expressions.each do |exp|
          if nil_return_guard?(exp)
            nil_guard = true
          elsif !exp.same?(last)
            exp.accept(gatherer)
            return unless gatherer.returns.empty?
          end
        end
        return result unless nil_guard
        parts = TypeUtils.expand_type_names(result)
        parts.any? { |part| part.lchop("::") == "Nil" } ? result : "#{result} | Nil"
      when Crystal::Return
        node.exp ? syntax_return_type_name(node.exp.not_nil!, ivars, class_method) : "Nil"
      when Crystal::Assign
        syntax_return_type_name(node.value, ivars, class_method)
      when Crystal::If
        then_type = syntax_return_type_name(node.then, ivars, class_method) || return
        else_type = syntax_return_type_name(node.else, ivars, class_method) || return
        then_type == else_type ? then_type : "#{then_type} | #{else_type}"
      when Crystal::StringLiteral, Crystal::StringInterpolation
        "String"
      when Crystal::Var
        # A body ending in `self` (macro-generated style setters like
        # Colorize's `def red; @fore = ...; self; end`): the "self"
        # marker is substituted for the owner by the callers.
        node.name == "self" ? "self" : nil
      when Crystal::NumberLiteral
        number_literal_type_name(node)
      when Crystal::BoolLiteral
        "Bool"
      when Crystal::CharLiteral
        "Char"
      when Crystal::SymbolLiteral
        "Symbol"
      when Crystal::NilLiteral
        "Nil"
      when Crystal::RegexLiteral
        "Regex"
      when Crystal::RangeLiteral
        "Range"
      when Crystal::TupleLiteral
        parts = [] of String
        node.elements.each do |element|
          parts << (syntax_return_type_name(element, ivars, class_method) || return)
        end
        "Tuple(#{parts.join(", ")})"
      when Crystal::ArrayLiteral
        if of = node.of
          "Array(#{of.to_s})"
        elsif element = node.elements.first?
          element_type = syntax_return_type_name(element, ivars)
          element_type ? "Array(#{element_type})" : "Array"
        else
          "Array"
        end
      when Crystal::Primitive
        node.type?.try(&.to_s)
      when Crystal::Not, Crystal::IsA, Crystal::RespondsTo
        "Bool"
      when Crystal::SizeOf, Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf, Crystal::OffsetOf
        "Int32"
      when Crystal::InstanceVar
        ivars[node.name]?.try(&.first?)
      when Crystal::Call
        syntax_call_return_type_name(node, ivars, class_method)
      else
        nil
      end
    end

    private def syntax_call_return_type_name(node : Crystal::Call, ivars : Hash(String, Array(String)), class_method : Bool = false) : String?
      if class_method && node.obj.nil? && node.name == "new"
        return "self"
      end
      if (obj = node.obj) && (obj.is_a?(Crystal::Path) || obj.is_a?(Crystal::Generic))
        return if node.name == "new" && obj.to_s.lchop("::") == "Tuple"
        return obj.to_s if node.name == "new" || (obj.is_a?(Crystal::Path) && node.name == obj.to_s)
        return nil
      end

      if node.name.in?("try", "tap", "itself", "not_nil!")
        receiver_type = node.obj ? syntax_return_type_name(node.obj.not_nil!, ivars) : nil
        return nil unless receiver_type
        if node.name == "not_nil!"
          parts = TypeUtils.expand_type_names(receiver_type).reject { |part| part.lchop("::") == "Nil" }
          return parts.join(" | ") unless parts.empty?
          return nil
        end
        if node.name == "try" && node.block
          # `x.try { ... }` returns the block's value, never x: do not
          # fall back to the receiver type when the block's return is
          # unknown (a wrong recorded return poisons every caller).
          return syntax_block_return_type_name(node.block.not_nil!, receiver_type)
        end
        return receiver_type
      end

      if node.name.in?("has_key?", "empty?", "includes?", "nil?") && node.obj
        return "Bool"
      end

      if node.name.in?("[]", "[]?", "fetch") && node.obj.is_a?(Crystal::InstanceVar)
        ivar_name = node.obj.as(Crystal::InstanceVar).name
        ivar_type = ivars[ivar_name]?.try(&.first?)
        return nil unless ivar_type
        if value_types = TypeUtils.hash_value_types(ivar_type)
          return value_types.join(" | ")
        elsif element_types = TypeUtils.array_element_types(ivar_type)
          return element_types.join(" | ")
        end
      end

      nil
    end

    private def number_literal_type_name(node : Crystal::NumberLiteral) : String?
      literal = node.to_s
      if literal.includes?('.') || literal.includes?('e') || literal.includes?('f')
        literal.ends_with?("f32") ? "Float32" : "Float64"
      elsif literal.ends_with?("u8")
        "UInt8"
      elsif literal.ends_with?("u16")
        "UInt16"
      elsif literal.ends_with?("u32")
        "UInt32"
      elsif literal.ends_with?("u64")
        "UInt64"
      elsif literal.ends_with?("i8")
        "Int8"
      elsif literal.ends_with?("i16")
        "Int16"
      elsif literal.ends_with?("i32")
        "Int32"
      elsif literal.ends_with?("i64")
        "Int64"
      else
        "Int32"
      end
    end

    # `x.try &.[0]` — apply the block body (`__arg0[0]`) to the receiver's
    # type: a tuple's `[0]` yields its first element type.
    private def syntax_block_return_type_name(block : Crystal::Block, receiver_type : String) : String?
      body = block.body
      return nil unless body.is_a?(Crystal::Call)
      return nil unless body.name == "[]"

      return unless body.args.size == 1 && (index = body.args.first.as?(Crystal::NumberLiteral).try(&.value.to_i?))
      types = TypeUtils.tuple_projection([receiver_type], "[]", index)
      types.join(" | ") if types && !types.empty?
    end

    protected def kind_for(type : Crystal::NamedType)
      case type
      when Crystal::Const
        # A constant (`LSP::Log = ::Log.for(self)`) is a value, not a
        # type: the resolver resolves it through the recorded parent (the
        # value's type) instead of the class-method view.
        TypeKind::Constant
      when Crystal::AnnotationType
        TypeKind::Annotation
      when Crystal::AliasType
        TypeKind::Alias
      when Crystal::EnumType
        TypeKind::Enum
      when Crystal::LibType
        TypeKind::Lib
      when Crystal::ClassType
        type.struct? ? TypeKind::Struct : TypeKind::Class
      when Crystal::ModuleType
        TypeKind::Module
      else
        TypeKind::Unknown
      end
    end
  end
end

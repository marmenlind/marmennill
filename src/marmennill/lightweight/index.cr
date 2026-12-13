require "compiler/crystal/syntax"
require "./type_utils"
require "./type_evidence"
require "./yield_body"
require "./macro_source"
require "./member_sources"
require "../require_graph"
require "../utils"

module Marmennill::Lightweight
  def self.record_type_path(call : Crystal::Call) : Crystal::Path?
    call.args.first?.as?(Crystal::Path) if !call.obj && call.name == "record"
  end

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

  def self.method_name_origin(definition : Crystal::Def | Crystal::Macro) : {Crystal::Location?, Int32}
    location = definition.location
    name = definition.name
    if location && (file = location.filename.as?(Crystal::VirtualFile)) && (origin = location.expanded_location)
      if loop = file.macro.body.as?(Crystal::MacroFor)
        if source_origin = MacroSource.method_name_origin(loop, name.to_s)
          return {source_origin, name.size}
        end
      end
      macro_def = file.macro
      if origin.same?(file.expanded_location) && stdlib_source?(macro_def.location.try(&.original_filename), "object/properties.cr")
        name = macro_def.name
      end
      return {origin, name.size}
    end
    {source_location(definition.name_location), name.size}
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
    external_name : String? = nil do
    def keyword
      external_name || name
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
    getter returns_block : Bool
    getter generated_new : Bool
    getter yield_body : String?
    getter original_owner : String?
    getter macro_origin : DetachedSpan?
    getter declaration_id : DetachedSymbolId?
    getter returned_arg : String?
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
      @returns_block : Bool = false,
      @generated_new : Bool = false,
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
    )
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
    getter unverified_ivars : Set(String)? = nil
    property constant_factory : {String, String}?
    property abstract_type : Bool = false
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
      @unverified_ivars = @unverified_ivars.try(&.dup)
      @delegates = @delegates.dup
    end

    def add_var_name(name : String, *, class_var : Bool = false) : Nil
      (class_var ? @class_vars : @ivars)[name] ||= [] of String
    end

    def add_var_type(name : String, type_name : String, *, class_var : Bool = false) : Nil
      append_unique_var(class_var ? @class_vars : @ivars, name, type_name)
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

    private def append_unique_var(map : Hash(String, Array(String)), name : String, type_name : String) : Nil
      list = (map[name] ||= [] of String)
      list << type_name unless list.includes?(type_name)
    end

    def mark_unverified_ivar(name : String) : Nil
      (@unverified_ivars ||= Set(String).new) << name
    end

    def each_defined_var(*, class_var : Bool, include_readers : Bool = true, & : String ->) : Nil
      (class_var ? @class_vars : @ivars).each_key { |name| yield name }
      {@declared_ivars, @shorthand_ivars}.each do |map|
        map.try(&.each_key { |name| yield name if name.starts_with?("@@") == class_var })
      end
      @ivar_initializers.try(&.each_key { |name| yield name }) unless class_var
      @unverified_ivars.try(&.each { |name| yield name if name.starts_with?("@@") == class_var })
      if include_readers
        methods.each do |method|
          yield method.backing_ivar.not_nil! if method.class_method == class_var && method.backing_ivar
        end
      end
    end

    def defines_var?(var_name : String, *, class_var : Bool) : Bool
      each_defined_var(class_var: class_var) do |name|
        return true if name == var_name
      end
      false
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
                # The compiled (semantic) def often drops the block
                # restriction (`(T -> _)`); the source-derived one carries
                # the real declaration. Prefer the richer method.
                existing_restriction = existing.methods[existing_index].block_restriction
                if existing_restriction.nil? || existing_restriction.includes?('_')
                  new_restriction = method.block_restriction
                  if new_restriction && !new_restriction.includes?('_')
                    existing.methods[existing_index] = method
                  end
                end
                # The semantic def also drops typed return types on free-var
                # methods (`group_by` keeps `(T -> U)` but loses
                # `Hash(U, Array(T))`): the source declaration wins.
                current = existing.methods[existing_index]
                if (current.return_type.nil? && method.return_type) || (current.backing_ivar && method.backing_ivar.nil?)
                  existing.methods[existing_index] = method
                end
              else
                existing.methods.unshift(method)
              end
            end
            existing.kind = type.kind if existing.kind.unknown?
            existing.superclass ||= type.superclass
            existing.abstract_type ||= type.abstract_type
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

    protected def index_macro_sources(type : Crystal::Type)
      type.macros.try &.each_value do |definitions|
        definitions.each { |definition| add_macro_source(definition.name, definition.location.try(&.original_filename)) }
      end
    end

    def self.from_program(program : Crystal::Program, *, prepare_lookups : Bool = true) : self
      new.tap do |index|
        index.compiled_files = program.requires.dup
        program.file_overrides.try &.each { |file, source| index.declaration_lines(file, source) }
        index.index_macro_sources(program.metaclass)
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

    protected def index_syntax_node(node : Crystal::ASTNode, namespace : String? = nil)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_syntax_node(expression, namespace) }
      when Crystal::Assign
        index_constant(node, namespace)
        # `COLORS = %w(...)` — a top-level word-list constant that macro
        # loops iterate (`{% for name in COLORS %}`).
        index_constant_word_list(node)
      when Crystal::VisibilityModifier
        if assign = node.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
        end
        index_syntax_node(node.exp, namespace)
      when Crystal::ClassDef
        type_name = qualify_type_name(generic_type_name(node.name, node.type_vars), namespace)
        kind = node.struct? ? TypeKind::Struct : TypeKind::Class
        type_info = source_type(type_name, kind, node)
        type_info.superclass ||= node.superclass.try(&.to_s)
        type_info.abstract_type = true if node.abstract?
        index_syntax_type_body(type_info, node.body, type_name)
        # `new` is compiler-synthesized from `initialize`: synthesize a
        # class method so `Class.` completion and hovers offer it.
        index_new_method(type_info, type_name)
      when Crystal::ModuleDef
        type_name = qualify_type_name(generic_type_name(node.name, node.type_vars), namespace)
        type_info = source_type(type_name, TypeKind::Module, node)
        index_syntax_type_body(type_info, node.body, type_name)
      when Crystal::EnumDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Enum, node)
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
        type_info = source_type(type_name, TypeKind::Annotation, node)
      when Crystal::Alias
        # An alias is a first-class type name: methods resolve through the
        # aliased type (its parent), so `Alias.` completes like the target.
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Alias, node)
        aliased_name = node.value.to_s
        type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
      when Crystal::LibDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        type_info = source_type(type_name, TypeKind::Lib, node)
        index_lib_body(node.body, type_info, type_name)
      when Crystal::Def
        if receiver = node.receiver.as?(Crystal::Path)
          index_source_method(source_def_owner(receiver, namespace), node)
        elsif node.receiver.nil?
          @top_level_methods << method_info_for(node, owner: "::")
        end
      when Crystal::Macro
        register_member_macro(node, namespace)
        # `macro finished` bodies (the LSP shard's request classes)
        # expand at compile time into real classes under the current
        # namespace. The body is raw macro text (MacroLiterals):
        # re-parse each literal and index whatever parses cleanly, so
        # those classes and their accessors (`property params`) resolve
        # before the first compile.
        index_macro_body(node.body, namespace)
      when Crystal::Call
        # A top-level `record Foo, ...` parses as a call.
        index_record_call(node, namespace)
      end
    end

    private def source_type(name, kind, node)
      type = @types[name] ||= TypeInfo.new(name, kind, node.doc)
      type.kind = kind if type.kind.unknown?
      name_loc = node.name_location || (node.name.is_a?(Crystal::Path) ? node.name.location : nil) || node.location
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
        args = node.args.map { |arg| ArgInfo.new(arg.name, arg.restriction.try(&.to_s)) }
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

    private def register_member_macro(definition : Crystal::Macro, owner : String?)
      add_macro_source(definition.name, definition.location.try(&.original_filename))
      return if @macro_source || %w(finished included extended inherited method_added).includes?(definition.name)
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

    private def index_source_method(type : TypeInfo, node : Crystal::Def)
      method = method_info_for(node, owner: type.name, class_method: !node.receiver.nil?)
      type.methods.reject! do |previous|
        (!@macro_source || previous.backing_ivar) && method.same_source_signature?(previous)
      end
      type.methods << method
    end

    protected def index_syntax_type_body(type_info : TypeInfo, node : Crystal::ASTNode, type_name : String)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_syntax_type_body(type_info, expression, type_name) }
      when Crystal::Def
        owner = node.receiver.as?(Crystal::Path).try { |path| source_def_owner(path, type_name) } || type_info
        index_source_method(owner, node)
        index_def_ivar_assignments(node, owner)
      when Crystal::VisibilityModifier
        if assign = node.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
        end
        index_syntax_type_body(type_info, node.exp, type_name)
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::AnnotationDef, Crystal::Alias, Crystal::LibDef
        index_nested_type(node, type_info, type_name)
      when Crystal::Call
        index_accessor_call(node, type_info)
        index_record_call(node, type_name)
        index_delegate_call(node, type_info)
        index_member_macro_call(node, type_info)
      when Crystal::Include, Crystal::Extend
        index_include(node, type_info)
      when Crystal::Macro
        register_member_macro(node, type_name)
        index_macro_body(node.body, type_name)
      when Crystal::MacroIf
        index_macro_branch(node.then, type_info, type_name)
        node.else.try { |e| index_macro_branch(e, type_info, type_name) }
      when Crystal::MacroFor
        index_macro_for(node, type_info, type_name)
      when Crystal::TypeDeclaration
        index_ivar_declaration(node, type_info)
      when Crystal::Assign
        index_constant(node, type_name)
        index_ivar_assignment(node, type_info, initializer: true)
      end
    end

    private def index_constant(node : Crystal::Assign, namespace : String?)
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
      return unless (declared_type = node.declared_type) && ((var = node.var).is_a?(Crystal::InstanceVar) || var.is_a?(Crystal::ClassVar))
      type_name = declared_type.to_s
      type_info.add_var_type(var.name, type_name, class_var: var.is_a?(Crystal::ClassVar))
      type_info.add_declared_ivar(var.name, type_name)
    end

    # Records class-level ivar assignments (`@x = value`), which are the only
    # declaration form for ivars without a type restriction. `||=` counts too
    # (`@cache ||= {} of ...`).
    protected def index_ivar_assignment(node : Crystal::Assign | Crystal::OpAssign, type_info : TypeInfo, *, initializer = false, in_initialize = false)
      target = node.target
      return unless target.is_a?(Crystal::InstanceVar) || target.is_a?(Crystal::ClassVar)
      if initializer && node.is_a?(Crystal::Assign) && target.is_a?(Crystal::InstanceVar) && (fact = ivar_initializer(node.value, in_initialize))
        type_info.add_ivar_initializer(target.name, fact)
      else
        type_info.mark_unverified_ivar(target.name)
      end
      return unless (value_type = syntax_value_type_name(node.value))
      type_info.add_var_type(target.name, value_type, class_var: target.is_a?(Crystal::ClassVar))
    end

    private def ivar_initializer(value : Crystal::ASTNode, in_initialize : Bool) : IvarInitializer?
      type_name = case value
                  when Crystal::ArrayLiteral, Crystal::HashLiteral
                    accessor_initializer_type(value) unless value.name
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
        # `@array = [] of Item(V)` — the `of` clause names the element
        # type so delegated/typed receivers resolve (`Array(Item(V))`).
        node.of.try { |of| "Array(#{of})" } || "Array"
      when Crystal::HashLiteral
        if entry = node.of
          "Hash(#{entry.key}, #{entry.value})"
        else
          "Hash"
        end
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

      def initialize(@index : Index, @type : TypeInfo)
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
        node.targets.each { |target| mark(target) }
        true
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
          @type.add_var_name(target.name, class_var: target.is_a?(Crystal::ClassVar))
        end
      end
    end

    ACCESSOR_MACROS = %w[getter setter property getter? setter? property? class_getter class_setter class_property class_getter? class_setter? class_property? getter! setter! property! class_getter! class_setter! class_property!]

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
    private def index_new_method(type_info : TypeInfo, type_name : String)
      initializers = type_info.methods.select { |m| !m.class_method && !m.macro && m.name == "initialize" }
      if initializers.empty?
        return if type_info.methods.any? { |m| m.class_method && m.name == "new" }
        type_info.methods << MethodInfo.new(
          name: "new",
          owner: type_name,
          args: [] of ArgInfo,
          return_type: type_name,
          class_method: true,
          doc: nil,
          location: nil,
          generated_new: true,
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
          generated_new: true,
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
      body = definition.body
      body = body.expressions.first? if body.is_a?(Crystal::Expressions) && body.expressions.size == 1
      call = body.as?(Crystal::Call)
      return unless call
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

    # `record Foo, x : Int32, y : String` parses as a call to the `record`
    # macro: synthesize a type with the fields as getters so receivers of
    # records resolve (`Crystal::Compiler::Result#node` etc.).
    private def index_record_call(call : Crystal::Call, type_name : String?)
      return unless first = Lightweight.record_type_path(call)

      record_name = qualify_type_name(first.to_s, type_name.try { |owner| TypeUtils.lexical_namespace(owner) })
      record_info = (@types[record_name] ||= TypeInfo.new(record_name, TypeKind::Struct, call.doc, call.location, first.name_location))

      fields = [] of ArgInfo
      call.args[1..].each do |arg|
        field_name = case arg
                     when Crystal::Arg
                       arg.name.to_s
                     when Crystal::TypeDeclaration
                       var = arg.var
                       var.is_a?(Crystal::Var) ? var.name : nil
                     end
        next unless field_name
        restriction = arg.is_a?(Crystal::TypeDeclaration) ? arg.declared_type.to_s : arg.as(Crystal::Arg).restriction.try(&.to_s)
        optional = arg.is_a?(Crystal::TypeDeclaration) ? !arg.value.nil? : !arg.as(Crystal::Arg).default_value.nil?
        fields << ArgInfo.new(field_name, restriction, optional: optional)
        if restriction
          record_info.add_var_type("@#{field_name}", restriction)
          record_info.add_declared_ivar("@#{field_name}", restriction)
        else
          record_info.add_var_name("@#{field_name}")
        end
        next if record_info.methods.any? { |m| m.name == field_name }
        record_info.methods << MethodInfo.new(
          name: field_name,
          owner: record_name,
          args: [] of ArgInfo,
          return_type: restriction,
          backing_ivar: restriction ? "@#{field_name}" : nil,
          class_method: false,
          doc: nil,
          location: call.location,
        )
      end

      unless record_info.methods.any? { |m| !m.class_method && m.name == "initialize" }
        record_info.methods << MethodInfo.new(
          name: "initialize",
          owner: record_name,
          args: fields,
          return_type: nil,
          class_method: false,
          doc: nil,
          location: call.location,
        )
      end

      call.block.try { |block| index_syntax_type_body(record_info, block.body, record_name) }
      index_new_method(record_info, record_name)
    end

    # Synthesize method entries for `getter`/`setter`/`property` macro calls,
    # which the source index cannot expand without compiling.
    protected def index_accessor_call(call : Crystal::Call, type_info : TypeInfo)
      return if call.obj
      macro_name = call.name
      return unless ACCESSOR_MACROS.includes?(macro_name)

      class_method = macro_name.starts_with?("class_")
      base_name = macro_name.lchop("class_")
      predicate = base_name.ends_with?("?")
      kind = base_name.rchop("?").rchop("!")
      name_end = macro_name_end(call.name_location)

      call.args.each do |arg|
        name, restriction = accessor_arg_info(arg)
        next unless name
        field_name = class_method ? "@@#{name}" : "@#{name}"
        type_info.add_var_name(field_name, class_var: class_method)

        if kind == "getter" || kind == "property"
          method_name = predicate ? "#{name}?" : name
          backing_ivar = call.block.nil? && !arg.is_a?(Crystal::Assign) ? field_name : nil
          backing_non_nil = !backing_ivar.nil? && base_name.ends_with?('!')
          method = MethodInfo.new(
            name: method_name,
            owner: type_info.name,
            args: [] of ArgInfo,
            return_type: restriction,
            class_method: class_method,
            doc: call.doc,
            location: call.location,
            name_location: call.name_location,
            name_end_location: name_end,
            name_size: macro_name.size,
            backing_ivar: backing_ivar,
            backing_non_nil: backing_non_nil,
          )
          unless type_info.methods.any? { |m| Index.same_method?(m, method) }
            type_info.methods << method
          end

          if restriction
            type_info.add_var_type(field_name, restriction, class_var: class_method)
            if arg.is_a?(Crystal::TypeDeclaration)
              declared_type = base_name.ends_with?('!') || call.block ? "#{restriction} | ::Nil" : restriction
              type_info.add_declared_ivar(field_name, declared_type)
            end
          elsif arg.is_a?(Crystal::Assign)
            type_info.mark_unverified_ivar(field_name)
          end
        end

        if kind == "setter" || kind == "property"
          type_info.methods << MethodInfo.new(
            name: "#{name}=",
            owner: type_info.name,
            args: [ArgInfo.new(name: "value", restriction: restriction)],
            return_type: restriction,
            class_method: class_method,
            doc: call.doc,
            location: call.location,
            name_location: call.name_location,
            name_end_location: name_end,
            name_size: macro_name.size,
          )
        end
      end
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
      writes = IvarWrites.new(self, type_info)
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
        type_info.add_var_type(target_name, name, class_var: is_cvar)
        type_info.add_shorthand_ivar(target_name, name)
      elsif initializer && !is_cvar && (default = arg.default_value) && (fact = ivar_initializer(default, true))
        type_info.add_ivar_initializer(target_name, fact)
      else
        type_info.mark_unverified_ivar(target_name)
      end
      true
    end

    private def accessor_arg_info(arg : Crystal::ASTNode) : {String?, String?}
      case arg
      when Crystal::TypeDeclaration
        {accessor_target_name(arg.var), arg.declared_type.to_s}
      when Crystal::Assign
        # `getter projects = [] of Project`: the initializer names the var
        # and its `of` clause names the element/key-value types.
        {accessor_target_name(arg.target), accessor_initializer_type(arg.value)}
      when Crystal::Call
        # A bare name parses as a zero-argument call.
        {arg.obj ? nil : arg.name.to_s, nil}
      when Crystal::SymbolLiteral
        {arg.value, nil}
      else
        {nil, nil}
      end
    end

    private def accessor_target_name(target : Crystal::ASTNode) : String?
      case target
      when Crystal::Var         then target.name
      when Crystal::InstanceVar then target.name.lchop('@')
      when Crystal::ClassVar    then target.name.lchop("@@")
      else                           nil
      end
    end

    # `getter x = [] of T` / `= {} of K => V`: the initializer's `of`
    # clause declares the element (or key/value) type of the getter.
    private def accessor_initializer_type(node : Crystal::ASTNode) : String?
      case node
      when Crystal::ArrayLiteral
        node.of.try { |of| "Array(#{of})" }
      when Crystal::HashLiteral
        if entry = node.of
          "Hash(#{entry.key}, #{entry.value})"
        end
      when Crystal::Call
        # `getter requires = Set(String).new`: the receiver of `new`
        # names the getter's type (a Generic or a Path).
        if node.name == "new"
          node.obj.try(&.to_s)
        end
      end
    end

    protected def index_nested_type(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::AnnotationDef | Crystal::Alias | Crystal::LibDef, type_info : TypeInfo, type_name : String)
      namespace = TypeUtils.lexical_namespace(type_name)
      nested_name = qualify_type_name(node.name.to_s, namespace)
      type_info.subtypes << nested_name unless type_info.subtypes.includes?(nested_name)
      index_syntax_node(node, namespace)
    end

    protected def qualify_type_name(name : String, namespace : String?)
      return name.lchop("::") if name.starts_with?("::")
      return name if namespace.nil? || name.includes?("::")
      "#{namespace}::#{name}"
    end

    # `class Set(T)` parses with the type vars detached from the name: rebuild
    # the generic form (`Set(T)`) so source generics match compiled keys.
    protected def generic_type_name(name : Crystal::Path, type_vars : Array(String)?)
      return name.to_s unless type_vars && type_vars.any?
      "#{name}(#{type_vars.join(", ")})"
    end

    protected def index_type(type : Crystal::NamedType)
      type_name = type.to_s
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, kind_for(type), type.doc))
      type.locations.try &.each do |location|
        source = Lightweight.source_location(location)
        type_info.add_declaration(source, declared_name_location(source, type_name))
      end

      if defs = type.defs
        defs.each_value do |items|
          items.each do |item|
            info = method_info_for(item.def, owner: type_name)
            if type.is_a?(Crystal::EnumType) && info.return_type.nil? && info.args.empty? && info.name.ends_with?('?')
              if (pred_call = item.def.body.as?(Crystal::Call)) && pred_call.obj.nil? && pred_call.name == "includes?"
                info = info.copy_with(return_type: "Bool")
              end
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
        next if parent_name == type_info.superclass
        type_info.parent_types << parent_name unless type_info.parent_types.includes?(parent_name)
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
      match = declaration.match(/\A\s*(?:(?:private|protected|abstract)\s+)*(?:class|struct|union|module|enum|annotation|alias|lib|type)\b/)
      return location unless match
      short_name = type_name.partition('(').first.rpartition("::").last
      offset = line.index(short_name, start_col0 + match.end(0))
      return unless offset
      Crystal::Location.new(filename, location.line_number, offset + 1)
    rescue
      nil
    end

    def self.arguments_for(definition : Crystal::Def | Crystal::Macro)
      splat_index = definition.responds_to?(:splat_index) ? definition.splat_index : nil
      definition.args.map_with_index do |arg, index|
        ArgInfo.new(
          name: arg.name.to_s,
          restriction: arg.restriction.try(&.to_s),
          splat: splat_index == index,
          optional: !!arg.default_value,
          external_name: arg.external_name == arg.name ? nil : arg.external_name,
        )
      end
    end

    protected def method_info_for(definition : Crystal::Def | Crystal::Macro, *, owner : String, class_method = false, is_macro = false)
      args = Index.arguments_for(definition)

      double_splat = definition.responds_to?(:double_splat) ? definition.double_splat.try { |arg| arg_info_for(arg) } : nil
      block_arg = definition.responds_to?(:block_arg) ? definition.block_arg.try { |arg| arg_info_for(arg) } : nil

      generated_new = class_method && definition.is_a?(Crystal::Def) && definition.new?
      return_type = definition.responds_to?(:return_type) ? definition.return_type.try(&.to_s) : nil
      yields = definition.is_a?(Crystal::Def) && !!definition.block_arity
      backing_ivar = nil.as(String?)
      backing_non_nil = false
      if definition.is_a?(Crystal::Def) && args.empty? && !yields && !definition.abstract?
        backing_ivar, backing_non_nil = simple_backing_ivar_body(definition.body)
      end
      if generated_new
        return_type ||= owner
      elsif return_type.nil? && !backing_ivar && definition.is_a?(Crystal::Def)
        return_type = syntax_return_type_name(definition.body, ivars_for(owner), owner, class_method)
        if !return_type && owner == "Int" && !class_method && args.size == 1 &&
           definition.name.in?("//", "%", "tdiv", "remainder", "<<", ">>") &&
           Lightweight.stdlib_source?(definition.location.try(&.original_filename), "int.cr")
          return_type = "self"
        end
        if !return_type && (value = returned_local_value(definition.body))
          if value.is_a?(Crystal::Var)
            returned_arg = value.name if args.any? { |arg| !arg.splat && arg.name == value.name }
          else
            return_type = syntax_return_type_name(value, ivars_for(owner), owner, class_method)
          end
        end
      end

      free_vars = definition.responds_to?(:free_vars) ? (definition.free_vars || [] of String).map(&.to_s) : [] of String
      block_restriction = definition.responds_to?(:block_arg) ? definition.block_arg.try(&.restriction.try(&.to_s)) : nil

      name_location, name_size = Lightweight.method_name_origin(definition)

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
        returns_block: yields && return_type.nil? && returns_block?(definition.body),
        generated_new: generated_new,
        returned_arg: returned_arg,
        abstract_def: definition.is_a?(Crystal::Def) && definition.abstract?,
        backing_ivar: backing_ivar,
        backing_non_nil: backing_non_nil,
        expanded_source: expanded_source,
        macro_origin: DetachedSymbolId.macro_span(definition),
      )
    end

    private def simple_backing_ivar_body(body : Crystal::ASTNode) : {String?, Bool}
      node = body
      while node.is_a?(Crystal::Expressions) && node.expressions.size == 1
        node = node.expressions.first
      end
      case node
      when Crystal::InstanceVar, Crystal::ClassVar
        {node.name, false}
      when Crystal::If
        cond = node.cond
        if cond.is_a?(Crystal::Call) && cond.name == "nil?" && cond.args.empty?
          inner = (obj = cond.obj).is_a?(Crystal::Expressions) && obj.expressions.size == 1 ? obj.expressions.first : obj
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

    private def returns_block?(body : Crystal::ASTNode)
      value = body
      loop do
        case value
        when Crystal::Expressions
          value = value.expressions.last? || return false
        when Crystal::ExceptionHandler
          return false if value.rescues || value.else
          value = value.body
        when Crystal::Yield
          finder = Crystal::ReturnGatherer.new
          body.accept(finder)
          return finder.returns.empty?
        else
          return false
        end
      end
    end

    private def ivars_for(type_name : String) : Hash(String, Array(String))
      @types[type_name]?.try(&.ivars) || {} of String => Array(String)
    end

    # Best-effort return type of an untyped def, from the body's last
    # expression. Conservative by design: anything it cannot type returns
    # nil, and the caller keeps no return type at all.
    private def syntax_return_type_name(node : Crystal::ASTNode, ivars : Hash(String, Array(String)), owner : String? = nil, class_method : Bool = false) : String?
      case node
      when Crystal::Expressions
        node.expressions.last?.try { |last| syntax_return_type_name(last, ivars, owner, class_method) }
      when Crystal::Return
        node.exp ? syntax_return_type_name(node.exp.not_nil!, ivars, owner, class_method) : "Nil"
      when Crystal::Assign
        syntax_return_type_name(node.value, ivars, owner, class_method)
      when Crystal::If
        then_type = node.then ? syntax_return_type_name(node.then.not_nil!, ivars, owner, class_method) : nil
        else_type = node.else ? syntax_return_type_name(node.else.not_nil!, ivars, owner, class_method) : nil
        if then_type && else_type && then_type != else_type
          "#{then_type} | #{else_type}"
        else
          then_type || else_type
        end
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
        # `{@nodes, @context}` — a tuple-valued last expression: record
        # the element types so multi-assigns (`a, b = ...`) split them.
        parts = node.elements.compact_map { |element| syntax_return_type_name(element, ivars, owner) }
        parts.empty? ? nil : "Tuple(#{parts.join(", ")})"
      when Crystal::ArrayLiteral
        if of = node.of
          "Array(#{of.to_s})"
        elsif element = node.elements.first?
          element_type = syntax_return_type_name(element, ivars, owner)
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
        syntax_call_return_type_name(node, ivars, owner, class_method)
      else
        nil
      end
    end

    private def syntax_call_return_type_name(node : Crystal::Call, ivars : Hash(String, Array(String)), owner : String? = nil, class_method : Bool = false) : String?
      if class_method && node.obj.nil? && node.name == "new"
        return "self"
      end
      if (obj = node.obj) && (obj.is_a?(Crystal::Path) || obj.is_a?(Crystal::Generic))
        return obj.to_s if node.name == "new" || (obj.is_a?(Crystal::Path) && node.name == obj.to_s)
        return nil
      end

      if node.name.in?("try", "tap", "itself", "not_nil!")
        receiver_type = node.obj ? syntax_return_type_name(node.obj.not_nil!, ivars, owner) : nil
        return nil unless receiver_type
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

      if node.obj.nil? && owner
        # A bare call as the last expression (`def italic; mode Mode::Italic;
        # end`): resolve the callee's recorded return through the owner's
        # entry so self-returning style setters keep the chain alive.
        if owner_type = @types[owner]?
          if callee = owner_type.methods.find { |m| m.name == node.name && !m.class_method && m.return_type }
            return callee.return_type
          end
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

      index = body.args.first?.try(&.to_s)
      return nil unless index

      if tuple_types = TypeUtils.tuple_element_types(receiver_type)
        return tuple_types[0]?.try(&.join(" | ")) if index == "0"
        return tuple_types[1]?.try(&.join(" | ")) if index == "1"
      end

      nil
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

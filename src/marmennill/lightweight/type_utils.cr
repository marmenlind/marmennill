module Marmennill::Lightweight::TypeUtils
  extend self

  def substitute_generic_params(value : String, mapping : Hash(String, String)) : String
    return value if mapping.empty?

    String.build do |result|
      index = 0
      while index < value.size
        char = value[index]

        if char == '*' && (next_char = value[index + 1]?) && token_start_char?(next_char)
          token_end = token_end_index(value, index + 1)
          token = value[index..token_end]
          result << (mapping[token]? || token)
          index = token_end + 1
        elsif token_start_char?(char)
          token_end = token_end_index(value, index)
          token = value[index..token_end]
          qualified = index >= 2 && value[index - 1] == ':' && value[index - 2] == ':'
          if token == "Union" && !qualified && value[token_end + 1]? == '(' && value[token_end + 2]? == '*'
            last = token_end_index(value, token_end + 3)
            if value[last + 1]? == ')' && (args = mapping[value[token_end + 2..last]]?) && !args.starts_with?('*')
              elements = split_top_level(args, ',').flat_map { |part| expand_type_names(part) }.uniq
              elements << "NoReturn" if elements.empty?
              result << (elements.includes?("_") ? "_" : elements.join(" | "))
              index = last + 2
              next
            end
          end
          result << (qualified ? token : mapping[token]? || token)
          index = token_end + 1
        else
          result << char
          index += 1
        end
      end
    end
  end

  def expand_type_names(type_name : String) : Array(String)
    normalized = unwrap_outer_parens(type_name.strip)
    parts = split_top_level(normalized, '|')
    if parts.size == 1 && normalized.ends_with?('?') && normalized.size > 1
      base = normalized[0...-1].rstrip
      unless base.empty? || base.ends_with?('?')
        return [base, "::Nil"]
      end
    end
    parts.empty? ? [normalized] : parts
  end

  # Normalize results only after evaluating each viable specialization.
  def join_results(types : Array(String)) : Array(String)
    result = types.uniq
    result.reject!(&.==("NoReturn")) if result.size > 1
    result << "Nil" if result.size > 1 && result.delete("Nil")
    result
  end

  def lookup_name(name : String) : String
    return "#{name.rchop("+.class")}.class" if name.ends_with?("+.class")
    name.rchop('+')
  end

  def index_name(name : String) : String
    name == "::" ? name : lookup_name(name).lchop("::")
  end

  def dispatch_receiver(types : Array(String), class_method : Bool = false) : {Array(String), Bool}
    return {types, class_method} unless types.any?(&.ends_with?(".class"))
    return {[] of String, false} unless types.all?(&.ends_with?(".class"))
    {types.map(&.rchop(".class")), true}
  end

  def semantic_type_name(type : Crystal::Type, nested : Bool = false, *, field : Bool = false) : String
    case type
    when Crystal::UnionType
      nil_types, members = type.union_types.partition(&.nil_type?)
      name = (members + nil_types).join(" | ") { |member| semantic_type_name(member, nested: true, field: field) }
      nested ? name : "(#{name})"
    when Crystal::VirtualType
      base = type.base_type
      name = semantic_type_name(base)
      field && base.is_a?(Crystal::GenericClassInstanceType) && base.leaf? ? name : "#{name}+"
    when Crystal::VirtualMetaclassType
      "#{semantic_type_name(type.instance_type)}.class"
    when Crystal::TupleInstanceType
      "Tuple(#{type.tuple_types.join(", ") { |element| semantic_type_name(element, nested: true) }})"
    when Crystal::NamedTupleInstanceType
      fields = type.entries.join(", ") do |entry|
        "#{Symbol.quote_for_named_argument(entry.name)}: #{semantic_type_name(entry.type, nested: true)}"
      end
      "NamedTuple(#{fields})"
    when Crystal::GenericInstanceType
      return type.to_s if type.splat_index || type.is_a?(Crystal::ProcInstanceType)
      args = type.type_vars.values.join(", ") do |arg|
        arg.is_a?(Crystal::Var) ? semantic_type_name(arg.type, nested: true) : arg.to_s
      end
      "#{type.generic_type.full_name}(#{args})"
    else
      type.to_s
    end
  end

  def split_top_level(value : String, delimiter : Char) : Array(String)
    parts = [] of String
    paren_depth = 0
    brace_depth = 0
    bracket_depth = 0
    start = 0

    value.each_char_with_index do |char, index|
      case char
      when '('
        paren_depth += 1
      when ')'
        paren_depth -= 1 if paren_depth > 0
      when '{'
        brace_depth += 1
      when '}'
        brace_depth -= 1 if brace_depth > 0
      when '['
        bracket_depth += 1
      when ']'
        bracket_depth -= 1 if bracket_depth > 0
      when delimiter
        next unless paren_depth == 0 && brace_depth == 0 && bracket_depth == 0

        parts << value[start...index].strip
        start = index + 1
      end
    end

    parts << value[start..].to_s.strip
    parts.reject(&.empty?)
  end

  private def token_start_char?(char : Char) : Bool
    char.ascii_letter? || char == '_'
  end

  private def token_end_index(value : String, start_index : Int32) : Int32
    index = start_index
    while (char = value[index + 1]?) && (char.ascii_alphanumeric? || char.in?('_', '?', '!'))
      index += 1
    end
    index
  end

  def unwrap_outer_parens(value : String) : String
    return value unless value.starts_with?('(') && value.ends_with?(')')
    return value unless wraps_whole_expression?(value)

    value[1...-1]
  end

  private def wraps_whole_expression?(value : String) : Bool
    depth = 0

    value.each_char_with_index do |char, index|
      case char
      when '('
        depth += 1
      when ')'
        depth -= 1
        return false if depth == 0 && index < value.size - 1
      end
    end

    depth == 0
  end

  # Extracts the top-level type arguments of a generic type string, e.g.
  # `Array(Int32)` for ("Array(Int32)", "Array", 1). Returns nil when the
  # name does not match *generic_name* or the arity differs.
  def generic_type_arguments(type_name : String, generic_name : String, arity : Int32?) : Array(String)?
    normalized = lookup_name(type_name.strip).lchop("::")
    prefix = "#{generic_name}("
    return unless normalized.starts_with?(prefix) && normalized.ends_with?(')')

    parts = split_top_level(normalized[prefix.size...-1], ',')
    return unless arity.nil? || parts.size == arity

    parts
  end

  def array_element_types(type_name : String) : Array(String)?
    generic_type_arguments(type_name, "Array", 1).try { |parts| expand_type_names(parts[0]) }
  end

  def hash_key_types(type_name : String) : Array(String)?
    generic_type_arguments(type_name, "Hash", 2).try { |parts| expand_type_names(parts[0]) }
  end

  def hash_value_types(type_name : String) : Array(String)?
    generic_type_arguments(type_name, "Hash", 2).try { |parts| expand_type_names(parts[1]) }
  end

  def tuple_element_types(type_name : String) : Array(Array(String))?
    parts = generic_type_arguments(type_name, "Tuple", nil)
    unless parts
      normalized = type_name.strip
      return unless normalized.starts_with?('{') && normalized.ends_with?('}')
      parts = split_top_level(normalized[1...-1], ',')
    end
    parts.map do |part|
      return if part.starts_with?('*')
      part == "_" ? [] of String : expand_type_names(part)
    end
  end

  def tuple_element_types(types : Array(String)) : Array(Array(String))?
    return if types.empty?
    merged = tuple_element_types(types.first) || return
    types.skip(1).each do |type|
      return unless merge_positions!(merged, tuple_element_types(type) || return)
    end
    merged
  end

  def merge_positions!(slots : Array(Array(String)), incoming : Array(Array(String))) : Bool
    return false unless slots.size == incoming.size
    slots.map_with_index! do |slot, i|
      slot.empty? || incoming[i].empty? ? [] of String : slot | incoming[i]
    end
    true
  end

  def tuple_projection(types : Array(String), name : String, index : Int32? = nil) : Array(String)?
    case name
    when "first", "first?" then index = 0
    when "last", "last?"   then index = -1
    when "[]", "[]?", "dig"
    else
      return
    end
    return unless types.any? { |type| tuple_element_types(type) }
    positions = tuple_element_types(types) || return [] of String
    optional = name.ends_with?('?')
    if index
      slot = positions[index]?
      return optional ? ["Nil"] : [] of String unless slot
      return slot
    end
    return [] of String if positions.any?(&.empty?)
    values = positions.flatten.uniq
    optional ? values | ["Nil"] : values
  end

  def named_tuple_type?(type_name : String) : Bool
    normalized = type_name.strip
    normalized.starts_with?("NamedTuple(") && normalized.ends_with?(')')
  end

  def named_tuple_value_types(type_name : String, field_name : String) : Array(String)?
    return unless named_tuple_type?(type_name)

    normalized = type_name.strip
    split_top_level(normalized["NamedTuple(".size...-1], ',').each do |part|
      key, value = part.split(":", 2)
      next unless value
      return expand_type_names(value) if key.strip == field_name
    end

    nil
  end

  def named_tuple_all_value_types(type_name : String) : Array(String)?
    return unless named_tuple_type?(type_name)

    normalized = type_name.strip
    value_types = split_top_level(normalized["NamedTuple(".size...-1], ',').flat_map do |part|
      _, value = part.split(":", 2)
      next [] of String unless value
      expand_type_names(value)
    end.uniq

    value_types.empty? ? nil : value_types
  end

  # The element type of an enumerable receiver (Array, Tuple, ...), or nil
  # when the type string is not an enumerable.
  def enumerable_element_types(type_name : String) : Array(String)?
    if elements = array_element_types(type_name)
      return elements
    end
    tuple = tuple_element_types(type_name) || return
    return ["NoReturn"] if tuple.empty?
    tuple.any?(&.empty?) ? [] of String : tuple.flatten.uniq
  end

  # Compiler-semantic accessors whose indexed form carries no usable
  # return type: `ASTNode#type?` is synthesized by the semantic pass (the
  # source carries no def), and the base `Type#parents`/`types?`/`remove_alias`
  # return nil on the base class while subclasses return real values. The
  # lightweight cannot run the semantic pass, so these carry the
  # compiler-level signatures, applied only when the index records no
  # return for a method that exists on a `Crystal::*` receiver.
  SEMANTIC_ACCESSOR_RETURNS = {
    "type?"        => "Crystal::Type | ::Nil",
    "parents"      => "Array(Crystal::Type) | ::Nil",
    "types?"       => "Hash(String, Crystal::Type) | ::Nil",
    "remove_alias" => "Crystal::Type",
    # `Parser#parse` has no declared return in the compiler source and is
    # never instantiated by the prelude driver program, so the index
    # records no type for it; the parsed node is the AST root.
    "parse" => "Crystal::ASTNode",
  }

  def semantic_accessor_return(method_name : String) : String?
    SEMANTIC_ACCESSOR_RETURNS[method_name]?
  end

  # Substitutes a method's generic free vars (`Array(T)#+` returning
  # `Array(T)`) with the receiver's concrete element types (`Array(X)`
  # yields `Array(X)`), so chains keep the real element type instead of
  # a bare `T` that no lookup can resolve. Class-level vars (`T` in
  # `Array(T | U)` where only `U` is recorded as a free var) are mapped
  # from the receiver's elements as well. Returns the original return
  # type when nothing can be substituted.
  def substitute_free_vars(return_type : String?, free_vars : Array(String), receiver_type_name : String) : String?
    return return_type if return_type.nil? || free_vars.empty?

    substitutions = {} of String => String
    if elements = array_element_types(receiver_type_name)
      free_vars.each_with_index do |var, index|
        substitutions[var] = elements[index]? || elements.first? || var
      end
    elsif (keys = hash_key_types(receiver_type_name)) && (values = hash_value_types(receiver_type_name))
      if (key_var = free_vars[0]?) && (key_type = keys.first?)
        substitutions[key_var] = key_type
      end
      if (value_var = free_vars[1]?) && (value_type = values.first?)
        substitutions[value_var] = value_type
      end
    elsif tuples = tuple_element_types(receiver_type_name)
      free_vars.each_with_index do |var, index|
        if (slot = tuples[index]?) && !slot.empty?
          substitutions[var] = slot.join(" | ")
        else
          substitutions[var] = var
        end
      end
    end

    # Class-level vars are not listed in the method's free vars: map any
    # remaining single-letter var in the return to the receiver's
    # elements (by order of appearance).
    element_pool = array_element_types(receiver_type_name) ||
                   hash_key_types(receiver_type_name) ||
                   hash_value_types(receiver_type_name) ||
                   enumerable_element_types(receiver_type_name)
    if element_pool && !element_pool.empty?
      pool_index = 0
      return_type.scan(/\b([A-Z])\b/) do |match|
        var = match[1]
        next if var.nil? || substitutions.has_key?(var)
        substitutions[var] = element_pool[pool_index % element_pool.size]
        pool_index += 1
      end
    end
    return return_type if substitutions.empty?

    pattern = substitutions.keys.map { |var| Regex.escape(var) }.join("|")
    substituted = return_type.gsub(/\b(#{pattern})\b/) { |match| substitutions[match] }
    return return_type if substituted == return_type

    deduplicate_substituted_unions(substituted)
  end

  # Substitution can collapse a union (`T | U` both mapping to the same
  # element): collapse the duplicate members so the result stays
  # resolvable (`Array(MethodInfo | MethodInfo)` -> `Array(MethodInfo)`).
  private def deduplicate_substituted_unions(type_name : String) : String
    if (parts = generic_type_arguments(type_name, "Array", 1)) && (element = parts[0]?)
      expanded = expand_type_names(element)
      if expanded.size > 1
        deduped = expanded.uniq
        return "Array(#{deduped.join(" | ")})" if deduped.size < expanded.size
      end
    end

    expanded = expand_type_names(type_name)
    if expanded.size > 1
      deduped = expanded.uniq
      return deduped.join(" | ") if deduped.size < expanded.size
    end

    type_name
  end

  def simple_generic_suffix?(name : String, open : Int32) : Bool
    return false unless name.ends_with?(')')
    bytes = name.to_slice
    depth = 0
    index = open
    while index < bytes.size
      byte = bytes[index]
      if byte == '('.ord
        depth += 1
      elsif byte == ')'.ord
        depth -= 1
        return false if depth == 0 && index < bytes.size - 1
      end
      index += 1
    end
    depth == 0
  end

  def qualify_type_name(name : String, namespace : String?) : String
    return name.lchop("::") if !namespace || name.starts_with?("::")
    "#{lexical_namespace(namespace)}::#{name}"
  end

  def lexical_namespace(name : String) : String
    return name unless open = name.byte_index('(')
    return name.byte_slice(0, open) if simple_generic_suffix?(name, open)

    depth = 0
    String.build do |io|
      name.each_char do |char|
        case char
        when '(' then depth += 1
        when ')' then depth -= 1
        else
          io << char if depth == 0
        end
      end
    end
  end

  def generic_type_name(node : Crystal::ClassDef | Crystal::ModuleDef) : String
    return node.name.to_s unless (params = node.type_vars) && !params.empty?
    "#{node.name}(#{params.join(", ")})"
  end

  def last_top_level_segment(value : String) : String
    bytes = value.to_slice
    paren = 0
    brace = 0
    bracket = 0
    last_sep = -1
    i = 0
    while i < bytes.size
      case bytes[i]
      when '('.ord then paren += 1
      when ')'.ord then paren -= 1 if paren > 0
      when '{'.ord then brace += 1
      when '}'.ord then brace -= 1 if brace > 0
      when '['.ord then bracket += 1
      when ']'.ord then bracket -= 1 if bracket > 0
      when ':'.ord
        if paren == 0 && brace == 0 && bracket == 0 && i + 1 < bytes.size && bytes[i + 1] == ':'.ord
          last_sep = i + 2
          i += 2
          next
        end
      end
      i += 1
    end
    last_sep >= 0 ? value.byte_slice(last_sep) : value
  end
end

module Marmennill::Lightweight::TypeLookup
  @lookup_lock = Mutex.new
  @lookup_size = -1
  @generic_candidates = {} of String => Array(String)
  @generic_templates = {} of String => String
  @short_names = {} of String => Array(String)

  def generic_candidates_for(base_name : String) : Array(String)?
    ensure_lookup_tables
    @generic_candidates[base_name]?
  end

  def generic_template_for(base_name : String) : String?
    ensure_lookup_tables
    @generic_templates[base_name]?
  end

  def types_for_short_name(short_name : String) : Array(String)?
    ensure_lookup_tables
    @short_names[short_name]?
  end

  def prepare_lookup_tables
    ensure_lookup_tables
  end

  # Enumerating names should not materialize the deferred summary values.
  def each_type_name(&)
    lookup_types.each_key { |name| yield name }
  end

  private def lookup_types
    @types
  end

  private def ensure_lookup_tables
    @lookup_lock.synchronize do
      entries = lookup_types
      return if @lookup_size == entries.size
      @generic_candidates.clear
      @generic_templates.clear
      @short_names.clear
      entries.each_key do |name|
        if pos = name.byte_index('(')
          loop do
            base = name.byte_slice(0, pos)
            (@generic_candidates[base] ||= [] of String) << name
            if Marmennill::Lightweight::TypeUtils.simple_generic_suffix?(name, pos)
              existing = @generic_templates[base]?
              @generic_templates[base] = name if existing.nil? || name.size < existing.size
            end
            break unless next_pos = name.byte_index('(', pos + 1)
            pos = next_pos
          end
        end
        short = Marmennill::Lightweight::TypeUtils.last_top_level_segment(name)
        (@short_names[short] ||= [] of String) << name
      end
      @lookup_size = entries.size
    end
  end
end

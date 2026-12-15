module Marmennill::Lightweight
  def self.record_type_path(call : Crystal::Call) : Crystal::Path?
    call.args.first?.as?(Crystal::Path) if !call.obj && call.name == "record"
  end

  class Index
    ACCESSOR_MACROS = %w[
      getter getter? getter! setter setter? setter! property property? property!
      class_getter class_getter? class_getter! class_setter class_setter? class_setter!
      class_property class_property? class_property!
    ]

    private def index_record_call(call : Crystal::Call, namespace : String?)
      return unless path = Lightweight.record_type_path(call)

      name = qualify_type_name(path.to_s, namespace.try { |owner| TypeUtils.lexical_namespace(owner) })
      type = @types[name] ||= TypeInfo.new(name, TypeKind::Struct, call.doc, call.location, path.name_location)
      fields = [] of ArgInfo
      call.args.each do |arg|
        field = case arg
                when Crystal::TypeDeclaration
                  next unless var = arg.var.as?(Crystal::Var)
                  ArgInfo.new(var.name, arg.declared_type.to_s, optional: !arg.value.nil?)
                when Crystal::Arg
                  ArgInfo.new(arg.name, arg.restriction.try(&.to_s), optional: !arg.default_value.nil?)
                else
                  next
                end
        fields << field
        ivar = "@#{field.name}"
        restriction = field.restriction
        type.add_var(ivar, restriction)
        type.add_declared_ivar(ivar, restriction) if restriction
        add_accessor(type, call, field.name, restriction, backing_ivar: restriction ? ivar : nil)
      end

      unless type.methods.any? { |method| !method.class_method && method.name == "initialize" }
        type.methods << MethodInfo.new("initialize", name, fields, nil, location: call.location)
      end
      call.block.try { |block| index_syntax_type_body(type, block.body, name) }
      index_new_method(type)
    end

    private def index_accessor_call(call : Crystal::Call, type : TypeInfo)
      return if call.obj || !ACCESSOR_MACROS.includes?(call.name)

      class_method = call.name.starts_with?("class_")
      kind = call.name.lchop("class_")
      reader = !kind.starts_with?("setter")
      writer = !kind.starts_with?("getter")
      call.args.each do |arg|
        name, restriction = accessor_arg_info(arg)
        next unless name
        ivar = class_method ? "@@#{name}" : "@#{name}"
        type.add_var(ivar, reader ? restriction : nil)

        if reader
          method_name = kind.ends_with?('?') ? "#{name}?" : name
          backing_ivar = ivar unless call.block || arg.is_a?(Crystal::Assign)
          add_accessor(type, call, method_name, restriction, class_method: class_method, backing_ivar: backing_ivar)
          if restriction && arg.is_a?(Crystal::TypeDeclaration)
            declared = kind.ends_with?('!') || call.block ? "#{restriction} | ::Nil" : restriction
            type.add_declared_ivar(ivar, declared)
          elsif !restriction && arg.is_a?(Crystal::Assign)
            type.mark_unverified_ivar(ivar)
          end
        end

        if writer
          add_accessor(type, call, name, restriction, class_method: class_method, writer: true)
        end
      end
    end

    private def add_accessor(type : TypeInfo, call : Crystal::Call, name : String, restriction : String?,
                             *, class_method = false, writer = false, backing_ivar : String? = nil)
      record = call.name == "record"
      name_location = call.name_location unless record
      method = MethodInfo.new(
        name: writer ? "#{name}=" : name,
        owner: type.name,
        args: writer ? [ArgInfo.new("value", restriction)] : [] of ArgInfo,
        return_type: restriction,
        returned_arg: writer ? "value" : nil,
        origin: MethodOrigin::Accessor,
        class_method: class_method,
        doc: record ? nil : call.doc,
        location: call.location,
        name_location: name_location,
        name_end_location: macro_name_end(name_location),
        name_size: record ? 0 : call.name.size,
        backing_ivar: backing_ivar,
        backing_non_nil: !backing_ivar.nil? && call.name.ends_with?('!'),
      )
      type.methods << method unless type.methods.any? { |existing| Index.same_method?(existing, method) }
    end

    private def accessor_arg_info(arg : Crystal::ASTNode) : {String?, String?}
      case arg
      when Crystal::TypeDeclaration
        {accessor_target_name(arg.var), arg.declared_type.to_s}
      when Crystal::Assign
        restriction = case value = arg.value
                      when Crystal::ArrayLiteral, Crystal::HashLiteral
                        collection_literal_type(value)
                      when Crystal::Call
                        value.obj.try(&.to_s) if value.name == "new"
                      end
        {accessor_target_name(arg.target), restriction}
      when Crystal::Call
        {arg.obj ? nil : arg.name, nil}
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
      end
    end
  end
end

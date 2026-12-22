require "../src/marmennill/requires"
require "compiler/crystal/tools/typed_def_processor"
require "json"

class Crystal::BenchmarkVisitor < Crystal::Visitor
  include Crystal::TypedDefProcessor

  @visited = Set(Def).new.compare_by_identity
  @methods = [] of Def
  @root = Dir.current + "/"
  @stdlib = File.expand_path(Crystal::CrystalPath.default_paths.find { |p| File.exists?(File.join(p, "prelude.cr")) }.not_nil!) + "/"

  def initialize(@target_location : Location)
  end

  def process(result : Compiler::Result)
    process_result(result)
    result.node.accept(self)
    emit_implementations(result.program)
    emit_syntax_facts
  end

  def visit(node : Def)
    @methods << node
    @visited.add?(node)
  end

  def end_visit(node : Def)
    @methods.pop
  end

  private def site(loc : Location?)
    return unless loc && (file = loc.filename).is_a?(String)
    if file.starts_with?(@root)
      file = file.lchop(@root)
    elsif file.starts_with?(@stdlib)
      file = "@crystal/" + file.lchop(@stdlib)
    else
      return
    end
    {file, loc.line_number, loc.column_number}
  end

  private def src_site(loc : Location?)
    return unless loc && (file = loc.filename).is_a?(String) && file.starts_with?(@root + "src/")
    {file.lchop(@root), loc.line_number, loc.column_number}
  end

  private def nominal(type : Type)
    type = type.devirtualize
    type = type.generic_type if type.is_a?(GenericInstanceType)
    type.locations.try(&.compact_map { |loc| site(loc) }) || [] of Tuple(String, Int32, Int32)
  end

  private def walk_types(type : Type, seen : Set(Type))
    return unless seen.add?(type)
    type.types?.try &.each_value { |child| walk_types(child, seen) }
  end

  private def emit_implementations(program : Program)
    seen = Set(Type).new.compare_by_identity
    walk_types(program, seen)
    concrete = seen.select do |t|
      (t.is_a?(NonGenericClassType) || t.is_a?(GenericClassType)) && !t.abstract? &&
        (t.locations.try(&.any? { |l| src_site(l) }) || false)
    end
    by_base = Hash(ModuleType, Array(ModuleType)).new { |h, k| h[k] = [] of ModuleType }
    concrete.each do |t|
      next unless t.is_a?(ModuleType)
      t.ancestors.each do |anc|
        base = anc.is_a?(GenericInstanceType) ? anc.generic_type : anc
        next unless base.is_a?(ModuleType)
        next unless (base.is_a?(ClassType) && base.abstract?) || !base.is_a?(ClassType)
        next unless base.locations.try(&.any? { |l| src_site(l) })
        by_base[base] << t unless by_base[base].includes?(t)
      end
    end
    all_subtypes = Hash(ModuleType, Array(ModuleType)).new { |h, k| h[k] = [] of ModuleType }
    seen.each do |t|
      next unless t.is_a?(ModuleType)
      next unless t.locations.try(&.any? { |l| src_site(l) })
      t.ancestors.each do |anc|
        base = anc.is_a?(GenericInstanceType) ? anc.generic_type : anc
        next unless base.is_a?(ModuleType)
        next unless (base.is_a?(ClassType) && base.abstract?) || !base.is_a?(ClassType)
        next unless base.locations.try(&.any? { |l| src_site(l) })
        all_subtypes[base] << t unless all_subtypes[base].includes?(t)
      end
    end
    by_base.each do |base, impls|
      base_locs = (base.locations.try(&.compact_map { |l| src_site(l) }) || [] of Tuple(String, Int32, Int32)).uniq.sort
      next if base_locs.empty?
      impl_groups = impls.compact_map do |t|
        locs = (t.locations.try(&.compact_map { |l| src_site(l) }) || [] of Tuple(String, Int32, Int32)).uniq.sort
        locs.empty? ? nil : locs
      end
      next if impl_groups.empty?
      puts({at: base_locs.first, kind: "impl_type", name: base.full_name, groups: impl_groups}.to_json)
      base.defs.try &.each_value do |defs|
        defs.each do |dm|
          d = dm.def
          next unless d.abstract?
          d_at = src_site(d.name_location || d.location)
          next unless d_at
          d_min = d.args.count { |a| a.default_value.nil? }
          d_max = d.splat_index ? Int32::MAX : d.args.size
          over_locs = [] of Tuple(String, Int32, Int32)
          all_subtypes[base].each do |t|
            t.defs.try &.[d.name]?.try &.each do |odm|
              od = odm.def
              next if od.abstract?
              od_min = od.args.count { |a| a.default_value.nil? }
              od_max = od.splat_index ? Int32::MAX : od.args.size
              next if od_max < d_min || d_max < od_min
              if oloc = src_site(od.name_location || od.location)
                over_locs << oloc
              end
            end
          end
          over_locs = over_locs.uniq.sort
          next if over_locs.empty?
          puts({at: d_at, kind: "impl_method", name: d.name, owner: base.full_name,
                generic: base.is_a?(GenericType), definitions: over_locs}.to_json)
        end
      end
    end
  end

  private class SyntaxCollector < Crystal::Visitor
    @depth = 0
    @nested_count = 0
    @string_count = 0
    @number_count = 0
    getter multiline_literal_lines = Set(Int32).new

    def initialize(@rel : String, @abs : String, @lines : Array(String))
    end

    def visit(node : Macro | MacroExpression | MacroIf | MacroFor)
      false
    end

    def visit(node : ClassDef)
      emit_decl(node.struct? ? "struct" : "class", node.name.names.last, node.location, node.end_location, node.abstract?)
      @depth += 1
      true
    end

    def end_visit(node : ClassDef)
      @depth -= 1
    end

    def visit(node : ModuleDef)
      emit_decl("module", node.name.names.last, node.location, node.end_location, false)
      @depth += 1
      true
    end

    def end_visit(node : ModuleDef)
      @depth -= 1
    end

    def visit(node : EnumDef)
      emit_decl("enum", node.name.names.last, node.location, node.end_location, false)
      @depth += 1
      true
    end

    def end_visit(node : EnumDef)
      @depth -= 1
    end

    def visit(node : Def)
      loc = node.name_location || node.location
      emit_decl("def", node.name, loc, node.end_location, node.abstract?)
      @depth += 1
      true
    end

    def end_visit(node : Def)
      @depth -= 1
    end

    def visit(node : StringLiteral)
      if (loc = node.location) && loc.filename == @abs
        eloc = node.end_location
        if eloc && eloc.filename == @abs && eloc.line_number > loc.line_number
          (loc.line_number..eloc.line_number).each { |ln| @multiline_literal_lines << ln }
        elsif @string_count < 2
          ln = loc.line_number
          col = loc.column_number
          line = @lines[ln - 1]? || ""
          if line[col - 1]? == '"' && node.value.size >= 5 && !node.value.includes?('\n') &&
             col + 2 <= line.size && line[col, node.value.size]? == node.value
            puts({at: {@rel, ln, col + 2}, kind: "negative", group: "string", name: ""}.to_json)
            @string_count += 1
          end
        end
      end
      true
    end

    def visit(node : StringInterpolation)
      if (loc = node.location) && loc.filename == @abs && (eloc = node.end_location) && eloc.filename == @abs
        if eloc.line_number > loc.line_number
          (loc.line_number..eloc.line_number).each { |ln| @multiline_literal_lines << ln }
        end
      end
      true
    end

    def visit(node : NumberLiteral)
      if @number_count < 2 && (loc = node.location) && loc.filename == @abs
        ln = loc.line_number
        col = loc.column_number
        raw = node.value
        line = @lines[ln - 1]? || ""
        if raw.size >= 2 && col >= 1 && line[col - 1, raw.size]? == raw
          puts({at: {@rel, ln, col}, kind: "negative", group: "number", name: raw}.to_json)
          @number_count += 1
        end
      end
      true
    end

    def visit(node : ASTNode)
      if @depth >= 2 && @nested_count < 8 && node.is_a?(Var | InstanceVar | Call)
        loc = node.is_a?(Call) ? node.name_location : node.location
        if loc && loc.filename == @abs
          name = node.name
          if name.matches?(/\A@?[A-Za-z_]\w*[?!]?\z/)
            puts({at: {@rel, loc.line_number, loc.column_number}, kind: "nested_token",
                  name: name, depth: @depth}.to_json)
            @nested_count += 1
          end
        end
      end
      true
    end

    private def emit_decl(decl_kind : String, name : String, loc : Location?, end_loc : Location?, is_abstract : Bool)
      return unless loc && loc.filename == @abs
      end_line = end_loc && end_loc.filename == @abs ? end_loc.line_number : loc.line_number
      puts({at: {@rel, loc.line_number, loc.column_number}, kind: "decl", decl_kind: decl_kind,
            name: name, end_line: end_line, depth: @depth, abstract: is_abstract}.to_json)
    end
  end

  private def emit_syntax_facts
    Dir.glob(File.join(@root, "src", "**", "*.cr")).sort.each do |abs|
      rel = abs.lchop(@root)
      source = File.read(abs)
      lines = source.lines
      collector = SyntaxCollector.new(rel, abs, lines)
      begin
        parser = Crystal::Parser.new(source)
        parser.filename = abs
        parser.parse.accept(collector)
      rescue Crystal::SyntaxException
        next
      end
      lit_lines = collector.multiline_literal_lines
      comment_count = 0
      blank_count = 0
      lines.each_with_index do |line, idx|
        ln = idx + 1
        next if lit_lines.includes?(ln)
        stripped = line.lstrip
        if blank_count < 2 && stripped.empty? && idx > 0 && idx + 1 < lines.size
          puts({at: {rel, ln, 1}, kind: "negative", group: "blank", name: ""}.to_json)
          blank_count += 1
        elsif comment_count < 2 && stripped.starts_with?('#') && stripped.size >= 6
          col = line.size - stripped.size + 4
          if col <= line.size
            puts({at: {rel, ln, col}, kind: "negative", group: "comment", name: ""}.to_json)
            comment_count += 1
          end
        end
      end
    end
  end

  def visit(node : ASTNode)
    if node.is_a?(Call)
      node.target_defs.try &.each { |definition| definition.accept(self) }
    end
    return true unless node.is_a?(Var | Arg | InstanceVar | Call | Path | Assign)
    loc = node.is_a?(Call) ? node.name_location : node.location
    return true unless loc && (file = loc.filename).is_a?(String) && file.starts_with?(@root + "src/")
    here = site(loc).not_nil!
    scope = @methods.last?
    owner = site(scope.try(&.location))
    case node
    when Assign
      if (target = node.target).is_a?(Var) && (rhs = node.value).is_a?(Call) && rhs.type?
        puts({at: site(target.location), kind: "assign", name: target.name, rhs: rhs.name, scope: owner}.to_json)
      end
      return true
    when Call
      name = node.name
      kind = "call"
      definitions = node.target_defs.try &.compact_map { |d| site(d.name_location || d.location) }
      if definitions && !definitions.empty? && !node.args.empty?
        tdefs = node.target_defs.not_nil!
        unless tdefs.any?(&.splat_index)
          node.args.each_with_index do |arg, idx|
            arg_at = src_site(arg.location)
            next unless arg_at && arg_at[0] == here[0] && arg_at[1] == here[1] && arg_at[2] > here[2]
            pnames = tdefs.compact_map { |d| d.args[idx]?.try(&.name) }.uniq
            prests = tdefs.map { |d| d.args[idx]?.try(&.restriction).try(&.to_s) }.uniq
            puts({at: arg_at, kind: "sig_arg", name: name, call_at: here, arg_index: idx,
                  params: pnames, restrictions: prests, arg_type: arg.type?.try(&.to_s),
                  arg_count: node.args.size, definitions: definitions}.to_json)
          end
        end
      end
    when Path
      name = node.names.last
      kind = "path"
      definitions = (node.target_const || node.target_type).try &.locations.try &.compact_map { |l| site(l) }
      here = {here[0], here[1], here[2] + node.name_size - name.size}
    when InstanceVar
      name = node.name
      kind = "ivar"
    when Arg, Var
      name = node.name
      kind = node.is_a?(Arg) || scope.try(&.args.any? { |a| a.name == name }) ? "parameter" : "local"
    else
      return true
    end
    type = node.type?
    return true unless type || definitions
    declarations = if type.is_a?(UnionType)
                     type.union_types.reject(&.nil_type?).flat_map { |t| nominal(t) }
                   elsif type && !type.nil_type?
                     nominal(type)
                   end
    puts({at: here, kind: kind, name: name, scope: owner, type: type.try(&.to_s),
          declarations: declarations, definitions: definitions}.to_json)
    true
  end
end

main = File.expand_path(ARGV.shift)
compiler = Crystal::Compiler.new
compiler.no_codegen = true
compiler.no_cleanup = true
result = compiler.compile(Crystal::Compiler::Source.new(main, File.read(main)), "")
Crystal::BenchmarkVisitor.new(Crystal::Location.new(main, 1, 1)).process(result)

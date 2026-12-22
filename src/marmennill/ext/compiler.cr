require "digest/sha256"

module Crystal
  class Compiler
    # Make it possible to compile in-memory.
    property file_overrides : Hash(String, String)? = nil

    private def new_program(sources)
      program = previous_def
      # Entry sources can be supplied from memory, just like require
      # overrides. Preserve their bytes for physical span extraction.
      inputs = @file_overrides.try(&.dup) || {} of String => String
      sources.each do |input|
        inputs[input.filename] = input.code
        program.record_source_digest(input.filename, input.code)
      end
      program.file_overrides = inputs
      program
    end
  end

  class Program < NonGenericModuleType
    # Make it possible to compile in-memory.
    property file_overrides : Hash(String, String)? = nil
    # Capture the actual inputs before parsing. Rereading files after semantic
    # analysis could fingerprint different bytes or a newer wildcard expansion.
    getter source_digests = {} of String => String
    getter source_non_bmp = Set(String).new

    def record_source_digest(filename : String, bytes : String) : Nil
      @source_digests[filename] = ::Digest::SHA256.hexdigest(bytes)
      if bytes.empty? || bytes.to_slice.any? { |b| b >= 0xF0_u8 }
        @source_non_bmp << filename
      end
    end

    # Location pragmas may switch back to a real filename while retaining
    # generated columns. Key by the exact parse token, never its coordinates.
    getter spliced_tokens = Hash(Location, Location).new.compare_by_identity

    # The generated getter/setter locations point at the macro invocation.
    # Preserve the individual authored arguments before normalization.
    def parse_macro_source(generated_source, macro_expansion_pragmas, the_macro, node, vars, current_def = nil, inside_type = false, inside_exp = false, visibility : Visibility = :public, &)
      previous_def(generated_source, macro_expansion_pragmas, the_macro, node, vars, current_def, inside_type, inside_exp, visibility) do |parser|
        file = parser.expansion_file
        parsed = yield parser
        if file && node.is_a?(Call) && node.location.try(&.filename).is_a?(String)
          if ::Marmennill::Lightweight.accessor_call?(node)
            file.field_locations = node.args.compact_map { |arg| ::Marmennill::Lightweight.field_token(arg) }.to_h
          end
          if node.spliced_body? && (block = node.block)
            ::Marmennill::Lightweight::SpliceTokens.map(@spliced_tokens, block.body, parsed)
          end
        end
        parsed
      end
    end

    getter resolved_requires = [] of Array(String)
    property has_opaque_macros = false
    property has_run_macros : Bool = false
    property has_reflective_macros = false
    getter macro_read_files = Set(String).new
    getter macro_line_files = Set(String).new
    getter macro_body_files = Set(String).new
    getter macro_doc_files = Set(String).new
    getter macro_file_exists = {} of String => Bool
    getter macro_env = {} of String => String?
    property gc_version_probe : String?
    getter semantic_failure : ::Exception?
    getter(method_body_instances) { Hash(Def, MethodBodyInstances).new.compare_by_identity }
  end

  class Lexer
    def expansion_file
      @filename.as?(VirtualFile)
    end
  end

  class MacroInterpreter
    # Require the caller's actual AST. A quoted copy or computed expression
    # is not an authored splice.
    def visit(node : MacroExpression)
      result = previous_def
      if node.output? && node.exp.as?(Call).try(&.name) == "body" &&
         (call = @call) && (block = @block) && @last.same?(block.body)
        call.spliced_body = true
      end
      result
    end

    @reflective_call : Call? = nil

    # A macro in another file can inspect a declaration even when the
    # edited file contains no macro call. Track the exact reflected file
    # and property instead of conflating AST reflection with shell backticks.
    def visit(node : Call)
      prev_call = @reflective_call
      if node.obj && node.name.in?("body", "doc", "doc_comment", "line_number", "end_line_number", "column_number", "end_column_number")
        @reflective_call = node
      else
        @reflective_call = nil
      end
      previous_def
    ensure
      @reflective_call = prev_call
    end

    def interpreted_hook(node : ASTNode, *, location custom_location : Location? = nil) : ASTNode
      result = previous_def
      if (call = @reflective_call) && call.obj.same?(node)
        @reflective_call = nil
        receiver = node.is_a?(Var) ? (@vars[node.name]? || @last) : @last
        record_macro_reflection(call, receiver)
      end
      result
    end

    private def record_macro_reflection(call : Call, receiver : ASTNode?) : Nil
      property_doc = call.name == "doc" && prelude_file?(call, "macros.cr")
      block_body = call.name == "body" && (block = @block) && (receiver.same?(block) || receiver.same?(block.body))
      return if property_doc || block_body
      target_file = receiver.try(&.location).try(&.original_filename)
      unless target_file
        @program.has_reflective_macros = true
        return
      end
      case call.name
      when "line_number", "end_line_number", "column_number", "end_column_number"
        @program.macro_line_files << target_file
      when "body"
        @program.macro_body_files << target_file
      when "doc", "doc_comment"
        @program.macro_doc_files << target_file
      end
    end

    def interpret_top_level_call?(node)
      case node.name
      when "`"
        # Crystal's prelude always queries the Boehm version on Unix. Only
        # this fixed stdlib probe can be independently verified on save.
        if gc_version_probe?(node)
          result = previous_def
          if result.is_a?(MacroId)
            @program.gc_version_probe = result.value
          else
            @program.has_opaque_macros = true
          end
          return result
        end
        @program.has_opaque_macros = true
      when "run"
        @program.has_opaque_macros = true
        @program.has_run_macros = true
      when "system", "read_file", "read_file?"
        @program.has_opaque_macros = true
      end
      previous_def
    end

    # Evaluate each argument once, including nested macro expressions. Let
    # Crystal diagnose invalid invocations with its usual source locations.
    def interpret_env(node)
      return previous_def unless node.args.size == 1 && !node.named_args && !node.block
      node.args.first.accept self
      key = @last.to_macro_id
      value = @program.macro_env[key] = ENV[key]?
      @last = value ? StringLiteral.new(value) : NilLiteral.new
    end

    def interpret_file_exists?(node)
      return previous_def unless node.args.size == 1 && !node.named_args && !node.block
      node.args.first.accept self
      path = File.expand_path(@last.to_macro_id)
      exists = @program.macro_file_exists[path] = File.exists?(path)
      @last = BoolLiteral.new(exists)
    end

    # Capture the exact macro input, including a computed filename. Keep
    # Crystal's argument diagnostics for malformed calls.
    def interpret_read_file(node, nilable = false)
      return previous_def unless node.args.size == 1 && !node.named_args && !node.block
      node.args.first.accept self
      path = File.expand_path(@last.to_macro_id)
      @program.macro_read_files << path
      begin
        bytes = File.read(path)
      rescue ex
        node.raise ex.to_s unless nilable
        @program.macro_file_exists[path] = false
        return @last = NilLiteral.new
      end
      @program.record_source_digest(path, bytes)
      @last = StringLiteral.new(bytes)
    end

    private def prelude_file?(node, relative_path)
      return false unless prelude = @program.resolved_requires.first?.try(&.first?)
      node.location.try(&.original_filename) == File.expand_path(relative_path, File.dirname(prelude))
    end

    private def gc_version_probe?(node)
      return false unless prelude_file?(node, "gc/boehm.cr")
      parts = node.args.first?.as?(StringInterpolation).try(&.expressions)
      parts && parts.size == 3 && parts[0].as?(StringLiteral).try(&.value) == "pkg-config " &&
        parts[1].to_s == "pkg_config_name" &&
        parts[2].as?(StringLiteral).try(&.value) == %( --silence-errors --modversion || printf "0.0.0")
    end
  end

  class Def
    # Retain free variable substitutions per typed instance during extraction.
    # An aggregate MethodBody alone cannot distinguish overload specializations.
    property snapshot_free_vars : String?
  end

  class MethodBodyInstances
    # Worker-only references. Return and field types can still converge after
    # instantiate returns, so project these rows only at snapshot extraction.
    record Variant, instance : Def, receiver : Type, scope : GenericInstanceType?, free_vars : Hash(String, TypeVar)?
    getter variants : Array(Variant)? = [] of Variant
    getter arguments = {} of String => Set(Type?)
    getter receivers = Set(Type).new
    getter bindings = Set({GenericInstanceType?, Hash(String, TypeVar)?}).new

    def add(match : Match, instance : Def, receiver : Type)
      context = match.context
      owner = context.defining_type.instance_type.as?(GenericInstanceType)
      free_vars = context.bound_free_vars
      free_vars = nil if free_vars.try(&.empty?)
      if (variants = @variants) && variants.none? { |row| row.instance.same?(instance) && row.receiver.same?(receiver) }
        if variants.size == ::Marmennill::Lightweight::CompilerBodySeed::MAX_VARIANTS
          # Never publish a truncated family as complete evidence.
          @variants = nil
        else
          variants << Variant.new(instance, receiver, owner, free_vars.try(&.dup))
        end
      end
      match.def.args.each_with_index do |formal, i|
        next if formal.name.empty? || i == match.def.splat_index
        actual = instance.args[i]?
        actual = instance.args.find(&.name.==(formal.name)) unless actual.try(&.name) == formal.name
        (arguments[formal.name] ||= Set(Type?).new) << actual.try(&.type?)
      end
      if owner || match.def.free_vars
        receivers << receiver if owner && !receiver.metaclass? && !receiver.unbound?
        if free_vars
          instance.snapshot_free_vars = free_vars.join(", ") { |key, value| "#{key}=#{value}" }
        end
        unless bindings.includes?({owner, free_vars})
          bindings << {owner, free_vars.try(&.dup)}
        end
      end
    end
  end

  class Call
    property? spliced_body = false

    def instantiate(signature, matches, owner, self_type, with_autocast)
      previous_def.tap do |instances|
        matches.each_with_index do |match, index|
          source = match.def
          next if source.new?
          next unless (filename = source.location.try(&.filename)).is_a?(String)
          if source.args.empty? && !source.free_vars && !match.context.defining_type.instance_type.is_a?(GenericInstanceType)
            if prelude = program.resolved_requires.first?.try(&.first?)
              next if filename.starts_with?(File.dirname(prelude))
            end
          end
          body = program.method_body_instances[source] ||= MethodBodyInstances.new
          body.add(match, instances[index], self_type || match.context.instantiated_type)
        end
      end
    end
  end

  class SemanticVisitor < Visitor
    property exp_nest : Int32

    # Make it possible to visit in-memory.
    def visit(node : Require)
      if (expanded = node.expanded)
        expanded.accept self
        return false
      end

      if inside_exp?
        node.raise "can't require dynamically"
      end

      location = node.location
      filename = node.string
      relative_to = location.try &.original_filename

      # Remember that the program depends on this require
      @program.record_require(filename, relative_to)

      filenames = @program.find_in_path(filename, relative_to)
      if filenames
        @program.resolved_requires << filenames unless @program.source_digests.empty?
        nodes = Array(ASTNode).new(filenames.size)
        filenames.each do |filename|
          if @program.requires.add?(filename)
            # Use file_overrides is needed to load files from memory.
            file_contents = @program.file_overrides.try(&.[filename]?) || File.read(filename)
            unless @program.source_digests.empty?
              @program.record_source_digest(filename, file_contents)
            end
            parser = Parser.new file_contents, @program.string_pool
            parser.filename = filename
            parser.wants_doc = @program.wants_doc?
            parsed_nodes = parser.parse
            parsed_nodes = @program.normalize(parsed_nodes, inside_exp: inside_exp?)
            # We must type the node immediately, in case a file requires another
            # *before* one of the files in `filenames`
            parsed_nodes.accept self
            nodes << FileNode.new(parsed_nodes, filename)
          end
        end
        expanded = Expressions.from(nodes)
      else
        expanded = Nop.new
      end

      node.expanded = expanded
      node.bind_to(expanded)
      false
    rescue ex : CrystalPath::NotFoundError
      message = "can't find file '#{ex.filename}'"
      notes = [] of String

      # FIXME: as(String) should not be necessary
      if ex.filename.as(String).starts_with? '.'
        if relative_to
          message += " relative to '#{relative_to}'"
        end
      else
        notes << <<-NOTE
            If you're trying to require a shard:
            - Did you remember to run `shards install`?
            - Did you make sure you're running the compiler in the same directory as your shard.yml?
            NOTE
      end

      node.raise "#{message}\n\n#{notes.join("\n")}"
    rescue ex : Crystal::CodeError
      node.raise "while requiring \"#{node.string}\"", ex
    rescue ex
      raise ::Exception.new("while requiring \"#{node.string}\"", ex)
    end
  end

  class Compiler
    # Will not raise if the semantic analysis fails.
    def error_tolerant_compile(source : Source | Array(Source), output_filename : String) : Result
      source = [source] unless source.is_a?(Array)
      program = new_program(source)
      node = parse program, source
      node = program.error_tolerant_semantic node, cleanup: !no_cleanup?
      Result.new(program, node)
    end
  end

  class Program
    property error_tolerant = false
    getter error_stack = Set(Crystal::CodeError).new

    # Will not raise if the semantic analysis fails.
    def error_tolerant_semantic(node : ASTNode, cleanup = true) : ASTNode
      node, processor = top_level_semantic(node)
      @error_tolerant = true
      error_stack.clear

      begin
        @progress_tracker.stage("Semantic (ivars initializers)") do
          visitor = InstanceVarsInitializerVisitor.new(self)
          visit_with_finished_hooks(node, visitor)
          visitor.finish
        end

        @progress_tracker.stage("Semantic (cvars initializers)") do
          visit_class_vars_initializers(node)
        end

        # Check that class vars without an initializer are nilable,
        # give an error otherwise
        processor.check_non_nilable_class_vars_without_initializers

        @progress_tracker.stage("Semantic (main)") do
          visit_main(node, process_finished_hooks: true, cleanup: cleanup)
        end

        @progress_tracker.stage("Semantic (cleanup)") do
          cleanup_types
          cleanup_files
        end

        @progress_tracker.stage("Semantic (recursive struct check)") do
          RecursiveStructChecker.new(self).run
        end
      rescue e : Crystal::CodeError
        error_stack << e
      rescue e
        @semantic_failure = e
      end

      node
    end
  end

  struct TypeDeclarationProcessor
    private def declare_meta_type_var(vars, owner, name, info : TypeGuessVisitor::TypeInfo, freeze_type = true)
      type = info.type
      type = Type.merge!(type, @program.nil) unless info.outside_def
      # add `location: info.location` argument to preserve TypeInfo location
      declare_meta_type_var(vars, owner, name, type, freeze_type: freeze_type, location: info.location)
    end
  end

  module ErrorFormat
    getter filename
  end

  module Conversions
    # Crystal probes for a numeric conversion before trying to_unsafe. Let
    # that probe catch its own lookup error, otherwise ASTNode#accept records
    # a spurious missing Bool#to_i32! for Win32 API calls in the prelude.
    def self.numeric_argument(node, var, visitor, unaliased_type, expected_type, actual_type)
      program = visitor.program
      tolerant = program.error_tolerant
      program.error_tolerant = false
      begin
        previous_def
      ensure
        program.error_tolerant = tolerant
      end
    end
  end

  class MainVisitor
    # Like exp_nest, these counters are paired around child visits in the
    # compiler. A recovered exception can bypass their decrements.
    def recovery_depths
      {@in_type_args, @typeof_nest, @block_nest, @needs_type_filters}
    end

    def recovery_depths=(depths)
      @in_type_args, @typeof_nest, @block_nest, @needs_type_filters = depths
    end
  end

  class ASTNode
    def accept(visitor)
      depth = visitor.exp_nest if visitor.is_a?(SemanticVisitor)
      counters = visitor.recovery_depths if visitor.is_a?(MainVisitor)
      previous_def
    rescue e : Crystal::CodeError
      if !visitor.is_a?(Crystal::TopLevelVisitor) && visitor.responds_to? :program && visitor.program.error_tolerant
        visitor.exp_nest = depth if visitor.is_a?(SemanticVisitor) && depth
        visitor.recovery_depths = counters if visitor.is_a?(MainVisitor) && counters
        # The compiler adds instantiation frames as an exception unwinds.
        # Let synthetic primitives reach the calling visitor before recovery.
        if visitor.is_a?(MainVisitor) && visitor.call && e.is_a?(TypeException)
          ::raise e if e.true_filename.empty? || e.inner.try(&.true_filename.empty?)
        end
        visitor.program.error_stack << e
      else
        ::raise e
      end
    end
  end

  struct CrystalPath
    # Keep the literal "lib" marker in the environment so each project
    # can substitute its own shards directory before resolving requires.
    def self.normalized_path : String
      {% if ::Marmennill.has_constant?(:EnvironmentConfig) %}
        ::Marmennill::EnvironmentConfig.ensure_crystal_path!
      {% end %}
      default_paths.map { |path| path == DEFAULT_LIB_PATH ? path : File.expand_path(path) }.uniq!.join(Process::PATH_DELIMITER)
    end

    def self.expanded_paths(*, include_lib = true) : Array(String)
      {% if ::Marmennill.has_constant?(:EnvironmentConfig) %}
        ::Marmennill::EnvironmentConfig.ensure_crystal_path!
      {% end %}
      paths = default_paths
      paths.delete(DEFAULT_LIB_PATH) unless include_lib
      paths.map! { |path| File.expand_path(path) }.uniq!
    end

    def self.default_path_without_lib : String
      expanded_paths(include_lib: false).join(Process::PATH_DELIMITER)
    end

    # Compilation, require traversal and fingerprint validation share this order.
    def self.for_project(lib_path : String)
      new(expanded_paths(include_lib: false).unshift(File.expand_path(lib_path)))
    end
  end

  class Program
    # Make it possible to use a custom library path.
    setter crystal_path
  end

  class Compiler
    # Make it possible to use a custom library path with the Program.
    property crystal_path = Crystal::CrystalPath.new(Crystal::CrystalPath.expanded_paths)

    private def new_program(sources)
      program = previous_def
      program.crystal_path = crystal_path
      program
    end
  end
end

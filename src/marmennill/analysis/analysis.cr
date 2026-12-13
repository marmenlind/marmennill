require "../diagnostics"
require "../compiler_queue"

module Marmennill::Analysis
  {% if Fiber.has_constant?(:ExecutionContext) %}
    # New execution-contexts runtime (Crystal >= 1.21): run compilation fibers on a
    # dedicated single-worker parallel context, so compiles never block the LSP
    # event loop (the main context is single-threaded by default).
    @@compile_context : Fiber::ExecutionContext::Parallel = Fiber::ExecutionContext::Parallel.new("marmennill-compile", 1)

    private def self.spawn_dedicated(*, name : String? = nil, &block)
      @@compile_context.spawn(name: name, &block)
    end
  {% elsif flag?(:preview_mt) %}
    # Legacy multithreading runtime: pin compilation fibers to a dedicated thread.
    @@dedicated_thread : Thread = Thread.new(name: "marmennill-dedicated-thread") do
      scheduler = Thread.current.scheduler
      scheduler.run_loop
    end

    private def self.spawn_dedicated(*, name : String? = nil, &block)
      fiber = Fiber.new(name, &block)
      fiber.set_current_thread(@@dedicated_thread)
      fiber.enqueue
      fiber
    end
  {% else %}
    # Single-threaded runtime: spawn on the current context.
    private def self.spawn_dedicated(*, name : String? = nil, &block)
      Fiber.new(name, &block).enqueue
    end
  {% end %}

  # Runs *block* on the dedicated compile context and waits for its result.
  # Keeps CPU-heavy work (compiles, index/summary builds) off the LSP event
  # loop whenever the runtime provides a parallel context.
  def self.run_dedicated(&block : -> T) : T forall T
    reply_channel = Channel(T | Exception).new
    spawn_dedicated do
      reply_channel.send(block.call)
    rescue e : Exception
      reply_channel.send(e)
    end
    result = reply_channel.receive
    raise result if result.is_a?(Exception)
    result
  end

  def self.run_background(&block : -> T) : Nil forall T
    spawn_dedicated { block.call }
    nil
  end

  # Compile a target *file_uri*.
  def self.compile(server : LSP::Server, file_uri : URI, *, lib_path : String? = nil, file_overrides : Hash(String, String)? = nil, ignore_diagnostics = false, wants_doc = false, fail_fast = false, top_level = false, compiler_flags : Array(String) = [] of String, diagnostics : Diagnostics? = nil, priority : CompilerQueue::Priority = CompilerQueue::Priority::Save, coalesce_key : String? = nil, stale : (-> Bool)? = nil) : Crystal::Compiler::Result?
    if file_uri.scheme == "file"
      file = File.new file_uri.decoded_path
      sources = [
        Crystal::Compiler::Source.new(file_uri.decoded_path, file.gets_to_end),
      ]
      file.close
      self.compile(server, sources, lib_path: lib_path, file_overrides: file_overrides, ignore_diagnostics: ignore_diagnostics, wants_doc: wants_doc, fail_fast: fail_fast, top_level: top_level, compiler_flags: compiler_flags, diagnostics: diagnostics, priority: priority, coalesce_key: coalesce_key, stale: stale)
    end
  end

  # Compile an array of *sources* through the reentrant single-slot compiler queue.
  def self.compile(server : LSP::Server, sources : Array(Crystal::Compiler::Source), *, lib_path : String? = nil, file_overrides : Hash(String, String)? = nil, ignore_diagnostics = false, wants_doc = false, fail_fast = false, top_level = false, compiler_flags : Array(String) = [] of String, diagnostics : Diagnostics? = nil, priority : CompilerQueue::Priority = CompilerQueue::Priority::Save, coalesce_key : String? = nil, stale : (-> Bool)? = nil) : Crystal::Compiler::Result?
    if CompilerQueue.instance.owned_by_current?
      return CompilerQueue.instance.run(priority: priority, coalesce_key: coalesce_key, stale: stale) do
        compile_in_slot(server, sources, lib_path: lib_path, file_overrides: file_overrides, ignore_diagnostics: ignore_diagnostics, wants_doc: wants_doc, fail_fast: fail_fast, top_level: top_level, compiler_flags: compiler_flags, diagnostics: diagnostics)
      end
    end

    slot_channel = Channel(Crystal::Compiler::Result | Exception | Nil).new(1)
    spawn_dedicated do
      begin
        res = CompilerQueue.instance.run(priority: priority, coalesce_key: coalesce_key, stale: stale) do
          compile_in_slot(server, sources, lib_path: lib_path, file_overrides: file_overrides, ignore_diagnostics: ignore_diagnostics, wants_doc: wants_doc, fail_fast: fail_fast, top_level: top_level, compiler_flags: compiler_flags, diagnostics: diagnostics)
        end
        slot_channel.send(res)
      rescue ex : Exception
        slot_channel.send(ex)
      end
    end
    reply = slot_channel.receive
    raise reply if reply.is_a?(Exception)
    reply
  end

  def self.compile_worker(sources, diagnostics : Diagnostics, **options)
    compile_in_slot(nil, sources, **options, diagnostics: diagnostics)
  end

  private def self.compile_in_slot(server : LSP::Server?, sources : Array(Crystal::Compiler::Source), *, lib_path : String? = nil, file_overrides : Hash(String, String)? = nil, ignore_diagnostics = false, wants_doc = false, fail_fast = false, top_level = false, compiler_flags : Array(String) = [] of String, diagnostics : Diagnostics? = nil) : Crystal::Compiler::Result?
    reports = diagnostics || Diagnostics.new
    LSP::Log.info { "compiler_flags: #{compiler_flags}" }

    reports.outcome = CompileOutcome::IncompleteAnalysis
    result = begin
      dev_null = File.open(File::NULL, "w")
      compiler = Crystal::Compiler.new
      compiler.no_codegen = true
      compiler.color = false
      compiler.no_cleanup = true
      compiler.file_overrides = file_overrides
      compiler.wants_doc = wants_doc
      compiler.stdout = dev_null
      compiler.stderr = dev_null
      compiler.flags = compiler_flags

      if (lib_path_override = lib_path)
        compiler.crystal_path = Crystal::CrystalPath.for_project(lib_path_override)
      end

      reply = begin
        if top_level
          # Top level only.
          compiler.top_level_semantic(sources)
        elsif fail_fast
          # Regular parser + semantic analysis phases.
          compiler.compile(sources, "")
        else
          # Error tolerant means that errors are collected instead of throwing during the semantic phase, and we still get a partially typed AST back.
          compiler.error_tolerant_compile(sources, "")
        end
      end
      reply
    ensure
      dev_null.try &.close
    end

    if failure = result.program.semantic_failure
      reports.outcome = CompileOutcome::InternalFailure
      LSP::Log.warn(exception: failure) { "Semantic analysis failed" }
      return nil
    end
    unless ignore_diagnostics
      result.program.requires.each do |path|
        reports.init_value("file://#{path}")
      end

      result.program.error_stack.try &.each do |e|
        next unless e.is_a?(Crystal::TypeException) || e.is_a?(Crystal::SyntaxException)
        # The error-tolerant semantic can emit bogus errors inside the stdlib's
        # llvm wrapper (e.g. Bool-to-Int32 conversions that a regular compile
        # never reports, see di_builder.cr). Real user-facing errors surface at
        # the user's call site instead, so these are safe to skip.
        next if stdlib_llvm_error?(e)
        reports.append_from_exception(e)
      end
    end

    reports.outcome = if !result.program.error_stack.empty?
                        CompileOutcome::RecoverableSourceErrors
                      elsif top_level
                        CompileOutcome::IncompleteAnalysis
                      else
                        CompileOutcome::CompleteSemantic
                      end
    result
  rescue e : Exception
    reports.try &.outcome = e.is_a?(Crystal::CodeError) ? CompileOutcome::RecoverableSourceErrors : CompileOutcome::InternalFailure
    if e.is_a?(Crystal::TypeException) || e.is_a?(Crystal::SyntaxException)
      LSP::Log.debug(exception: e) { "#{e}" }
      reports.try &.append_from_exception(e) unless ignore_diagnostics
    else
      LSP::Log.debug(exception: e) { "#{e.message}\n#{e.backtrace?}" }
    end
    nil
  ensure
    # Propagate diagnostics to the client.
    reports.try &.publish(server) if server && !ignore_diagnostics && !diagnostics
  end

  # True when the error is located inside the stdlib's llvm wrapper, where the
  # error-tolerant semantic can report errors a regular compile never does.
  private def self.stdlib_llvm_error?(e : Crystal::CodeError) : Bool
    return false unless e.is_a?(Crystal::TypeException)

    filename = e.filename
    return false unless filename

    filename.to_s.includes?("/src/llvm/") || filename.to_s.includes?("\\src\\llvm\\")
  end
end

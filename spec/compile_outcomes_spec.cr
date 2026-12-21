require "spec"
require "file_utils"
require "../src/marmennill/main"
require "./progress_client"

class LSP::Server
  def deliver_for_test(controller, response : LSP::ResponseMessage)
    delegate(controller, response)
  end
end

class Marmennill::Workspace
  def diagnostic_store_for_test : DiagnosticStore
    @diagnostic_store
  end
end

class Crystal::Program
  def visit_class_vars_initializers(node)
    raise "injected semantic fault" if filename == "/outcome-injected-fault.cr"
    previous_def
  end
end

private def quick_server(progress = true)
  server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
  server.enable_progress_for_test if progress
  server
end

private def progress_kinds(server)
  input = IO::Memory.new(server.output.to_s)
  kinds = [] of String
  while header = input.gets
    input.gets
    frame = JSON.parse(input.read_string(header.split(":").last.to_i))
    kinds << frame["params"]["value"]["kind"].as_s if frame["method"]? == "$/progress"
  end
  kinds
end

private def take_create(server)
  server.pending_sent_count.should eq(1)
  server.unregister_sent_request(server.requests_sent.keys.first).as(LSP::WorkDoneProgressCreateRequest)
end

private def with_quick_project(source = "puts 42\n", &)
  root = File.join(Dir.tempdir, "marmennill-quick-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(File.join(root, "src/handlers"))
  File.write(File.join(root, "shard.yml"), "name: example\n")
  File.write(File.join(root, "src/handlers/one.cr"), "ONE = 1\n")
  path = File.join(root, "src/example.cr")
  File.write(path, source)
  server = quick_server(false)
  workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
  uri = Marmennill::Utils.parse_file_uri(path)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 1, text: source)))
  params = LSP::DidSaveTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s))
  yield workspace, server, uri, params, root
ensure
  FileUtils.rm_rf(root) if root
end

describe LSP::Server do
  it "emits exactly one of error and result on the wire" do
    success = JSON.parse(LSP::ResponseMessage(Nil).new(id: 1, result: nil).to_json)
    success["result"].raw.should be_nil
    success.as_h.has_key?("error").should be_false
    error = LSP::ResponseError.new(code: -32800, message: "Request cancelled")
    failure = JSON.parse(LSP::ResponseMessage(String).new(id: 2, result: "ignored", error: error).to_json)
    failure["jsonrpc"].should eq("2.0")
    failure["error"]["code"].should eq(-32800)
    failure.as_h.has_key?("result").should be_false
  end

  it "allocates distinct nonzero IDs and removes requests before callbacks" do
    server = quick_server
    controller = Marmennill::Controller.new(server, start: false)
    done = Channel(Int64).new(32)
    32.times do
      spawn do
        id = server.next_request_id
        request = LSP::WorkDoneProgressCreateRequest.new(id: id, params: LSP::WorkDoneProgressCreateParams.new(token: id.to_s))
        request.on_response { done.send(server.requests_sent.has_key?(id) ? 0_i64 : id) }
        server.send(request)
        server.deliver_for_test(controller, LSP::ResponseMessage(JSON::Any?).new(id: id, result: nil))
      end
    end
    ids = Array.new(32) { done.receive }
    ids.sort.should eq((1_i64..32_i64).to_a)
    server.pending_sent_count.should eq(0)
    server.output.close
    expect_raises(IO::Error) do
      server.send(LSP::WorkDoneProgressCreateRequest.new(id: server.next_request_id, params: LSP::WorkDoneProgressCreateParams.new(token: "test")))
    end
    server.pending_sent_count.should eq(0)
  end

  it "distinguishes progress cancellation from request cancellation" do
    raw = %({"jsonrpc":"2.0","params":{"token":17},"method":"window/workDoneProgress/cancel"})
    LSP::NotificationMessage.from_json(raw).as(LSP::WorkDoneProgressCancelNotification).params.token.should eq(17)
    LSP::NotificationMessage.from_json(%({"method":"$/cancelRequest","params":{"id":17}})).should be_a(LSP::CancelNotification)
  end
end

describe Marmennill::Progress do
  it "runs immediately without any RPC for a client with no progress support" do
    server = quick_server(false)
    ran = false
    Marmennill::Progress.new("test", "Test").report(server) { ran = true; nil }
    ran.should be_true
    server.output.to_s.should be_empty
  end

  it "runs even when the create write fails" do
    server = quick_server
    server.output.close
    ran = false
    Marmennill::Progress.new("test", "Test").report(server) { ran = true; nil }
    ran.should be_true
    server.pending_sent_count.should eq(0)
  end

  it "retires an unanswered create and suppresses late success" do
    server = quick_server
    request = nil
    Marmennill::Progress.new("test", "Test").report(server) do
      request = server.requests_sent.values.first.as(LSP::WorkDoneProgressCreateRequest)
      nil
    end
    server.pending_sent_count.should eq(0)
    request.not_nil!.on_response(nil, nil)
    progress_kinds(server).should be_empty
  end

  it "suppresses begin and end after a rejected create" do
    server = quick_server
    Marmennill::Progress.new("test", "Test").report(server) do
      take_create(server).on_response(nil, LSP::ResponseError.new(code: -32601, message: "No"))
      nil
    end
    progress_kinds(server).should be_empty
  end

  it "cancels the matching token before acknowledgement" do
    server = quick_server
    controller = Marmennill::Controller.new(server, start: false)
    progress = Marmennill::Progress.new("test", "Test")
    progress.report(server) do
      request = take_create(server)
      controller.on_notification(LSP::WorkDoneProgressCancelNotification.new(params: LSP::WorkDoneProgressCancelParams.new(token: progress.token)))
      progress.cancelled?.should be_true
      request.on_response(nil, nil)
      nil
    end
    progress_kinds(server).should be_empty
  end

  it "emits one ordered pair on worker timeout" do
    server = quick_server
    pending!("Requires a worker deadline") unless ENV.has_key?("MARMENNILL_WORKER_BIN")
    dispatch = Marmennill::DiagnosticStore::DispatchSnapshot.new(0_u64, nil, [] of String,
      {} of String => Marmennill::DiagnosticStore::DocumentVersion)
    job = Marmennill::WorkerProtocol::AnalyzeRequest.new(:standalone_overlay, "", "/test.cr", nil,
      dispatch.flags, false, false, true, "", dispatch, {} of String => String, [{"/test.cr", "puts 1"}])
    progress = Marmennill::Progress.new("test", "Test")
    progress.report(server) do
      request = take_create(server)
      request.on_response(nil, nil)
      request.on_response(nil, nil)
      Marmennill::WorkerClient.new.run(job, timeout: 1.microsecond).outcome.should eq(Marmennill::CompileOutcome::TimedOut)
      "Timed out"
    end
    Fiber.yield
    progress_kinds(server).should eq(["begin", "end"])
  end
end

describe Marmennill::Controller do
  it "raises RequestCancelled consistently for interactive methods" do
    controller = Marmennill::Controller.new(quick_server, start: false)
    %w(textDocument/hover textDocument/completion textDocument/semanticTokens/full
      textDocument/foldingRange textDocument/selectionRange textDocument/documentHighlight
      textDocument/signatureHelp workspace/symbol textDocument/definition
      textDocument/typeDefinition textDocument/references).each_with_index do |method, id|
      params = {textDocument: {uri: "file:///test.cr"}, position: {line: 0, character: 0}, positions: [] of Int32, query: ""}
      request = LSP::RequestMessage.from_json({jsonrpc: "2.0", method: method, id: id, params: params}.to_json)
      request.should_not be_a(LSP::UnknownRequest)
      controller.on_notification(LSP::CancelNotification.new(params: LSP::CancelParams.new(id: id)))
      error = expect_raises(LSP::Exception, "Request cancelled") { controller.on_request(request) }
      error.code.should eq(LSP::ErrorCodes::RequestCancelled)
    end
  end
end

describe Marmennill::CompileOutcome do
  it "distinguishes clean analysis, source errors, top-level only, and internal semantic faults" do
    server = quick_server(false)
    {
      {"/outcome.cr", "puts 1", false, Marmennill::CompileOutcome::CompleteSemantic},
      {"/outcome.cr", "lib ProbeLib\n  fun probe(flag : Int32)\nend\nProbeLib.probe(true)", false, Marmennill::CompileOutcome::CompleteSemantic},
      {"/outcome.cr", "1.no_such_method", false, Marmennill::CompileOutcome::RecoverableSourceErrors},
      {"/outcome.cr", "puts 1", true, Marmennill::CompileOutcome::IncompleteAnalysis},
      {"/outcome-injected-fault.cr", "puts 1", false, Marmennill::CompileOutcome::InternalFailure},
    }.each do |path, text, top_level, outcome|
      diagnostics = Marmennill::Diagnostics.new
      source = Crystal::Compiler::Source.new(path, text)
      result = Marmennill::Analysis.compile(server, [source], diagnostics: diagnostics, top_level: top_level)
      diagnostics.outcome.should eq(outcome)
      diagnostics.completed?.should eq(outcome.complete_semantic? || outcome.recoverable_source_errors?)
      result.should be_nil if outcome.internal_failure?
    end
  end
end

describe Marmennill::Workspace do
  it "keeps saved reports and calls on identical bytes, clearing only transient lanes" do
    with_quick_project do |workspace, server, uri, params, root|
      workspace.compile(server, uri).should_not be_nil
      project = workspace.projects.first
      project.compile_fingerprint.not_nil!.outcome.should eq(Marmennill::CompileOutcome::CompleteSemantic)
      calls = project.call_diagnostics.not_nil!
      key = uri.to_s
      store = workspace.diagnostic_store_for_test
      report = LSP::Diagnostic.new(1, 1, 1, "saved", Marmennill::Utils.uri_to_path(uri))
      store.set_saved_compiler(key, [report])
      store.set_syntax(key, [report])
      store.set_local_proved(key, [report], track: true)
      store.set_overlay_compiler(key, [report], 1_u64, 1)
      params.text = File.read(Marmennill::Utils.uri_to_path(uri))
      workspace.handle_save(server, params).should be_false
      project.call_diagnostics.should be(calls)
      store.saved_compiler(key).should eq([report])
      store.has_syntax?(key).should be_false
      store.tracking_local?(key).should be_false
      store.clear_overlay_compiler(key).should be_false

      params.text = "puts 43\n"
      File.write(Marmennill::Utils.uri_to_path(uri), params.text)
      workspace.handle_save(server, params).should be_true
      workspace.opened_documents[key].unsaved?.should be_false
      project.call_diagnostics.should be_nil
      store.saved_compiler(key).should eq([report])
    end
  end

  it "verifies disk despite didSave text and re-resolves wildcard expansions and dependency bytes" do
    with_quick_project(%(require "./handlers/*"\nputs ONE\n)) do |workspace, server, uri, params, root|
      workspace.compile(server, uri).should_not be_nil
      workspace.handle_save(server, params).should be_false
      File.write(File.join(root, "src/handlers/two.cr"), "TWO = 2\n")
      workspace.handle_save(server, params).should be_true
      workspace.compile(server, uri).should_not be_nil
      File.write(File.join(root, "src/handlers/one.cr"), "ONE = 2\n")
      workspace.handle_save(server, params).should be_true
      workspace.compile(server, uri).should_not be_nil
      params.text = File.read(Marmennill::Utils.uri_to_path(uri))
      File.write(Marmennill::Utils.uri_to_path(uri), "puts 3\n")
      workspace.handle_save(server, params).should be_true
      workspace.opened_documents[uri.to_s].unsaved?.should be_true
    end
  end

  it "detects a higher priority shard file even when the previous file is unchanged" do
    with_quick_project(%(require "probe"\n)) do |workspace, server, uri, params, root|
      Dir.mkdir_p(File.join(root, "lib/probe/src"))
      File.write(File.join(root, "lib/probe/src/probe.cr"), "PROBE = 1")
      workspace.compile(server, uri).should_not be_nil
      workspace.handle_save(server, params).should be_false
      File.write(File.join(root, "lib/probe.cr"), "PROBE = 1")
      workspace.handle_save(server, params).should be_true
    end
  end

  it "reloads shard settings and invalidates when the lock file appears" do
    with_quick_project do |workspace, server, uri, params, root|
      workspace.compile(server, uri).should_not be_nil
      File.write(File.join(root, "shard.yml"), "name: example\nmarmennill:\n  flags: [probe]\n")
      workspace.handle_save(server, params).should be_true
      workspace.projects.first.flags.should eq(["probe"])
      workspace.compile(server, uri).should_not be_nil
      workspace.handle_save(server, params).should be_false
      File.write(File.join(root, "shard.lock"), "version: 2.0\n")
      workspace.handle_save(server, params).should be_true
    end
  end

  it "never skips on source errors or partial analysis" do
    with_quick_project("1.unknown_outcome_method\n") do |workspace, server, uri, params, root|
      project = workspace.projects.first
      workspace.compile(server, uri)
      project.compile_fingerprint.not_nil!.outcome.should eq(Marmennill::CompileOutcome::RecoverableSourceErrors)
      workspace.handle_save(server, params).should be_true
      workspace.compile(server, uri, top_level: true)
      project.compile_fingerprint.not_nil!.outcome.should eq(Marmennill::CompileOutcome::IncompleteAnalysis)
      workspace.handle_save(server, params).should be_true
    end
  end

  it "skips identical Crystal saves with backtick or system commands" do
    ["{{ `shards --version`.stringify }}", %({{ system("shards --version").stringify }})].each do |source|
      with_quick_project(source) do |workspace, server, uri, params, root|
        workspace.compile(server, uri).should_not be_nil
        fingerprint = workspace.projects.first.compile_fingerprint.not_nil!
        fingerprint.outcome.should eq(Marmennill::CompileOutcome::CompleteSemantic)
        fingerprint.has_opaque_macros.should be_true
        fingerprint.has_run_macros.should be_false
        params.text = source
        workspace.handle_save(server, params).should be_false
        params.text = source + "\nputs 42\n"
        File.write(Marmennill::Utils.uri_to_path(uri), params.text)
        workspace.handle_save(server, params).should be_true
      end
    end
  end

  it "rechecks tracked macro inputs on identical saves with opaque commands" do
    source = <<-'CR'
      {{ `shards --version`.stringify }}
      {{ read_file(__DIR__ + "/data") }}
      {{ file_exists?(__DIR__ + "/switch") }}
      {{ env("MARMENNILL_SAVE_FLAG") }}
      CR
    old = ENV["MARMENNILL_SAVE_FLAG"]?
    [:read, :exists, :env].each do |change|
      ENV["MARMENNILL_SAVE_FLAG"] = "one"
      with_quick_project(source) do |workspace, server, uri, params, root|
        data = File.join(root, "src/data")
        File.write(data, "one")
        workspace.compile(server, uri).not_nil!.committed.should be_true
        workspace.handle_save(server, params).should be_false
        case change
        when :read   then File.write(data, "two")
        when :exists then File.write(File.join(root, "src/switch"), "")
        when :env    then ENV["MARMENNILL_SAVE_FLAG"] = "two"
        end
        workspace.handle_save(server, params).should be_true
      end
    end
  ensure
    ENV["MARMENNILL_SAVE_FLAG"] = old
  end

  it "rechecks read_file bytes for a required stdlib file on an unchanged save" do
    old_path = ENV["CRYSTAL_PATH"]?
    stdlib = File.join(Dir.tempdir, "marmennill-stdlib-#{Random::Secure.hex(8)}")
    Dir.mkdir(stdlib)
    FileUtils.cp(Crystal::CrystalPath.new.find("prelude").first, File.join(stdlib, "prelude.cr"))
    ENV["CRYSTAL_PATH"] = "#{stdlib}#{Process::PATH_DELIMITER}#{Crystal::CrystalPath.normalized_path}"
    probe = File.join(stdlib, "review_probe.cr")
    File.write(probe, "# marker one\n")
    source = <<-CR
      require "review_probe"
      {{ read_file(#{probe.inspect}) }}
      {{ `shards --version`.stringify }}
      CR
    with_quick_project(source) do |workspace, server, uri, params, root|
      workspace.compile(server, uri).not_nil!.committed.should be_true
      project = workspace.projects.first
      fingerprint = project.compile_fingerprint.not_nil!
      fingerprint.dependencies.should contain(probe)
      fingerprint.macro_read_files.should contain(probe)
      workspace.handle_save(server, params).should be_false
      project.epoch.should eq(0_u64)

      before = File.info(probe)
      File.write(probe, "# marker two\n")
      File.touch(probe, before.modification_time)
      after = File.info(probe)
      after.same_file?(before).should be_true
      after.size.should eq(before.size)
      after.modification_time.should eq(before.modification_time)
      {workspace.handle_save(server, params), project.epoch}.should eq({true, 1_u64})
    end
  ensure
    ENV["CRYSTAL_PATH"] = old_path
    FileUtils.rm_rf(stdlib) if stdlib
  end

  it "rejects run reuse even when only the generator or its inputs change" do
    source = %({{ run("./writer.cr") }})
    with_quick_project(source) do |workspace, server, uri, params, root|
      writer = File.join(root, "src/writer.cr")
      part = File.join(root, "src/handlers/one.cr")
      offset = File.join(root, "src/offset")
      File.write(writer, %(require "./handlers/*"\nputs ONE + File.read(__DIR__ + "/offset").to_i\n))
      File.write(offset, "1")
      workspace.compile(server, uri).not_nil!.committed.should be_true
      project = workspace.projects.first
      fingerprint = project.compile_fingerprint.not_nil!
      fingerprint.outcome.should eq(Marmennill::CompileOutcome::CompleteSemantic)
      fingerprint.has_opaque_macros.should be_true
      fingerprint.has_run_macros.should be_true
      path = Marmennill::Utils.uri_to_path(uri)
      matches = -> { fingerprint.matches?(project.configuration, path, source, snapshot: project.snapshot, allow_opaque_commands: true) }
      matches.call.should be_false
      File.write(offset, "2")
      matches.call.should be_false
      File.write(offset, "1")
      File.write(part, "ONE = 2\n")
      matches.call.should be_false
      File.write(part, "ONE = 1\n")
      File.write(writer, "puts 42\n")
      workspace.handle_save(server, params).should be_true
    end
  end
end

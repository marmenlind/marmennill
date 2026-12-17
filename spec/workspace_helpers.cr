require "spec"
require "./progress_client"
require "file_utils"
require "../src/marmennill/requires"
require "../src/marmennill/main"

def with_workspace_document(source : String, *, library = false, &)
  root = File.join(Dir.tempdir, "marmennill-workspace-interactive-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  path = File.join(root, "src", library ? "workspace_interactive.cr" : "main.cr")
  Dir.mkdir_p(File.dirname(path))
  manifest = "name: workspace_interactive\n"
  unless library
    manifest += <<-YAML
      targets:
        workspace_interactive:
          main: src/main.cr
      YAML
  end
  File.write(File.join(root, "shard.yml"), manifest)
  File.write(path, source)

  begin
    Marmennill::EnvironmentConfig.run
    output = IO::Memory.new
    server = LSP::Server.new(IO::Memory.new, output)
    workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
    uri = Marmennill::Utils.parse_file_uri(path)
    workspace.opened_documents[uri.to_s] = Marmennill::TextDocument.new(uri, workspace.projects.first?, source)
    yield server, workspace, uri, output
  ensure
    FileUtils.rm_rf(root)
  end
end

class Marmennill::Workspace
  def send_lightweight_query_for_test(document : Marmennill::TextDocument)
    lightweight_query_for(document)
  end

  def compiled_sites_for_test(uri : URI)
    request_state(@opened_documents[uri.to_s]).sites
  end

  def compile_invalidated_for_test?(key : String, since : Time::Instant? = nil)
    @documents_mutex.synchronize { compile_invalidated?(key, since) }
  end

  def publish_compiler_result_for_test(server, project, result)
    dispatch = @documents_mutex.synchronize { capture_dispatch_locked(project, project.entry_point?.not_nil!) }
    snapshot = Lightweight::ProjectSnapshot.build(result, project.root_path, dispatch, Lightweight::SnapshotMode::FullSemantic)
    project.install_snapshot(snapshot, dispatch.project_epoch).should be_true
    snapshot_installed(server, project, snapshot)
  end

  def install_indexes_for_test(project, index, summary)
    target = Marmennill::Utils.uri_to_path(project.entry_point?.not_nil!)
    digests = index.source_files.to_h { |path| {path, Digest::SHA256.hexdigest(File.read(path))} }
    generation = Lightweight::AnalysisGeneration.new(target, project.flags, "", Hash(String, Int32).new,
      Crystal::VERSION, project.epoch, source_digests: digests)
    calls = ProjectCallDiagnostics.new(project_index: index, prelude_index: Lightweight::Index.new)
    snapshot = Lightweight::ProjectSnapshot.new(generation, index.source_files, Hash(String, Array(String)).new,
      index, summary, calls, Lightweight::DetachedSnapshot.from_index(generation, index))
    project.install_snapshot(snapshot, project.epoch).should be_true
  end

  def publish_compiler_diagnostics_for_test(server, diagnostics, project_compile : Bool)
    @documents_mutex.synchronize { publish_compiler_diagnostics_locked(server, diagnostics, project_compile) }
    @projects.each { |owner| refresh_project_call_diagnostics(server, owner, force_publish: true) } if project_compile
  end
end

module Marmennill::Analysis
  def self.stdlib_llvm_error_for_test?(e : Crystal::CodeError)
    stdlib_llvm_error?(e)
  end
end

def mark_workspace_document_dirty(document : Marmennill::TextDocument, contents : String, version : Int32 = 1)
  document.update_contents([{contents, nil}], version: version)
end

def open_diagnostics_document(server, workspace, uri : String, text : String)
  workspace.open_document(LSP::DidOpenTextDocumentParams.new(
    text_document: LSP::TextDocumentItem.new(uri: uri, language_id: "crystal", version: 1, text: text),
  ), server: server)
end

def change_diagnostics_document(server, workspace, uri : String, text : String, version : Int32)
  workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
    text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri, version: version),
    content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: text)],
  ))
end

def diagnostic_notifications(output : IO::Memory, uri : String)
  input = IO::Memory.new(output.to_s)
  reports = [] of LSP::PublishDiagnosticsParams
  while header = input.gets
    length = header.split(":").last.to_i
    input.gets
    message = input.read_string(length)
    next unless JSON.parse(message)["method"]? == "textDocument/publishDiagnostics"

    params = LSP::PublishDiagnosticsNotification.from_json(message).params
    reports << params if params.uri == uri
  end
  reports
end

def diagnostic_reports(output : IO::Memory, uri : String)
  diagnostic_notifications(output, uri).map(&.diagnostics)
end

def wait_for_workspace_notification(& : -> Bool)
  deadline = Time.instant + 10.seconds
  until yield
    raise "Timed out waiting for workspace notification" if Time.instant >= deadline
    sleep 10.milliseconds
  end
end

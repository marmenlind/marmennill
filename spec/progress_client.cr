class LSP::Server
  def enable_progress_for_test
    @client_capabilities = LSP::ClientCapabilities.from_json(%({"window":{"workDoneProgress":true},"textDocument":{"publishDiagnostics":{}}}))
  end
end

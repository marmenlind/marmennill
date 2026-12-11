require "spec"
require "../src/marmennill/requires"
require "../src/marmennill/main"

describe "Gate 4 LSP Protocol Extensions & Cancellation" do
  it "advertises typeDefinitionProvider and referencesProvider in SERVER_CAPABILITIES" do
    json = JSON.parse(Marmennill::SERVER_CAPABILITIES.to_json)
    json["typeDefinitionProvider"].as_bool.should be_true
    json["referencesProvider"].as_bool.should be_true
    json["definitionProvider"].as_bool.should be_true
  end

  it "deserializes textDocument/references and textDocument/typeDefinition cleanly without lib/lsp edits" do
    ref_false = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":10,"method":"textDocument/references","params":{"textDocument":{"uri":"file:///tmp/a.cr"},"position":{"line":1,"character":2},"context":{"includeDeclaration":false}}}))
    ref_false.should be_a(LSP::ReferencesRequest)
    ref_false.as(LSP::ReferencesRequest).params.context.include_declaration.should be_false

    ref_default = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":11,"method":"textDocument/references","params":{"textDocument":{"uri":"file:///tmp/a.cr"},"position":{"line":1,"character":2},"context":{}}}))
    ref_default.as(LSP::ReferencesRequest).params.context.include_declaration.should be_true

    tdef = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":"t1","params":{"textDocument":{"uri":"file:///tmp/a.cr"},"position":{"line":3,"character":4}},"method":"textDocument/typeDefinition"}))
    tdef.should be_a(LSP::TypeDefinitionRequest)
    tdef.id.should eq("t1")

    hov = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":12,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/a.cr"},"position":{"line":0,"character":0}}}))
    hov.should be_a(LSP::HoverRequest)

    unk = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":13,"method":"custom/unknown"}))
    unk.should be_a(LSP::UnknownRequest)
  end

  it "honors pre-spawn cancellation notifications on Controller#on_request" do
    input = IO::Memory.new
    output = IO::Memory.new
    server = LSP::Server.new(input, output, Marmennill::SERVER_CAPABILITIES)
    ctrl = Marmennill::Controller.new(server, start: false)

    cancel_note = LSP::NotificationMessage.from_json(%({"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":999}}))
    ctrl.on_notification(cancel_note)

    req = LSP::RequestMessage.from_json(%({"jsonrpc":"2.0","id":999,"method":"textDocument/references","params":{"textDocument":{"uri":"file:///tmp/a.cr"},"position":{"line":0,"character":0},"context":{"includeDeclaration":true}}}))
    ex = expect_raises(LSP::Exception) do
      ctrl.on_request(req)
    end
    ex.code.should eq(LSP::ErrorCodes::RequestCancelled)
  end
end

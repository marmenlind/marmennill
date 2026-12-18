require "spec"
require "log/spec"
require "../src/marmennill/requires"
require "../src/marmennill/main"

describe "LSP protocol extensions and cancellation" do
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

private def protocol_exchange(*bodies : String)
  input = IO::Memory.new
  bodies.each { |body| input << "Content-Length: #{body.bytesize}\r\n\r\n#{body}" }
  output = IO::Memory.new
  server = LSP::Server.new(input.rewind, output)
  logs = Log.capture(LSP::Log.source, :warn) { server.start(nil) }
  output.rewind
  replies = [] of JSON::Any
  while header = output.gets
    output.gets.should eq("")
    frame = JSON.parse(output.read_string(header.split(':').last.to_i))
    replies << frame unless frame["method"]?
  end
  {replies, logs}
end

private def protocol_initialize(id, number)
  %({"jsonrpc":"2.0","params":{"capabilities":{},"initializationOptions":{"maxSnapshotMB":#{number}}},"method":"initialize","id":#{id.to_json}})
end

describe "LSP frame handling" do
  it "replies to oversized integers in initialize and accepts a valid retry" do
    replies, _ = protocol_exchange(
      protocol_initialize(1, "99999999999999999999"),
      protocol_initialize(2, "9223372036854775808"),
      protocol_initialize("init-1", "99999999999999999999"),
      protocol_initialize(3, "9223372036854775807"),
    )
    replies.map(&.["id"].raw).should eq([1, 2, "init-1", 3])
    replies.first(3).each do |reply|
      reply["error"]["code"].should eq(-32602)
      reply["error"]["message"].as_s.should contain("Invalid Int64")
    end
    replies.last["result"]["capabilities"].as_h.should_not be_empty
  end

  it "rejects malformed requests after initialization and continues serving valid requests" do
    replies, _ = protocol_exchange(
      protocol_initialize(1, "1e20"),
      %({"jsonrpc":"2.0","params":{"query":99999999999999999999,"id":123},"method":"workspace/symbol","id":"symbol"}),
      %({"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{}}),
      %({"jsonrpc":"2.0","id":"bad-type","method":"textDocument/hover","params":"not-an-object"}),
      %({"jsonrpc":"2.0","id":99,"method":"workspace/symbol"}),
      %({"jsonrpc":"2.0","id":-1,"method":"workspace/symbol","params":{"query":99999999999999999999}}),
      %({"jsonrpc":"2.0","id":3,"method":"workspace/symbol","params":{"query":"ok"}}),
    )
    replies.map(&.["id"].raw).should eq([1, "symbol", 2, "bad-type", 99, -1, 3])
    replies.first["result"]["capabilities"].as_h.should_not be_empty
    replies[1..5].each { |reply| reply["error"]["code"].should eq(-32602) }
    replies.last["result"].raw.should be_nil
  end

  it "warns without replying to a malformed notification and accepts subsequent frames" do
    replies, logs = protocol_exchange(
      protocol_initialize(1, "128"),
      %({"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"id":9,"maxSnapshotMB":99999999999999999999}}}),
      %({"jsonrpc":"2.0","method":"custom/unknown"}),
      %({"jsonrpc":"2.0","id":42,"result":{"method":"initialize"}}),
      %({"jsonrpc":"2.0","id":2,"method":"shutdown"}),
    )
    logs.check(:warn, /workspace\/didChangeConfiguration.*Invalid Int64/)
    replies.map(&.["id"].raw).should eq([1, 2])
    replies.last["result"].raw.should be_nil
  end
end

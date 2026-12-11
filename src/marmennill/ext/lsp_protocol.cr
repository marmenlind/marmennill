module LSP
  struct ReferenceContext
    include Initializer
    include JSON::Serializable

    @[JSON::Field(key: "includeDeclaration")]
    property include_declaration : Bool = true
  end

  struct ReferenceParams
    include TextDocumentPositionParams
    include WorkDoneProgressParams
    include PartialResultParams
    include Initializer
    include JSON::Serializable

    property context : ReferenceContext = ReferenceContext.new
  end

  class ReferencesRequest < RequestMessage(Array(Location)?)
    @method = "textDocument/references"
    property params : ReferenceParams
  end

  class TypeDefinitionRequest < RequestMessage((Location | Array(Location) | Array(LocationLink))?)
    @method = "textDocument/typeDefinition"
    property params : DefinitionParams
  end

  # Reopen LSP::RequestMessage(Result) because lib/lsp's json_discriminator
  # expands statically at load time. Peek "method" from raw JSON to construct
  # ReferencesRequest and TypeDefinitionRequest cleanly without modifying lib/lsp/.
  class RequestMessage(Result)
    def self.new(pull : ::JSON::PullParser)
      raw = pull.read_raw
      method_name = nil
      parser = ::JSON::PullParser.new(raw)
      parser.read_object do |key|
        if key == "method"
          method_name = parser.read_string
        else
          parser.skip
        end
      end

      case method_name
      when "textDocument/references"
        ReferencesRequest.from_json(raw)
      when "textDocument/typeDefinition"
        TypeDefinitionRequest.from_json(raw)
      else
        previous_def(::JSON::PullParser.new(raw))
      end
    end
  end
end

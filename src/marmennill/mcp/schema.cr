require "json"

module Marmennill::Mcp
  alias Params = Hash(String, JSON::Any)

  class InvalidParams < Exception
  end

  class ToolError < Exception
  end

  # Use the same field declarations for discovery and request validation.
  record Field, type : String, description : String, choices : Array(String)? = nil do
    def schema
      result = {"type" => type, "description" => description} of String => String | Array(String)
      choices.try { |values| result["enum"] = values }
      result
    end

    def accepts?(value : JSON::Any)
      case type
      when "string"
        value.as_s? && (choices.try(&.includes?(value.as_s)) != false)
      when "integer"
        value.as_i64?.try { |number| Int32::MIN <= number <= Int32::MAX }
      when "boolean"
        value.raw.is_a?(Bool)
      end
    end
  end

  record Tool, name : String, description : String, fields : Hash(String, Field), required = [] of String do
    def schema
      input = {type: "object", properties: fields.transform_values(&.schema),
               required: required, additionalProperties: false}
      if fields.has_key?("symbol")
        pair = name == "crystal_inspect_range" ? %w(start_line end_line) : %w(line column)
        input = input.merge({anyOf: [{required: %w(symbol)}, {required: pair}]})
      end
      {name: name, description: description, inputSchema: input}
    end

    def validate(args : Params)
      required.each do |key|
        raise InvalidParams.new("Missing argument '#{key}'") unless args.has_key?(key)
      end
      args.each do |key, value|
        field = fields[key]? || raise InvalidParams.new("Unknown argument '#{key}'")
        next if field.accepts?(value)
        expected = field.choices.try(&.join(" or ")) || field.type
        raise InvalidParams.new("Expected #{expected} for '#{key}'")
      end
      if fields.has_key?("symbol")
        if symbol = args["symbol"]?
          raise InvalidParams.new("Expected a non-empty symbol") if symbol.as_s.blank?
          if args["start_line"]? || args["end_line"]?
            raise InvalidParams.new("Choose a symbol or a line range")
          end
        elsif name == "crystal_inspect_range"
          unless args["start_line"]? && args["end_line"]?
            raise InvalidParams.new("Provide symbol or both start_line and end_line")
          end
        elsif !args["line"]? || !args["column"]?
          raise InvalidParams.new("Provide symbol or both line and column")
        end
      end
    end
  end

  module Schema
    FILE  = Field.new("string", "Crystal file path, absolute or relative to the workspace root.")
    LIMIT = Field.new("integer", "Maximum results, 1 to 500 (default 100).")

    def self.wait_options(wait, timeout)
      {
        "wait_for_compile" => Field.new("boolean", "Wait for background analysis (default #{wait})."),
        "timeout_ms"       => Field.new("integer", "Wait up to 100 to 120000 ms (default #{timeout})."),
      }
    end

    READ   = wait_options(false, 30000)
    SYMBOL = READ.merge({
      "file"       => FILE,
      "symbol"     => Field.new("string", "Non-empty Crystal identifier or operator. Supply a symbol or both coordinates."),
      "line"       => Field.new("integer", "1-based line. For symbols, search up to 3 lines away if needed."),
      "occurrence" => Field.new("integer", "1-based match number on the line, in the nearby lines, or in the file."),
    })
    POSITION = SYMBOL.merge({"column" => Field.new("integer", "1-based character column.")})

    TOOLS = [
      Tool.new("crystal_project_status", "Show projects, targets, flags, snapshots and diagnostic counts.", READ),
      Tool.new("crystal_hover", "Inspect the signature, inferred type and documentation at a symbol or position.",
        POSITION, %w(file)),
      Tool.new("crystal_definition", "Find declarations or type definitions with numbered source context.",
        POSITION.merge({"kind" => Field.new("string", "Navigation kind (default definition).", %w(definition type_definition))}), %w(file)),
      Tool.new("crystal_references", "List references with source locations and matching lines.",
        POSITION.merge({"include_declaration" => Field.new("boolean", "Include declarations (default true)."),
                        "limit"               => Field.new("integer", "Maximum results, 1 to 500 (default 50).")}), %w(file)),
      Tool.new("crystal_symbols", "Outline a file or search for symbols across the workspace.",
        READ.merge({"file" => FILE, "query" => Field.new("string", "Case-insensitive symbol name substring."), "limit" => LIMIT})),
      Tool.new("crystal_diagnostics", "Check errors and warnings on disk, optionally for one file.",
        wait_options(true, 45000).merge({"file" => FILE})),
      Tool.new("crystal_rename_preview", "Check a rename for collisions and preview edits without writing files.",
        POSITION.merge({"new_name" => Field.new("string", "Replacement Crystal identifier.")}), %w(file new_name)),
      Tool.new("crystal_inspect_range", "Summarize declarations, types and outgoing calls for a symbol or an inclusive range of up to 150 lines.",
        SYMBOL.merge({"start_line" => Field.new("integer", "1-based first line."),
                      "end_line"   => Field.new("integer", "1-based last line.")}), %w(file)),
    ]

    def self.call(params : Params)
      name = params["name"]?.try(&.as_s?) || raise InvalidParams.new("Expected a tool name")
      tool = TOOLS.find { |item| item.name == name } || raise InvalidParams.new("Unknown tool '#{name}'")
      args = if arguments = params["arguments"]?
               arguments.as_h? || raise InvalidParams.new("Expected an arguments object")
             else
               Params.new
             end
      tool.validate(args)
      {name, args}
    end
  end
end

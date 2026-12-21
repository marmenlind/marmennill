require "./workspace_helpers"

describe Marmennill::Workspace do
  it "startup generic receiver evidence" do
    source = <<-CRYSTAL
      class Key
        def outer_member
        end
      end

      module Shelf
        class Key
          def inner_member
          end
        end

        class Ledger(K)
          @entries : Hash(K, UInt8) = Hash(K, UInt8).new

          def entries : Hash(K, UInt8)
            @entries
          end

          def visit
            @entries.each { |shared, value| puts shared.to_s, value }
          end
        end
      end

      class Catalog
        getter ledger : Shelf::Ledger(Key) = Shelf::Ledger(Key).new
      end

      require "./callers"
      CRYSTAL
    calls = <<-CRYSTAL
      macro visit_ledger(receiver)
        {{ receiver }}.{{ ("vi" + "sit").id }}
      end

      def visit_second(receiver)
        visit_ledger(receiver)
      end

      outer = Catalog.new.ledger
      inner = Shelf::Ledger(Shelf::Key).new
      outer.entries.each { |outer_key, value| puts outer_key.to_s, value }
      inner.entries.each { |inner_key, value| puts inner_key.to_s, value }
      outer.visit
      CRYSTAL

    {false, true}.each do |second_visit|
      with_workspace_document(source) do |server, workspace, uri|
        caller_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "callers.cr")
        caller_uri = Marmennill::Utils.parse_file_uri(caller_path)
        caller_source = second_visit ? calls + "\nvisit_second(inner)\n" : calls
        File.write(caller_path, caller_source)
        open_diagnostics_document(server, workspace, caller_uri.to_s, caller_source)

        hover_type = ->(file : URI, line : String, name : String) do
          contents = workspace.opened_documents[file.to_s].contents.lines
          row = contents.index!(&.includes?(line))
          col = contents[row].index!(name)
          hover = workspace.hover(server, file, LSP::Position.new(line: row, character: col))
          hover.should_not(be_nil).contents.as(LSP::MarkupContent).value.lines[1].split(" : ").last.split(" | ").sort
        end
        shared = -> { hover_type.call(uri, "|shared,", "shared") }
        expected = second_visit ? ["Key", "Shelf::Key"] : ["Key"]
        order = second_visit ? {"inner_key", "outer_key"} : {"outer_key", "inner_key"}
        check_receivers = ->(inner_type : String) do
          order.each do |name|
            hover_type.call(caller_uri, "|#{name},", name).should eq([name == "outer_key" ? "Key" : inner_type])
          end
        end

        complete = ->(file : URI, name : String) do
          lines = workspace.opened_documents[file.to_s].contents.lines
          row = lines.index!(&.includes?("#{name}.to_s"))
          col = lines[row].index!("#{name}.to_s") + name.size + 1
          result = workspace.completion(server, file, LSP::Position.new(line: row, character: col), ".")
          result.as(LSP::CompletionList).items.compact_map(&.insert_text)
        end
        check_members = ->(inner : String) do
          outer_methods = complete.call(caller_uri, "outer_key")
          outer_methods.should contain("outer_member")
          outer_methods.should_not contain("inner_member")
          inner_methods = complete.call(caller_uri, "inner_key")
          inner_methods.should contain(inner)
          inner_methods.should_not contain("outer_member")
          shared_methods = complete.call(uri, "shared")
          shared_methods.should contain("outer_member")
          shared_methods.includes?(inner).should eq(second_visit)
        end

        shared.call.should eq(expected)
        workspace.recalculate_dependencies(server, workspace.projects.first)
        2.times { shared.call.should eq(expected) }
        check_members.call("inner_member")
        hover_type.call(uri, "|shared,", "value").should eq(["UInt8"])
        check_receivers.call("Shelf::Key")

        server.enable_progress_for_test
        workspace.compile(server, uri, ignore_diagnostics: true)
        server.pending_sent_count.should eq(0)
        2.times { shared.call.should eq(expected) }
        check_receivers.call("Shelf::Key")

        changed = caller_source.sub("Shelf::Ledger(Shelf::Key).new", "Shelf::Ledger(Symbol).new")
        change_diagnostics_document(server, workspace, caller_uri.to_s, changed, 2)
        updated = second_visit ? ["Key", "Symbol"] : ["Key"]
        shared.call.should eq(updated)
        check_members.call("to_i")
        check_receivers.call("Symbol")

        buffer = source.sub("@entries.each { |shared, value| puts shared.to_s, value }", "@entries.each do |shared, value|\n          shared.\n        end")
        change_diagnostics_document(server, workspace, uri.to_s, buffer, 2)
        row = buffer.lines.index!(&.strip.==("shared."))
        position = LSP::Position.new(line: row, character: buffer.lines[row].size)
        items = workspace.completion(server, uri, position, ".").as(LSP::CompletionList).items
        items.any?(&.insert_text.==("outer_member")).should be_true
        items.any?(&.insert_text.==("to_i")).should eq(second_visit)
      end
    end
  end

  it "uses summary-backed lightweight hover on dirty generic receiver chains" do
    source = <<-CRYSTAL
      def demo
        reply_channel = Channel(String).new
        reply_channel.receive.upcase
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("reply_channel.receive.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# String\ndef upcase")
    end
  end

  it "uses current-source lightweight overlays for dirty file method hovers" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end

      def demo
        greeter = Greeter.new
        greeter.shout
      end
    CRYSTAL

    dirty_source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end

        def whisper : String
          "."
        end
      end

      def demo
        greeter = Greeter.new
        greeter.whisper
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, dirty_source)

      lines = dirty_source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("greeter.whisper") }
      character = lines[line_number].rindex("whisper").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# Greeter\ndef whisper() : String")
    end
  end

  it "refreshes edited method hovers and definitions and restores them after revert and close" do
    source = <<-CRYSTAL
      class EditedBox
        def val
          1_i32
        end
      end

      box_value = EditedBox.new.val
      box_value
    CRYSTAL
    edited = <<-CRYSTAL
      class EditedBox
        def label
          "box"
        end

        def val
          true
        end
      end

      box_value = EditedBox.new.val
      box_value
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      fixed_source = Marmennill::BrokenSourceFixer.fix(source)
      base = Marmennill::Lightweight::Index.from_source(fixed_source, Marmennill::Utils.uri_to_path(uri)).not_nil!
      original_method = base.types["EditedBox"].methods.find! { |method| method.name == "val" }
      summary = Marmennill::Lightweight::Summary.new
      summary_type = Marmennill::Lightweight::SummaryType.new("EditedBox")
      summary_type.methods << original_method.copy_with(return_type: "Int32")
      summary.types["EditedBox"] = summary_type
      workspace.install_indexes_for_test(project, base, summary)

      change = ->(contents : String, version : Int32) {
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: version),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: contents)],
        ))
      }
      hover_for = ->(contents : String) {
        line = contents.lines(chomp: false).index! { |entry| entry.includes?("box_value") && !entry.includes?("=") }
        workspace.hover(server, uri, LSP::Position.new(line: line, character: 2)).not_nil!.contents.as(LSP::MarkupContent).value
      }
      definition_line = ->(contents : String) {
        lines = contents.lines(chomp: false)
        line = lines.index! { |entry| entry.includes?("EditedBox.new.val") }
        locations = workspace.definitions(server, uri, LSP::Position.new(line: line, character: lines[line].rindex("val").not_nil! + 1)).as(Array(LSP::Location))
        locations.map(&.range.start.line).should eq([lines.index! { |entry| entry.includes?("def val") }])
      }

      change.call(edited, 2)
      hover_for.call(edited).should contain("Bool")
      definition_line.call(edited)

      change.call(source, 3)
      hover_for.call(source).should contain("Int32")
      definition_line.call(source)

      change.call(edited, 4)
      hover_for.call(edited).should contain("Bool")
      workspace.close_document(server, LSP::DidCloseTextDocumentParams.new(text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s)))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: uri.to_s, language_id: "crystal", version: 5, text: source),
      ))
      hover_for.call(source).should contain("Int32")
      definition_line.call(source)
    end
  end

  it "applies an unsaved dependency edit to hover and definitions in an open sibling" do
    main_source = <<-CRYSTAL
      require "./box"

      box = CrossBox.new
      box.val
    CRYSTAL
    box_source = <<-CRYSTAL
      class CrossBox
        def val
          1_i32
        end
      end
    CRYSTAL
    edited_box = <<-CRYSTAL
      class CrossBox
        def label
          "box"
        end

        def val
          true
        end
      end
    CRYSTAL

    with_workspace_document(main_source) do |server, workspace, main_uri|
      box_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(main_uri)), "box.cr")
      File.write(box_path, box_source)
      box_uri = Marmennill::Utils.parse_file_uri(box_path)
      project = workspace.projects.first
      box_index = Marmennill::Lightweight::Index.from_source(box_source, box_path).not_nil!
      main_index = Marmennill::Lightweight::Index.from_source(main_source, Marmennill::Utils.uri_to_path(main_uri)).not_nil!
      base = Marmennill::Lightweight::Index.merge([box_index, main_index])
      original_method = box_index.types["CrossBox"].methods.find! { |method| method.name == "val" }
      summary = Marmennill::Lightweight::Summary.new
      summary_type = Marmennill::Lightweight::SummaryType.new("CrossBox")
      summary_type.methods << original_method.copy_with(return_type: "Int32")
      summary.types["CrossBox"] = summary_type
      workspace.install_indexes_for_test(project, base, summary)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: box_uri.to_s, language_id: "crystal", version: 1, text: box_source),
      ))

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: box_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: edited_box)],
      ))

      hover = workspace.hover(server, main_uri, LSP::Position.new(line: 3, character: 6)).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("Bool")
      locations = workspace.definitions(server, main_uri, LSP::Position.new(line: 3, character: 6)).as(Array(LSP::Location))
      locations.map(&.range.start.line).should eq([edited_box.lines(chomp: false).index! { |line| line.includes?("def val") }])
    end
  end

  it "keeps inherited methods specialized for sibling buffers after an unsaved edit" do
    main = <<-CRYSTAL
      require "./sibling"

      class StoredValue(T)
        def echo(value : T) : T
          value
        end
      end

      class WrappedValue(T) < StoredValue(T)
      end

      value = WrappedValue(String).new.echo("text")
      value.upcase
      CRYSTAL
    sibling = <<-CRYSTAL
      value = WrappedValue(Int32).new.echo(42)
      value.abs
      CRYSTAL

    with_workspace_document(main) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "sibling.cr")
      File.write(path, sibling)
      sibling_uri = Marmennill::Utils.parse_file_uri(path)
      open_diagnostics_document(server, workspace, sibling_uri.to_s, sibling)
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)
      project.lightweight_index.should_not be_nil

      sibling_call = LSP::Position.new(line: 0, character: sibling.lines.first.index!("echo"))
      main_dot = LSP::Position.new(line: main.lines.size - 1, character: "value.".size)
      sibling_dot = LSP::Position.new(line: 1, character: "value.".size)
      labels = ->(file : URI, position : LSP::Position) {
        workspace.completion(server, file, position, ".").not_nil!.items.compact_map(&.insert_text)
      }

      labels.call(sibling_uri, sibling_dot).should contain("abs")
      original = labels.call(uri, main_dot)
      original.should contain("upcase")

      edited = sibling.sub("Int32", "Bool").sub("42", "true").sub("value.abs", "value.to_s")
      change_diagnostics_document(server, workspace, sibling_uri.to_s, edited, 2)
      updated_call = LSP::Position.new(line: 0, character: edited.lines.first.index!("echo"))
      hover = workspace.hover(server, sibling_uri, updated_call).not_nil!.contents.as(LSP::MarkupContent)
      hover.value.should contain("Bool")
      labels.call(sibling_uri, sibling_dot).should_not contain("abs")
      labels.call(uri, main_dot).should eq(original)

      change_diagnostics_document(server, workspace, sibling_uri.to_s, sibling, 3)
      hover = workspace.hover(server, sibling_uri, sibling_call).not_nil!.contents.as(LSP::MarkupContent)
      hover.value.should contain("Int32")
    end
  end

  it "uses dirty-buffer hover for relative namespace tuple and try chains" do
    source = <<-CRYSTAL
      module Outer
        class Visitor
          def process : Tuple(Array(String), Hash(String, Tuple(String | Nil, Int32 | Nil)))
            {["hello"], {"key" => {nil, 1}}}
          end
        end

        def self.demo
          nodes, context = Visitor.new.process
          nodes.last?.try do |node|
            node.upcase
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("node.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# String\ndef upcase")
    end
  end

  it "uses dirty-buffer hover through is_a? and conditional-assignment helper chains" do
    source = <<-CRYSTAL
      module Outer
        class Location
          def expanded_location : String
            "x"
          end
        end

        class Item
          def location : Outer::Location | Nil
            Outer::Location.new
          end
        end

        class Node
          def target_defs : Array(Outer::Item) | Nil
            [Outer::Item.new]
          end
        end

        def self.demo(node : Outer::Node | String)
          if node.is_a?(Outer::Node)
            if (defs = node.target_defs)
              defs.compact_map do |d|
                d.location.try do |loc|
                  loc.expanded_location.upcase
                end
              end
            end
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("loc.expanded_location.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# String\ndef upcase")
    end
  end

  it "uses dirty-buffer hover inside exception-handler bodies" do
    source = <<-CRYSTAL
      def demo
        reply_channel = Channel(String).new

        begin
          reply_channel.receive.upcase
        rescue error : Exception
          error.message
        ensure
          1
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("reply_channel.receive.upcase") }
      character = lines[line_number].rindex("receive").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# Channel(String)\ndef receive()")
    end
  end

  it "uses dirty-buffer hover inside assigned begin-style value bodies" do
    source = <<-CRYSTAL
      def demo(items : Array(String))
        value = begin
          items.each do |item|
            item.upcase
          end
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)
      result = Marmennill::Analysis.compile(
        server,
        uri,
        lib_path: project.default_lib_path,
        ignore_diagnostics: true,
        wants_doc: true,
        compiler_flags: project.flags,
      )
      result.should_not be_nil
      workspace.publish_compiler_result_for_test(server, project, result.not_nil!)

      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s].not_nil!, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("item.upcase") }
      character = lines[line_number].rindex("upcase").not_nil! + 2
      position = LSP::Position.new(line: line_number, character: character)

      hover = workspace.hover(server, uri, position)
      hover.should_not be_nil
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# String\ndef upcase")
    end
  end

  it "gives non-dependency files lightweight project context" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first?.not_nil!
      workspace.recalculate_dependencies(server, project)

      # A second file inside the project root that the entry point does not
      # require: it must still resolve project types in lightweight queries.
      scratch_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "scratch.cr")
      scratch_uri = Marmennill::Utils.parse_file_uri(scratch_path)
      scratch_document = Marmennill::TextDocument.new(scratch_uri, nil, "greeter = Greeter.new\ngreeter.shout\n")
      workspace.opened_documents[scratch_uri.to_s] = scratch_document

      query = workspace.send_lightweight_query_for_test(scratch_document).should_not be_nil
      query.not_nil!.find_type("Greeter").should_not be_nil
    end
  end

  it "returns an empty list for resolved-but-empty lightweight completions" do
    source = <<-CRYSTAL
      class Greeter
        def demo
          @zzz
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s].not_nil!
      mark_workspace_document_dirty(document, source)

      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("@zzz") }
      character = lines[line_number].size - 1
      position = LSP::Position.new(line: line_number, character: character)

      # The engine resolves the request but finds no matching ivars: the
      # client must get a real (empty) list, not a fallthrough to nil.
      result = workspace.completion(server, uri, position, "@")
      result.should_not be_nil
      result = result.as(LSP::CompletionList)
      result.items.should be_empty
      result.is_incomplete.should be_false
    end
  end

  it "exposes lightweight miss reasons for dirty-buffer interactive requests" do
    # The prelude (stdlib surface) loads asynchronously once in the
    # process: load it deterministically so this spec behaves the same
    # whether it runs first or after the lightweight suite.
    Marmennill::Lightweight::PreludeIndex.ensure_loaded
    until Marmennill::Lightweight::PreludeIndex.get
      sleep 50.milliseconds
    end

    source = <<-CRYSTAL
      def demo(items : Array(String))
        items.unknown_method
      end
    CRYSTAL

    with_workspace_document(source) do |_server, workspace, uri|
      workspace.opened_documents[uri.to_s].not_nil!.update_contents([{source, nil}], version: 1)
      fixed_source = workspace.opened_documents[uri.to_s].not_nil!.contents
      lines = fixed_source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("items.unknown_method") }
      character = lines[line_number].rindex("unknown_method").not_nil! + 2
      completion_context = Marmennill::CompletionContext.detect(lines[line_number], character, ".").not_nil!
      query = workspace.send_lightweight_query_for_test(workspace.opened_documents[uri.to_s].not_nil!).not_nil!

      Marmennill::Lightweight::Hover.diagnose(fixed_source, line_number, character, query).should contain("no lightweight method hover")
      Marmennill::Lightweight::Definitions.diagnose(fixed_source, uri, line_number, character, query).should contain("no lightweight method definitions")
      # With the prelude layered under the project source, `items` (an
      # `Array(String)`) resolves to the full stdlib method list: the
      # completion itself is not a miss, only the unknown method is.
      Marmennill::Lightweight::Completion.diagnose(fixed_source, line_number, completion_context, query).should contain("resolved")
    end
  end

  it "rebuilds lightweight queries when the document changes" do
    source = <<-CRYSTAL
      class Greeter
        def shout : String
          "!"
        end
      end
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      workspace.recalculate_dependencies(server, workspace.projects.first?.not_nil!)

      document = workspace.opened_documents[uri.to_s].not_nil!
      first_query = workspace.send_lightweight_query_for_test(document).not_nil!

      # A second request with the same contents is served from the cache.
      workspace.send_lightweight_query_for_test(document).should be(first_query)

      document.update_contents([{source.sub("def shout", "def shouter"), nil}], version: 1)

      # After the change the query is rebuilt from the new buffer.
      workspace.send_lightweight_query_for_test(document).should_not be(first_query)
    end
  end

  it "rebuilds cached queries when the prelude is published" do
    source = "def demo(value : PreludeProbe)\nend\n"

    with_workspace_document(source) do |_server, workspace, _uri|
      prelude_index = Marmennill::Lightweight::PreludeIndex.snapshot[0]
      Marmennill::Lightweight::PreludeIndex.replace_for_test(nil)
      begin
        document = workspace.opened_documents.values.first
        first_query = workspace.send_lightweight_query_for_test(document).not_nil!
        first_query.find_type("PreludeProbe").should be_nil
        workspace.send_lightweight_query_for_test(document).should be(first_query)

        published = Marmennill::Lightweight::Index.new
        published.types["PreludeProbe"] = Marmennill::Lightweight::TypeInfo.new("PreludeProbe", Marmennill::Lightweight::TypeKind::Class)
        Marmennill::Lightweight::PreludeIndex.replace_for_test(published)

        refreshed_query = workspace.send_lightweight_query_for_test(document).not_nil!
        refreshed_query.should_not be(first_query)
        refreshed_query.find_type("PreludeProbe").should_not be_nil
      ensure
        Marmennill::Lightweight::PreludeIndex.replace_for_test(prelude_index)
      end
    end
  end

  it "refreshes cached queries when saving updates the project source index" do
    source = "def demo\n  1\nend\n"

    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s].not_nil!
      first_query = workspace.send_lightweight_query_for_test(document).not_nil!
      first_query.find_type("SavedProjectType").should be_nil

      extra_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "extra.cr")
      File.write(extra_path, "class SavedProjectType\nend\n")
      workspace.handle_save(
        server,
        LSP::DidSaveTextDocumentParams.new(
          text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s),
        ),
      )

      refreshed_query = workspace.send_lightweight_query_for_test(document).not_nil!
      refreshed_query.should_not be(first_query)
      refreshed_query.find_type("SavedProjectType").should_not be_nil
    end
  end

  it "filters error-tolerant artifacts from the stdlib llvm wrapper" do
    llvm_error = Crystal::TypeException.new(
      "bogus conversion",
      Crystal::Location.new("/home/linuxbrew/.linuxbrew/Cellar/crystal/1.21.0/share/crystal/src/llvm/di_builder.cr", 99, 13),
    )
    user_error = Crystal::TypeException.new(
      "real error",
      Crystal::Location.new("/home/user/project/src/main.cr", 1, 1),
    )

    Marmennill::Analysis.stdlib_llvm_error_for_test?(llvm_error).should be_true
    Marmennill::Analysis.stdlib_llvm_error_for_test?(user_error).should be_false
  end

  it "invalidates the entry on save even when dependency lookup no longer matches" do
    with_workspace_document("class Greeter; def shout : String; \"!\"; end; end") do |server, workspace, uri|
      project = workspace.projects.first
      entry = project.entry_point?.not_nil!
      project.dependencies.should eq(Set{Marmennill::Utils.uri_to_path(entry)})
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = project.snapshot.not_nil!
      workspace.compile_invalidated_for_test?(entry.to_s).should be_false
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)

      # A document can still remember its original project after leaving the closure.
      sibling = URI.parse(uri.to_s.sub("main.cr", "old.cr"))
      File.write(Marmennill::Utils.uri_to_path(sibling), "OLD = 1")
      workspace.opened_documents[sibling.to_s] = Marmennill::TextDocument.new(sibling, project, "OLD = 1")
      project.dependencies.should_not contain(Marmennill::Utils.uri_to_path(sibling))
      workspace.handle_save(server, LSP::DidSaveTextDocumentParams.new(
        text_document: LSP::TextDocumentIdentifier.new(uri: sibling.to_s),
      )).should be_true

      workspace.compile_invalidated_for_test?(entry.to_s).should be_true
      project.snapshot.should be(snapshot)
      workspace.compiled_sites_for_test(uri).should be_nil
    end
  end

  it "keeps dependency discovery across a byte-identical editor resync" do
    source = "puts 42"
    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      queue = workspace.scheduler
      done = Channel(Nil).new
      queue.pause_slot_for_test do
        spawn do
          workspace.recalculate_dependencies(server, project)
          done.send(nil)
        end
        wait_for_workspace_notification { queue.pending_count > 0 }
        change_diagnostics_document(server, workspace, uri.to_s, source, 2)
      end
      done.receive
      snapshot = project.snapshot.not_nil!
      snapshot.generation.mode.top_level?.should be_true
      snapshot.generation.source_digest(Marmennill::Utils.uri_to_path(uri)).should eq(Digest::SHA256.hexdigest(source))
      project.call_diagnostics.should be(snapshot.call_diagnostics)
      workspace.compiled_sites_for_test(uri).should be_nil
      workspace.compile_invalidated_for_test?(uri.to_s).should be_true
    end
  end

  it "accepts identical bytes for a newly discovered dependency without publishing stale diagnostics" do
    with_workspace_document(%(require "./providers/*")) do |server, workspace, uri, output|
      project = workspace.projects.first
      folder = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "providers")
      Dir.mkdir(folder)
      File.write(File.join(folder, "first.cr"), "FIRST = 1")
      workspace.recalculate_dependencies(server, project)
      project.snapshot.not_nil!.generation.mode.top_level?.should be_true

      path = File.join(folder, "second.cr")
      source = "SECOND = 2"
      File.write(path, source)
      key = Marmennill::Utils.path_to_uri(path)
      open_diagnostics_document(server, workspace, key, source)
      project.dependencies.should_not contain(path)
      queue = workspace.scheduler
      reply = Channel(Marmennill::CompileSummary?).new(1)
      queue.pause_slot_for_test do
        spawn { reply.send(workspace.compile(server, uri)) }
        wait_for_workspace_notification { queue.pending_count > 0 }
        change_diagnostics_document(server, workspace, key, source, 2)
      end
      reply.receive.not_nil!.committed.should be_true
      snapshot = project.snapshot.not_nil!
      snapshot.generation.mode.full_semantic?.should be_true
      snapshot.generation.source_digest(path).should eq(Digest::SHA256.hexdigest(source))
      diagnostic_notifications(output, key).should be_empty
    end
  end

  it "reuses a clean publication and rejects a compile invalidated while waiting for the compiler" do
    source = "puts 42"
    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      first = workspace.compile(server, uri).not_nil!
      first.committed.should be_true
      first.outcome.complete_semantic?.should be_true
      snapshot = project.snapshot.not_nil!
      first.snapshot_id.should eq(snapshot.id)
      workspace.compile_invalidated_for_test?(uri.to_s).should be_false
      hit = workspace.compile(server, uri).not_nil!
      hit.should eq(first.copy_with(committed: false))
      project.snapshot.should be(snapshot)

      queue = workspace.scheduler
      reply = Channel(Marmennill::CompileSummary?).new(1)
      queue.pause_slot_for_test do
        spawn { reply.send(workspace.compile(server, uri, ignore_cached_result: true)) }
        wait_for_workspace_notification { queue.pending_count > 0 }
        started = Time.instant
        change_diagnostics_document(server, workspace, uri.to_s, source, 2)
        workspace.compile_invalidated_for_test?(uri.to_s, started).should be_true
        workspace.compile_invalidated_for_test?(uri.to_s, Time.instant).should be_false
      end
      reply.receive.should be_nil
      workspace.compile_invalidated_for_test?(uri.to_s).should be_true
      project.snapshot.should be(snapshot)
      fresh = workspace.compile(server, uri).not_nil!
      fresh.committed.should be_true
      fresh.snapshot_id.should eq(project.snapshot.not_nil!.id)
      fresh.snapshot_id.should_not eq(first.snapshot_id)
      workspace.compile_invalidated_for_test?(uri.to_s).should be_false
    end
  end

  it "keeps the previous snapshot and resolves the saved buffer through an overlay after an edit" do
    source = <<-CRYSTAL
      def demo(message : Message)
        message.params
      end
      class Message
        def params; 42; end
      end
      demo(Message.new)
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = project.snapshot.not_nil!
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      workspace.update_document(
        server,
        LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: uri.to_s, version: 2),
          content_changes: [
            LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(
              range: LSP::Range.new(
                start: LSP::Position.new(line: 1, character: 1),
                end: LSP::Position.new(line: 1, character: 1),
              ),
              text: " ",
            ),
          ],
        ),
      )
      File.write(Marmennill::Utils.uri_to_path(uri), workspace.opened_documents[uri.to_s].contents)
      workspace.handle_save(
        server,
        LSP::DidSaveTextDocumentParams.new(
          text_document: LSP::TextDocumentIdentifier.new(uri: uri.to_s),
        ),
      ).should be_true

      project.snapshot.should be(snapshot)
      workspace.opened_documents[uri.to_s].unsaved?.should be_false
      workspace.compiled_sites_for_test(uri).should be_nil
      snapshot.generation.source_digest(Marmennill::Utils.uri_to_path(uri)).should eq(Digest::SHA256.hexdigest(source))
      lines = source.lines(chomp: false)
      line_number = lines.index! { |line| line.includes?("message.params") }
      character = lines[line_number].rindex("params").not_nil! + 2
      hover = workspace.hover(server, uri, LSP::Position.new(line: line_number, character: character))
      hover.not_nil!.contents.as(LSP::MarkupContent).value.should contain("# Message\ndef params")
    end
  end

  it "accepts identical bytes and rejects a same-mtime rewrite of a closed provider" do
    source = %(require "./message"\nmessage = Message.new\nmessage.params\n)
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "message.cr")
      provider = "class Message; def params; 42; end; end"
      File.write(path, provider)
      workspace.compile(server, uri, wants_doc: true).should_not be_nil
      snapshot = workspace.projects.first.snapshot.not_nil!
      snapshot.generation.source_digest(path).should eq(Digest::SHA256.hexdigest(provider))
      position = LSP::Position.new(line: 2, character: 10)
      workspace.hover(server, uri, position).should_not be_nil

      File.touch(path)
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      mtime = File.info(path).modification_time
      File.write(path, provider.sub("params", "others"))
      File.touch(path, mtime)
      workspace.compiled_sites_for_test(uri).should be_nil
      workspace.hover(server, uri, position).should be_nil
      workspace.compile(server, uri).should be_nil
      workspace.projects.first.snapshot.should be(snapshot)
      workspace.projects.first.compile_fingerprint.not_nil!.outcome.recoverable_source_errors?.should be_true
      File.write(path, provider)
      workspace.compiled_sites_for_test(uri).should be(snapshot.compiled_sites)
      workspace.hover(server, uri, position).should_not be_nil
    end
  end
end

describe Marmennill::Workspace do
  it "completes truncated shorthand and cast-name prefixes in a dirty document" do
    source = "require \"json\"\nparsed = JSON.parse(%({\"tags\":[\"one\"]}))\n"
    with_workspace_document(source) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s]
      ["parsed[\"tags\"].as", "parsed[\"tags\"].as_a.map(&.as"].each_with_index do |line, index|
        mark_workspace_document_dirty(document, source + line + "\n", index + 1)
        result = workspace.completion(server, uri, LSP::Position.new(line: 2, character: line.size), nil)
        result.as(LSP::CompletionList).items.map(&.filter_text).should contain("as_s")
      end
    end
  end
end

describe Marmennill::Workspace do
  it "resolves the complete method name at EOF in an unfinished def" do
    path = File.expand_path("fixtures/inherited_dispatch/greet.cr", __DIR__)
    output = IO::Memory.new
    Process.run("crystal", ["run", path], output: output).success?.should be_true
    output.to_s.chomp.should eq("HELLO")
    source = File.read(path)
    with_workspace_document(source) do |server, workspace, uri|
      unfinished = source.lines.first(2).join("\n")
      mark_workspace_document_dirty(workspace.opened_documents[uri.to_s], unfinished)
      position = LSP::Position.new(line: 1, character: 9)
      locations = workspace.definitions(server, uri, position).as(Array(LSP::Location))
      locations.map { |loc| {File.basename(loc.uri), loc.range.start.line + 1} }.should eq([{"string.cr", 1416}])
      workspace.hover(server, uri, position).not_nil!.contents.as(LSP::MarkupContent).value.should contain("# String\ndef upcase")
    end
  end

  it "drops stale overlay declarations when editing a reopened sibling across cached source_index merges" do
    root = File.join(Dir.tempdir, "marmennill-reopen-edit-#{Random::Secure.hex(8)}")
    src_dir = File.join(root, "src")
    Dir.mkdir_p(src_dir)
    File.write(File.join(root, "shard.yml"), <<-YAML)
      name: reopen_edit
      targets:
        reopen_edit:
          main: src/main.cr
    YAML
    base_path = File.join(src_dir, "base.cr")
    reopen_path = File.join(src_dir, "reopen.cr")
    main_path = File.join(src_dir, "main.cr")

    File.write(base_path, <<-CRYSTAL)
      class Widget
        def base_only : Int32
          1
        end
      end
    CRYSTAL
    File.write(reopen_path, "class Widget\nend\n")
    main_source = <<-CRYSTAL
      require "./reopen"

      def demo
        widget = Widget.new
        widget.
      end
    CRYSTAL
    File.write(main_path, main_source)

    begin
      Marmennill::EnvironmentConfig.run
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)
      reopen_uri = Marmennill::Utils.parse_file_uri(reopen_path)
      project = workspace.projects.first

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: reopen_uri.to_s, language_id: "crystal", version: 1, text: "class Widget\nend\n"),
      ))
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: main_uri.to_s, language_id: "crystal", version: 1, text: main_source),
      ))

      project.source_index.should_not be_nil

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: reopen_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: "class Widget\n  def alpha_only : String\n    \"a\"\n  end\nend\n")],
      ))
      dot_pos = LSP::Position.new(line: 4, character: main_source.lines[4].size)
      first_items = workspace.completion(server, main_uri, dot_pos, nil).as(LSP::CompletionList)
      first_names = first_items.items.map(&.filter_text)
      first_names.should contain("base_only")
      first_names.should contain("alpha_only")

      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: reopen_uri.to_s, version: 3),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: "class Widget\n  def beta_only : Bool\n    true\n  end\nend\n")],
      ))
      second_items = workspace.completion(server, main_uri, dot_pos, nil).as(LSP::CompletionList)
      second_names = second_items.items.map(&.filter_text)
      second_names.should contain("base_only")
      second_names.should contain("beta_only")
      second_names.should_not contain("alpha_only")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "refreshes declared and forwarded block inputs from an edited dependency after publication" do
    fixture = File.read(File.join(__DIR__, "fixtures/yielded_receivers.cr"))
    declarations, caller = fixture.split("class Press < Printer")
    source = "require \"./printer\"\nclass Press < Printer" + caller
    with_workspace_document(source) do |server, workspace, uri|
      path = File.join(File.dirname(Marmennill::Utils.uri_to_path(uri)), "printer.cr")
      File.write(path, declarations)
      provider = Marmennill::Utils.parse_file_uri(path)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: provider.to_s, language_id: "crystal", version: 1, text: declarations),
      ))
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)
      project.lightweight_index.should_not be_nil
      sites = ["      puts tip.mark", "Press.write { |nib| puts nib.mark"].map do |text|
        row = source.lines.index!(&.includes?(text))
        LSP::Position.new(line: row, character: source.lines[row].index!("mark"))
      end
      edited = declarations.sub("Nib, Broad ->", "Broad, Nib ->")
        .sub("yield Nib.new, Broad.new", "yield Broad.new, Nib.new")
        .sub("nib = Nib.new", "nib = Broad.new")
      [{declarations, 5}, {edited, 11}, {declarations, 5}].each_with_index do |(buffer, target), i|
        workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
          text_document: LSP::VersionedTextDocumentIdentifier.new(uri: provider.to_s, version: i + 2),
          content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: buffer)],
        ))
        sites.each do |position|
          locations = workspace.definitions(server, uri, position).as(Array(LSP::Location))
          locations.map { |loc| {loc.uri, loc.range.start.line + 1} }.should eq([{provider.to_s, target}])
        end
      end
    end
  end

  it "completes receiver members inside unfinished interpolations while preserving UTF-16 ranges, prose rejection, and buffer state" do
    base = <<-CRYSTAL
      class BeaconLedger
        def beacon_fingerprint : String
          "fp"
        end
      end

      class DecoyRecord
        def decoy_signal : String
          "no"
        end
      end

      class BeaconFault < Exception
        def fault_code : Int32
          42
        end
      end

      class Coordinator
        def initialize(@ledger : BeaconLedger)
          @label = "😀 \#{@ledger.beacon_fingerprint} tail"
        end

        def capture
          1
        rescue fault : BeaconFault
          log { "Timeout (\#{fault.fault_code})" }
        end
      end
    CRYSTAL

    with_workspace_document(base) do |server, workspace, uri|
      document = workspace.opened_documents[uri.to_s]
      label_row = base.lines.index!(&.includes?("@ledger.beacon_fingerprint"))
      rescue_row = base.lines.index!(&.includes?("fault.fault_code"))

      version = 1
      [
        {label_row, %(    @label = "😀 \#{@ledger.), ".", "beacon_fingerprint", 27, 27},
        {label_row, %(    @label = "😀 \#{@ledger.bea), "a", "beacon_fingerprint", 27, 30},
        {label_row, %(    @label = "😀 \#{@ledger.}"), ".", "beacon_fingerprint", 27, 27},
        {label_row, %(    @label = "😀 \#{@ledger.beacon_fingerprint}"), "a", "beacon_fingerprint", 27, 45},
        {rescue_row, %[    log { "Timeout (\#{fault.], ".", "fault_code", 28, 28},
        {rescue_row, %[    log { "Timeout (\#{fault.fau], "u", "fault_code", 28, 31},
      ].each do |row, edited_line, trigger, expected, start_utf16, end_utf16|
        lines = base.lines
        lines[row] = edited_line
        mutated = lines.join("\n") + "\n"
        version += 1
        mark_workspace_document_dirty(document, mutated, version)

        cursor_char = edited_line.includes?("beacon_fingerprint") ? edited_line.index!("bea") + 3 : edited_line.ends_with?("}\"") ? edited_line.size - 2 : edited_line.size
        pos = LSP::Position.new(line: row, character: Marmennill::PositionUtils.char_to_utf16_index(edited_line, cursor_char))
        result = workspace.completion(server, uri, pos, trigger).as(LSP::CompletionList)
        names = result.items.map(&.insert_text).compact
        names.should contain(expected)
        names.should_not contain("decoy_signal")

        matched = result.items.find { |item| item.insert_text == expected }.not_nil!
        range = matched.text_edit.not_nil!.range
        range.start.line.should eq(row)
        range.start.character.should eq(start_utf16)
        range.end.line.should eq(row)
        range.end.character.should eq(end_utf16)
        document.contents.should eq(mutated)
      end

      version += 1
      mark_workspace_document_dirty(document, base, version)

      orig_label = base.lines[label_row]
      before_interp = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("\#{"))
      after_interp = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("tail") + 2)
      workspace.completion(server, uri, LSP::Position.new(line: label_row, character: before_interp), nil).should be_nil
      workspace.completion(server, uri, LSP::Position.new(line: label_row, character: after_interp), nil).should be_nil

      member_col = Marmennill::PositionUtils.char_to_utf16_index(orig_label, orig_label.index!("beacon_fingerprint") + 2)
      hover = workspace.hover(server, uri, LSP::Position.new(line: label_row, character: member_col)).not_nil!
      hover.contents.as(LSP::MarkupContent).value.should contain("# BeaconLedger\ndef beacon_fingerprint")

      defs = workspace.definitions(server, uri, LSP::Position.new(line: label_row, character: member_col)).as(Array(LSP::Location))
      defs.map { |loc| loc.range.start.line + 1 }.should eq([2])

      [
        %(    @label = "😀   @ledger.bea"),
        %(    @label = "😀 \\\#{@ledger.bea"),
      ].each do |prose_line|
        lines = base.lines
        lines[label_row] = prose_line
        version += 1
        mark_workspace_document_dirty(document, lines.join("\n") + "\n", version)
        pos = LSP::Position.new(line: label_row, character: Marmennill::PositionUtils.char_to_utf16_index(prose_line, prose_line.size - 1))
        workspace.completion(server, uri, pos, "a").should be_nil
      end
    end
  end

  it "shares clean project queries across unmodified documents and refreshes after edits" do
    dir = File.join(Dir.tempdir, "marmennill-shared-query-#{Random::Secure.hex(8)}")
    src_dir = File.join(dir, "src")
    FileUtils.mkdir_p(src_dir)
    File.write(File.join(dir, "shard.yml"), "name: sample\ntargets:\n  sample:\n    main: src/main.cr\n")
    main_path = File.join(src_dir, "main.cr")
    helper_path = File.join(src_dir, "helper.cr")
    main_source = <<-CRYSTAL
      require "./helper"

      class Runner
        def run
          Helper.new.greet
        end
      end
    CRYSTAL
    helper_source = <<-CRYSTAL
      class Helper
        def greet : String
          "hi"
        end
      end
    CRYSTAL
    File.write(main_path, main_source)
    File.write(helper_path, helper_source)

    begin
      server = LSP::Server.new(IO::Memory.new, IO::Memory.new)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(dir))
      main_uri = Marmennill::Utils.parse_file_uri(main_path)
      helper_uri = Marmennill::Utils.parse_file_uri(helper_path)
      project = workspace.projects.first
      workspace.recalculate_dependencies(server, project)

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: main_uri.to_s, language_id: "crystal", version: 1, text: main_source),
      ))
      main_doc = workspace.opened_documents[main_uri.to_s]
      first_query = workspace.send_lightweight_query_for_test(main_doc).not_nil!

      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(uri: helper_uri.to_s, language_id: "crystal", version: 1, text: helper_source),
      ))
      helper_doc = workspace.opened_documents[helper_uri.to_s]
      second_query = workspace.send_lightweight_query_for_test(helper_doc).not_nil!
      second_query.should be(first_query)

      greet_row = main_source.lines.index!(&.includes?("Helper.new.greet"))
      greet_col = main_source.lines[greet_row].index!("greet")
      hover_before = workspace.hover(server, main_uri, LSP::Position.new(line: greet_row, character: greet_col)).not_nil!
      hover_before.contents.as(LSP::MarkupContent).value.should contain("String")

      edited_helper = helper_source.sub("def greet : String", "def greet : Int32").sub("\"hi\"", "42")
      workspace.update_document(server, LSP::DidChangeTextDocumentParams.new(
        text_document: LSP::VersionedTextDocumentIdentifier.new(uri: helper_uri.to_s, version: 2),
        content_changes: [LSP::DidChangeTextDocumentParams::TextDocumentContentChangeEvent.new(range: nil, text: edited_helper)],
      ))

      updated_query = workspace.send_lightweight_query_for_test(main_doc).not_nil!
      updated_query.should_not be(first_query)
      hover_after = workspace.hover(server, main_uri, LSP::Position.new(line: greet_row, character: greet_col)).not_nil!
      hover_after.contents.as(LSP::MarkupContent).value.should contain("Int32")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "completes macro-generated ivars, compiled untyped parameters, and trailing dots before rescue on dirty buffers" do
    source = <<-CRYSTAL
      require "atomic"

      module CounterMacro
        macro counter(name)
          @{{ name.id }}_count = Atomic(UInt64).new(0_u64)
        end
      end

      class Worker
        include CounterMacro
        counter deliver

        def tick(reason)
          @deliver_count.add(1)
          reason.to_s
          begin
            return File.read("/tmp/x").to_i64?
          rescue File::NotFoundError
          end
        end
      end

      Worker.new.tick(:ok)
    CRYSTAL

    with_workspace_document(source) do |server, workspace, uri|
      project = workspace.projects.first
      result = Marmennill::Analysis.compile(server, uri, lib_path: project.default_lib_path, ignore_diagnostics: true).not_nil!
      workspace.publish_compiler_result_for_test(server, project, result)
      document = workspace.opened_documents[uri.to_s]
      version = 1

      ivar_dirty = source.sub("@deliver_count.add(1)", "@deliver_count.")
      version += 1
      mark_workspace_document_dirty(document, ivar_dirty, version)
      ivar_row = ivar_dirty.lines.index!(&.includes?("@deliver_count."))
      ivar_col = ivar_dirty.lines[ivar_row].size
      ivar_list = workspace.completion(server, uri, LSP::Position.new(line: ivar_row, character: ivar_col), nil).not_nil!
      ivar_list.items.map(&.insert_text).should contain("add")

      param_dirty = source.sub("reason.to_s", "reason.")
      version += 1
      mark_workspace_document_dirty(document, param_dirty, version)
      param_row = param_dirty.lines.index!(&.includes?("reason."))
      param_col = param_dirty.lines[param_row].size
      param_list = workspace.completion(server, uri, LSP::Position.new(line: param_row, character: param_col), nil).not_nil!
      param_list.items.map(&.insert_text).should contain("to_s")

      rescue_dirty = source.sub("return File.read(\"/tmp/x\").to_i64?", "return File.read(\"/tmp/x\").")
      version += 1
      mark_workspace_document_dirty(document, rescue_dirty, version)
      rescue_row = rescue_dirty.lines.index!(&.includes?("File.read(\"/tmp/x\")."))
      rescue_col = rescue_dirty.lines[rescue_row].size
      rescue_list = workspace.completion(server, uri, LSP::Position.new(line: rescue_row, character: rescue_col), nil).not_nil!
      rescue_list.items.map(&.insert_text).should contain("to_i64?")
    end
  end

  it "propagates verified call exits, short-block receivers, enum base values, and multi-hop formal witnesses while preserving intentional_unknown" do
    helper_source = <<-CRYSTAL
      enum ReplyCode : UInt16
        NotFound = 404_u16
        Internal = 500_u16
      end

      abstract class AbstractSink
        abstract def settle(tag : UInt64)
        abstract def ambiguous(tag : UInt64)
      end

      class MemorySink < AbstractSink
        def settle(tag : UInt64)
          @last = tag
          nil
        end

        def ambiguous(tag : UInt64)
          external_unknown(tag)
        end
      end

      struct RawSample
        getter ticks : Int64

        def initialize(@ticks : Int64)
        end
      end

      struct SampleUsage
        getter span : Int64

        def initialize(raw)
          @span = RawSample.scale(raw.ticks)
        end
      end

      struct RawSample
        def self.scale(ticks)
          ticks * 1000_i64
        end
      end

      class EntryItem
        getter label : String
        property limit : Int64?

        def initialize(@label : String, @active : Bool = true)
        end

        def active? : Bool
          @active
        end
      end

      class VerifiedPipeline
        def initialize(@sink : AbstractSink, @items : Array(EntryItem), @payload : String | Array(String) | Nil)
        end

        def items_list
          case @payload
          in String
            [@payload]
          in Array(String)
            @payload
          in Nil
            nil
          end
        end

        def non_exhaustive_tag(input : Int32 | String)
          case input
          when Int32
            "num"
          end
        end

        def close_with_ensure(code : ReplyCode)
          case code
          in ReplyCode::NotFound
            @closed = true
          in ReplyCode::Internal
            @closed = false
          end
          nil
        ensure
          @cleaned = true
        end

        def check_code(code : ReplyCode) : Bool
          case code
          in .not_found?
            true
          in .internal?
            false
          end
        end

        def run_entry(entry : EntryItem)
          step_one(entry)
        end

        private def step_one(entry)
          label = entry.label
          step_two(label)
        end

        private def step_two(label)
          step_three(label)
        end

        private def step_three(text)
          text.rindex(':')
        end

        def orphan_untyped(mystery)
          mystery
        end

        def settle_sink
          @sink.settle(1_u64)
          @sink.ambiguous(1_u64)
        end
      end
    CRYSTAL

    main_source = <<-CRYSTAL
      require "./verified_helper"

      raw = RawSample.new(5_i64)
      usage = SampleUsage.new(raw)
      item = EntryItem.new("alpha:1")
      item.limit = "12".to_i64?
      pipe = VerifiedPipeline.new(MemorySink.new, [item], "aud")
      list = pipe.items_list
      if list
        has_aud = list.includes?("aud")
      end
      choice = [1, "str"].first
      maybe_tag = pipe.non_exhaustive_tag(choice)
      pipe.close_with_ensure(ReplyCode::NotFound)
      sink : AbstractSink = MemorySink.new
      sink.settle(1_u64)
      sink.ambiguous(1_u64)
      items = [item]
      picked = items.find(&.active?).try(&.label.split(":"))
      code = ReplyCode::NotFound
      raw_code = code.value
      prefix = 16_u8
      quotient = prefix // 8
      bytes_len = sizeof(Int32) + 4
      left = [1]
      right = ["two"]
      combined = left + right
    CRYSTAL

    with_workspace_document(main_source) do |server, workspace, main_uri|
      helper_path = File.join(File.dirname(Marmennill::Utils.uri_to_path(main_uri)), "verified_helper.cr")
      helper_uri = Marmennill::Utils.parse_file_uri(helper_path)
      File.write(helper_path, helper_source)
      workspace.open_document(LSP::DidOpenTextDocumentParams.new(
        text_document: LSP::TextDocumentItem.new(
          uri: helper_uri.to_s,
          language_id: "crystal",
          version: 1,
          text: helper_source,
        ),
      ))

      hover_line = ->(u : URI, src : String, needle : String, token : String) do
        row = src.lines.index!(&.includes?(needle))
        col = src.lines[row].index!(token)
        workspace.hover(server, u, LSP::Position.new(line: row, character: col)).try(&.contents.as(LSP::MarkupContent).value.split("```")[1].lines.skip(1).join("\n"))
      end

      tdef_lines = ->(u : URI, src : String, needle : String, token : String) do
        row = src.lines.index!(&.includes?(needle))
        col = src.lines[row].index!(token)
        locs = workspace.type_definitions(server, u, LSP::Position.new(line: row, character: col)).as(Array(LSP::Location))
        locs.map { |loc| File.basename(Marmennill::Utils.uri_to_path(loc.uri)) }.uniq.sort
      end

      hover_line.call(helper_uri, helper_source, "text.rindex(':')", "text").should eq("text : String")
      hover_line.call(helper_uri, helper_source, "ticks * 1000_i64", "ticks").should eq("ticks : Int64")
      hover_line.call(helper_uri, helper_source, "in .not_found?", "not_found?").not_nil!.should contain(": Bool")
      hover_line.call(helper_uri, helper_source, "def orphan_untyped(mystery)", "mystery").should be_nil

      hover_line.call(main_uri, main_source, "item.limit =", "limit").not_nil!.should contain(": Int64 | Nil")
      hover_line.call(main_uri, main_source, "has_aud = list.includes?", "includes?").not_nil!.should contain(": Bool")
      hover_line.call(main_uri, main_source, "maybe_tag = pipe.non_exhaustive_tag", "maybe_tag").should eq("maybe_tag : String | Nil")
      hover_line.call(main_uri, main_source, "pipe.close_with_ensure", "close_with_ensure").not_nil!.should contain(": Nil")
      hover_line.call(helper_uri, helper_source, "@sink.settle(1_u64)", "settle").should eq("# AbstractSink\ndef settle(tag : UInt64) : Nil")
      hover_line.call(helper_uri, helper_source, "@sink.ambiguous(1_u64)", "ambiguous").should eq("# AbstractSink\ndef ambiguous(tag : UInt64)")
      hover_line.call(main_uri, main_source, "picked = items.find(&.active?)", "active?").not_nil!.should contain(": Bool")
      hover_line.call(main_uri, main_source, "picked = items.find(&.active?)", "picked").should eq("picked : Array(String) | Nil")
      hover_line.call(main_uri, main_source, "raw_code = code.value", "raw_code").should eq("raw_code : UInt16")
      hover_line.call(main_uri, main_source, "bytes_len = sizeof(Int32) + 4", "bytes_len").should eq("bytes_len : Int32")
      hover_line.call(main_uri, main_source, "combined = left + right", "+").not_nil!.should contain(": Array(Int32 | String)")

      tdef_lines.call(main_uri, main_source, "raw_code = code.value", "value").should contain("int.cr")
      tdef_lines.call(main_uri, main_source, "quotient = prefix // 8", "//").should contain("int.cr")
      tdef_lines.call(main_uri, main_source, "bytes_len = sizeof(Int32) + 4", "+").should contain("int.cr")
    end
  end

  it "routes sibling-target src files through project diagnostics instead of standalone compiles" do
    root = File.tempname("marmennill-multitarget-")
    main_path = File.join(root, "src", "app.cr")
    helper_path = File.join(root, "src", "helper.cr")
    cli_path = File.join(root, "src", "appctl", "cli.cr")
    Dir.mkdir_p(File.dirname(cli_path))
    File.write(File.join(root, "shard.yml"), "name: app\ntargets:\n  app:\n    main: src/app.cr\n  appctl:\n    main: src/appctl/cli.cr\n")
    File.write(helper_path, "class Helper\nend\n")
    File.write(main_path, "require \"./helper\"\nHelper.new\n")
    cli_source = "class CLI\n  def run\n    1\n  end\nend\n"
    File.write(cli_path, cli_source)
    begin
      Marmennill::EnvironmentConfig.run
      output = IO::Memory.new
      server = LSP::Server.new(IO::Memory.new, output)
      workspace = Marmennill::Workspace.new(server, Marmennill::Utils.path_to_uri(root))
      workspace.recalculate_dependencies(server, workspace.projects.first)
      workspace.projects.first.dependencies.size.should be > 1

      cli_uri = Marmennill::Utils.path_to_uri(cli_path)
      open_diagnostics_document(server, workspace, cli_uri, cli_source)
      change_diagnostics_document(server, workspace, cli_uri, "class CLI\n  def run\n    1.missing_call_target\n  end\nend\n", 2)
      reports = diagnostic_reports(output, cli_uri)
      reports.should_not be_empty
      reports.last.any?(&.message.includes?("missing_call_target")).should be_true
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

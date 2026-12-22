require "./session"
require "./position"
require "./inspect"

module Marmennill::Mcp
  # Per-call source lines keep location rendering consistent without keeping
  # another buffer cache alive across calls.
  class Tools
    @lines = {} of String => Array(String)

    def initialize(@session : Session)
    end

    private def workspace
      @session.workspace
    end

    private def lsp
      @session.lsp
    end

    def call(name : String, args : Params, &)
      @lines.clear
      document = @session.sync(args["file"]?.try(&.as_s))
      if document
        @lines[document.path] = document.contents.lines
      end

      diagnostics = name == "crystal_diagnostics"
      wait = args["wait_for_compile"]?.try(&.as_bool)
      wait = diagnostics if wait.nil?
      @session.check_compiler_inputs if wait || diagnostics || name == "crystal_project_status"
      if wait
        timeout = args["timeout_ms"]?.try(&.as_i) || (diagnostics ? 45000 : 30000)
        deadline = Time.instant + timeout.clamp(100, 120000).milliseconds
        while workspace.analysis_pending? || workspace.saves_pending?
          remaining = deadline - Time.instant
          break if remaining <= Time::Span.zero || yield
          sleep Math.min(remaining, 10.milliseconds)
        end
      else
        workspace.await_startup_restore(document.try(&.uri))
      end
      limit = (args["limit"]?.try(&.as_i) || (name == "crystal_references" ? 50 : 100)).clamp(1, 500)
      text = case name
             when "crystal_project_status"
               project_status
             when "crystal_diagnostics"
               analysis = freshness(document)
               source = analysis == :up_to_date ? :compiled_snapshot : :lightweight_fallback
               notices = workspace.projects.compact_map do |project|
                 if issue = project.snapshot_status.last_failure
                   "Diagnostics may be incomplete for #{project.root_path}. Full analysis failed: #{issue.description}\n"
                 end
               end
               notices.join + header(source, analysis) + diagnostic_text(document, analysis)
             when "crystal_symbols"
               symbols(document, args["query"]?.try(&.as_s) || "", limit)
             else
               read(name, args, document.not_nil!, limit)
             end
      if wait && workspace.saves_pending?
        text += "\nCache save: pending (wait timed out)."
      end
      result(text)
    rescue ex : ToolError | LSP::Exception | File::Error
      result(ex.message || "Unable to complete tool call.", true)
    end

    private def read(name, args, doc, limit)
      # A background publication can expire the read view mid-query.
      # Retry once against the new snapshot with the same disk buffers.
      pos = resolve_position(doc, args) unless name == "crystal_inspect_range"
      2.times do |attempt|
        @read = Lightweight::ReadProvenance.new
        text = if !pos
                 inspect_range(doc, args)
               else
                 case name
                 when "crystal_hover"
                   hover(doc, pos)
                 when "crystal_definition"
                   definitions(doc, pos, args["kind"]? == "type_definition")
                 when "crystal_references"
                   references(doc, pos, args["include_declaration"]? != false, limit)
                 when "crystal_rename_preview"
                   return rename(doc, pos, args["new_name"].as_s)
                 else
                   raise InvalidParams.new("Unknown tool '#{name}'")
                 end
               end
        return header(@read.source, freshness(doc, @read)) + text
      rescue ex : LSP::Exception
        raise ex unless attempt == 0 && ex.code.request_cancelled?
      end
      raise ToolError.new("Read view expired")
    end

    @read = Lightweight::ReadProvenance.new

    private def freshness(doc, read = nil)
      return :restricted unless workspace.compile_enabled?
      projects = workspace.projects
      if doc
        project = doc.project? || Project.best_fit_for_file(projects, doc.uri, require_dependency: false)
        projects = [project] if project
      end
      return :unavailable if projects.any?(&.snapshot_status.last_failure)
      return :warm_stale if read.try(&.stale?) || projects.any?(&.warm_stale?)
      return :refreshing if projects.any? { |project| workspace.refresh_pending?(project) }
      return :library if projects.any?(&.library_mode?)
      return :unavailable if projects.empty? || projects.any? { |item| !item.compile_fingerprint }
      :up_to_date
    end

    private def header(source, analysis)
      "[source: #{source} · analysis: #{analysis}]\n"
    end

    private def result(text, failed = false)
      {content: [{type: "text", text: text}], isError: failed}
    end

    private def relative(path)
      path.lchop(Utils.directory_prefix(@session.root)).gsub('\\', '/')
    end

    private def lines(path)
      @lines[path] ||= File.read_lines(path)
    rescue File::Error
      [] of String
    end

    private def position(doc, line, column)
      rows = lines(doc.path)
      unless line > 0 && (source = rows[line - 1]?)
        raise ToolError.new("Line #{line} out of range in #{relative(doc.path)} (#{rows.size} lines).")
      end
      unless 1 <= column <= source.size + 1
        raise ToolError.new("Column #{column} out of range on line #{line} (1..#{source.size + 1}).")
      end
      LSP::Position.new(line: line - 1, character: PositionUtils.char_to_utf16_index(source, column - 1))
    end

    private def location(path, pos)
      source = lines(path)[pos.line]?
      column = source ? PositionUtils.utf16_to_char_index(source, pos.character) : pos.character
      "#{relative(path)}:#{pos.line + 1}:#{column + 1}"
    end

    private def project_status
      reports = workspace.current_diagnostics.values.flatten
      errors = reports.count { |report| report.severity == 1 }
      warnings = reports.count { |report| report.severity == 2 }
      rows = ["Workspace: #{@session.root}"]
      rows << "Restricted mode: compilation disabled (--no-compile)." unless workspace.compile_enabled?
      workspace.projects.each do |project|
        config = project.configuration
        snapshot = project.snapshot
        status = project.snapshot_status
        state = if !workspace.compile_enabled?
                  "restricted"
                elsif status.last_failure
                  "degraded"
                elsif project.warm_stale?
                  "warm_stale"
                elsif workspace.refresh_pending?(project)
                  "analyzing"
                elsif project.library_mode?
                  "library"
                elsif snapshot && snapshot.generation.epoch == project.epoch && snapshot.generation.mode.full_semantic? && project.compile_fingerprint.try(&.outcome.complete_semantic?)
                  "ready"
                else
                  "degraded"
                end
        manifest = File.join(project.root_path, "shard.yml")
        rows << "Project: #{File.file?(manifest) ? relative(manifest) : "no shard.yml"} (#{state})"
        targets = config.secondary_targets.map { |key, path| "#{key} (#{path})" }
        entry = config.entry_point.try { |uri| relative(Utils.uri_to_path(uri)) }
        rows << "Targets: #{targets.join(", ").presence || "none"} | Main: #{entry || "none"}"
        rows << "Flags: #{config.flags.map { |flag| "-D#{flag}" }.join(" ").presence || "none"}"
        rows << "Snapshot: #{snapshot.try(&.id) || "none"} | Epoch: #{project.epoch} | Indexed files: #{snapshot.try(&.dependencies.size) || 0}"
        rows.concat(status.rows(config.limits))
      end
      rows << "Diagnostics: #{count_label(errors, "error")}, #{count_label(warnings, "warning")}"
      rows.join('\n')
    end

    private def count_label(count, label)
      "#{count} #{label}#{count == 1 ? "" : "s"}"
    end

    private def diagnostic_text(document, analysis)
      rows = [] of String
      @session.diagnostics(document).each do |uri, reports|
        path = Utils.uri_to_path(uri)
        next if document && document.path != path
        reports.each do |report|
          severity = LSP::DiagnosticSeverity.from_value?(report.severity || 1).to_s.downcase
          rows << "#{location(path, report.range.start)} [#{severity}] #{report.message.strip}"
        end
      end
      rows.unshift("Analysis in progress. Diagnostics may be incomplete.") if analysis == :refreshing || (analysis == :warm_stale && workspace.analysis_pending?)
      rows.empty? ? "No diagnostics (0 errors, 0 warnings)." : rows.join('\n')
    end

    private def hover(doc, pos)
      line = lines(doc.path)[pos.line]
      if span = Lightweight::Resolver.token_span(line, pos.character)
        token = line[span[0]...span[1]]
      end
      context = "#{location(doc.path, pos)}: #{line.strip}"
      if info = workspace.hover(lsp, doc.uri, pos, provenance: @read)
        content = case value = info.contents
                  when LSP::MarkupContent
                    value.value
                  when String
                    value
                  when Array
                    value.join("\n") { |item| item.is_a?(String) ? item : item[:value] }
                  else
                    value[:value]
                  end
        "#{context}\n#{content.strip}"
      else
        "#{context}\nNo hover information for #{token || "this position"}."
      end
    end

    private def definitions(doc, pos, type)
      targets = if type
                  workspace.type_definitions(lsp, doc.uri, pos, provenance: @read)
                else
                  workspace.definitions(lsp, doc.uri, pos, provenance: @read).as?(Array(LSP::Location))
                end
      return "No definition found at #{location(doc.path, pos)}." unless targets && !targets.empty?
      targets.map do |target|
        path = Utils.uri_to_path(target.uri)
        start = target.range.start
        source = lines(path)
        first = (start.line - 2).clamp(0, Math.max(source.size - 5, 0))
        rows = [location(path, start)]
        source[first, Math.min(5, source.size)].each_with_index do |line, i|
          rows << "#{first + i + 1} | #{line}"
        end
        rows.join('\n')
      end.join("\n\n")
    end

    private def references(doc, pos, include_declaration, limit)
      targets = workspace.references(lsp, doc.uri, pos, include_declaration: include_declaration, provenance: @read)
        .uniq { |target| {target.uri, target.range.start.line, target.range.start.character} }
      rows = [count_label(targets.size, "reference")]
      rows[0] += " (showing #{limit})" if limit < targets.size
      targets.first(limit).each do |target|
        path = Utils.uri_to_path(target.uri)
        start = target.range.start
        rows << "#{location(path, start)}: #{lines(path)[start.line]?.try(&.strip)}"
      end
      rows.join('\n')
    end

    private def symbols(document, query, limit)
      rows = [] of String
      if document
        if items = workspace.document_symbols(lsp, document.uri)
          outline(items, query.downcase, limit, rows, 0)
        end
      else
        workspace.workspace_symbols(query).first(limit).each do |item|
          path = Utils.uri_to_path(item.location.uri)
          name = [item.container_name, item.name].compact.join("::")
          rows << "#{location(path, item.location.range.start)} #{item.kind} #{name}"
        end
      end
      rows.empty? ? "No matching symbols." : rows.join('\n')
    end

    private def outline(items, query, limit, rows, depth) : Nil
      items.each do |item|
        break if rows.size == limit
        if item.name.downcase.includes?(query)
          range = item.range
          rows << "#{"  " * depth}#{item.kind} #{item.name} (#{range.start.line + 1}-#{range.end.line + 1})"
        end
        item.children.try { |children| outline(children, query, limit, rows, depth + 1) }
      end
    end

    private def rename(doc, pos, new_name)
      prepared = workspace.rename(doc.uri, pos).as?(LSP::PrepareRenameResult)
      # A failed preparation returns nil. Rename supplies the precise refusal.
      edit = workspace.rename(doc.uri, pos, new_name).as?(LSP::WorkspaceEdit)
      raise ToolError.new("Cannot prepare rename at #{location(doc.path, pos)}.") unless prepared && edit
      rows = ["Rename #{prepared.placeholder} to #{new_name} (preview only)"]
      edit.changes.each do |uri, changes|
        path = Utils.uri_to_path(uri)
        rows << "--- #{relative(path)}" << "+++ #{relative(path)}"
        changes.group_by(&.range.start.line).to_a.sort_by(&.[0]).each do |row, edits|
          before = lines(path)[row]
          after = before
          edits.sort_by(&.range.start.character).reverse_each do |change|
            range = change.range
            first = PositionUtils.utf16_to_char_index(before, range.start.character)
            last = PositionUtils.utf16_to_char_index(before, range.end.character)
            after = after[...first] + change.new_text + after[last..]
          end
          rows << "@@ -#{row + 1} +#{row + 1} @@" << "-#{before}" << "+#{after}"
        end
      end
      rows.join('\n')
    end
  end
end

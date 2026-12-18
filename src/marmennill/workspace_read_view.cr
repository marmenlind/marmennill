require "./lightweight/dirty_snapshot_reuse"

class Marmennill::Workspace
  @dirty_reuse = Lightweight::DirtySnapshotReuse.new

  private def buffer_stamps_locked
    @opened_documents.values.map { |doc| Lightweight::BufferStamp.capture(doc) }.sort_by! { |s| {s.path, s.open_token} }
  end

  private def with_read_view(uri, operation, provenance = nil, *, cancelled : (-> Bool)? = nil, &)
    document, stamps = @documents_mutex.synchronize do
      doc = @opened_documents[uri.to_s]? || return
      {doc, buffer_stamps_locked}
    end
    project = document.project? || project_for_file(uri, require_dependency: false)
    epoch = project.try(&.epoch)
    snapshot = project.try(&.snapshot)
    attempt = 0
    loop do
      started = Time.instant
      view = Lightweight::ReadView.new(operation, snapshot.try(&.id), epoch, stamps)
      view.provenance = provenance
      view.veto(:ambiguous_path) if stamps.uniq(&.path).size != stamps.size
      state = request_state(document, project, snapshot, view: view)
      prepared = Time.instant
      result = yield document, state, view
      current_stamps, current_epoch, current_snapshot = @documents_mutex.synchronize do
        {buffer_stamps_locked, project.try(&.epoch), project.try(&.snapshot)}
      end
      current_snapshot_id = current_snapshot.try(&.id)
      inputs_unchanged = current_stamps == view.stamps && current_epoch == view.epoch
      unless inputs_unchanged && current_snapshot_id == view.snapshot_id
        view.veto(:expired)
        if attempt == 0 && inputs_unchanged
          raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Request cancelled") if cancelled.try(&.call)
          if provenance
            provenance.source = :lightweight_fallback
            provenance.stale = false
          end
          snapshot = current_snapshot
          attempt += 1
          next
        end
        raise LSP::Exception.new(code: LSP::ErrorCodes::RequestCancelled, message: "Read view expired")
      end
      if provenance
        provenance.source = view.dirty? ? :dirty_snapshot_reused : :compiled_snapshot if view.hits > 0 && !provenance.seeded?
        provenance.stale = view.vetoes.any? { |reason| reason.in?(:disk, :epoch, :inputs, :macro_input, :require_closure) }
      end
      return result
    ensure
      if view && prepared && started
        LSP::Log.debug do
          "[read-view] op=#{operation} snapshot=#{view.snapshot_id} epoch=#{view.epoch} version=#{document.try(&.version?)} " \
          "class=#{view.classification} reason=#{view.reason || (view.hits > 0 ? :site : :no_anchor)} vetoes=#{view.vetoes.join(',')} sites=#{view.hits} " \
          "proof_us=#{view.proof_us} prepare_us=#{(prepared - started).total_microseconds.to_i64} read_us=#{(Time.instant - prepared).total_microseconds.to_i64}"
        end
      end
    end
  end

  # Used only by read operations. Other features require the entire
  # original generation and never receive a projected site or an old graph.
  private def certify_read(view, project, snap, changes)
    if changes.empty?
      view.authorize(snap)
      return
    end
    view.mark_dirty
    mode = ENV["MARMENNILL_DIRTY_REUSE"]?
    return view.veto(:disabled) if mode == "off"
    fingerprint = project.compile_fingerprint
    if project.warm_stale? || !fingerprint || !fingerprint.outcome.complete_semantic? || fingerprint.has_reflective_macros
      view.veto(:opaque_macro)
      return unless mode == "shadow"
    end
    started = Time.instant
    changes.each do |doc|
      if fingerprint && fingerprint.macro_read_files.includes?(doc.path)
        view.veto(:opaque_macro)
        next unless mode == "shadow"
      end
      stamp = view.stamps.find { |s| s.open_token == doc.open_token }
      unless stamp && stamp == Lightweight::BufferStamp.capture(doc)
        view.veto(:expired)
        next
      end
      line_reflected = fingerprint ? fingerprint.macro_line_files.includes?(doc.path) : true
      proof = @dirty_reuse.classify(snap, doc, stamp, verified_macros: !line_reflected)
      if fingerprint && (map = proof.map || proof.seed.try(&.map))
        if (proof.local_edit && fingerprint.macro_body_files.includes?(doc.path)) ||
           (!proof.changed_docs.empty? && fingerprint.macro_doc_files.includes?(doc.path)) ||
           (line_reflected && !map.zero_shift?)
          view.veto(:opaque_macro)
          next unless mode == "shadow"
        end
      end
      if changes.size == 1 && view.vetoes.empty? && mode != "shadow" && ENV["MARMENNILL_BODY_SEED_READER"]? != "off"
        view.seed_alignment = proof.seed
      end
      view.include_proof(doc.path, proof)
    end
    view.proof_us = (Time.instant - started).total_microseconds.to_i64
    view.veto(:shadow) if mode == "shadow"
    view.authorize(snap)
  end

  # Capture one publication and check the actual inputs before looking up
  # either sites or shared queries. A closed provider may change without a
  # notification (even with identical size and mtime).
  private record RequestState, project : Project?, snapshot : Lightweight::ProjectSnapshot?,
    compiled : Bool, external : Hash(String, String), view : Lightweight::ReadView? do
    def seed
      view.try(&.seed_alignment)
    end

    def sites
      snapshot.try(&.compiled_sites) if compiled
    end
  end

  private def request_state(document, project = document.project? || project_for_file(document.uri, require_dependency: false),
                            snap = project.try(&.snapshot), *, view : Lightweight::ReadView? = nil) : RequestState
    external = {} of String => String
    compiled = false
    macro_change = false
    if project && snap && snap.generation.mode.full_semantic?
      # Only read views certify dirty buffers. Other callers still need the
      # full disk closure to match, even for an open file.
      if view
        overlays = @documents_mutex.synchronize do
          @opened_documents.values.select(&.unsaved?).to_h { |doc| {doc.path, doc.content_sha256} }
        end
        project.compile_fingerprint.try(&.macro_read_files.each { |file| overlays.delete(file) })
      end
      valid = project.editor_snapshot?(snap, external, overlays: overlays) { true }
      if !valid
        view.try(&.veto(!external.empty? ? :disk : (snap.generation.epoch != project.epoch ? :epoch : :inputs)))
      elsif project.library_mode?
        view.try(&.veto(:library))
      elsif !snap.includes?(document.path)
        view.try(&.veto(:outside_closure))
      elsif @diagnostic_store.has_syntax?(diagnostic_key(document.uri.to_s, document.uri))
        view.try(&.veto(:syntax))
      else
        changes = changed_dependencies(project, snap, include_macro_inputs: true)
        if view
          open = @documents_mutex.synchronize { @opened_documents.values.select(&.unsaved?) }
          open.each do |doc|
            if project.macro_presence_input?(doc.path) || (!snap.includes?(doc.path) && snap.generation.source_digest(doc.path))
              macro_change = true
              view.veto(:macro_input)
            elsif !snap.includes?(doc.path) && snap.additional_input?(doc.path)
              external[doc.path] = doc.contents
              view.veto(:require_closure)
            end
          end
          certify_read(view, project, snap, changes)
        end
        compiled = changes.empty? && !changed_dependency?(document, snap) && (!view || view.eligible?)
      end
    else
      view.try(&.veto(:snapshot))
    end
    unless external.empty?
      # A watcher echo can arrive before the editor decides to reload a
      # clean buffer. Keep its open text authoritative for other consumers.
      @documents_mutex.synchronize do
        @opened_documents.each_value do |opened|
          external[opened.path] = opened.contents if external.has_key?(opened.path)
        end
      end
    end
    # Even fallback queries must not reuse a macro-generated signature or
    # summary after its inputs change.
    if project && (inputs = project.compile_fingerprint)
      macro_change ||= external.any? { |path, _| inputs.macro_read_files.includes?(path) }
    end
    if macro_change || (!valid && project && snap && (!project.macro_inputs_match?(snap) || snap.changed_inputs(nil, macro_only: true)))
      snap = nil
    end
    RequestState.new(project, snap, compiled, external, view)
  end

  # The whole range, including its hints and call targets, belongs to one
  # checked publication. Avoid validating the disk closure once per token.
  def with_inspection(uri, range, ast, provenance, &)
    with_read_view(uri, :inspect, provenance) do |doc, state, view|
      query = request_query(doc, state, parsed_ast: ast)
      filename = body_filename(uri, query, state) if query
      context = Lightweight::InlayHints::Context.new(query, filename, state.sites, state.project.try(&.overlay_state), view)
      hints = @inlay_hints.hints(doc, range) { context }
      yield query, filename, view, hints, state.snapshot
    end
  end
end

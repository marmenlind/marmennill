require "./diagnostics"

module Marmennill
  # Per-URI versioned diagnostic state store (`REQ-DIAG-02`).
  # Keeps saved compiler reports, syntax parser errors, local proved
  # diagnostics, and overlay compiler diagnostics strictly separated so
  # parser repairs restore prior semantic errors and stale compiles never
  # overwrite newer open/edit states.
  class DiagnosticStore
    record DocumentVersion, open_token : UInt64, version : Int32?, unsaved : Bool

    record DispatchSnapshot,
      project_epoch : UInt64,
      entry_point : String?,
      flags : Array(String),
      doc_versions : Hash(String, DocumentVersion),
      id : UInt64 = 0_u64

    class UriLanes
      property provisional_worker : Array(LSP::Diagnostic)? = nil
      property provisional_gen_id : UInt64? = nil
      property saved_compiler : Array(LSP::Diagnostic) = [] of LSP::Diagnostic
      property syntax : Array(LSP::Diagnostic)? = nil
      property local_proved : Array(LSP::Diagnostic) = [] of LSP::Diagnostic
      property? tracking_local : Bool = false
      property overlay_compiler : Array(LSP::Diagnostic)? = nil
      property overlay_token : UInt64? = nil
      property overlay_version : Int32? = nil
    end

    @provisional_uris_by_gen = {} of UInt64 => Set(String)

    def initialize
      @lanes = {} of String => UriLanes
    end

    def clear : Nil
      @lanes.clear
      @provisional_uris_by_gen.clear
    end

    def delete(key : String) : Nil
      if generation = @lanes.delete(key).try(&.provisional_gen_id)
        @provisional_uris_by_gen[generation]?.try(&.delete(key))
      end
    end

    def has_syntax?(key : String) : Bool
      !@lanes[key]?.try(&.syntax).nil?
    end

    def has_local_proved?(key : String) : Bool
      @lanes[key]?.try { |l| !l.local_proved.empty? } || false
    end

    def tracking_local?(key : String) : Bool
      @lanes[key]?.try(&.tracking_local?) || false
    end

    def set_syntax(key : String, diags : Array(LSP::Diagnostic)) : Nil
      lane = ensure_lane(key)
      lane.syntax = diags
    end

    def clear_syntax(key : String) : Bool
      return false unless lane = @lanes[key]?
      return false if lane.syntax.nil?
      lane.syntax = nil
      true
    end

    def set_local_proved(key : String, diags : Array(LSP::Diagnostic), *, track : Bool = false) : Nil
      lane = ensure_lane(key)
      lane.local_proved = diags
      lane.tracking_local = track
      prune_if_empty(key, lane) unless track
    end

    def clear_local_proved(key : String) : Bool
      return false unless lane = @lanes[key]?
      return false if lane.local_proved.empty?
      lane.local_proved = [] of LSP::Diagnostic
      lane.tracking_local = false
      true
    end

    def stage_provisional(gen_id : UInt64, key : String, diags : Array(LSP::Diagnostic)) : Nil
      lane = ensure_lane(key)
      return if (lane.provisional_gen_id || 0_u64) > gen_id
      lane.provisional_gen_id = gen_id
      lane.provisional_worker = diags
      (@provisional_uris_by_gen[gen_id] ||= Set(String).new) << key
    end

    def promote_provisional(gen_id : UInt64) : Set(String)
      finish_provisional(gen_id, promote: true)
    end

    def rollback_provisional(gen_id : UInt64) : Set(String)
      finish_provisional(gen_id, promote: false)
    end

    private def finish_provisional(gen_id, *, promote)
      affected = Set(String).new
      @provisional_uris_by_gen.delete(gen_id).try &.each do |key|
        next unless (lane = @lanes[key]?) && lane.provisional_gen_id == gen_id
        lane.saved_compiler = lane.provisional_worker.not_nil! if promote
        lane.provisional_worker = nil
        lane.provisional_gen_id = nil
        prune_if_empty(key, lane)
        affected << key
      end
      affected
    end

    def set_saved_compiler(key : String, diags : Array(LSP::Diagnostic)) : Nil
      if diags.empty?
        if lane = @lanes[key]?
          lane.saved_compiler = [] of LSP::Diagnostic
          prune_if_empty(key, lane)
        end
      else
        ensure_lane(key).saved_compiler = diags
      end
    end

    def saved_compiler(key : String) : Array(LSP::Diagnostic)
      @lanes[key]?.try(&.saved_compiler) || [] of LSP::Diagnostic
    end

    def delete_saved_compiler(key : String) : Nil
      return unless lane = @lanes[key]?
      lane.saved_compiler = [] of LSP::Diagnostic
      prune_if_empty(key, lane)
    end

    def set_overlay_compiler(key : String, diags : Array(LSP::Diagnostic), open_token : UInt64, version : Int32?) : Nil
      lane = ensure_lane(key)
      lane.overlay_compiler = diags
      lane.overlay_token = open_token
      lane.overlay_version = version
    end

    def clear_overlay_compiler(key : String) : Bool
      return false unless lane = @lanes[key]?
      had = !lane.overlay_compiler.nil?
      lane.overlay_compiler = nil
      lane.overlay_token = nil
      lane.overlay_version = nil
      prune_if_empty(key, lane)
      had
    end

    def clear_on_close(key : String) : Bool
      return false unless lane = @lanes[key]?
      had = lane.tracking_local? || !lane.syntax.nil? || !lane.local_proved.empty? || !lane.overlay_compiler.nil?
      lane.syntax = nil
      lane.local_proved = [] of LSP::Diagnostic
      lane.tracking_local = false
      lane.overlay_compiler = nil
      lane.overlay_token = nil
      lane.overlay_version = nil
      prune_if_empty(key, lane)
      had
    end

    def clear_on_save(key : String) : Nil
      # Keep the last committed diagnostics until the new generation commits.
      clear_local_proved(key)
      clear_overlay_compiler(key)
    end

    def snapshot_valid?(
      snapshot : DispatchSnapshot,
      current_epoch : UInt64,
      current_docs : Hash(String, DocumentVersion),
      uri_key : String,
    ) : Bool
      return false unless snapshot.project_epoch == current_epoch
      if dispatched = snapshot.doc_versions[uri_key]?
        current = current_docs[uri_key]?
        return false unless current && current.open_token == dispatched.open_token && current.version == dispatched.version
      elsif current = current_docs[uri_key]?
        return false if current.unsaved
      end
      true
    end

    def effective_diagnostics(
      key : String,
      *,
      open_token : UInt64? = nil,
      version : Int32? = nil,
      saved_contents : String? = nil,
      current_contents : String? = nil,
      checked : Set({Int32, Int32})? = nil,
    ) : Array(LSP::Diagnostic)
      lane = @lanes[key]?
      return [] of LSP::Diagnostic unless lane

      if syn = lane.syntax
        return syn
      end

      if ov = lane.overlay_compiler
        if lane.overlay_token == open_token && lane.overlay_version == version
          return ov
        end
      end

      retained = retain_saved_diagnostics(lane.provisional_worker || lane.saved_compiler, saved_contents, current_contents, checked)
      merged = lane.local_proved + retained
      deduplicate(merged)
    end

    def retain_saved_diagnostics(
      reports : Array(LSP::Diagnostic),
      saved : String?,
      contents : String?,
      checked : Set({Int32, Int32})? = nil,
    ) : Array(LSP::Diagnostic)
      return reports if reports.empty? || saved.nil? || contents.nil? || saved == contents

      before = saved.lines
      after = contents.lines
      reports.compact_map do |report|
        start = report.range.start
        original_line = before[start.line]?
        next unless original_line

        matches = after.each_with_index.select { |line_text, _| line_text == original_line }.to_a
        next if matches.empty?

        line = if matches.size == 1
                 matches.first[1]
               elsif after[start.line]? == original_line
                 start.line
               else
                 matches.find do |_, candidate|
                   prev_ok = start.line == 0 || before[start.line - 1]? == after[candidate - 1]?
                   next_ok = start.line + 1 >= before.size || before[start.line + 1]? == after[candidate + 1]?
                   prev_ok && next_ok
                 end.try(&.[1]) || next
               end

        next if checked.try(&.includes?({line, start.character}))
        next report if line == start.line

        shifted = report.dup
        shifted.range = LSP::Range.new(
          start: LSP::Position.new(line: line, character: start.character),
          end: LSP::Position.new(line: line + report.range.end.line - start.line, character: report.range.end.character),
        )
        shifted
      end
    end

    private def ensure_lane(key : String) : UriLanes
      @lanes[key] ||= UriLanes.new
    end

    private def prune_if_empty(key : String, lane : UriLanes) : Nil
      if lane.provisional_worker.nil? && lane.saved_compiler.empty? && lane.syntax.nil? && lane.local_proved.empty? && !lane.tracking_local? && lane.overlay_compiler.nil?
        @lanes.delete(key)
      end
    end

    private def deduplicate(list : Array(LSP::Diagnostic)) : Array(LSP::Diagnostic)
      return list if list.size <= 1
      seen = Set({Int32, Int32, String}).new
      list.select do |d|
        seen.add?({d.range.start.line, d.range.start.character, d.message})
      end
    end
  end
end

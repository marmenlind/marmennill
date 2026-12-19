module Marmennill::Lightweight
  # Format a method or macro as valid Crystal declaration syntax so fenced
  # ```crystal hover blocks highlight every token instead of treating `#`
  # in `Owner#method` as a line comment.
  def self.format_hover_method(name : String, parameters : String, *, class_method : Bool = false,
                               is_macro : Bool = false, return_type : String? = nil,
                               free_vars : String? = nil) : String
    String.build do |str|
      if is_macro
        str << "macro " << name << parameters
      else
        str << "def "
        str << "self." if class_method
        str << name << parameters
        str << " : " << return_type if return_type
        str << " forall " << free_vars if free_vars
      end
    end
  end

  # Deduplicate `{owner, signature}` entries before emitting `# Owner` comment
  # headers so union calls with identical signatures on different owners keep
  # every owner's declaration.
  def self.format_hover_entries(entries : Array({String?, String})) : Array(String)
    lines = [] of String
    last_owner = nil
    entries.uniq.each do |owner, signature|
      if owner && owner != last_owner
        lines << "# #{owner}"
      end
      last_owner = owner
      lines << signature
    end
    lines
  end
end

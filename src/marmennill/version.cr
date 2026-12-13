module Marmennill
  # The LSP's own version (shard version + build commit), kept in its own
  # file so it is defined before the lightweight files are required: the
  # prelude cache is keyed on it, so upgraded builds regenerate their
  # prelude instead of reusing a stale one forever.
  VERSION = {{ `shards version #{__DIR__}`.stringify.strip + "+" +
               (file_exists?("#{__DIR__}/../../.git") ? `git rev-parse --short HEAD`.stringify.strip : "unknown") }}
end

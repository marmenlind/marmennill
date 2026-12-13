require "./marmennill/requires"
require "./marmennill/*"

Marmennill.binary_entrypoint = true
if ARGV.includes?("--analyze")
  exit Marmennill::WorkerMain.run(ARGV)
end

if ARGV.includes?("--version")
  puts("#{Marmennill::VERSION} (Crystal #{Crystal::VERSION})")
  exit
end

Marmennill.init

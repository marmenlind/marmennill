require "./marmennill/requires"
require "./marmennill/*"

Marmennill.binary_entrypoint = true
if ARGV.first? != "query" && ARGV.includes?("--analyze") && !ARGV.includes?("--mcp") && !ARGV.includes?("--no-compile")
  exit Marmennill::WorkerMain.run(ARGV)
end

if ARGV.first? != "query" && ARGV.includes?("--version")
  puts("#{Marmennill::VERSION} (Crystal #{Crystal::VERSION})")
  exit
end

exit Marmennill::CLI.run(ARGV)

require "./marmennill/requires"
require "./marmennill/*"

if ARGV.includes?("--version")
  puts(Marmennill::VERSION)
  exit
end

Marmennill.init

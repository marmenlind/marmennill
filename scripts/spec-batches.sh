#!/usr/bin/env bash
# Keep each Crystal compiler invocation small enough for a hosted runner.
set -euo pipefail
cd "$(dirname "$0")/.."
export MARMENNILL_WORKER_BIN="${MARMENNILL_WORKER_BIN:-$PWD/bin/marmennill}"
export LC_ALL=C

if (($# > 0)); then
  exec crystal spec --no-debug "$@"
fi

run_batches() {
  local parts=$1 start end i
  shift
  local files=("$@")
  for ((i = 0; i < parts; i++)); do
    start=$((i * ${#files[@]} / parts))
    end=$(((i + 1) * ${#files[@]} / parts))
    echo "Testing ${files[start]} through ${files[end-1]}"
    crystal spec --no-debug "${files[@]:start:end-start}"
  done
}

run_batches 2 spec/lightweight/*_spec.cr
run_batches 3 spec/*_spec.cr

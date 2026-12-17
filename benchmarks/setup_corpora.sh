#!/bin/sh
# Fetch the same source trees as the published run. Never reset a user's checkout.
set -eu
cd "$(dirname "$0")"
mkdir -p corpora
cd corpora

checkout() {
  repo=$1
  commit=$2
  dir=${repo##*/}
  if [ ! -e "$dir" ]; then
    git init -q "$dir"
    git -C "$dir" remote add origin "https://github.com/$repo.git"
    git -C "$dir" fetch --depth 1 origin "$commit"
    git -C "$dir" checkout -q --detach FETCH_HEAD
  fi
  if [ "$(git -C "$dir" rev-parse HEAD)" != "$commit" ] || [ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]; then
    echo "$dir must be clean at $commit. Move the checkout aside and retry." >&2
    exit 1
  fi
  echo "$repo $commit"
}

checkout cloudamqp/lavinmq 21a0b1169a38f01b23eabb3743a8984d217475b1
(cd lavinmq && shards install --production --frozen)
checkout crystal-lang/crystal-db 358bd4a58955bdaca2ece566fe11cf51ed33e792
# Extra application for trying out new probes. No dependency resolution needed for the two suites.
checkout kemalcr/kemal 75d5ef10465f1d42e232d0454ff926cf004e3d4f

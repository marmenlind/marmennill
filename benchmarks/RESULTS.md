# Crystal LSP comparison (Marmennill 0.21.0)

22 December 2026 / [Methodology and CLI](./README.md) / [Raw JSON and hashes](./results/0.21.0.json) / [Cross-language benchmark](./CROSS_LANGUAGE.md)

> Documented by an AI assistant on behalf of Olle Marmenlind. All charts below are generated directly from [results/0.21.0.json](./results/0.21.0.json) by [charts.py](./charts.py) and checked by [test_benchmarks.py](./test_benchmarks.py).

This run evaluates four Crystal language servers on four pinned repositories using 1,265 probes sampled from stock `Crystal::Compiler` (suite `v2`, seed `20261217`: 318 each on LavinMQ, Marmennill, and crystal-db; 311 on Kemal). The suite tests all 18 standard LSP providers Marmennill advertises (plus `prepareRename`) alongside completion ranking, broken-syntax recovery, cross-file unsaved edits, non-symbol sites, live diagnostics, save cycles, binary size, and one-shot CLI queries.

Marmennill runs in `AST-only` (no compiler run), `cold compile` (empty cache, full background build), and `disk cache` (restarted on the snapshot written by `cold compile`); charts show the warm `disk cache` column alongside `AST-only` and surface cold build and opening deltas separately. `clear-ls` runs in `cold`, `disk cache`, `no compiler` (`initializationOptions.compiler.enabled: false`), and library entry-point configured modes (`initializationOptions.compiler.entries`). Microlite runs in default static mode, configured entry-point mode (`.microlite.json`), and `--macros` compiler-reflection mode.

## Overview

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-overview-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-overview-light.svg">
  <img alt="Crystal LSP overview across 1,265 probes (suite v2)" src="./assets/crystal-overview-light.svg" width="100%">
</picture>

- **`marmennill (cold compile)`:** `965/1,073` steady (`962` under 200 ms), `183/192` edit-based, `59/80` opening (`1` under 200 ms). `40/40` broken syntax, `16/16` cross-file unsaved edits, `39/40` non-symbol sites, `11/16` code actions. References: `40/40` local, `19/40` cross-file. Renames: `26/28` local, `16/32` cross-file. Completion ranking: `6/100` Top-1, `35/100` Top-5 (`0.210` MRR).
- **`marmennill (disk cache)`:** Same `965/1,073` steady (`962` under 200 ms) and `183/192` edit-based, lifting opening batches to `72/80` (`60` under 200 ms).
- **`marmennill (AST-only)`:** `881/1,073` steady (`876` under 200 ms) and `160/192` edit-based without running the compiler (`19/100` Top-1, `33/100` Top-5, `0.268` MRR). Advertises `18/26` tracked LSP providers.
- **`clear-ls` (`0.28.0`):** `878/1,073` steady (`874` under 200 ms configured, `876` disk cache), `149/192` edit-based, `62/80` opening (`46` under 200 ms cold, `27` disk cache). Advertises `22/26` tracked LSP providers (adding `declaration`, `documentLink`, `callHierarchy`, and `typeHierarchy`), `60/60` prepareRename, `56/60` signature help, and top completion ranking (`21/100` Top-1, `36/100` Top-5, `0.291` MRR). Does not publish unsaved syntax diagnostics or diagnostic quick-fix code actions (`0/16`).
- **`clear-ls (no compiler)`:** `872/1,073` steady (`871` under 200 ms), `148/192` edit-based, and `62/80` opening (`48` under 200 ms). Disabling the compiler cuts startup to `0.89–1.58 s`, cuts peak RAM to `160–523 MB`, removes save-cycle recompiles, and drops baseline errors to `0`, while giving up on-save type diagnostics and 7 semantic hits across the four repos.
- **`microlite` (`v0.44.1`):** `781/1,073` steady and `100/192` edit-based out of the box, rising to `843/1,073` steady (`835` under 200 ms) and `111/192` edit-based with `.microlite.json` pointing to `src/db.cr` on `crystal-db`. Smallest binary (`13.6 MB`) and RAM (`112–206 MB`), advertises `17/26` providers (including `documentLink` and pull `diagnostic`), and is the only server reporting live unsaved type errors (`40.86 ms` on `marmennill`). `0/100` Top-1 / `1/100` Top-5 completion ranking; does not advertise semantic tokens or formatting. Enabling `--macros` produces identical `v2` accuracy on all 1,265 probes while raising startup (`4.8 -> 18.3 s` on LavinMQ), peak RAM (`1.91–2.57 GB` on apps), and save-cycle reflection (`1.0–13.6 s`).
- **`crystalline` (`0.20.0`):** `378/1,073` steady and `91/192` edit-based across its `12/26` advertised providers (`0/16` cross-file unsaved edits, `0–10%` selection range), crashing with `SIGSEGV` at `73/270` steady probes on `crystal-db`.

## Capabilities, diagnostics, saves, configs, and CLI

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-systems-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-systems-light.svg">
  <img alt="Crystal LSP capabilities, binary size, diagnostics, save cycles, library configs, and CLI comparison" src="./assets/crystal-systems-light.svg" width="100%">
</picture>

- **Diagnostics & save cycles:** `Unsaved syntax` times publish and clear after appending an unclosed `def`. `Type error diag` replaces one cross-file call argument with an incompatible type and times live unsaved arrival (if any) or on-save compiler diagnostics. `No-op save` measures unchanged `.cr` saves (`skipped` and `no compile` modes avoid wasted recompiles at `0 ms`), while `Edited save` compares compiler refresh latency against non-compiling modes.
- **Library configs & modes:** On `crystal-db`, Microlite's `src/<folder>.cr` lookup misses `src/db.cr` without `.microlite.json`. On `kemal` and `crystal-db`, `clear-ls` checks every file independently by default (`3.38–3.92 GB` peak tree RAM and `10–13` baseline errors), dropping to `517–544 MB` and `0–1` baseline errors when `initializationOptions.compiler.entries` points to `src/kemal.cr` or `src/db.cr`. Microlite `--macros` runs background `crystal` macro reflection after indexing and on every save, matching static accuracy across all four repos while adding compile memory and save-cycle time.
- **One-shot CLI:** Queries the same method-parameter position in separate processes after untimed cache warming (`marmennill query status --wait`). `crystal tool context` lists every variable in scope while `marmennill query hover` describes one token. LavinMQ and Marmennill hovers used `compiled_snapshot`, while both library hovers used `lightweight_fallback`.

## Per-repository breakdown

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-projects-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-projects-light.svg">
  <img alt="Crystal LSP per-project breakdown across lavinmq, marmennill, kemal, and crystal-db" src="./assets/crystal-projects-light.svg" width="100%">
</picture>

## Measurement notes and run conditions

- **Latency & denominators:** Percentiles (`p50`, `p95`, nearest rank) count correct replies only (`—` means no correct sample or unadvertised provider). Opening batches pipeline 10 definitions and 10 hovers right after opening files; `<200ms %` divides correct sub-200 ms replies by all 20 opening or 263–270 steady probes. Edit latency starts right before `didChange` across all 48 edit-based probes per project.
- **Lifecycle & memory:** `Analysis s` measures launch to startup analysis end (excluding `clear-ls`'s low-priority background workspace pre-warming); `Reopen ms` measures launch to the first cached state (`ready`, `warm_stale`, or `indexed`). `Parent MB` is read after the steady pass; `Peak tree MB` is the largest simultaneous sum across server and descendants sampled every 25 ms in decimal MB across the whole session (including save-cycle compiles).
- **Excluded and retired servers:** `ameba-ls` (lint-only), `larimar` (early prototype), and `liger` (unmaintained upstream of Lattice) are excluded. `crystalino`, `lattice`, and `cr-analyzer` were retired after commit `5518887` due to repeated crashes and timeouts.
- **Host and limits:** Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, 6-CPU container quota, 8 GiB memory cap. Single run per configuration.
- **Toolchain:** Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0. Fresh project copy and XDG cache per cold process; `disk cache` reused the preceding snapshot/index cache (`MARMENNILL_SNAPSHOT_CACHE_DIR` / `CLEAR_LS_CACHE_DIR`) while OS page cache and compiler cache persisted.
- **Pinned repositories:** LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1`, crystal-db `358bd4a`. Libraries opened as shipped in every default LSP session; compiler sampling and `crystal tool context` used standalone drivers. Marmennill is also one of the four measured projects.
- **Tested binaries (full SHA-256 digests, per-probe traces, and raw numbers in [results/0.21.0.json](./results/0.21.0.json)):**
  - [Marmennill](https://github.com/marmenlind/marmennill) `0.21.0+408d756` (`-O2 --no-debug`, `42.2 MB`, SHA `0059d60c...`)
  - [Microlite](https://github.com/nobodywasishere/microlite) `v0.44.1` (`d1e77d01`, release build, `13.6 MB`, SHA `da0972d1...`)
  - [clear-ls](https://github.com/TunkShif/clear-ls) `0.28.0` (`3bb9bd6`, release build with tree-sitter-crystal ABI 15, `26.9 MB`, SHA `9506ad6d...`)
  - [Crystalline](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328) `0.20.0` (`16.4 MB`, SHA `1b5c7b9e...`)
- **Timeouts:** 35 s startup (45 s for `clear-ls`, 65 s for `microlite --macros`), 15 s per serial request, 3 consecutive serial timeouts limit, 300 s session cap. Error counts in completed sessions are intentional rename/prepareRename refusals (`-32803` / `-32602`). See [README.md](./README.md) for commands and scoring rules.

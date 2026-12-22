# Crystal LSP comparison (Marmennill 0.21.0)

22 December 2026 / [Methodology and CLI](./README.md) / [Raw JSON and hashes](./results/0.21.0.json) / [Cross-language benchmark](./CROSS_LANGUAGE.md)

All charts below are generated directly from [results/0.21.0.json](./results/0.21.0.json) by [charts.py](./charts.py) and checked by [test_benchmarks.py](./test_benchmarks.py).

This run evaluates four Crystal language servers on four pinned repositories using 1,265 probes sampled from stock `Crystal::Compiler` (suite `v2`, seed `20261217`: 318 each on LavinMQ, Marmennill, and crystal-db; 311 on Kemal). The suite tests all 18 standard LSP providers Marmennill advertises (plus `prepareRename`) alongside completion ranking, broken-syntax recovery, cross-file unsaved edits, non-symbol sites, live diagnostics, save cycles, binary size, and one-shot CLI queries.

- Marmennill ran `AST-only` (no compiler run), `cold compile` (empty cache, full background build), and `disk cache` (restarted on the snapshot written by `cold compile`). Charts show the warm `disk cache` column alongside `AST-only` and surface cold build and opening deltas separately. `disk cache` and `cold compile` produce the same accuracy.
- `clear-ls` ran in `cold`, `disk cache`, `no compiler` (`initializationOptions.compiler.enabled: false`), and library entry-point configured modes (`initializationOptions.compiler.entries`).
- Microlite ran in default static mode, configured entry-point mode (`.microlite.json`), and `--macros` compiler-reflection mode.

## Overview

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-overview-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-overview-light.svg">
  <img alt="Crystal LSP overview across 1,265 probes (suite v2)" src="./assets/crystal-overview-light.svg" width="100%">
</picture>

- **Opening under 200 ms:** Pipelines the first 10 saved definitions and 10 hovers right after opening files (80 startup queries across four repos). Numerators count verified replies under 200 ms; denominators include unsupported or failed queries. Subtitles on cached columns show the matching cold-start rate.
- **Saved-file under 200 ms:** Runs all non-mutating probes serially after startup analysis finishes (1,073 saved probes total). A dash (`—`) marks an unadvertised provider.
- **Edit-based accuracy:** Replays 48 in-memory `didChange` probes per repository (192 total), restoring buffers between probes: 20 valid unsaved edits, 10 broken-syntax edits (trailing dot and unclosed `def`), 4 cross-file unsaved shifts, 5 full-file and 5 range formatting checks, and 4 diagnostic-backed code actions.
- **Core LSP, structural, and completion rank:** Exact compiler-verified targets across definitions, type definitions, implementations, hovers, references, completions, renames, prepareRename, inlay hints, signature help, symbols, highlights, semantic tokens, folding, selection ranges, and non-symbol negative checks. Completion rank reports Top-1, Top-5, and MRR by LSP sort order (`sortText` or `label`).
- **Process-tree memory:** Solid bars show resident parent RAM after the steady pass. Shaded bars show peak simultaneous RSS across the server and descendants sampled every 25 ms in decimal MB across the whole session (including save-cycle compiles).

## Capabilities, diagnostics, saves, configs, and CLI

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-systems-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-systems-light.svg">
  <img alt="Crystal LSP capabilities, binary size, diagnostics, save cycles, library configs, and CLI comparison" src="./assets/crystal-systems-light.svg" width="100%">
</picture>

- **Capabilities and binary size:** Tracks all 26 standard LSP providers advertised during `initialize` alongside release binary size on disk.
- **Diagnostics and save cycles:** `Unsaved syntax` times publish and clear after appending an unclosed `def`. `Type error diag` replaces one cross-file call argument with an incompatible type and times live unsaved arrival (if any) or on-save compiler diagnostics. `No-op save` measures unchanged `.cr` saves (`skipped` and `no compile` modes avoid wasted recompiles at `0 ms`), while `Edited save` compares compiler refresh latency against non-compiling modes.
- **Library configs and optional flags:** Libraries without a `shard.yml` target have no default compiler entry point. Compares default sessions against `.microlite.json` (`crystal-db`), `clear-ls` `initializationOptions.compiler.entries` (`kemal` and `crystal-db`), and Microlite `--macros` background compiler reflection (`lavinmq`).
- **One-shot CLI:** Queries the same method-parameter position in separate processes after untimed cache warming (`marmennill query status --wait`). `crystal tool context` lists every variable in scope while `marmennill query hover` describes one token, served from the cached disk snapshot on applications and the AST analyzer on libraries.

## Per-repository breakdown

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-projects-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-projects-light.svg">
  <img alt="Crystal LSP per-project breakdown across lavinmq, marmennill, kemal, and crystal-db" src="./assets/crystal-projects-light.svg" width="100%">
</picture>

- **Latency percentiles:** `p50` and `p95` (nearest rank) count verified correct replies only (`—` means no correct sample or unadvertised provider). Edit latency starts right before `didChange`.
- **Build and reopen:** Measures launch to initial analysis end (excluding `clear-ls` background workspace pre-warming), or cached reopen time to the first usable state (`ready`, `warm_stale`, or `indexed`). Cold compile durations appear in subtitles on cached columns.
- **Configured library sessions:** Main columns use configured entry points where supported (`clear-ls` on `kemal` and `crystal-db`, Microlite on `crystal-db`), with unconfigured default scores in subtitles (`default`).

## Run conditions

- **Excluded and retired servers:** `ameba-ls` (lint-only), `larimar` (early prototype), and `liger` (unmaintained upstream of Lattice) are excluded. `crystalino`, `lattice`, and `cr-analyzer` were retired after commit `5518887` due to repeated crashes and timeouts.
- **Host and limits:** Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, 6-CPU container quota, 8 GiB memory cap. Single run per configuration.
- **Toolchain:** Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0. Fresh project copy and XDG cache per cold process. `disk cache` reused the preceding snapshot or index cache (`MARMENNILL_SNAPSHOT_CACHE_DIR` or `CLEAR_LS_CACHE_DIR`) while OS page cache and compiler cache persisted.
- **Pinned repositories:** LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1`, crystal-db `358bd4a`. Libraries opened as shipped in every default LSP session. Compiler sampling and `crystal tool context` used standalone drivers. Marmennill is also one of the four measured projects.
- **Tested binaries (full SHA-256 digests, per-probe traces, and raw numbers in [results/0.21.0.json](./results/0.21.0.json)):**
  - [Marmennill](https://github.com/marmenlind/marmennill) `0.21.0+408d756` (`-O2 --no-debug`, `42.2 MB`, SHA `0059d60c...`)
  - [Microlite](https://github.com/nobodywasishere/microlite) `v0.44.1` (`d1e77d01`, release build, `13.6 MB`, SHA `da0972d1...`)
  - [clear-ls](https://github.com/TunkShif/clear-ls) `0.28.0` (`3bb9bd6`, release build with tree-sitter-crystal ABI 15, `26.9 MB`, SHA `9506ad6d...`)
  - [Crystalline](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328) `0.20.0` (`16.4 MB`, SHA `1b5c7b9e...`)
- **Timeouts and errors:** 35 s startup (45 s for `clear-ls`, 65 s for `microlite --macros`), 15 s per serial request, 3 consecutive serial timeouts limit, 300 s session cap. Error counts in completed sessions are intentional rename or prepareRename refusals (`-32803` or `-32602`). See [README.md](./README.md) for commands and scoring rules.

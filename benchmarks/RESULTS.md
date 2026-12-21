# Crystal LSP comparison (Marmennill 0.21.0)

18 December 2026 / [Methodology and CLI](./README.md) / [Raw JSON and hashes](./results/0.21.0.json) / [Cross-language benchmark](./CROSS_LANGUAGE.md)

> Documented by an AI assistant on behalf of Olle Marmenlind. Tables below are generated from [results/0.21.0.json](./results/0.21.0.json) and checked by `benchmarks/test_benchmarks.py`.

This run evaluates Crystal language servers on four pinned repositories using 760 `v1` probes (190 per project, seed `20261217`) sampled from stock `Crystal::Compiler`, including 80 independently compiled unsaved edits.

Marmennill is tested in three modes:

- **`marmennill (lightweight)`:** Pre-compile AST engine only (`--analyze` disabled).
- **`marmennill (cold compile)`:** Empty cache, completing a full background compile.
- **`marmennill (disk cache)`:** Restarted on the snapshot cache written by `cold compile`.

### Headline totals across all 4 projects (`results/0.21.0.json`)

- **`marmennill (cold compile)`:** `607/680` steady (`606` under 200 ms), `77/80` dirty edits, `67/80` opening (`0` under 200 ms). References: `39/40` local, `24/40` cross-file. Renames: `28/28` local, `17/32` cross-file.
- **`marmennill (disk cache)`:** Same `607/680` steady (`607` under 200 ms) and `77/80` dirty edits, lifting opening batches to `73/80` (`25` under 200 ms).
- **`marmennill (lightweight)`:** `540/680` steady (`537` under 200 ms) and `64/80` dirty edits without running the compiler.
- **`microlite`:** `441/680` steady and `49/80` dirty edits out of the box, rising to `497/680` steady and `57/80` dirty edits when configured with `.microlite.json` pointing to `src/db.cr` on `crystal-db`.
- **`crystalline`:** `216/680` steady and `51/80` dirty edits across its three advertised providers (definition, hover, completion).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-lavinmq-scorecard-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-lavinmq-scorecard-light.svg">
  <img alt="Crystal LSP comparison scorecard on LavinMQ including lifecycle" src="./assets/crystal-lavinmq-scorecard-light.svg" width="100%">
</picture>

<details>
<summary><strong>Expand full 4-project visual scorecard (lavinmq + lifecycle, marmennill, kemal, crystal-db)</strong></summary>
<br>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/crystal-scorecard-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/crystal-scorecard-light.svg">
  <img alt="Crystal LSP comparison scorecard across all four projects" src="./assets/crystal-scorecard-light.svg" width="100%">
</picture>
</details>

### Trade-offs in these numbers

- **Steady and dirty latency, cold index time, and memory:** With `crystal-db` configured (`src/db.cr`), `microlite` is much faster than Marmennill's `3301877` compiled build on steady (`0.67–1.59 ms` median vs. `9.0–27.0 ms`) and dirty (`2.34–12.96 ms` vs. `14.0–62.7 ms`) latency. It also cold-indexes in `2.7–4.7 s`, stays flat at `100–178 MB` RAM with no compiler spike, beats Marmennill on `kemal` references (`80%` vs. `75%`) and completion (`92%` vs. `84%`), and beats Marmennill's `lightweight` mode on `marmennill` definition (`91.4%` vs. `82.9%`), type definition (`92%` vs. `84%`), and completion (`88%` vs. `72%`).
- **Cold compile time and peak RAM:** `marmennill (cold compile)` takes `22.6 s` on `lavinmq` and `26.6 s` on `marmennill`, with `Peak tree MB` peaking at `1,961 MB` and `3,307 MB` during `--analyze` before the worker exits and resident memory drops back to `404–505 MB`.
- **Cold opening batches:** `marmennill (cold compile)` hits `0%` under 200 ms on the immediate 20-request opening batch while compiling (`disk cache` recovers `30–55%` on `lavinmq`, `kemal`, and `crystal-db`). `crystalline` responds faster on cold opening batches (`20–35%` under 200 ms) at lower overall accuracy and coverage.

### How to read the tables

- **Accuracy:** Per project: 35 definitions, 25 type definitions, 35 hovers, 20 reference sets, 25 completions, 15 rename previews, 15 inlay hints, and 20 unsaved edits. `references` (10 cross-file, 10 local) and `rename` (8 cross-file, 7 local) require exact identifier range multisets under `src/`; extra `src/` hits fail even if reachable from another entry point. A dash (`—`) means the server does not advertise that provider.
- **Latency:** Correct replies only (`—` means no correct sample). Opening batches pipeline 10 definitions and 10 hovers right after opening files. `<200ms %` divides correct sub-200 ms replies by all 20 opening or 170 steady probes. Steady requests run serially; dirty time starts right before `didChange`.
- **Lifecycle and memory:** `Analysis s` measures launch to progress end; `Reopen ms` measures launch to the first usable cached state (`ready` or `warm_stale`). `Parent MB` is read after the steady pass; `Peak tree MB` is the largest simultaneous sum across the server and descendants sampled every 25 ms in decimal MB.
- **Excluded and retired servers:** `ameba-ls` (lint-only), `larimar` (early prototype), and `liger` (unmaintained upstream of Lattice) are excluded. Three older servers (`crystalino`, `lattice`, `cr-analyzer`) were retired after commit `5518887` due to repeated crashes and timeouts.
- **Microlite flags and `crystal-db`:** `microlite --stdio --macros` was tested separately (waiting for its background `crystal build --no-codegen`) and matched `microlite --stdio` on all 32 accuracy cells while raising peak tree RAM to `1,367 MB` on LavinMQ and `2,505 MB` on Marmennill. On `crystal-db`, Microlite appears both out of the box (where its `src/<folder>.cr` lookup misses `src/db.cr`) and with `.microlite.json` pointing to `src/db.cr`.
- **Errors column:** Every error count in these tables is an intentional rename refusal (`-32803` for Microlite, `-32602` for Marmennill), not a crash.

Bold values mark the best result in each column among completed sessions.

## lavinmq

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 94.3% | 76% | 85.7% | 80% | 84% | **73.3%** | 60% | 75% |
| marmennill (cold compile) | **100%** | **100%** | **100%** | **90%** | **100%** | **73.3%** | **100%** | **100%** |
| marmennill (disk cache) | **100%** | **100%** | **100%** | **90%** | **100%** | **73.3%** | **100%** | **100%** |
| microlite | 82.9% | 68% | 62.9% | 65% | 88% | 60% | 66.7% | 65% |
| crystalline | 80% | — | 51.4% | — | 88% | — | — | 65% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 1,010.74 | 1,314.18 | 80.6% | 6.64 | 98.50 | 61.14 | 90.51 | 430.0 | 468.3 | 1 | 0 | complete |
| marmennill (cold compile) | 22.642 | — | 0% | 968.25 | 1,335.55 | **96.5%** | 18.59 | 51.24 | 42.82 | 99.00 | 404.2 | 1,961.2 | 1 | 0 | complete |
| marmennill (disk cache) | 10.855 | **364.95** | 30% | 285.52 | 428.23 | **96.5%** | 18.11 | 49.79 | 42.66 | 91.35 | 413.1 | 1,637.9 | 1 | 0 | complete |
| microlite | **4.721** | — | 0% | 5,543.66 | 5,569.38 | 71.8% | **1.35** | **11.54** | **12.96** | **43.22** | **169.2** | **169.3** | 5 | 0 | complete |
| crystalline | 6.436 | — | **35%** | **160.70** | **203.09** | 25.9% | 84.06 | 503.25 | 419.60 | 982.36 | 1,652.2 | 1,652.4 | 0 | 0 | complete |

## marmennill

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 82.9% | 84% | 88.6% | **70%** | 72% | 80% | 80% | 70% |
| marmennill (cold compile) | **100%** | **100%** | **100%** | **70%** | **100%** | **86.7%** | **100%** | **95%** |
| marmennill (disk cache) | **100%** | **100%** | **100%** | **70%** | **100%** | **86.7%** | **100%** | **95%** |
| microlite | 91.4% | 92% | 77.1% | **70%** | 88% | 73.3% | 40% | 75% |
| crystalline | 97.1% | — | 85.7% | — | 96% | — | — | 85% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 1,063.84 | 1,516.30 | 80% | 11.14 | 126.78 | 80.49 | 168.37 | 414.3 | 432.2 | 0 | 0 | complete |
| marmennill (cold compile) | 26.613 | — | 0% | 899.15 | 1,320.76 | 94.7% | 26.24 | 66.47 | 62.74 | 192.96 | 504.8 | 3,307.4 | 0 | 0 | complete |
| marmennill (disk cache) | 25.261 | **445.58** | **10%** | 415.45 | 649.11 | **95.3%** | 26.99 | 63.56 | 61.76 | 393.91 | 546.4 | 3,386.4 | 0 | 0 | complete |
| microlite | **4.266** | — | 0% | 5,545.80 | 5,567.53 | 79.4% | **1.59** | **12.22** | **8.14** | **91.13** | **175.1** | **178.4** | 4 | 0 | complete |
| crystalline | 16.925 | — | 5% | **399.48** | **409.14** | 30.6% | 129.97 | 1,946.20 | 119.96 | 1,171.01 | 4,640.6 | 4,640.8 | 0 | 0 | complete |

## kemal

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 82.9% | 76% | 68.6% | 75% | 76% | **73.3%** | 53.3% | 85% |
| marmennill (cold compile) | **94.3%** | **80%** | **82.9%** | 75% | 84% | **73.3%** | **73.3%** | **100%** |
| marmennill (disk cache) | **94.3%** | **80%** | **82.9%** | 75% | 84% | **73.3%** | **73.3%** | **100%** |
| microlite | 91.4% | **80%** | 60% | **80%** | **92%** | **73.3%** | 46.7% | 85% |
| crystalline | 42.9% | — | 28.6% | — | 24% | — | — | 65% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 391.34 | 406.39 | 73.5% | 1.00 | 5.20 | 7.94 | 16.81 | 113.2 | 123.6 | 0 | 0 | complete |
| marmennill (cold compile) | 5.510 | — | 0% | 369.29 | 378.83 | **82.4%** | 13.68 | 23.34 | 23.92 | 34.51 | 204.9 | 630.7 | 0 | 0 | complete |
| marmennill (disk cache) | **2.527** | **91.27** | 30% | 258.35 | 382.76 | **82.4%** | 13.51 | 23.45 | 22.12 | 38.24 | 210.2 | 606.5 | 0 | 0 | complete |
| microlite | 2.689 | — | 0% | 3,376.32 | 3,382.84 | 76.5% | 0.82 | **3.42** | **3.01** | **3.66** | **100.0** | **100.0** | 3 | 0 | complete |
| crystalline | — | — | **35%** | **16.20** | **25.16** | 18.2% | **0.45** | 8.00 | 49.06 | 195.31 | 301.3 | 301.9 | 0 | 0 | complete |

## crystal-db

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 94.3% | **96%** | 68.6% | **80%** | **100%** | **66.7%** | **46.7%** | **90%** |
| marmennill (cold compile) | **97.1%** | **96%** | **71.4%** | **80%** | **100%** | **66.7%** | **46.7%** | **90%** |
| marmennill (disk cache) | **97.1%** | **96%** | **71.4%** | **80%** | **100%** | **66.7%** | **46.7%** | **90%** |
| microlite | 40% | 12% | 31.4% | 50% | 32% | 46.7% | 6.7% | 20% |
| microlite (src/db.cr) | 80% | 72% | 51.4% | 65% | 80% | **66.7%** | 20% | 60% |
| crystalline | 25.7% | — | 22.9% | — | 48% | — | — | 40% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 286.53 | 301.80 | 81.8% | 1.27 | 5.23 | 6.09 | 24.79 | 122.9 | 123.7 | 0 | 0 | complete |
| marmennill (cold compile) | 4.476 | — | 0% | 288.78 | 302.98 | **82.9%** | 9.02 | 17.80 | 14.07 | 42.03 | 198.7 | 545.1 | 0 | 0 | complete |
| marmennill (disk cache) | — | **93.83** | **55%** | 163.47 | 258.44 | **82.9%** | 8.96 | 16.59 | 13.98 | 43.53 | 171.8 | 207.6 | 0 | 0 | complete |
| microlite | **2.654** | — | 0% | 4,713.61 | 8,876.63 | 17.6% | 16.68 | 556.03 | 530.89 | 541.77 | 112.2 | 113.0 | 4 | 0 | complete |
| microlite (src/db.cr) | 2.656 | — | 0% | 3,176.37 | 3,181.39 | 64.7% | 0.67 | 1.79 | **2.34** | **13.62** | **100.9** | **101.0** | 4 | 0 | complete |
| crystalline | — | — | 20% | **22.10** | **36.79** | 17.1% | **0.48** | **0.86** | 4.74 | 185.72 | 291.5 | 300.2 | 0 | 0 | complete |

## One-shot CLI

| Project | Cursor | Snapshot | `marmennill query hover` ms | `crystal tool context` ms | Context / hover |
| :--- | :--- | :--- | ---: | ---: | ---: |
| lavinmq | `src/lavinmq/amqp/exchange/topic.cr:130:38` | warm_stale | **276.33** | 14,104.30 | 51.04× |
| marmennill | `src/marmennill/lightweight/summary.cr:310:10` | warm_stale | **359.41** | 11,266.40 | 31.35× |
| kemal | `src/kemal/param_parser.cr:27:22` | warm_stale | **129.16** | 1,088.65 | 8.43× |
| crystal-db | `src/db/connection.cr:156:49` | exact | 133.66 | — | — |

Each pair queries the same parameter position in separate processes after untimed cache warming (`marmennill query status --wait`). `Snapshot` reports `marmennill --doctor .`, where `warm_stale` is a provisional snapshot and `exact` is a validated match.

`crystal tool context` lists every variable in scope while `marmennill query hover` describes one token. On `crystal-db`, `crystal tool context` failed because the sampled method is uncalled under the driver. LavinMQ and Marmennill hovers used `compiled_snapshot`, while both library hovers used `lightweight_fallback`.

## Run conditions

- **Host and limits:** Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, 6-CPU container quota, 8 GiB memory cap. Single run per configuration.
- **Toolchain:** Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0. Fresh project copy and XDG cache per cold process; `disk cache` reused the preceding Marmennill snapshot cache while OS page cache and compiler cache persisted.
- **Pinned repositories:** LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1`, crystal-db `358bd4a`. Libraries opened as shipped in every LSP session; compiler sampling and `crystal tool context` used standalone drivers. Marmennill is also one of the four measured projects.
- **Tested binaries (full SHA-256 digests in [results/0.21.0.json](./results/0.21.0.json)):**
  - [Marmennill](https://github.com/marmenlind/marmennill) `0.21.0+3301877` (`-O2 --no-debug`, SHA `f944eb48...`)
  - [Microlite](https://github.com/nobodywasishere/microlite) `v0.42.3` (`2fac97e`, release build, SHA `2e629f93...`)
  - [Crystalline](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328) `0.20.0` (SHA `1b5c7b9e...`)
- **Timeouts:** 30 s startup, 15 s per serial request, 3 consecutive serial timeouts limit, 180 s session cap. See [README.md](./README.md) for commands and scoring rules.

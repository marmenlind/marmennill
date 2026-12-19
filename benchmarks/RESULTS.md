# Crystal LSP comparison · Marmennill 0.21.0

18 December 2026 · [Reproduction and scoring](./README.md) · [Raw samples and hashes](./results/0.21.0.json) · [Separate cross-language run](./CROSS_LANGUAGE.md)

The comparison covers four pinned projects. The stock Crystal compiler supplied the candidates and reference answers. Each project has 190 `v1` probes randomly sampled across features with seed `20261217`. All 760 probes passed compiler verification, including 80 independently compiled edits. The sample covers code instantiated by the selected entry points.

Marmennill is measured in three modes: `marmennill (lightweight)` queries the pre-compile AST engine immediately without running `--analyze`, `marmennill (cold compile)` starts with an empty cache and completes a full background compile, and `marmennill (disk cache)` reopens with the compiled snapshot already cached on disk. Across `cold compile` sessions, Marmennill matched 604/680 steady requests and 74/80 edits (`537/680` steady and `62/80` edits in `lightweight` without compiling). All 604 correct steady replies arrived in under 200 ms. In the opening batches it matched 67/80, with none under 200 ms. Local references matched 39/40 and cross-file references 24/40. Local renames matched 28/28 and cross-file renames 17/32.

**Accuracy** uses 35 definitions, 25 type definitions, 35 hovers, 20 reference sets, 25 completions, 15 rename previews, 15 inlay hints and 20 unsaved edits per project. Ten reference sets and eight renames span source files. Both require exact identifier ranges under `src/`, including the declaration (edits and uses outside `src/` are ignored; extra `src/` locations fail even if another entry point would resolve them). A dash means an unadvertised provider. Misses, errors and unattempted probes remain in the denominator for each advertised feature.

**Latency** uses correct replies only; a dash means no sample or event. The opening batch pipelines ten definitions and ten hovers immediately after opening the queried files, so latency includes queueing and can extend past compilation. The under-200-ms columns divide correct replies below 200 ms by all 20 opening or 170 steady requests, including unsupported requests. Steady requests are serial. Dirty time starts with the unsaved change.

**Process measurements** run from launch to the end of reported compiler progress for analysis, and from launch to the first usable cached state for reopen (a provisional restore can also trigger a refresh). RSS shows the parent after the steady pass and the largest simultaneous sum for the process tree sampled every 25 ms, in decimal MB. Shared pages can count more than once. Status fractions count replies received in the interrupted phase over all scheduled cases there. Shutdown timeouts are separate from request and session timeouts.

Three tools are excluded (`ameba-ls`, lint-only; Larimar, early Tree-sitter prototype; Liger, unmaintained upstream of Lattice), and three legacy servers (`crystalino`, `lattice`, `cr-analyzer`) were retired from the main table after `5518887` due to repeated crashes and timeouts. `microlite --stdio --macros` was tested separately (including waiting for its background `crystal build --no-codegen` to exit) and matched `microlite --stdio` on 32/32 accuracy cells while increasing peak tree RAM to 1,367 MB on LavinMQ and 2,505 MB on Marmennill. On `crystal-db`, Microlite appears twice: out of the box (where its `src/<folder-name>.cr` heuristic misses `src/db.cr` inside `crystal-db/`, `shard.yml` `name: db`) and with `.microlite.json` pointing to `src/db.cr`. All `Errors` counts in this table are intentional rename refusals (`-32803` for Microlite, `-32602` for Marmennill), not crashes.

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

Bold values mark the best result in each column (among completed sessions in the performance tables). `marmennill (cold compile)` and `marmennill (disk cache)` evaluate steady probes against the same compiled snapshot once ready and differ in the startup, reopen, latency and memory columns.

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

Each pair uses the same parameter position in separate processes. Cache preparation and validation are outside the timed interval. The ratio divides context wall time by hover wall time. Context lists variables in scope and hover describes one token.

The snapshot column reports `marmennill --doctor .` after an untimed `query status --wait`. `WarmStale` is a provisional snapshot and `ExactHit` is a validated match. The LavinMQ and Marmennill hovers used compiled snapshots; the two library hovers used lightweight inference with a cache present.

On the Marmennill checkout, the LSP restored a provisional snapshot in 439.24 ms and completed its background refresh at 22.503 s. The separate CLI process reported `compiled_snapshot` and returned the hover in 419.91 ms.

## Session outcomes

- Crystalline completed all four projects. On the Marmennill checkout it matched 34/35 definitions and 16/20 edits. Marmennill matched 35/35 and 17/20 respectively.
- Crystalino exited with code 11 during LavinMQ steady requests, reached three consecutive request timeouts on Marmennill, exited with code 11 on Kemal and completed crystal-db.
- Lattice completed three projects. On LavinMQ its parent used 61.0 MB after steady requests and its tree peaked at 1,282.2 MB. On Marmennill, eight opening requests were still pending at the deadline.
- cr-analyzer exited with code 11 while opening LavinMQ and received SIGSEGV while opening Marmennill and during the crystal-db opening batch. It finished the Kemal workload and exceeded the shutdown deadline.

## Run conditions

Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, six-CPU container quota and 8 GiB memory limit. Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3 and Shards 0.20.0. Each fresh process used a separate project copy and XDG cache; the reopen process reused the preceding Marmennill cache. The OS page cache and installed compiler cache persisted. Single run per configuration.

The [pinned projects](./README.md#inputs) were LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1` and crystal-db `358bd4a`. The two libraries were opened as shipped in every LSP session. The compiler and context command used standalone drivers to instantiate library code. The resulting answer keys may include specializations unavailable to an editor opening the library alone. Marmennill is also one of the measured projects.

Executable SHA-256 digests are in the [raw report](./results/0.21.0.json). The [Marmennill](https://github.com/marmenlind/marmennill) binary reported `0.21.0+3301877`, built cleanly with `-O2 --no-debug` from commit `3301877` (`f944eb48f7615223063b95a228ca975800f18aa8e3aef41850f6a0717e363696`). The measured project stayed at `44b5394`. The comparison binaries were prebuilt. Their accompanying checkouts were [Crystalline 0.20.0](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328), [Crystalino 0.20.0](https://github.com/renich/crystalino/tree/53e3692b52d77bb56fea84c1a2e739d448fd46eb), [Lattice 0.9.3](https://codeberg.org/DaZhi-the-Revelator/lattice/src/commit/f252ec15048bf2951218f2182674e6a363cd17f0) and [cr-analyzer 0.1.0](https://github.com/mikeoz32/cr-analyzer/tree/f6b5dc1e480ca87f8de29cd74d1bc327927946ce).

Servers ran over stdio with default flags. The run used a 30-second startup deadline, 15 seconds per serial request, a limit of three consecutive request timeouts and a 180-second session cap. See the [commands and measurement rules](./README.md#reproduce). Pull requests with reproducible server flags, newer commits or corrections are welcome.

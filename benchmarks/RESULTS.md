# Crystal LSP comparison · Marmennill 0.21.0

17 December 2026 · [Reproduction and scoring](./README.md) · [Raw samples and hashes](./results/0.21.0.json) · [Separate cross-language run](./CROSS_LANGUAGE.md)

The comparison covers four pinned projects. The stock Crystal compiler supplied the candidates and reference answers. Each project has 190 `v1` probes randomly sampled across features with seed `20261217`. All 760 probes passed compiler verification, including 80 independently compiled edits. The sample covers code instantiated by the selected entry points.

Marmennill is measured in three modes: `marmennill (lightweight)` queries the pre-compile AST engine immediately without running `--analyze`, `marmennill (cold compile)` starts with an empty cache and completes a full background compile, and `marmennill (disk cache)` reopens with the compiled snapshot already cached on disk. Across `cold compile` sessions, Marmennill matched 604/680 steady requests and 74/80 edits (`537/680` steady and `62/80` edits in `lightweight` without compiling). All 604 correct steady replies arrived in under 200 ms. In the opening batches it matched 67/80, with none under 200 ms. Local references matched 39/40 and cross-file references 24/40. Local renames matched 28/28 and cross-file renames 17/32.

**Accuracy** uses 35 definitions, 25 type definitions, 35 hovers, 20 reference sets, 25 completions, 15 rename previews, 15 inlay hints and 20 unsaved edits per project. Ten reference sets and eight renames span source files. Both require exact identifier ranges under `src/`, including the declaration (edits and uses outside `src/` are ignored; extra `src/` locations fail even if another entry point would resolve them). A dash means an unadvertised provider. Misses, errors and unattempted probes remain in the denominator for each advertised feature.

**Latency** uses correct replies only; a dash means no sample or event. The opening batch pipelines ten definitions and ten hovers immediately after opening the queried files, so latency includes queueing and can extend past compilation. The under-200-ms columns divide correct replies below 200 ms by all 20 opening or 170 steady requests, including unsupported requests. Steady requests are serial. Dirty time starts with the unsaved change.

**Process measurements** run from launch to the end of reported compiler progress for analysis, and from launch to the first usable cached state for reopen (a provisional restore can also trigger a refresh). RSS shows the parent after the steady pass and the largest simultaneous sum for the process tree sampled every 25 ms, in decimal MB. Shared pages can count more than once. Status fractions count replies received in the interrupted phase over all scheduled cases there. Shutdown timeouts are separate from request and session timeouts.

Three tools are excluded: `ameba-ls` (lint-only, no navigation providers), Larimar (early Tree-sitter prototype), and Liger (unmaintained upstream of Lattice, which fixes Liger's `include_declaration` JSON deserialization error).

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
| crystalline | 80% | — | 51.4% | — | 88% | — | — | 65% |
| crystalino | 34.3% | — | 17.1% | — | 12% | 13.3% | — | 0% |
| lattice | 45.7% | 0% | 17.1% | 20% | 28% | 26.7% | 0% | 0% |
| cr-analyzer | 0% | 0% | 0% | 0% | 0% | 0% | — | 0% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 5% | 646.76 | 959.11 | 81.2% | 6.46 | 88.63 | 52.21 | **85.21** | 428.6 | **466.4** | 1 | 0 | complete |
| marmennill (cold compile) | 21.555 | — | 0% | 809.15 | 1,133.47 | **96.5%** | 17.09 | 54.68 | 38.20 | 99.11 | 417.3 | 1,978.2 | 1 | 0 | complete |
| marmennill (disk cache) | 9.984 | **324.00** | 25% | 287.67 | 389.66 | **96.5%** | 16.79 | **50.78** | **37.09** | 97.06 | 422.8 | 1,668.5 | 1 | 0 | complete |
| crystalline | **5.480** | — | **40%** | **126.42** | **168.62** | 27.6% | 70.44 | 506.17 | 363.25 | 932.54 | 1,860.6 | 1,869.0 | 0 | 0 | complete |
| crystalino | 5.636 | — | 30% | 177.31 | 220.59 | 9.4% | 57.46 | 878.91 | — | — | — | 1,810.3 | 0 | 0 | exit 11 at 32/170 steady |
| lattice | — | — | 0% | 1,340.03 | 19,590.13 | 19.4% | **2.48** | 424.04 | — | — | **61.0** | 1,282.2 | 1 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 747.6 | 0 | 0 | exit 11 during open |

## marmennill

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 82.9% | 84% | 88.6% | **70%** | 72% | 80% | 80% | 65% |
| marmennill (cold compile) | **100%** | **100%** | **100%** | **70%** | **100%** | **86.7%** | **100%** | **85%** |
| marmennill (disk cache) | **100%** | **100%** | **100%** | **70%** | **100%** | **86.7%** | **100%** | **85%** |
| crystalline | 97.1% | — | 85.7% | — | 96% | — | — | 80% |
| crystalino | 60% | — | 62.9% | — | 64% | 40% | — | 0% |
| lattice | 0% | 0% | 0% | 0% | 0% | 0% | 0% | 0% |
| cr-analyzer | 0% | 0% | 0% | 0% | 0% | 0% | — | 0% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | **10%** | 456.82 | 808.12 | 80.6% | **10.53** | 125.59 | 80.05 | **161.19** | **431.4** | **431.4** | 0 | 0 | complete |
| marmennill (cold compile) | 25.626 | — | 0% | 851.56 | 1,270.47 | **95.3%** | 26.12 | 68.58 | 67.27 | 228.33 | 548.6 | 3,427.9 | 0 | 0 | complete |
| marmennill (disk cache) | 22.503 | **439.24** | 5% | 458.76 | 682.51 | **95.3%** | 25.31 | **58.34** | **64.85** | 416.55 | 550.3 | 3,529.4 | 0 | 0 | complete |
| crystalline | **14.922** | — | **10%** | **367.52** | **378.88** | 30.6% | 132.67 | 1,738.37 | 90.40 | 1,331.88 | 4,297.4 | 4,297.6 | 0 | 0 | complete |
| crystalino | 13.983 | — | 10% | 358.85 | 373.17 | 24.1% | 103.76 | 2,214.87 | — | — | — | 4,304.7 | 0 | 3 | timeout at 74/170 steady, shutdown timeout |
| lattice | — | — | 0% | 12,136.49 | 23,277.38 | 0% | — | — | — | — | — | 2,467.4 | 0 | 8 | timeout at 12/20 cold, shutdown timeout |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 664.4 | 0 | 0 | SIGSEGV during open |

## kemal

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 82.9% | 76% | 68.6% | **75%** | 76% | **73.3%** | 53.3% | 85% |
| marmennill (cold compile) | **94.3%** | **80%** | **82.9%** | **75%** | **84%** | **73.3%** | **73.3%** | **100%** |
| marmennill (disk cache) | **94.3%** | **80%** | **82.9%** | **75%** | **84%** | **73.3%** | **73.3%** | **100%** |
| crystalline | 42.9% | — | 28.6% | — | 24% | — | — | 65% |
| crystalino | 0% | — | 0% | — | 0% | 0% | — | 0% |
| lattice | 54.3% | 20% | 22.9% | 35% | 28% | 40% | 6.7% | 15% |
| cr-analyzer | 51.4% | 36% | 5.7% | 55% | 32% | 46.7% | — | 0% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 318.11 | 328.72 | 73.5% | 1.04 | **5.01** | **7.24** | **16.72** | 113.5 | **123.3** | 0 | 0 | complete |
| marmennill (cold compile) | 5.353 | — | 0% | 349.70 | 358.46 | **82.4%** | 13.16 | 22.82 | 22.72 | 32.68 | 210.5 | 624.4 | 0 | 0 | complete |
| marmennill (disk cache) | **2.511** | **89.58** | 30% | 248.77 | 375.71 | **82.4%** | 13.55 | 22.72 | 20.59 | 37.58 | 205.3 | 624.0 | 0 | 0 | complete |
| crystalline | — | — | **35%** | **16.24** | **25.26** | 18.2% | 0.48 | 7.62 | 49.81 | 193.27 | 300.7 | 301.2 | 0 | 0 | complete |
| crystalino | — | — | 10% | 12.82 | 15.40 | 0% | — | — | — | — | — | 133.7 | 0 | 0 | exit 11 at 3/20 cold |
| lattice | — | — | 5% | 324.33 | 2,276.77 | 30% | 0.35 | 36.52 | 16.57 | 17.14 | **24.9** | 339.2 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | 445.46 | 447.50 | 28.8% | **0.31** | 308.90 | — | — | 459.3 | 518.8 | 0 | 0 | complete, shutdown timeout |

## crystal-db

| Server | Definition | Type definition | Hover | References | Completion | Rename | Inlay hints | Dirty edits |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill (lightweight) | 94.3% | **96%** | 60% | **80%** | **100%** | **66.7%** | **46.7%** | **85%** |
| marmennill (cold compile) | **97.1%** | **96%** | **62.9%** | **80%** | **100%** | **66.7%** | **46.7%** | **85%** |
| marmennill (disk cache) | **97.1%** | **96%** | **62.9%** | **80%** | **100%** | **66.7%** | **46.7%** | **85%** |
| crystalline | 25.7% | — | 20% | — | 48% | — | — | 35% |
| crystalino | 28.6% | — | 20% | — | 48% | 46.7% | — | 35% |
| lattice | 31.4% | 0% | 8.6% | 15% | 56% | 20% | 6.7% | 5% |
| cr-analyzer | 0% | 0% | 0% | 0% | 0% | 0% | — | 0% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 0% | 251.24 | 269.71 | 80% | 1.22 | 4.89 | 5.65 | 25.18 | 123.9 | **124.6** | 0 | 0 | complete |
| marmennill (cold compile) | **4.285** | — | 0% | 254.26 | 270.05 | **81.2%** | 8.84 | 19.11 | 13.65 | 40.25 | 205.1 | 539.5 | 0 | 0 | complete |
| marmennill (disk cache) | — | **92.66** | **60%** | 163.26 | 264.83 | **81.2%** | 8.77 | 16.64 | 13.12 | 41.65 | 172.4 | 208.0 | 0 | 0 | complete |
| crystalline | — | — | 20% | **16.15** | 30.66 | 16.5% | **0.47** | **0.84** | 5.35 | 230.94 | 291.8 | 300.0 | 0 | 0 | complete |
| crystalino | — | — | 20% | 16.89 | **29.84** | 21.2% | 0.48 | 1.16 | **4.85** | 199.10 | 291.9 | 292.6 | 0 | 0 | complete |
| lattice | — | — | 5% | 331.38 | 423.99 | 17.6% | 0.52 | 324.60 | 23.44 | **23.44** | **28.3** | 259.6 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 424.9 | 0 | 0 | SIGSEGV at 0/20 cold |

## One-shot CLI

| Project | Cursor | Snapshot | `marmennill query hover` ms | `crystal tool context` ms | Context / hover |
| :--- | :--- | :--- | ---: | ---: | ---: |
| lavinmq | `src/lavinmq/amqp/exchange/topic.cr:130:38` | WarmStale | **275.62** | 4,421.07 | 16.04× |
| marmennill | `src/marmennill/lightweight/summary.cr:310:10` | WarmStale | **419.91** | 11,156.60 | 26.57× |
| kemal | `src/kemal/param_parser.cr:27:22` | WarmStale | **125.40** | 1,042.72 | 8.32× |
| crystal-db | `src/db/connection.cr:156:49` | ExactHit | 133.29 | — | — |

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

Executable SHA-256 digests are in the [raw report](./results/0.21.0.json). The [Marmennill](https://github.com/marmenlind/marmennill) binary reported `0.21.0+ec27825`, built cleanly with `-O2 --no-debug` from commit `ec27825` (`a53c3657149453aea64001db3f758814bbc2325f41fc3eef2fa55f4d97643772`). The measured project stayed at `44b5394`. The comparison binaries were prebuilt. Their accompanying checkouts were [Crystalline 0.20.0](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328), [Crystalino 0.20.0](https://github.com/renich/crystalino/tree/53e3692b52d77bb56fea84c1a2e739d448fd46eb), [Lattice 0.9.3](https://codeberg.org/DaZhi-the-Revelator/lattice/src/commit/f252ec15048bf2951218f2182674e6a363cd17f0) and [cr-analyzer 0.1.0](https://github.com/mikeoz32/cr-analyzer/tree/f6b5dc1e480ca87f8de29cd74d1bc327927946ce).

Servers ran over stdio with default flags. The run used a 30-second startup deadline, 15 seconds per serial request, a limit of three consecutive request timeouts and a 180-second session cap. See the [commands and measurement rules](./README.md#reproduce). Pull requests with reproducible server flags, newer commits or corrections are welcome.

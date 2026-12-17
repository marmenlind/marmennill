# Crystal LSP comparison · Marmennill 0.21.0

17 December 2026 · [Reproduction and scoring](./README.md) · [Raw samples and hashes](./results/0.21.0.json) · [Separate cross-language run](./CROSS_LANGUAGE.md)

The comparison covers four pinned projects. The stock Crystal compiler supplied the candidates and answer keys. Each project has 190 `v1` probes randomly sampled (stratified across features) with seed `20261217`. All 760 probes passed compiler verification, including 80 independently compiled edits. The sample covers code instantiated by the selected entry points. Other callers, compilers and seeds can change the results.

Marmennill is measured in three modes: `marmennill (lightweight)` queries the pre-compile AST engine immediately without running `--analyze`, `marmennill (cold compile)` starts with an empty cache and completes a full background compile, and `marmennill (disk cache)` reopens with the compiled snapshot already cached on disk. Across `cold compile` sessions, Marmennill matched 604/680 steady requests and 74/80 edits (`537/680` steady and `62/80` edits in `lightweight` without compiling). All 604 correct steady replies arrived in under 200 ms. In the opening batches it matched 67/80, with none under 200 ms. Local references matched 39/40 and cross-file references 24/40. Local renames matched 28/28 and cross-file renames 17/32.

**Accuracy** uses 35 definitions, 25 type definitions, 35 hovers, 20 reference sets, 25 completions, 15 rename previews, 15 inlay hints and 20 unsaved edits per project. Ten reference sets and eight renames span source files. These require exact identifier ranges, including the declaration. Extra source locations fail even if another entry point would resolve them. A dash means an unadvertised provider. Misses, errors and unattempted probes remain in the denominator for each advertised feature.

**Latency** uses correct replies only. A dash means no sample or event. The opening batch pipelines ten definitions and ten hovers immediately after opening the queried files. Its latency includes queueing and can extend beyond compilation. The two under-200-ms columns count correct replies below 200 ms divided by all 20 opening or 170 steady requests, including unsupported requests. Steady requests are serial. Dirty time starts with the unsaved change. Small samples and different sets of hits limit comparisons between percentiles.

**Process measurements** use launch to the end of reported compiler progress for analysis and launch to the first usable cached state for reopen. A provisional restore can also report a refresh. RSS shows the parent after the steady pass and the largest simultaneous sum for the process tree sampled every 25 ms, in decimal MB. Shared pages can be counted more than once. Status fractions count replies received in the interrupted phase over all scheduled cases there. Shutdown timeouts are separate from request and session timeouts.

Three tools are outside this comparison. The lint-only companion runs alongside Marmennill and advertises no navigation providers. Larimar is an early Tree-sitter framework prototype. Liger is the unmaintained upstream of Lattice. Lattice fixes Liger's `include_declaration` JSON deserialization error.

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
| marmennill (lightweight) | — | — | 5% | 661.20 | 974.85 | 81.2% | 6.03 | 92.11 | 51.96 | **84.78** | 425.8 | **464.5** | 1 | 0 | complete |
| marmennill (cold compile) | 22.026 | — | 0% | 861.78 | 1,234.31 | **96.5%** | 17.31 | 46.60 | **37.42** | 97.96 | 417.6 | 1,979.4 | 1 | 0 | complete |
| marmennill (disk cache) | 10.234 | **339.51** | 30% | 249.35 | 395.02 | **96.5%** | 17.15 | **45.56** | 38.58 | 99.57 | 407.4 | 1,682.2 | 1 | 0 | complete |
| crystalline | **5.347** | — | **40%** | **127.93** | **168.56** | 27.1% | 76.77 | 476.40 | 290.06 | 917.16 | 1,652.6 | 1,669.5 | 0 | 0 | complete |
| crystalino | 5.233 | — | 40% | 121.29 | 164.04 | 8.8% | 54.04 | 835.51 | — | — | — | 1,685.5 | 0 | 0 | exit 11 at 32/170 steady |
| lattice | — | — | 0% | 1,287.76 | 19,724.79 | 19.4% | **2.55** | 487.92 | — | — | **67.0** | 1,290.3 | 1 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 749.6 | 0 | 0 | SIGSEGV during open |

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
| marmennill (lightweight) | — | — | **10%** | 419.66 | 770.20 | 80% | **10.41** | 139.38 | 96.68 | **167.85** | **413.1** | **413.1** | 0 | 0 | complete |
| marmennill (cold compile) | 25.993 | — | 0% | 895.89 | 1,315.56 | **95.3%** | 25.22 | 69.36 | 65.35 | 226.07 | 556.4 | 3,429.2 | 0 | 0 | complete |
| marmennill (disk cache) | 22.772 | **432.66** | 0% | 442.57 | 664.74 | **95.3%** | 26.20 | **61.99** | **64.50** | 408.98 | 555.5 | 3,509.4 | 0 | 0 | complete |
| crystalline | **16.105** | — | **10%** | **364.66** | **376.56** | 30.6% | 135.47 | 1,606.57 | 126.06 | 1,385.47 | 4,623.9 | 4,628.9 | 0 | 0 | complete |
| crystalino | 13.737 | — | 10% | 345.42 | 355.17 | 22.9% | 107.97 | 2,156.38 | — | — | — | 4,299.7 | 0 | 3 | timeout at 74/170 steady, shutdown timeout |
| lattice | — | — | 0% | 11,999.75 | 22,924.91 | 0% | — | — | — | — | — | 2,456.3 | 0 | 8 | timeout at 12/20 cold, shutdown timeout |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 662.9 | 0 | 0 | SIGSEGV during open |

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
| marmennill (lightweight) | — | — | 0% | 330.97 | 342.84 | 73.5% | 1.07 | **5.27** | **7.32** | **16.22** | 113.0 | **122.8** | 0 | 0 | complete |
| marmennill (cold compile) | 5.364 | — | 0% | 360.23 | 376.19 | **82.4%** | 13.04 | 22.94 | 23.25 | 33.79 | 211.5 | 618.1 | 0 | 0 | complete |
| marmennill (disk cache) | **2.499** | **88.13** | 30% | 261.98 | 370.40 | **82.4%** | 12.90 | 21.70 | 22.46 | 37.34 | 204.3 | 607.9 | 0 | 0 | complete |
| crystalline | — | — | **35%** | **16.23** | **25.84** | 18.2% | 0.58 | 7.91 | 50.36 | 192.04 | 301.3 | 301.9 | 0 | 0 | complete |
| crystalino | — | — | 10% | 12.12 | 14.60 | 0% | — | — | — | — | — | 134.2 | 0 | 0 | exit 11 at 3/20 cold |
| lattice | — | — | 5% | 302.28 | 2,194.00 | 30% | 0.34 | 34.88 | 16.80 | 17.51 | **23.3** | 355.7 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | 459.20 | 461.33 | 28.8% | **0.30** | 302.51 | — | — | 459.6 | 518.4 | 0 | 0 | complete, shutdown timeout |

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
| marmennill (lightweight) | — | — | 0% | 249.02 | 264.50 | 80% | 1.16 | 4.84 | **5.10** | 25.30 | 124.3 | **125.0** | 0 | 0 | complete |
| marmennill (cold compile) | **4.415** | — | 0% | 281.20 | 299.26 | **81.2%** | 8.87 | 18.65 | 13.44 | 40.72 | 206.7 | 541.6 | 0 | 0 | complete |
| marmennill (disk cache) | — | **90.85** | **50%** | 164.61 | 272.66 | **81.2%** | 9.05 | 17.27 | 13.40 | 41.57 | 172.1 | 207.5 | 0 | 0 | complete |
| crystalline | — | — | 20% | 16.48 | 30.28 | 16.5% | **0.47** | **0.79** | 5.17 | 185.78 | 308.0 | 317.7 | 0 | 0 | complete |
| crystalino | — | — | 20% | **15.49** | **28.34** | 21.2% | 0.49 | 0.93 | 5.18 | 199.29 | 303.6 | 310.0 | 0 | 0 | complete |
| lattice | — | — | 5% | 327.43 | 421.04 | 17.6% | 0.55 | 326.40 | 22.92 | **22.92** | **30.2** | 258.7 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 434.6 | 0 | 0 | SIGSEGV at 0/20 cold |

## One-shot CLI

| Project | Cursor | Snapshot | `marmennill query hover` ms | `crystal tool context` ms | Context / hover |
| :--- | :--- | :--- | ---: | ---: | ---: |
| lavinmq | `src/lavinmq/amqp/exchange/topic.cr:130:38` | WarmStale | **278.45** | 4,567.07 | 16.40× |
| marmennill | `src/marmennill/lightweight/summary.cr:310:10` | WarmStale | **412.99** | 10,661.23 | 25.81× |
| kemal | `src/kemal/param_parser.cr:27:22` | WarmStale | **126.78** | 1,041.37 | 8.21× |
| crystal-db | `src/db/connection.cr:156:49` | ExactHit | 131.61 | — | — |

Each pair uses the same parameter position in separate processes. Cache preparation and validation are outside the timed interval. The ratio divides context wall time by hover wall time. Context lists variables in scope and hover describes one token.

**Cache state matters.** The snapshot column reports the result of `marmennill --doctor .` after an untimed `query status --wait`. WarmStale indicates a provisional snapshot. ExactHit indicates a validated match. The LavinMQ and Marmennill hovers used compiled snapshots. The library hovers used lightweight inference with a cache present.

On the Marmennill checkout, the LSP restored a provisional snapshot in 432.66 ms and completed its background refresh at 22.772 s. The separate CLI process reported `compiled_snapshot` and returned the hover in 412.99 ms.

## Session outcomes

- Crystalline completed all four projects. On the Marmennill checkout it matched 34/35 definitions and 16/20 edits. Marmennill matched 35/35 and 17/20 respectively.
- Crystalino exited with code 11 during LavinMQ steady requests, reached three consecutive request timeouts on Marmennill, exited with code 11 on Kemal and completed crystal-db.
- Lattice completed three projects. On LavinMQ its parent used 67.0 MB after steady requests and its tree peaked at 1,290.3 MB. On Marmennill, eight opening requests were still pending at the deadline.
- cr-analyzer received SIGSEGV while opening LavinMQ and Marmennill and during the crystal-db opening batch. It finished the Kemal workload and exceeded the shutdown deadline.

## Run conditions

Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, six-CPU container quota and 8 GiB memory limit. Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3 and Shards 0.20.0. Each fresh process used a separate project copy and XDG cache. The reopen process reused the preceding Marmennill cache. The OS page cache and installed compiler cache persisted. These are single observations without repeated trials or confidence intervals.

The [pinned projects](./README.md#inputs) were LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1` and crystal-db `358bd4a`. The two libraries were opened as shipped in every LSP session. The compiler and context command used standalone drivers to instantiate library code. The resulting answer keys may include specializations unavailable to an editor opening the library alone. Marmennill is also one of the measured projects.

Executable SHA-256 digests are in the [raw report](./results/0.21.0.json). The [Marmennill](https://github.com/marmenlind/marmennill) binary reported `0.21.0+5964906`, built cleanly with `-O2 --no-debug` from commit `5964906` (`d088ce328cbdfdf3f7d1292d3cbe36a93af1ee663e76c61ac772f455a5948f0b`). The measured project stayed at `44b5394`. The comparison binaries were prebuilt. Their accompanying checkouts were [Crystalline 0.20.0](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328), [Crystalino 0.20.0](https://github.com/renich/crystalino/tree/53e3692b52d77bb56fea84c1a2e739d448fd46eb), [Lattice 0.9.3](https://codeberg.org/DaZhi-the-Revelator/lattice/src/commit/f252ec15048bf2951218f2182674e6a363cd17f0) and [cr-analyzer 0.1.0](https://github.com/mikeoz32/cr-analyzer/tree/f6b5dc1e480ca87f8de29cd74d1bc327927946ce).

Servers ran over stdio with default flags. The run used a 30-second startup deadline, 15 seconds per serial request, a limit of three consecutive request timeouts and a 180-second session cap. See the [commands and measurement rules](./README.md#reproduce). Pull requests with reproducible server flags, newer commits or corrections are welcome.

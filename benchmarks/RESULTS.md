# Crystal LSP comparison · Marmennill 0.21.0

17 December 2026 · [Reproduction and scoring](./README.md) · [Raw samples and hashes](./results/0.21.0.json) · [Separate cross-language run](./CROSS_LANGUAGE.md)

The comparison covers four pinned projects. The Marmennill sessions and CLI timings were rerun after fixing snapshot construction. The four comparison servers retain their original sessions on the same inputs. The stock Crystal compiler supplied the candidates and answer keys. Each project has 190 `v1` probes randomly sampled (stratified across features) with seed `20261217`. All 760 probes passed compiler verification, including 80 independently compiled edits. The sample covers code instantiated by the selected entry points. Other callers, compilers and seeds can change the results.

Marmennill is measured in three modes: `marmennill (lightweight)` queries the pre-compile AST engine immediately without running `--analyze`, `marmennill (cold compile)` starts with an empty cache and completes a full background compile, and `marmennill (disk cache)` reopens with the compiled snapshot already cached on disk. Across `cold compile` sessions, Marmennill matched 604/680 steady requests and 74/80 edits (`534/680` steady and `62/80` edits in `lightweight` without compiling). All 604 correct steady replies arrived in under 200 ms. In the opening batches it matched 67/80, with none under 200 ms. Local references matched 39/40 and cross-file references 24/40. Local renames matched 28/28 and cross-file renames 17/32.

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
| crystalline | 91.4% | — | 74.3% | — | 96% | — | — | 65% |
| crystalino | 31.4% | — | 22.9% | — | 12% | 13.3% | — | 0% |
| lattice | 45.7% | 0% | 17.1% | 20% | 28% | 26.7% | 0% | 0% |
| cr-analyzer | 0% | 0% | 0% | 0% | 0% | 0% | — | 0% |

| Server | Analysis s | Reopen ms | Open <200ms % | Open p50 ms | Open p95 ms | Steady <200ms % | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Parent MB | Peak tree MB | Errors | Timeouts | Status |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| marmennill (lightweight) | — | — | 5% | 700.44 | 1,099.90 | 81.2% | 6.76 | 105.54 | 60.39 | **97.71** | 426.5 | **465.0** | 1 | 0 | complete |
| marmennill (cold compile) | 14.255 | — | 0% | 845.09 | 1,184.94 | **96.5%** | 17.80 | 50.59 | 39.87 | 104.00 | 416.1 | 1,684.9 | 1 | 0 | complete |
| marmennill (disk cache) | 10.002 | **330.39** | 30% | 247.99 | 397.24 | **96.5%** | 17.70 | **48.06** | **38.83** | 100.06 | 425.7 | 1,671.4 | 1 | 0 | complete |
| crystalline | **7.401** | — | **40%** | **134.38** | **179.44** | 31.8% | 99.61 | 1,044.48 | 291.22 | 1,491.55 | 2,290.1 | 2,290.1 | 0 | 0 | complete |
| crystalino | 6.994 | — | 35% | 162.75 | 206.54 | 8.2% | 97.54 | 1,413.44 | — | — | — | 2,047.5 | 0 | 1 | SIGSEGV at 32/170 steady |
| lattice | — | — | 0% | 1,358.88 | 11,373.22 | 19.4% | **2.75** | 509.50 | — | — | **63.7** | 1,117.9 | 1 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 761.8 | 0 | 0 | exit 11 during open |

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
| marmennill (lightweight) | — | — | **10%** | 435.73 | 793.60 | 79.4% | **10.70** | 133.76 | 82.45 | **189.31** | **412.0** | **412.0** | 0 | 0 | complete |
| marmennill (cold compile) | 26.775 | — | 0% | 932.43 | 1,353.76 | **95.3%** | 26.01 | 69.56 | 80.39 | 249.12 | 549.5 | 3,415.8 | 0 | 0 | complete |
| marmennill (disk cache) | 23.206 | **448.39** | 5% | 468.58 | 686.48 | **95.3%** | 27.70 | **67.27** | **71.69** | 426.17 | 620.5 | 3,526.3 | 0 | 0 | complete |
| crystalline | **15.523** | — | 5% | **395.54** | **406.67** | 29.4% | 141.95 | 1,947.05 | 136.06 | 1,217.40 | 4,333.2 | 4,333.3 | 0 | 0 | complete |
| crystalino | 16.433 | — | 10% | 382.74 | 391.35 | 24.1% | 110.83 | 1,982.64 | — | — | — | 4,615.8 | 0 | 3 | timeout at 74/170 steady, shutdown timeout |
| lattice | — | — | 0% | 14,360.88 | 27,388.02 | 0% | — | — | — | — | — | 2,460.2 | 0 | 8 | timeout at 12/20 cold, shutdown timeout |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 662.4 | 0 | 0 | SIGSEGV during open |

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
| marmennill (lightweight) | — | — | 0% | 359.80 | 372.91 | 73.5% | 1.42 | **5.69** | **7.89** | **16.44** | 112.6 | **122.4** | 0 | 0 | complete |
| marmennill (cold compile) | 5.773 | — | 0% | 373.01 | 386.13 | **82.4%** | 13.86 | 24.28 | 24.43 | 34.06 | 211.3 | 630.4 | 0 | 0 | complete |
| marmennill (disk cache) | **2.672** | **95.04** | 25% | 270.82 | 386.32 | **82.4%** | 14.70 | 25.46 | 23.59 | 38.10 | 205.0 | 621.9 | 0 | 0 | complete |
| crystalline | — | — | **35%** | **15.80** | **24.63** | 18.2% | 0.43 | 8.84 | 52.06 | 202.08 | 299.9 | 300.7 | 0 | 0 | complete |
| crystalino | — | — | 10% | 12.64 | 15.26 | 0% | — | — | — | — | — | 132.1 | 0 | 0 | exit 11 at 3/20 cold |
| lattice | — | — | 5% | 309.87 | 2,700.84 | 30% | 0.37 | 35.50 | 17.99 | 21.57 | **22.6** | 335.9 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | 483.32 | 485.37 | 28.8% | **0.30** | 320.49 | — | — | 457.7 | 516.4 | 0 | 0 | complete, shutdown timeout |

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
| marmennill (lightweight) | — | — | 0% | 261.60 | 275.25 | 80% | 1.17 | 5.29 | 5.25 | 25.15 | 122.3 | **122.9** | 0 | 0 | complete |
| marmennill (cold compile) | **4.788** | — | 0% | 287.89 | 304.45 | **81.2%** | 9.36 | 22.09 | 19.79 | 41.84 | 204.7 | 550.8 | 0 | 0 | complete |
| marmennill (disk cache) | — | **104.45** | **45%** | 178.27 | 288.71 | **81.2%** | 10.22 | 20.82 | 15.09 | 45.67 | 170.7 | 206.4 | 0 | 0 | complete |
| crystalline | — | — | 20% | 18.20 | 31.24 | 16.5% | **0.48** | **0.90** | **5.08** | 201.97 | 309.7 | 316.9 | 0 | 0 | complete |
| crystalino | — | — | 20% | **16.54** | **30.25** | 21.2% | 0.51 | 1.15 | 5.42 | 200.85 | 308.2 | 308.9 | 0 | 0 | complete |
| lattice | — | — | 5% | 331.74 | 428.93 | 17.6% | 0.78 | 375.32 | 24.84 | **24.84** | **27.7** | 258.7 | 0 | 0 | complete |
| cr-analyzer | — | — | 0% | — | — | 0% | — | — | — | — | — | 434.3 | 0 | 0 | SIGSEGV at 0/20 cold |

## One-shot CLI

| Project | Cursor | Snapshot | `marmennill query hover` ms | `crystal tool context` ms | Context / hover |
| :--- | :--- | :--- | ---: | ---: | ---: |
| lavinmq | `src/lavinmq/amqp/exchange/topic.cr:130:38` | WarmStale | **335.58** | 4,706.34 | 14.02× |
| marmennill | `src/marmennill/lightweight/summary.cr:310:10` | WarmStale | **427.78** | 11,598.83 | 27.11× |
| kemal | `src/kemal/param_parser.cr:27:22` | WarmStale | **132.00** | 1,175.36 | 8.90× |
| crystal-db | `src/db/pool.cr:22:64` | ExactHit | **130.75** | 976.32 | 7.47× |

Each pair uses the same parameter position in separate processes. Cache preparation and validation are outside the timed interval. The ratio divides context wall time by hover wall time. Context lists variables in scope and hover describes one token.

**Cache state matters.** The snapshot column reports the result of `marmennill --doctor .` after an untimed `query status --wait`. WarmStale indicates a provisional snapshot. ExactHit indicates a validated match. The LavinMQ and Marmennill hovers used compiled snapshots. The library hovers used lightweight inference with a cache present.

On the Marmennill checkout, the LSP restored a provisional snapshot in 448.39 ms and completed its background refresh at 23.206 s. The separate CLI process reported `compiled_snapshot` and returned the hover in 427.78 ms.

## Session outcomes

- Crystalline completed all four projects. On the Marmennill checkout it matched 34/35 definitions and 16/20 edits. Marmennill matched 35/35 and 17/20 respectively.
- Crystalino received SIGSEGV on LavinMQ, reached three consecutive request timeouts on Marmennill, exited with code 11 on Kemal and completed crystal-db. A [separate Kemal retry](./results/crystalino-kemal.json) with `--no-mid-compile` received SIGSEGV after five steady replies. The retry is excluded from all tables. These observations do not establish a cause.
- Lattice completed three projects. On LavinMQ its parent used 63.7 MB after steady requests and its tree peaked at 1,117.9 MB. On Marmennill, eight opening requests were still pending at the deadline.
- cr-analyzer exited with code 11 while opening LavinMQ and received SIGSEGV while opening Marmennill and during the crystal-db opening batch. It finished the Kemal workload and exceeded the shutdown deadline. Positive exit code 11 and termination by signal 11 are recorded separately.

## Run conditions

Ubuntu 26.04.1 x86-64 on Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, six-CPU container quota and 8 GiB memory limit. Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3 and Shards 0.20.0. Each fresh process used a separate project copy and XDG cache. The reopen process reused the preceding Marmennill cache. The OS page cache and installed compiler cache persisted. These are single observations without repeated trials or confidence intervals.

The [pinned projects](./README.md#inputs) were LavinMQ `21a0b11`, Marmennill `44b5394`, Kemal `75d5ef1` and crystal-db `358bd4a`. The two libraries were opened as shipped in every LSP session. The compiler and context command used standalone drivers to instantiate library code. The resulting answer keys may include specializations unavailable to an editor opening the library alone. Marmennill is also one of the measured projects.

Executable SHA-256 digests are in the [raw report](./results/0.21.0.json). The [Marmennill](https://github.com/marmenlind/marmennill) binary reported `0.21.0+9ef62b5`. It was built with `-O2 --no-debug` from that revision with the nil-safe `resolved_type?` lookup in `Utils.resolve_path`. The measured project stayed at `44b5394`. The comparison binaries were prebuilt. Their accompanying checkouts were [Crystalline 0.20.0](https://github.com/elbywan/crystalline/tree/a5f6f1bb9d55decf507138da7b2c47628ee15328), [Crystalino 0.20.0](https://github.com/renich/crystalino/tree/53e3692b52d77bb56fea84c1a2e739d448fd46eb), [Lattice 0.9.3](https://codeberg.org/DaZhi-the-Revelator/lattice/src/commit/f252ec15048bf2951218f2182674e6a363cd17f0) and [cr-analyzer 0.1.0](https://github.com/mikeoz32/cr-analyzer/tree/f6b5dc1e480ca87f8de29cd74d1bc327927946ce).

Servers ran over stdio with default flags. The run used a 30-second startup deadline, 15 seconds per serial request, a limit of three consecutive request timeouts and a 180-second session cap. See the [commands and measurement rules](./README.md#reproduce). Pull requests with reproducible server flags, newer commits or corrections are welcome.

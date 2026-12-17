# Crystal LSP comparison · Marmennill 0.21.0

**17 December 2026** · [Run it yourself](./README.md) · [Raw timings, counts, misses and binary hashes](./results/0.21.0.json)

See the [cross-language comparison](./CROSS_LANGUAGE.md) for a separate run against gopls, rust-analyzer, ZLS, typescript-language-server and Pyright. The probe mix, cache controls and memory sampling differ between the two runs.

Marmennill answered 55 of 56 LavinMQ tasks and 53 of 55 crystal-db tasks exactly, with the same results on reopen. It matched all 16 unsaved edits. On LavinMQ, Crystalline completed cold analysis sooner (7.68 s versus 13.37 s). Marmennill used less parent memory at the end of the session (370 MB versus 2,252 MB) and had a lower steady p95 (34 ms versus 914 ms). Marmennill's separate compiler worker peaked at 1,407 MB.

**Read the percentages per column.** Each suite has 10 definitions, 8 or 7 type definitions respectively, 10 hovers, 5 local reference sets, 7 completion checks, 8 dirty hovers, 4 local renames and 4 type hints. A dash in the accuracy table means the server did not advertise that provider or the session failed. A zero means it advertised the feature and none of these answers matched. No server gets credit for a fast but incorrect answer.

**Read the timings alongside coverage.** The latency columns show p50 / p95 in milliseconds for non-error responses, including empty results. The query mixes differ across servers. With eight dirty edits, p95 is the maximum. Analysis is time from process launch to the end of reported compiler progress. Reopen is the first usable cached state. First navigation times the initial definition only. A miss means it returned no correct target. Missing progress, workers or samples are shown as dashes. Errors count JSON-RPC error responses. Orphans count observed `--analyze` workers still alive after shutdown.

## LavinMQ

| Server | Definition | Type definition | Hover type | References | Completion | Dirty edits | Rename | Inlay hints |
|---|---|---|---|---|---|---|---|---|
| marmennill | 100% | 100% | 100% | 100% | 100% | 100% | 100% | 75% |
| marmennill (reopen) | 100% | 100% | 100% | 100% | 100% | 100% | 100% | 75% |
| crystalline | 100% | — | 70% | — | 100% | 37.5% | — | — |
| crystalino | — | — | — | — | — | — | — | — |
| lattice | 70% | 0% | 0% | 60% | 57.1% | 0% | 50% | 25% |
| liger | 70% | — | 0% | 0% | 0% | 0% | 50% | — |
| cr-analyzer | 80% | 62.5% | 0% | 100% | 71.4% | 0% | 100% | — |
| larimar | — | — | — | — | 0% | — | — | 0% |
| ameba-ls | — | — | — | — | — | — | — | — |

| Server | Analysis s | Reopen ms | First nav ms | Steady ms | Compiling ms | Dirty ms | Parent MB | Worker MB | Crashes | Timeouts | Orphans | Errors |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| marmennill | 13.366 | — | 357.75 | 16.39 / 33.70 | 4.11 / 10.13 | 34.33 / 105.91 | 370.4 | 1407.2 | 0 | 0 | 0 | 0 |
| marmennill (reopen) | 9.648 | 163.57 | 223.82 | 16.64 / 33.95 | 17.73 / 34.59 | 34.04 / 303.67 | 464.4 | 1411.1 | 0 | 0 | 0 | 0 |
| crystalline | 7.684 | — | 114.16 | 24.78 / 914.18 | 45.88 / 221.65 | 98.57 / 1010.40 | 2252.4 | — | 0 | 0 | 0 | 0 |
| crystalino | — | — | 114.43 | — | 39.28 / 196.44 | — | — | — | 1 | 0 | 0 | 0 |
| lattice | — | — | miss | 0.68 / 4674.31 | — | 327.87 / 368.05 | 46.3 | — | 0 | 0 | 0 | 0 |
| liger | — | — | miss | 0.69 / 660.96 | — | 349.09 / 411.95 | 49.3 | — | 0 | 0 | 0 | 5 |
| cr-analyzer | — | — | 16730.07 | 0.20 / 1.58 | — | 230.67 / 395.67 | 756.8 | — | 0 | 1 | 0 | 0 |
| larimar | — | — | — | 0.29 / 1.03 | — | — | 73.9 | — | 0 | 0 | 0 | 7 |
| ameba-ls | — | — | — | — | — | — | 15.5 | — | 0 | 0 | 0 | 0 |

One-shot cached hover took 258.82 ms. Restore state was `warm_stale`.

A separate `crystal tool context` process took 4916.08 ms.

### Crystalino follow-up on LavinMQ

Crystalino exited with signal 11 during compilation. Its seven completed mid-compile requests are shown above. A [second run](./results/crystalino-lavinmq.json) kept the first lookup and omitted the extra requests during compilation. It completed all 39 probes for its advertised providers and matched 31. One successful retry cannot establish what caused the crash.

| Server | Definition | Type definition | Hover type | References | Completion | Dirty edits | Rename | Inlay hints |
|---|---|---|---|---|---|---|---|---|
| crystalino | 100% | — | 80% | — | 100% | 25% | 100% | — |

| Server | Analysis s | Reopen ms | First nav ms | Steady ms | Compiling ms | Dirty ms | Parent MB | Worker MB | Crashes | Timeouts | Orphans | Errors |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| crystalino | 6.875 | — | 118.93 | 41.30 / 1037.85 | — | 142.05 / 459.53 | 2010.6 | — | 0 | 0 | 0 | 0 |

```sh
python3 benchmarks/run_benchmarks.py --project lavinmq --no-mid-compile \
  --server crystalino="$(command -v crystalino)" --output /tmp/crystalino-quiescent.json
```

## crystal-db

| Server | Definition | Type definition | Hover type | References | Completion | Dirty edits | Rename | Inlay hints |
|---|---|---|---|---|---|---|---|---|
| marmennill | 100% | 71.4% | 100% | 100% | 100% | 100% | 100% | 100% |
| marmennill (reopen) | 100% | 71.4% | 100% | 100% | 100% | 100% | 100% | 100% |
| crystalline | 70% | — | 50% | — | 71.4% | 87.5% | — | — |
| crystalino | 80% | — | 60% | — | 85.7% | 100% | 100% | — |
| lattice | 50% | 0% | 0% | 20% | 0% | 0% | 0% | 0% |
| liger | 50% | — | 0% | 0% | 0% | 0% | 25% | — |
| cr-analyzer | 70% | 42.9% | 0% | 100% | 57.1% | 0% | 100% | — |
| larimar | — | — | — | — | 0% | — | — | 0% |
| ameba-ls | — | — | — | — | — | — | — | — |

| Server | Analysis s | Reopen ms | First nav ms | Steady ms | Compiling ms | Dirty ms | Parent MB | Worker MB | Crashes | Timeouts | Orphans | Errors |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| marmennill | 4.347 | — | 266.53 | 8.90 / 18.42 | 1.26 / 12.12 | 12.38 / 34.56 | 221.6 | 369.3 | 0 | 0 | 0 | 0 |
| marmennill (reopen) | — | 89.27 | 112.35 | 8.62 / 15.75 | — | 12.30 / 34.27 | 173.0 | — | 0 | 0 | 0 | 0 |
| crystalline | — | — | 35.29 | 2.14 / 11.97 | — | 5.90 / 31.32 | 320.0 | — | 0 | 0 | 0 | 0 |
| crystalino | — | — | 38.95 | 0.89 / 20.18 | — | 5.22 / 26.47 | 293.3 | — | 0 | 0 | 0 | 0 |
| lattice | — | — | miss | 0.42 / 571.82 | — | 29.74 / 40.46 | 25.0 | — | 0 | 0 | 0 | 0 |
| liger | — | — | miss | 1.45 / 597.97 | — | 27.56 / 36.84 | 18.4 | — | 0 | 0 | 0 | 5 |
| cr-analyzer | — | — | miss | 0.23 / 1.31 | — | 74.21 / 128.31 | 417.9 | — | 0 | 1 | 0 | 0 |
| larimar | — | — | — | 0.18 / 0.55 | — | — | 72.1 | — | 0 | 0 | 0 | 7 |
| ameba-ls | — | — | — | — | — | — | 14.2 | — | 0 | 0 | 0 | 0 |

One-shot cached hover took 116.43 ms. Restore state was `ready`.

A separate `crystal tool context` process took 931.95 ms.

## What happened in these sessions

- **Marmennill** restored LavinMQ in 164 ms. Its version macro invokes a shell command, so the server marked the snapshot provisional and completed a background refresh at 9.65 s. The library restored in 89 ms without a new worker. The [snapshot architecture](../docs/ARCHITECTURE.md) lets the parent keep navigation data after the compiler exits. In the dirty cases, new locals exercise inference inside edited methods and later reads exercise line remapping. The LSP results measure the answers, without attributing an individual answer to a particular inference path.
- **The three misses** were a suppressed hint on `lock = DataDirLock.new(...)` (the type is explicit in the constructor) and two missing type-definition locations for `cnn` and `tx` in nested blocks in `src/db/database.cr`. The library has no application target that specializes those blocks during the LSP run.
- **Crystalline** builds a lightweight index and runs compiler analysis in the server process. It reached the first LavinMQ definition quickly and matched all ten scored definitions there. Some hover results were broader than the compiled types. For instance, it included `String` alongside `Array(String)` for `argv`. Five of eight dirty LavinMQ lookups missed. Neither Crystalline nor Crystalino selected an executable target from crystal-db's manifest.
- **Crystalino** also combines a lightweight index with in-process analysis. Its LavinMQ process closed stdout during the concurrent pass. The exit code establishes the failure, without establishing its cause. On crystal-db it completed the run and matched every local rename and dirty hover.
- **Lattice** uses a persistent symbol index and syntax-based resolution. **Liger** also scans symbols. Both implementations can invoke `crystal tool context` for individual queries. Small parent RSS excludes those helpers. Both initially returned a standard-library `run` for the broker and a channel's `close` for the database. Some hovers returned assignment text instead of a type. Liger returned five errors per project because its reference handler expected `include_declaration` when the LSP client sent `includeDeclaration`.
- **cr-analyzer** builds a Facet index of the workspace, dependencies and standard library. The first LavinMQ request took 16.73 s. Subsequent reference and rename requests matched every local range. Several hovers returned just the identifier. On both projects the server logged an unhandled shutdown request, exceeded the five-second shutdown deadline and exited with code 0 after exit and EOF.
- **Larimar** advertised completion and inlay hints. The completion provider tried to open `src/larimar.cr` in both workspaces, returning seven errors per project. Its hint provider uses a placeholder type. Its steady latency here covers four non-error hint replies.
- **Ameba LS** provides lint diagnostics and code actions. It initialized and opened the files in each project. None of the navigation or editing providers in this workload were advertised. These tables say nothing about lint accuracy.

## Checking how an edited method gets its type

The LSP hover response does not identify the inference path. In a separate [MCP session](../README.md#built-in-mcp-for-coding-agents), we checked the source headers on a disposable LavinMQ checkout. These checks use disk edits and are outside the timed LSP results.

To reproduce, start `marmennill --mcp --workspace /path/to/lavinmq` and call `crystal_project_status` with `{"wait_for_compile":true}`. In `src/lavinmq/launcher.cr`, insert the listed text with the same indentation as the following line. Save and immediately call `crystal_hover` with the file, line and symbol below. Restore the original file and wait for compilation again before each case.

| Insert before original line | Hover after the edit | Returned type | Source while refreshing |
| --- | --- | --- | --- |
| 119 · `# Lock the data directory.` | 194 · `amqp_server` | `LavinMQ::Server` | `dirty_snapshot_reused` |
| 119 · `audit_lock = lock` | 194 · `amqp_server` | `LavinMQ::Server` | `lightweight_fallback` |
| 222 · `broker = amqp_server` then `broker.to_s` on a new line | 223 · `broker` | `LavinMQ::AMQP::Server` | `compiler_seeded_body` |

## Environment and reproduction

Single sequential run on Ubuntu 26.04.1 x86-64, Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, container quota of six CPUs and 8 GiB RAM. Python 3.14.4, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3. Memory is decimal MB from Linux procfs. These are individual observations on one machine. Source selection, disk caches, toolchain versions and background load can change the numbers substantially.

| Binary | Version | Source revision |
| --- | --- | --- |
| [Marmennill](https://github.com/marmenlind/marmennill) | 0.21.0+30c9183 | `30c9183bbfb8c5c03cef392613992ab23cebe1ca` |
| [Crystalline](https://github.com/elbywan/crystalline) | 0.20.0+a5f6f1b | `a5f6f1bb9d55decf507138da7b2c47628ee15328` |
| [Crystalino](https://github.com/renich/crystalino) | 0.20.0+53e3692 | `53e3692b52d77bb56fea84c1a2e739d448fd46eb` |
| [Lattice](https://codeberg.org/DaZhi-the-Revelator/lattice) | 0.9.3 | `f252ec15048bf2951218f2182674e6a363cd17f0` |
| [Liger](https://github.com/navid-m/liger) | 0.1.3 | `0be296eabc18ddf19a51412f2b36e7748765c19d` |
| [cr-analyzer](https://github.com/mikeoz32/cr-analyzer) | 0.1.0 | `f6b5dc1e480ca87f8de29cd74d1bc327927946ce` |
| [Larimar](https://github.com/nobodywasishere/larimar) | 0.1.0 | `897f385c7b809cd0d1ab1402c220bc47ed3523f3` |
| [Ameba LS](https://github.com/crystal-ameba/ameba-ls) | 0.2.1-dev | `ab815324490a8f002a42b5af6cb27c4663e28365` |

Marmennill was built with `-O2 --no-debug`. Other binaries were prebuilt. The table records their accompanying checkouts and uses manifest versions where the server lacks a version command. The raw report identifies the exact executables by SHA-256.

Each server ran with its default configuration on Crystal 1.22.3. If a different flag, environment setting or newer commit improves another server's coverage or avoids a failure, pull requests updating `benchmarks/` are very welcome. Larimar used `libtree-sitter.so.0.27` and [tree-sitter-crystal](https://github.com/crystal-lang-tools/tree-sitter-crystal/tree/50ca9e6fcfb16a2cbcad59203cfd8ad650e25c49). Put the runtime library on the loader path and list the parent of the built `tree-sitter-crystal` directory in `parser-directories` in `$XDG_CONFIG_HOME/tree-sitter/config.json`.

Follow the [setup commands and matching rules](./README.md). With these binaries on PATH, run from the repository root.

```sh
benchmarks/setup_corpora.sh
python3 benchmarks/verify_probes.py
python3 benchmarks/run_benchmarks.py --context --verbose
```

The measured source trees matched LavinMQ `21a0b1169a38f01b23eabb3743a8984d217475b1` and crystal-db `358bd4a58955bdaca2ece566fe11cf51ed33e792`. The run used existing copies selected with `--lavinmq-dir` and `--crystal-db-dir`, and explicit `--server` paths as in the guide. The optional CLI baseline used `src/lavinmq/launcher.cr:119:7` with `src/lavinmq.cr`, and `src/db.cr:132:7` with [the dummy driver example](./db_example.cr). The one-shot hover used those same cursor positions on the original projects.

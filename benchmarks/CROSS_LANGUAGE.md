# Cross-language LSP benchmark (Marmennill 0.21.0)

18 December 2026 / [Raw JSON traces](./cross_language/results/0.21.0.json) / [Probe fixtures](./cross_language/probes/) / [Runner](./cross_language/run_cross_language.py)

> Documented by an AI assistant on behalf of Olle Marmenlind. Tables below are verified against [cross_language/results/0.21.0.json](./cross_language/results/0.21.0.json) by `benchmarks/test_cross_language.py`.

## Scope and caveats

This benchmark measures startup, request latency, and resident memory across seven workloads in six languages (25,097–44,162 lines of production code each). Marmennill runs on both `lavinmq` and `marmennill`; every other server runs on one project in its own language.

- Each row pairs a different language, compiler toolchain, and codebase, so these numbers give ecosystem context rather than an apples-to-apples server ranking.
- [Workload response checks](#workload-response-verification) act as a validity gate so empty or wrong replies never enter timing distributions.
- Readiness signals and background work differ by server, and the first valid definition can arrive before full analysis completes. Single run per workload.

## Source trees

| Language | Project | Commit | Files | Nonblank LOC | Total LOC |
| :--- | :--- | :--- | ---: | ---: | ---: |
| Crystal | [cloudamqp/lavinmq](https://github.com/cloudamqp/lavinmq/tree/21a0b1169a38f01b23eabb3743a8984d217475b1) | `21a0b1169a38f01b23eabb3743a8984d217475b1` | 257 | 33,363 | 37,245 |
| Crystal | [marmenlind/marmennill](https://github.com/marmenlind/marmennill/tree/44b539426cb5745591663a13b2b3f6b5cc8ceb93) | `44b539426cb5745591663a13b2b3f6b5cc8ceb93` | 99 | 32,431 | 35,744 |
| Go | [coredns/coredns](https://github.com/coredns/coredns/tree/33e3c3a6dc9dfcd22d8f556e614c2f7afe271b7e) | `33e3c3a6dc9dfcd22d8f556e614c2f7afe271b7e` | 351 | 38,461 | 44,162 |
| Rust | [bytebeamio/rumqtt](https://github.com/bytebeamio/rumqtt/tree/e886a788935d1b78a666b45124b9036cd6d14002) | `e886a788935d1b78a666b45124b9036cd6d14002` | 108 | 21,602 | 25,097 |
| Zig | [zigtools/zls](https://github.com/zigtools/zls/tree/7485feeeda45d1ad09422ae83af73307ab9e6c9e) | `7485feeeda45d1ad09422ae83af73307ab9e6c9e` | 41 | 27,469 | 31,297 |
| TypeScript | [honojs/hono](https://github.com/honojs/hono/tree/aa9467bcdbb4fc82e2b94c12d6d7cf2692c432d6) | `aa9467bcdbb4fc82e2b94c12d6d7cf2692c432d6` | 157 | 23,360 | 25,528 |
| Python | [aio-libs/aiohttp](https://github.com/aio-libs/aiohttp/tree/9d1c5ca7d5c4d3b33cdaa044e655a92d7b598993) | `9d1c5ca7d5c4d3b33cdaa044e655a92d7b598993` | 51 | 22,931 | 27,214 |

[Counting rules](./cross_language/workload.py) include Git-tracked files under `src/` (LavinMQ, Marmennill, ZLS, Hono), the module root (CoreDNS), `rumqttc/src/` and `rumqttd/src/` (rumqtt), and `aiohttp/` (aiohttp). Tests, fixtures, examples, benchmarks, fuzz targets, vendored code, inline Rust `#[cfg(test)]` modules, Zig `test` blocks, and two CoreDNS generators are excluded. Counts include comments and checked-in generated source; servers can still load tests, dependencies, and standard libraries.

## Performance and memory

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/cross-language-scorecard-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/cross-language-scorecard-light.svg">
  <img alt="Cross-language LSP benchmark scorecard and startup and memory bars" src="./assets/cross-language-scorecard-light.svg" width="100%">
</picture>

Bold values mark the best result in each numeric column.

| Server | Project | Cold first nav ms | Cold analysis s | Warm first nav ms | Warm ready ms | Steady p50 ms | Steady p95 ms | Dirty p50 ms | Dirty p95 ms | Steady parent MB | Peak tree MB |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill | lavinmq | **402.29** | 21.192 | 236.76 | 173.58 | 17.00 | 57.68 | 75.21 | 101.58 | 364.6 | 1,956.9 |
| marmennill | marmennill | 617.46 | 28.058 | 338.35 | 237.77 | 24.99 | 92.41 | 113.39 | 202.88 | 475.8 | 3,308.5 |
| gopls | coredns | 7,718.85 | 12.450 | 824.23 | 893.47 | **0.39** | **3.26** | **13.35** | **15.53** | 3,563.1 | 3,593.9 |
| rust-analyzer | rumqtt | 13,514.81 | 39.461 | 4,309.15 | 4,795.83 | 10.34 | 155.01 | 89.33 | 183.89 | 1,644.8 | 3,713.7 |
| zls | zls | 15,403.70 | 15.352 | **170.32** | **71.50** | 0.48 | 5.04 | 15.14 | 27.48 | **25.6** | 922.0 |
| typescript-language-server | hono | 2,124.81 | **2.294** | 2,170.40 | 2,340.44 | 1.54 | 43.18 | 16.98 | 21.15 | 69.1 | 1,089.1 |
| pyright | aiohttp | 1,257.46 | 2.386 | 1,344.10 | 2,382.10 | 0.48 | 34.09 | 56.23 | 77.15 | 336.7 | **336.7** |

### Trade-offs in these numbers

- **Where Marmennill does well:** Cold first cross-file jump (`402 ms` on LavinMQ, `617 ms` on Marmennill via the pre-compile engine), fast warm snapshot reopen (`174–238 ms`), and moderate steady parent RAM (`365–476 MB`, far below `gopls` at `3,563 MB` and `rust-analyzer` at `1,645 MB`).
- **Where mature peers win:** `gopls`, `zls`, `pyright`, and `typescript-language-server` answer steady requests in `0.39–1.54 ms` median (compared to `17–25 ms` on Marmennill `3301877`), and `gopls`, `rust-analyzer`, `typescript-language-server`, and `pyright` publish live cross-file type errors while typing on unsaved edits (Marmennill refreshes full project type diagnostics on save).

### Timing and readiness rules

- **First navigation:** Launch to the first verified cross-file definition. After opening the five probe files, the runner polls every 100 ms until success or a final attempt after readiness.
- **Cold analysis and warm ready:** Launch to the server's completion signal plus 750 ms of quiet (quiet window excluded). Missing signals fail the run:
  - **Marmennill:** `marmennill/projectStatus` (`ready`) or `workspace/compile` progress end; warm ready counts the first usable snapshot (`warm_stale` on both projects, refreshed in the background).
  - **gopls:** `verboseWorkDoneProgress` enabled; waits for workspace setup, initial diagnostics, and opened-file diagnostics.
  - **rust-analyzer:** `experimental/serverStatus` (`quiescent: true`) plus indexing and `cargo check` progress completion.
  - **ZLS:** Diagnostics for all five files, build configuration load success, and compiler subprocess quiet.
  - **Pyright and typescript-language-server:** Diagnostics for all five files and no active progress (does not imply a whole-project type check).
- **Steady and dirty latency:** Nearest-rank percentiles over correct replies only. Steady covers 24 serial requests after analysis, while 2 rename previews are verified separately. Dirty covers 4 unsaved 3-line insertions, timing a hover on the new local and a definition 3 lines below from right before `didChange`, then restoring the buffer (with 8 correct dirty replies, `p95` is the maximum).

| Server | Project | Steady tree MB | Peak parent MB | Peak single child MB | Peak children MB | Peak tree MB |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| marmennill | lavinmq | 364.6 | 364.6 | 1,707.6 | 1,707.6 | 1,956.9 |
| marmennill | marmennill | 475.8 | 490.3 | 3,034.6 | 3,034.6 | 3,308.5 |
| gopls | coredns | 3,593.9 | 3,563.1 | 121.8 | 257.5 | 3,593.9 |
| rust-analyzer | rumqtt | 1,770.7 | 2,253.4 | 399.0 | 1,496.9 | 3,713.7 |
| zls | zls | **242.1** | **25.6** | 548.5 | 896.9 | 922.0 |
| typescript-language-server | hono | 1,089.1 | 69.1 | 720.7 | 1,020.1 | 1,089.1 |
| pyright | aiohttp | 336.7 | 336.7 | **9.7** | **9.7** | **336.7** |

Memory is reported in decimal MB, sampled every 25 ms from Linux `/proc/<pid>/stat` across the process group, session, and recursive descendants. `Steady tree MB` is one simultaneous sample after the cold workload; `Peak tree MB` is the largest simultaneous sum of parent plus children (separate peak columns can occur at different instants). Shared pages can count more than once, and sub-25 ms peaks can be missed.

## Workload response verification

The 30 hand-selected probes per workload gate which responses count as valid. These totals are not cross-language accuracy ceilings: `gopls` and `tsserver` build on explicit package or module boundaries, `rust-analyzer`'s `{unknown}` rate depends on proc-macros and traits, ZLS leaves some `comptime` unevaluated, Pyright depends on annotations, and Crystal infers types across the whole program from an entry point. See [RESULTS.md](./RESULTS.md) for the 760-probe shared-compiler Crystal comparison.

| Server | Project | Definition | Hover | Type definition | References | Completion | Rename | Dirty pairs | Total |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill | lavinmq | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| marmennill | marmennill | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| gopls | coredns | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| rust-analyzer | rumqtt | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| zls | zls | 6/6 | 6/6 | 3/4 | 0/4 | 4/4 | 2/2 | 4/4 | 25/30 |
| typescript-language-server | hono | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| pyright | aiohttp | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |

The [seven fixtures](./cross_language/probes/) anchor one-based lines and symbols converted to UTF-16 offsets and verified against each clean checkout before launch:

- **Definition and type definition:** Require the expected file and declaration line (`@std/` resolves to toolchain stdlib or stubs; either concrete target of LavinMQ's union dispatch passes).
- **Hover:** Requires the expected concrete type in the signature or type block (`any`, `unknown`, bare names, or wider unions fail).
- **References and rename:** Require exact production identifier range multisets across files (including declaration) and exact requested replacement text on previewed local renames.
- **Completion and dirty pairs:** Require the expected member in dot completion; dirty pairs require both the new local's inferred type and the shifted definition below the edit.

Six workloads passed `30/30`. On ZLS, probe 13 returned no type definition for `handle`, and probes 17–20 omitted cross-file references outside `src/DocumentStore.zig`, leaving 19 steady latency samples.

## Diagnostics and editor features

| Server | Project | Type error ms | Call hierarchy | Type hierarchy | Implementation | Import fix | Import completion | Extract function | Disk MB |
| :--- | :--- | ---: | :---: | :---: | :---: | :---: | :---: | :---: | ---: |
| marmennill | lavinmq | — | — | — | — | — | — | — | 41.9 |
| marmennill | marmennill | — | — | — | — | — | — | — | 41.9 |
| gopls | coredns | **41.89** | yes | yes | yes | yes | yes | yes | 45.9 |
| rust-analyzer | rumqtt | 1,184.83 | yes | — | yes | yes | — | yes | 44.7 |
| zls | zls | — | — | — | — | — | — | — | **17.4** |
| typescript-language-server | hono | 398.64 | yes | — | yes | yes | yes | yes | 26.8 + 124.7 Node |
| pyright | aiohttp | 698.95 | yes | — | — | — | — | — | 19.5 + 124.7 Node |

- **Type error ms:** Separate warm observation after analysis. Replaces one argument at a cross-file call with an incompatible type (same arity) and waits up to 3 seconds for an error diagnostic on that line (`—` means no error arrived in time). Marmennill runs full project type diagnostics on save rather than while typing.
- **Hierarchy and implementation:** Recorded from advertised LSP server capabilities.
- **Import fix, import completion, and extract function:** Checked via code actions and completion additional text edits without applying changes (`—` means no matching offer).
- **Disk MB:** Native server binary size, or installed npm package files plus Node shown separately (excluding compilers, system libraries, dependencies, and caches).

## Environment and reproduction

Ubuntu 26.04.1 LTS x86-64, Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, 6-CPU container quota, 8 GiB RAM limit. Full SHA-256 digests are in [cross_language/results/0.21.0.json](./cross_language/results/0.21.0.json).

- **Crystal:** Marmennill `0.21.0+3301877` (`-O2 --no-debug`, SHA `f944eb48...`), Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0.
- **Go:** Go 1.27.5, `gopls` v0.25.0.
- **Rust:** rustup 1.29.3, rustc 1.100.1, Cargo 1.100.1, `rust-src`, `rust-analyzer` `0.3.3154-standalone` (2026-12-14).
- **Zig:** Zig 0.14.0, ZLS 0.14.0.
- **TypeScript:** Node 22.22.2, npm 9.2.0, pnpm 12.6.0, `typescript-language-server` 6.1.0, TypeScript 6.0.3 (`tsserver`).
- **Python:** Python 3.14.4, Pyright 1.1.414 (`pyright-langserver --stdio`).

### Run locally (Linux x86-64)

Requires a disposable Linux x86-64 host with `/proc`, cgroup v2, seccomp support, Git, curl, Bash, tar, gzip, Python 3.14, Node 22 with npm, C/C++ build tools, `pkg-config`, OpenSSL dev headers, Crystal, Shards, and matching LLVM dev files. Only run trusted sources.

```sh
shards install
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug
benchmarks/cross_language/setup_ecosystem.sh
python3 benchmarks/cross_language/run_cross_language.py --output /tmp/cross-language.json
python3 -m unittest discover -s benchmarks
```

`setup_ecosystem.sh` populates `/tmp/xlang-tools` and `/tmp/xlang-corpora` (start with both paths empty) and installs all frozen dependencies offline before timing starts. `run_cross_language.py` installs a seccomp filter blocking IPv4 and IPv6 socket creation for itself and child processes so no network downloads occur during measurement.

Each workload runs a cold process with empty caches followed immediately by a warm process reusing the workspace and caches on disk. Pass `--language crystal`, `--language crystal_marmennill`, or `--verbose` to filter workloads or inspect startup events and misses.

# Cross-language LSP benchmark · Marmennill 0.21.0

**18 December 2026** · [Raw timings, outcomes, progress events and RSS samples](./cross_language/results/0.21.0.json) · [Probe definitions](./cross_language/probes/) · [Runner](./cross_language/run_cross_language.py)

## Scope and caveats

This run measures startup, request latency and resident memory on seven workloads across six languages. Each row covers one server, one toolchain and one project. Marmennill runs on both LavinMQ and Marmennill. The other servers each run on one project. The source trees contain 25,097–44,162 lines of production code.

The [response checks](#workload-response-verification) filter which replies enter the timing distributions. Readiness signals and background work vary by server, and the first correct definition can arrive before full analysis finishes. Single run per server and project.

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

CoreDNS is the Go project. The Rust source count covers the MQTT client and broker. The editor opens the workspace root. ZLS itself is the Zig project and built successfully with the selected Zig release.

[Counting rules](./cross_language/workload.py) use Git-tracked files with the language extension. Roots are `src/` for LavinMQ, Marmennill, ZLS and Hono, the module root for Go, `rumqttc/src/` and `rumqttd/src/` for Rust, and `aiohttp/` for Python. The same path filter omits tests, fixtures, examples, benchmarks, fuzz targets and vendored trees. The Go count also excludes two standalone generators. Inline Rust test modules and Zig test blocks and named test helpers are removed using the pinned files' indentation. Counts include comments and checked-in generated production source. Nonblank lines contain at least one non-whitespace character. These counts describe the projects. Servers can also load tests, dependencies, generated files and standard libraries.

## Performance and memory

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/cross-language-scorecard-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/cross-language-scorecard-light.svg">
  <img alt="Cross-language LSP benchmark scorecard and startup/memory bars" src="./assets/cross-language-scorecard-light.svg" width="100%">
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

**First navigation** runs from process launch to the first correct cross-file definition. The client initializes, opens the five probe files and requests the first fixture's definition. It retries a miss or error after 100 ms until success or a final attempt after readiness. The measurement includes polling delay. The JSON retains all attempts. The scored definition is requested again after analysis.

**Cold analysis** runs from launch to the signal described below. The client waits for outstanding progress to end and 750 ms of quiet before scoring. The quiet interval is excluded from reported readiness. A missing signal fails the run. The same criteria apply on reopen.

- Marmennill reports `marmennill/projectStatus` with `ready` or ends its `workspace/compile` progress token. Warm ready counts the first usable snapshot. Both projects reported `warm_stale` and refreshed in the background.

- gopls runs with `verboseWorkDoneProgress` enabled. The runner waits for workspace setup, initial diagnostics and opened-file diagnostics to end, including any overlapping progress.
- rust-analyzer must report `experimental/serverStatus` with `quiescent: true` and finish both indexing and `cargo check`.
- ZLS must publish diagnostics for all five files and report a successful build configuration load. The runner also waits for compiler subprocess activity to settle. ZLS can launch more work during queries. Pyright and typescript-language-server must publish diagnostics for all five files and finish active progress. These signals do not imply a whole-project type check.

**Steady latency** covers verified replies from 24 serial requests after analysis. The two rename previews are checked separately. **Dirty latency** covers verified replies to four unsaved changes. Each change inserts three lines, including a local initialized by a project call. The client sends a full-text `didChange`, then a hover on the local and a definition request three lines below the original call position. Both clocks start immediately before the change. The client restores the original text after both replies.

Percentiles use nearest rank over correct responses only. An empty, incorrect or error reply contributes no latency sample. A correct reply in a partly successful dirty pair contributes its own time. The pair counts as verified only if both replies pass. The JSON records the sample count for each percentile pair. With eight correct dirty replies, p95 is the maximum.

| Server | Project | Steady tree MB | Peak parent MB | Peak single child MB | Peak children MB | Peak tree MB |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| marmennill | lavinmq | 364.6 | 364.6 | 1,707.6 | 1,707.6 | 1,956.9 |
| marmennill | marmennill | 475.8 | 490.3 | 3,034.6 | 3,034.6 | 3,308.5 |
| gopls | coredns | 3,593.9 | 3,563.1 | 121.8 | 257.5 | 3,593.9 |
| rust-analyzer | rumqtt | 1,770.7 | 2,253.4 | 399.0 | 1,496.9 | 3,713.7 |
| zls | zls | **242.1** | **25.6** | 548.5 | 896.9 | 922.0 |
| typescript-language-server | hono | 1,089.1 | 69.1 | 720.7 | 1,020.1 | 1,089.1 |
| pyright | aiohttp | 336.7 | 336.7 | **9.7** | **9.7** | **336.7** |

**Memory** is decimal MB. The sampler targets a 25 ms interval for reading Linux `/proc/<pid>/stat` from spawn through shutdown. It includes the process group, session and recursive descendants, even when a worker starts its own group. Steady is one simultaneous sample after the cold workload. Peak children is the maximum sum of all workers at one sample. Peak tree uses the parent and children at the same instant. Separate maxima can occur at different times. RSS can double count shared pages and miss short peaks. Each JSON trace row contains elapsed milliseconds, parent bytes, largest child bytes and summed child bytes.

## Workload response verification

The 30 hand-selected probes per project serve as a response-validity gate. A fast empty result fails. Timed navigation must resolve a real cross-file target, hover must identify a concrete type and reference sets must include uses in other files. The checks also cover completions, local rename previews and edits to unsaved buffers.

The totals cover only these 30 sites and are not cross-language accuracy ceilings. gopls uses Go's `go/types` and tsserver uses the TypeScript compiler behind `tsc`, both with explicit package or module boundaries. rust-analyzer runs an independent inference engine whose `{unknown}` rate depends on procedural macros and trait resolution. ZLS leaves some `comptime` expressions unevaluated, and Pyright depends on annotation density. Crystal infers types across the whole program and expands macros, so the chosen entry point affects which methods get concrete types. See the [760-probe Crystal comparison](./RESULTS.md) for a shared-compiler accuracy benchmark.

| Server | Project | Definition | Hover | Type definition | References | Completion | Rename | Dirty pairs | Total |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| marmennill | lavinmq | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| marmennill | marmennill | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| gopls | coredns | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| rust-analyzer | rumqtt | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| zls | zls | 6/6 | 6/6 | 3/4 | 0/4 | 4/4 | 2/2 | 4/4 | 25/30 |
| typescript-language-server | hono | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |
| pyright | aiohttp | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | **30/30** |

The [seven fixtures](./cross_language/probes/) use one-based source lines and identifier anchors converted to UTF-16 positions. The runner verifies anchors against the clean pinned checkout before launching each pair. The expectations were checked against source declarations, signatures and call sites. In the JSON fixtures, `@std/` resolves to the pinned toolchain library or bundled stubs. The `below` line is the original source line.

- **Definition and type definition** require the expected file and declaration line in a location or location link. Each suite includes a standard library or dependency jump. Either concrete target of LavinMQ's union dispatch is accepted.
- **Hover** requires the expected concrete type in the signature or type block. A name alone, `any`, `unknown` or a wider union misses. Rust's `ConnectionId` is a `usize` alias.
- **References** require the exact multiset of production identifier ranges across files, including the declaration. **Rename** requires all and only the listed local ranges and the requested replacement text. The client previews the edits.
- **Completion** requires the expected member among the items at the dot before an existing call. **Dirty pairs** require both the inferred type of the new local and the correct definition below the insertion. The JSON separates the two outcomes.

Six workloads passed all 30 checks. On ZLS, probe 13 returned no type definition for `handle`. Probes 17–20 returned references only in `src/DocumentStore.zig`, omitting uses in other files. The steady percentiles for ZLS use 19 replies. All seven workloads passed both checks on each of the four edits.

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

**Type error** is a separate observation after warm analysis. The client changes an argument to an incompatible type at a call declared in another file, keeps the arity unchanged and waits up to three seconds for a published error on that line. The JSON includes the error message. A dash means no matching error before the deadline. The initial diagnostics are recorded separately. Pyright reported existing type issues in aiohttp. TypeScript reported suggestions in Hono.

The diagnostics and action requests run separately from the 30 probes. Marmennill refreshes full project type diagnostics on save. While typing it checks syntax and some argument counts.

Hierarchy and implementation columns record advertised LSP providers. For the other three columns, the client selects a statement for extraction, inserts an unimported name, and checks quick fixes and the matching completion's additional text edits without applying them. A dash means no matching offer. The warm session's `actions` object records the exact input and returned titles.

**Disk MB** counts the native server executable, or the installed npm package files (including TypeScript) plus Node shown separately. It excludes compilers, system libraries, project dependencies, and caches.

## Environment and reproduction

Ubuntu 26.04.1 LTS x86-64, Linux 6.6.114.1 under WSL2, AMD Ryzen 5 5600X, container quota of six CPUs and 8 GiB of RAM. The JSON records the versions and SHA-256 hashes of the server entry points.

- Marmennill `0.21.0+3301877`, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0 (`b2b98ca`), built cleanly with `-O2 --no-debug` from commit `3301877` (`f944eb48f7615223063b95a228ca975800f18aa8e3aef41850f6a0717e363696`).
- Go 1.27.5 and gopls v0.25.0.
- rustup 1.29.3, rustc 1.100.1 (`20ddd0171`), Cargo 1.100.1 (`3acc79c0c`), matching rust-src and rust-analyzer 0.3.3154-standalone from 2026-12-14.
- Zig 0.14.0 and ZLS 0.14.0. Initialization sets both the Zig executable and library paths.
- Node 22.22.2, npm 9.2.0, pnpm 12.6.0, typescript-language-server 6.1.0 and Hono's TypeScript 6.0.3 tsserver.
- Python 3.14.4 and Pyright 1.1.414 (`pyright-langserver --stdio`) with the project dependencies in a virtual environment.

Use a disposable Linux x86-64 environment with procfs, cgroup v2, permission to install a process-local seccomp filter, Git, curl, Bash, tar, gzip, Python 3.14, Node 22 with npm, a C/C++ toolchain, pkg-config, OpenSSL development files, Crystal, Shards and matching LLVM development files. Run only trusted source trees. Compiler macros, package installation and build scripts can execute code.

From the repository root, build the server and run the suite.

```sh
shards install
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug
benchmarks/cross_language/setup_ecosystem.sh
python3 benchmarks/cross_language/run_cross_language.py --output /tmp/cross-language.json
python3 -m unittest discover -s benchmarks
```

[Setup](./cross_language/setup_ecosystem.sh) uses `/tmp/xlang-tools` and `/tmp/xlang-corpora`. Start with those paths unused. Setup uses a detached local worktree for Marmennill when the pinned commit is available and can reuse the checkout's locked shards. It checks out the pinned commits and runs frozen production Shards installation, `go mod download`, locked Cargo fetches for the workspace and rust-src, Zig fetch and build, Hono's frozen pnpm install and aiohttp's locked runtime requirements. The runner blocks IPv4 and IPv6 socket creation for itself and its descendants and requests offline package resolution. No dependency download is timed.

The runner launches a cold and a warm process for each workload. Each pair gets a fresh home, XDG caches, Crystal and snapshot caches, Go build cache, Cargo target directory and Zig build caches. Only Zig's downloaded packages are linked into its new global cache. Installed dependencies, toolchains and OS page cache remain available. Warm means a new process immediately after shutdown on the same workspace and caches. The [Crystal-only run](./RESULTS.md) uses separate cache controls and a different workload.

The runner prints the tables and writes raw JSON. Use `--language crystal` for LavinMQ, `--language crystal_marmennill` for Marmennill or `--verbose` to inspect startup events and missed replies. The tests compare the published tables, fixture hashes, counts, latency summaries and sampled peaks with the checked-in JSON. They run without the projects or language servers.

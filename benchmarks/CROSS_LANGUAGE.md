# Cross-language LSP benchmark · Marmennill 0.21.0

**17 December 2026** · [Raw timings, outcomes, progress events and RSS samples](./cross_language/results/0.21.0.json) · [Probe definitions](./cross_language/probes/) · [Runner](./cross_language/run_cross_language.py)

## Scope and caveats

This measures editor responsiveness, resident memory and semantic accuracy on six network and systems projects with 25,097–44,162 lines of production source. Each row describes one server, one toolchain and one project on one machine. Changing any of the three can change the result. A language-wide ranking would require more projects and repeated runs.

The type systems and the scope of background work differ. Crystal performs global inference and expands macros. Go uses package boundaries and explicit signatures. Rust resolves traits and expands declarative and procedural macros. Zig evaluates code at `comptime`. Hono exercises TypeScript generics and aiohttp combines annotations with Python's dynamic dispatch. An editor can get a correct definition before a full check, and some servers primarily analyze open files. The readiness signals below have different meanings.

Marmennill returned the first correct cross-file definition in 403 ms. Cold analysis took 21.268 s. The other five servers had lower steady medians on their respective projects. gopls had the lowest steady and dirty medians at 0.39 ms and 11.69 ms. ZLS returned the first correct definition on reopen in 147 ms. Pyright had the lowest peak process-tree RSS at 336.7 MB.

## Source trees

| Language | Project | Commit | Files | Nonblank LOC | Total LOC |
| --- | --- | --- | --- | --- | --- |
| Crystal | [cloudamqp/lavinmq](https://github.com/cloudamqp/lavinmq/tree/21a0b1169a38f01b23eabb3743a8984d217475b1) | `21a0b1169a38f01b23eabb3743a8984d217475b1` | 257 | 33363 | 37245 |
| Go | [coredns/coredns](https://github.com/coredns/coredns/tree/33e3c3a6dc9dfcd22d8f556e614c2f7afe271b7e) | `33e3c3a6dc9dfcd22d8f556e614c2f7afe271b7e` | 351 | 38461 | 44162 |
| Rust | [bytebeamio/rumqtt](https://github.com/bytebeamio/rumqtt/tree/e886a788935d1b78a666b45124b9036cd6d14002) | `e886a788935d1b78a666b45124b9036cd6d14002` | 108 | 21602 | 25097 |
| Zig | [zigtools/zls](https://github.com/zigtools/zls/tree/7485feeeda45d1ad09422ae83af73307ab9e6c9e) | `7485feeeda45d1ad09422ae83af73307ab9e6c9e` | 41 | 27469 | 31297 |
| TypeScript | [honojs/hono](https://github.com/honojs/hono/tree/aa9467bcdbb4fc82e2b94c12d6d7cf2692c432d6) | `aa9467bcdbb4fc82e2b94c12d6d7cf2692c432d6` | 157 | 23360 | 25528 |
| Python | [aio-libs/aiohttp](https://github.com/aio-libs/aiohttp/tree/9d1c5ca7d5c4d3b33cdaa044e655a92d7b598993) | `9d1c5ca7d5c4d3b33cdaa044e655a92d7b598993` | 51 | 22931 | 27214 |

CoreDNS was closer to LavinMQ by both line counts. [NSQ at `85cf10c09c6c3c86160d6f0eb156f62d0efc1648`](https://github.com/nsqio/nsq/tree/85cf10c09c6c3c86160d6f0eb156f62d0efc1648) had 88 production files, 12,222 nonblank lines and 14,262 total. The Rust source count covers the MQTT client and broker. The editor opens the workspace root. ZLS itself is the Zig project and built successfully with the selected Zig release.

[Counting rules](./cross_language/workload.py) use Git-tracked files with the language extension. Roots are `src/` for LavinMQ, ZLS and Hono, the module root for Go, `rumqttc/src/` and `rumqttd/src/` for Rust, and `aiohttp/` for Python. The same path filter omits tests, fixtures, examples, benchmarks, fuzz targets and vendored trees. The Go count also excludes two standalone generators. Inline Rust test modules and Zig test blocks and named test helpers are removed using the pinned files' indentation. Counts include comments and checked-in generated production source. Nonblank lines contain at least one non-whitespace character. These counts describe the projects. Servers can also load tests, dependencies, generated files and standard libraries.

## Performance and memory

| Server | Cold first nav ms | Cold analysis s | Warm first nav ms | Warm ready ms | Steady p50 / p95 ms | Dirty p50 / p95 ms | Steady parent MB | Peak tree MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| marmennill | 402.61 | 21.268 | 219.15 | 159.86 | 17.66 / 50.13 | 70.08 / 92.31 | 373.6 | 1960.7 |
| gopls | 7706.44 | 11.388 | 821.43 | 913.18 | 0.39 / 3.11 | 11.69 / 13.95 | 3540.7 | 3571.8 |
| rust-analyzer | 10512.03 | 35.626 | 3702.15 | 4106.44 | 9.68 / 151.99 | 90.00 / 187.34 | 1664.4 | 3569.0 |
| zls | 12280.83 | 12.249 | 147.20 | 53.90 | 0.45 / 3.66 | 12.85 / 19.35 | 25.6 | 928.9 |
| typescript-language-server | 1802.87 | 1.957 | 1861.10 | 2015.11 | 1.60 / 31.00 | 14.16 / 19.09 | 71.0 | 1085.1 |
| pyright | 1171.17 | 2.233 | 1244.67 | 2257.00 | 0.51 / 28.12 | 55.35 / 66.36 | 336.7 | 336.7 |

**First navigation** starts just before process launch and ends at the first correct cross-file definition. The client initializes, opens the entry file and four more probe files, then requests the first fixture's definition. The client retries a miss or an error after 100 ms until success or a final attempt after readiness. This measures when a client observed success, with polling delay. Cold navigation took one attempt on Marmennill, gopls and Pyright, six on TypeScript, 11 on rust-analyzer and 121 on ZLS. The JSON retains all attempts. The scored definition is requested again after analysis.

**Cold analysis** runs from launch to the signal described below. The client waits for outstanding progress to end and 750 ms of quiet before scoring. The quiet interval is excluded from reported readiness. A missing signal fails the run. The same criteria apply on reopen.

- Marmennill reports `marmennill/projectStatus` with `ready` or ends its `workspace/compile` progress token. Warm ready counts the first usable snapshot. On LavinMQ this was `warm_stale`. The warm process completed its background refresh at 9.543 s.
- gopls runs with `verboseWorkDoneProgress` enabled. The runner waits for workspace setup, initial diagnostics and opened-file diagnostics to end, including any overlapping progress.
- rust-analyzer reported `experimental/serverStatus` with `quiescent: true` at 20.746 s cold. The runner also waits for indexing and the subsequent `cargo check` to finish.
- ZLS must publish diagnostics for all five files and report a successful build configuration load. The runner also waits for compiler subprocess activity to settle. ZLS can launch more work during queries. Pyright and typescript-language-server must publish diagnostics for all five files and finish active progress. These signals do not imply a whole-project type check.

**Steady latency** covers 24 serial, post-analysis requests per server. Rename contributes to accuracy only. **Dirty latency** covers eight responses to four changes. Each change inserts a three-line block inside a method or function with an unannotated local initialized by a project call. The client sends a full-text `didChange`, then hover and definition back to back. Both response clocks start immediately before the change. The definition cursor is three lines below its saved position. The client restores the original text in memory after both replies. No edit is saved. Percentiles use nearest rank, so dirty p95 is the maximum. Empty and incorrect results count toward latency. JSON-RPC errors count as misses and are excluded from latency. All 12 processes exited with code 0.

| Server | Steady tree MB | Peak parent MB | Peak single child MB | Peak children MB | Peak tree MB |
| --- | --- | --- | --- | --- | --- |
| marmennill | 373.6 | 373.6 | 1709.1 | 1709.1 | 1960.7 |
| gopls | 3571.8 | 3540.7 | 120.0 | 328.9 | 3571.8 |
| rust-analyzer | 1792.7 | 2276.5 | 399.4 | 1539.3 | 3569.0 |
| zls | 237.2 | 25.8 | 549.6 | 903.6 | 928.9 |
| typescript-language-server | 1085.1 | 71.0 | 711.1 | 1014.0 | 1085.1 |
| pyright | 336.7 | 336.7 | 9.2 | 9.2 | 336.7 |

**Memory** is decimal MB. The sampler targets a 25 ms interval for reading Linux `/proc/<pid>/stat` from spawn through shutdown. It includes the process group, session and recursive descendants, even when a worker starts its own group. Steady is one simultaneous sample after the cold workload. Peak children is the maximum sum of all workers at one sample. Peak tree uses the parent and children at the same instant. Separate maxima can occur at different times. RSS can double count shared pages and miss short peaks. The longest observed sampling gap was 62.48 ms. Each JSON trace row contains elapsed milliseconds, parent bytes, largest child bytes and summed child bytes.

Marmennill's separate `--analyze` process peaked at 1,709.1 MB. Its tree dropped to 373.6 MB by the end of the workload. Pyright used 336.7 MB at that point. The TypeScript adapter held 71.0 MB in its parent and 1,085.1 MB including its Node processes. Concurrent children of rust-analyzer reached 1,539.3 MB, including Cargo and compiler processes. The measurements also include Go's package loaders and Zig's build helpers.

## Semantic accuracy

| Server | Definition | Hover | Type definition | References | Completion | Rename | Dirty pairs | Total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| marmennill | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | 30/30 |
| gopls | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | 30/30 |
| rust-analyzer | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | 30/30 |
| zls | 6/6 | 6/6 | 3/4 | 0/4 | 4/4 | 2/2 | 4/4 | 25/30 |
| typescript-language-server | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | 30/30 |
| pyright | 6/6 | 6/6 | 4/4 | 4/4 | 4/4 | 2/2 | 4/4 | 30/30 |

The [six fixtures](./cross_language/probes/) use one-based source lines and identifier anchors converted to UTF-16 positions. They group completion and rename as editing operations and give those operations separate columns. The runner verifies anchors against the clean pinned checkout before launching each pair. The expectations were checked against source declarations, signatures and call sites. In the JSON fixtures, `@std/` resolves to the pinned toolchain library or bundled stubs. The `below` line is the original source line. They are hand-selected examples, with no estimate of coverage beyond these sites.

- **Definition and type definition** require the expected file and declaration line in a location or location link. Each suite includes a standard library or dependency jump. Either concrete target of LavinMQ's union dispatch is accepted.
- **Hover** requires the expected concrete type in the signature or type block. A name alone, `any`, `unknown` or a wider union misses. Rust's `ConnectionId` is a `usize` alias.
- **References** require the exact multiset of production identifier ranges across files, including the declaration. **Rename** requires all and only the listed local ranges and the requested replacement text. The client previews the edits.
- **Completion** requires the expected member among the items at the dot before an existing call. **Dirty pairs** require both the inferred type of the new local and the correct definition below the insertion. The JSON separates the two outcomes.

All six servers matched both replies on all four unsaved changes. Five matched all 30 probes. On ZLS, probe 13 returned no type definition for `handle` in `src/features/goto.zig`. Probes 17–20 returned locations only in `src/DocumentStore.zig`, missing cross-file uses of `collectDependencies`, `collectIncludeDirs`, `fromMainConfig` and `isOpen`. Its 0/4 represents incomplete sets.

With 24 steady requests, p95 is the second slowest. The first references request took 1,987.30 ms on TypeScript and 50.06 ms on ZLS. Neither maximum appears in the p95 column. On rust-analyzer the two slowest requests were completions on `broker` and `timer_thread` at 235.72 ms and 151.99 ms. On Marmennill the two slowest were the `add_connection` and `rm_connection` reference sets at 57.49 ms and 50.13 ms.

## Capability & Trade-Off Matrix

| Server | Type error ms | Call hierarchy | Type hierarchy | Implementation | Import fix | Import completion | Extract function | Disk MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| marmennill | — | — | — | — | — | — | — | 41.3 |
| gopls | 41.89 | yes | yes | yes | yes | yes | yes | 45.9 |
| rust-analyzer | 883.24 | yes | — | yes | yes | — | yes | 44.7 |
| zls | — | — | — | — | — | — | — | 17.4 |
| typescript-language-server | 392.62 | yes | — | yes | yes | yes | yes | 26.8 + 124.7 Node |
| pyright | 660.06 | yes | — | — | — | — | — | 19.5 + 124.7 Node |

**Type error** is a separate observation after warm analysis. The client changes an argument to an incompatible type at a call declared in another file, keeps the arity unchanged and waits up to three seconds for a published error on that line. The JSON includes the error message. A dash means no matching error before the deadline. The initial diagnostics are recorded separately. Pyright reported existing type issues in aiohttp. TypeScript reported suggestions in Hono.

gopls, rust-analyzer, tsserver through typescript-language-server, and Pyright each reported the unsaved argument mismatch in under one second. All four advertised call hierarchy. gopls also advertised type hierarchy. The Go, Rust and TypeScript servers advertised implementation lookup and offered both an import fix and function extraction. Marmennill checks syntax and some argument counts while typing and refreshes full project type diagnostics on save. Neither it nor ZLS reported this mismatch within three seconds.

Hierarchy and implementation columns record advertised LSP providers. A dash here means no advertised provider. For the other three features the client selects a statement for extraction, then inserts an unimported name and checks quick fixes and the matching completion's additional text edits. No action is applied. A dash means the example produced no matching offer. Another selection, import or editor integration may behave differently. The warm session's `actions` object records the exact input and returned titles.

**Disk MB** counts the native server executable, or the installed npm package files including TypeScript for the adapter, plus Node shown separately. It excludes compilers, system libraries, project dependencies and caches. These sizes describe the files on disk.

## Environment and reproduction

Ubuntu 26.04.1 LTS x86-64, Linux 6.6.114.1 under WSL2, AMD Ryzen 5 5600X, container quota of six CPUs and 8 GiB of RAM. The JSON records the versions and SHA-256 hashes of the server entry points.

- Marmennill `0.21.0+00c295e`, Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0 (`b2b98ca`). The existing binary was built with `-O2 --no-debug`.
- Go 1.27.5 and gopls v0.25.0.
- rustup 1.29.3, rustc 1.100.1 (`20ddd0171`), Cargo 1.100.1 (`3acc79c0c`), matching rust-src and rust-analyzer 0.3.3154-standalone from 2026-12-14.
- Zig 0.14.0 and ZLS 0.14.0. Initialization sets both the Zig executable and library paths.
- Node 22.22.2, npm 9.2.0, pnpm 12.6.0, typescript-language-server 6.1.0 and Hono's TypeScript 6.0.3 tsserver.
- Python 3.14.4 and Pyright 1.1.414 (`pyright-langserver --stdio`) with the project dependencies in a virtual environment.

Use a disposable Linux x86-64 environment with procfs, cgroup v2, permission to install a process-local seccomp filter, Git, curl, Bash, tar, gzip, Python 3.14, Node 22 with npm, a C/C++ toolchain, pkg-config, OpenSSL development files, Crystal, Shards and matching LLVM development files. Run only trusted source trees. Compiler macros, package installation and build scripts can execute code.

From the Marmennill repository root, use the existing binary or rebuild it from the measured revision.

```sh
# For a source rebuild in a separate checkout
git worktree add --detach /tmp/marmennill-build 00c295e5b7c71c0eb4196837c639d13fa5ad8d35
(cd /tmp/marmennill-build && shards install && mkdir -p bin && \
  crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug)
mkdir -p bin
cp /tmp/marmennill-build/bin/marmennill bin/marmennill
```

```sh
benchmarks/cross_language/setup_ecosystem.sh
python3 benchmarks/cross_language/run_cross_language.py --output /tmp/cross-language.json
python3 -m unittest discover -s benchmarks
```

[Setup](./cross_language/setup_ecosystem.sh) uses `/tmp/xlang-tools` and `/tmp/xlang-corpora`. Start with those paths unused. It checks out the pinned commits and runs frozen production Shards installation, `go mod download`, locked Cargo fetches for the workspace and rust-src, Zig fetch and build, Hono's frozen pnpm install and aiohttp's locked runtime requirements. The runner blocks IPv4 and IPv6 socket creation for itself and its descendants and requests offline package resolution. No dependency download is timed.

The published data come from one sequential pass in table order, with one cold/warm pair per server. Pilot sessions checked the response formats, readiness signals and fixtures. Before the reported pass we installed aiohttp’s full runtime lockfile and replaced three completions on annotated receivers with unannotated cases. All three original completions had matched. No timing samples from those pilots are included. Each pair gets a fresh home, XDG caches, Crystal and snapshot caches, Go build cache, Cargo target directory and Zig build caches. Only Zig's downloaded packages are linked into its new global cache. Installed dependencies, toolchains and OS page cache remain available. Warm means a new process immediately after shutdown on the same workspace and caches. Timing varies with machine load and cache state. The [Crystal-only run](./RESULTS.md) uses different cache controls and a different workload.

The runner prints the tables and writes raw JSON. Use `--language rust` to select a single pair or `--verbose` to inspect startup events and missed replies. The tests compare the published tables, fixture hashes, counts, latency summaries and sampled peaks with the checked-in JSON. They run without the projects or language servers.

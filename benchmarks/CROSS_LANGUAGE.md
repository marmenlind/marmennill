# Cross-language LSP benchmark (Marmennill 0.21.0)

21 December 2026 / [Raw JSON traces](./cross_language/results/0.21.0.json) / [Probe fixtures](./cross_language/probes/) / [Runner](./cross_language/run_cross_language.py)

> Documented by an AI assistant on behalf of Olle Marmenlind. All charts below are generated directly from [cross_language/results/0.21.0.json](./cross_language/results/0.21.0.json) by [charts.py](./charts.py) and verified by [test_cross_language.py](./test_cross_language.py).

## Scope and caveats

This benchmark measures startup, request latency, and resident memory across seven workloads in six languages (27.5k–37.4k nonblank production LOC, or 31,297–41,920 total lines each). Marmennill runs on both `lavinmq` and `marmennill`; every other server runs on one project in its own language.

- Each column pairs a different language, compiler toolchain, and codebase, so these numbers give ecosystem context rather than an apples-to-apples server ranking.
- The 30 hand-selected probes per workload act as a response validity gate so empty or wrong replies never enter timing distributions. See [RESULTS.md](./RESULTS.md) for the 1,265-probe shared-compiler Crystal comparison.
- Readiness signals and background work differ by server, and the first valid definition can arrive before full analysis completes. Single run per workload.

## Performance and memory

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/cross-language-scorecard-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/cross-language-scorecard-light.svg">
  <img alt="Cross-language LSP benchmark performance, readiness, latency, and full memory breakdown" src="./assets/cross-language-scorecard-light.svg" width="100%">
</picture>

- **First navigation:** Launch to the first verified cross-file definition. After opening the five probe files, the runner polls every 100 ms until success or a final attempt after readiness.
- **Cold analysis and warm ready:** Launch to the server's completion signal plus 750 ms of quiet (quiet window excluded). Missing signals fail the run:
  - **Marmennill:** `marmennill/projectStatus` (`ready`) or `workspace/compile` progress end; warm ready counts the first usable snapshot (`warm_stale` on both projects, refreshed in the background).
  - **gopls:** `verboseWorkDoneProgress` enabled; waits for workspace setup, initial diagnostics, and opened-file diagnostics.
  - **rust-analyzer:** `experimental/serverStatus` (`quiescent: true`) plus indexing and `cargo check` progress completion.
  - **ZLS:** Diagnostics for all five files, build configuration load success, and compiler subprocess quiet.
  - **Pyright and typescript-language-server:** Diagnostics for all five files and no active progress (does not imply a whole-project type check).
- **Steady and dirty latency:** Nearest-rank percentiles over correct replies only. Steady covers 24 serial requests after analysis, while 2 rename previews are verified separately. Dirty covers 4 unsaved 3-line insertions, timing a hover on the new local and a definition 3 lines below from right before `didChange`, then restoring the buffer (with 8 correct dirty replies, `p95` is the maximum).
- **Memory:** Decimal MB sampled every 25 ms from Linux `/proc/<pid>/stat` across the process group, session, and recursive descendants. `Steady tree` is one simultaneous sample after the cold workload; `Peak tree` is the largest simultaneous sum of parent plus children (separate peak rows can occur at different instants). Shared pages can count more than once, and sub-25 ms peaks can be missed.

## Repositories, response gate, and editor features

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/cross-language-features-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/cross-language-features-light.svg">
  <img alt="Cross-language pinned repositories, 30-probe response gate breakdown, diagnostics, editor features, and binary size" src="./assets/cross-language-features-light.svg" width="100%">
</picture>

- **Pinned source trees:** [cloudamqp/lavinmq](https://github.com/cloudamqp/lavinmq/tree/21a0b1169a38f01b23eabb3743a8984d217475b1), [marmenlind/marmennill](https://github.com/marmenlind/marmennill/tree/44b539426cb5745591663a13b2b3f6b5cc8ceb93), [ergochat/ergo](https://github.com/ergochat/ergo/tree/6a3d2ad8206d5db7aff105ecad3356ff4a0770fc), [BurntSushi/ripgrep](https://github.com/BurntSushi/ripgrep/tree/3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f), [zigtools/zls](https://github.com/zigtools/zls/tree/7485feeeda45d1ad09422ae83af73307ab9e6c9e), [TypeStrong/typedoc](https://github.com/TypeStrong/typedoc/tree/6d8c856bbb46b089371952981f113c3e318818fd), and [pytest-dev/pytest](https://github.com/pytest-dev/pytest/tree/d1be9125e96cf00b919825f2a764d5de7f2ca8e0). [Counting rules](./cross_language/workload.py) include Git-tracked files under `src/` (LavinMQ, Marmennill, ZLS, TypeDoc), the module root (Ergo), `crates/` (ripgrep), and `src/_pytest/` (pytest), excluding tests, fixtures, examples, benchmarks, fuzz targets, vendored code, inline Rust `#[cfg(test)]` modules, and Zig `test` blocks.
- **Response gate:** The [seven fixtures](./cross_language/probes/) verify definition and type definition target file/line (`@std/` resolves to toolchain stdlib/stubs), exact concrete hover type (`any`, `unknown`, bare names, or wider unions fail), exact cross-file reference multisets, exact local rename replacement text, dot completion membership, and both dirty replies. Six workloads passed `30/30`; ZLS missed 1 type definition (`handle`) and 4 cross-file reference sets outside `src/DocumentStore.zig` (`25/30`, leaving 19 steady latency samples).
- **Unsaved type error & editor features:** Separate warm observation after analysis replacing one argument at a cross-file call with an incompatible type (same arity, 3 s deadline; Marmennill runs full project type diagnostics on save rather than while typing). Hierarchy and implementation come from advertised LSP capabilities; import fix, import completion, and extract function are checked via code actions and completion additional text edits without applying changes. Disk size reports native server binaries, or installed npm package files plus Node separately.

## Environment and reproduction

Ubuntu 26.04.1 LTS x86-64, Linux 6.6.114.1 (WSL2), AMD Ryzen 5 5600X, 6-CPU container quota, 8 GiB RAM limit. Full SHA-256 digests and raw traces are in [cross_language/results/0.21.0.json](./cross_language/results/0.21.0.json).

- **Crystal:** Marmennill `0.21.0+408d756` (`-O2 --no-debug`, SHA `0059d60c...`), Crystal 1.22.3 (`3462c0774`), LLVM 22.1.3, Shards 0.20.0.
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
python3 benchmarks/charts.py
python3 -m unittest discover -s benchmarks
```

`setup_ecosystem.sh` populates `/tmp/xlang-tools` and `/tmp/xlang-corpora` (start with both paths empty) and installs all frozen dependencies offline before timing starts. `run_cross_language.py` installs a seccomp filter blocking IPv4 and IPv6 socket creation for itself and child processes so no network downloads occur during measurement. Each workload runs a cold process with empty caches followed immediately by a warm process reusing the workspace and caches on disk.

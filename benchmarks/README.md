# Crystal language server benchmarks

Replay 111 editor tasks over stdio on two unmodified public projects. The [0.21.0 run](./RESULTS.md) matched **55/56** LavinMQ probes and **53/55** crystal-db probes with Marmennill. Cold analysis took 13.366 s and 4.347 s. A second process restored a usable snapshot in 163.57 ms and 89.27 ms respectively. The LavinMQ restore needed a background refresh.

The [cross-language benchmark](./CROSS_LANGUAGE.md) uses a separate 30-probe workload for Crystal, Go, Rust, Zig, TypeScript and Python. It includes whole-process-tree memory, four unsaved edits per project and independent checks of diagnostics and code actions.

## Run locally

Use Linux x86-64 for comparable results. Install Git, Python 3.9+, Crystal 1.22.3, Shards and matching LLVM development files. The runner uses the Python standard library. Run only trusted projects and binaries. Crystal macros can run code at compile time.

From the Marmennill root, build the binary and fetch the projects.

```sh
shards install
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug
benchmarks/setup_corpora.sh
python3 benchmarks/run_benchmarks.py --server marmennill="$PWD/bin/marmennill" --context
```

With no `--server`, the runner uses the local Marmennill build and looks up the other seven names on PATH. Missing executables are skipped. Repeat `--server name=/absolute/path` to select specific binaries, including any other stdio Crystal LSP. Use an executable wrapper if a server needs extra arguments. The name `marmennill` enables the second process and one-shot hover.

For the full [comparison](./RESULTS.md), put the listed binaries on PATH, configure Larimar as described there and run the following. Substitute the corresponding paths for locally installed binaries.

```sh
python3 benchmarks/run_benchmarks.py --context --verbose \
  --server marmennill="$PWD/bin/marmennill" \
  --server crystalline="$(command -v crystalline)" \
  --server crystalino="$(command -v crystalino)" \
  --server lattice="$(command -v lattice)" \
  --server liger="$(command -v liger)" \
  --server cr-analyzer="$(command -v cr-analyzer)" \
  --server larimar="$(command -v larimar)" \
  --server ameba-ls="$(command -v ameba-ls)"
```

Markdown goes to stdout and `benchmarks/results/latest.md`. The sibling `latest.json` contains per-feature hit counts, one-based missed probe numbers, samples, percentiles, process exit codes and SHA-256 binary hashes. Use `--output /tmp/run.json` to change both filenames. Progress and verbose response excerpts go to stderr. Keep verbose logs local if source paths or snippets are sensitive.

- `--project lavinmq` or `--project crystal-db` selects one suite. Both run by default.
- `--lavinmq-dir PATH` and `--crystal-db-dir PATH` accept existing checkouts with dependencies installed. Defaults are under `benchmarks/corpora/`.
- `--timeout 60` sets the request and analysis deadlines in seconds. Use `--no-mid-compile` to investigate a server that fails under concurrent analysis.
- `--context` times one separate `crystal tool context` process per project. It is a single compiler lookup, with no persistent LSP session.

### Pinned source trees

| Project | Revision | Use |
| --- | --- | --- |
| [LavinMQ](https://github.com/cloudamqp/lavinmq/tree/21a0b1169a38f01b23eabb3743a8984d217475b1) | `21a0b1169a38f01b23eabb3743a8984d217475b1` | Broker, launcher, configuration, file locks and network listeners. Shards installs the locked production dependencies. |
| [crystal-db](https://github.com/crystal-lang/crystal-db/tree/358bd4a58955bdaca2ece566fe11cf51ed33e792) | `358bd4a58955bdaca2ece566fe11cf51ed33e792` | Library with no executable target. Drivers, pooled connections, generic options and transactions. |
| [Kemal](https://github.com/kemalcr/kemal/tree/75d5ef10465f1d42e232d0454ff926cf004e3d4f) | `75d5ef10465f1d42e232d0454ff926cf004e3d4f` | Extra public checkout for exploring new cases. No measured suite or dependencies installed. |

### Inspect and verify a probe

Open [lavinmq.json](./probes/lavinmq.json) or [crystal_db.json](./probes/crystal_db.json). Each line identifies the LSP method, project-relative file, one-based line and symbol. An optional `occurrence` disambiguates repeated tokens. The runner converts the prefix to UTF-16 to find the LSP column.

```json
{"method": "definition", "file": "src/lavinmq/launcher.cr", "line": 119, "symbol": "acquire", "expect": "src/lavinmq/data_dir_lock.cr:15"}
```

Run `python3 benchmarks/verify_probes.py` after setup to recheck the fixtures. It builds [a small compiler visitor](./compiler_facts.cr) against Crystal's compiler sources using the repository's compiler imports. No LSP answers are used to set expectations. It compiles the saved tree and each independent edit in temporary copies, without generating or executing the application. For crystal-db, [db_example.cr](./db_example.cr) instantiates the public test driver for verification and the context baseline only. **All LSP sessions open the library as shipped.**

| Feature | A hit requires |
| --- | --- |
| Go to definition / type definition | A returned location or location link starts in the expected file on the expected declaration line. Overloads may return additional locations. |
| Hover type | A complete type line or `symbol : Type` signature with the expected nominal type. The trailing virtual-dispatch marker `+` is ignored. |
| References / rename | The exact set of local identifier ranges, including the binding. Every rename edit must use the requested replacement. The verifier compares the hand-listed ranges with all typed uses of that local name in the method. |
| Completion | The exact member name among the items at the dot before a real, compiler-resolved call. Argument lists and label detail are ignored. |
| Inlay hint | The expected type label at the end of the binding name. An intentionally suppressed hint counts as a miss. |
| Dirty edit | The same type check as hover, after inserting the listed lines inside a method via `didChange`, without saving. Six cases per project read new locals and two read a shifted site in another method. Each change is undone before the next case. |

Each percentage is hits divided by probes for that feature. The runner requests advertised providers only. A dash means unsupported, unobserved or incomplete. Explicit JSON-RPC errors count as misses. There is no combined rank. The probe set emphasizes navigation in selected source files and local edits. It does not measure lint quality, project-wide rename coverage or every Crystal idiom.

Run `python3 -m unittest discover -s benchmarks` to check the scoring rules and published tables without downloading projects or starting a server.

## How timing works

1. Start a fresh server in a temporary project copy with an empty XDG cache. The OS page cache and Crystal installation stay in place. Open all queried files. Time from process launch to the response to the first definition request (`Launcher#run` or `Database#close`). Report a miss if that answer is wrong. The JSON also retains the phase and elapsed time of the first later successful definition.
2. Acknowledge server requests, including progress creation. For servers emitting `workspace/compile` progress, measure launch to the matching end. Send up to twelve navigation queries after begin and before end. A query still counts if its response arrives after end. If no comparable signal appears within three seconds after the initial lookup, proceed without assigning an analysis time. Marmennill waits up to the configured deadline for progress or a restored status.
3. Issue the scored requests serially. Steady timings include empty and incorrect results. JSON-RPC errors are counted separately and excluded from latency. Dirty latency starts immediately before sending the change and ends at the hover response. Percentiles use nearest rank. With eight dirty edits, p95 is the slowest one.
4. Read the parent's RSS at the end of the workload. On Linux, sample each direct `--analyze` child's RSS every 20 ms, report the largest observed value in decimal MB and check for surviving workers after shutdown. The sample can miss brief peaks. Other servers' helper processes are outside this metric. Allow five seconds for shutdown and five for exit.
5. For Marmennill, launch a second process against the same directory and cache. Reopen readiness is the first `ready` or `warm_stale` project notification before compilation. A provisional restore can also have a refresh time. Finally time one new `marmennill query hover` process against the same cache.

See [the architecture guide](../docs/ARCHITECTURE.md) for what changes during compilation and how the server decides whether to reuse a site.

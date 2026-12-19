# Crystal language server benchmarks

The [0.21.0 comparison](./RESULTS.md) uses 760 compiler-verified tasks on four pinned Crystal projects. Each server gets the same fixtures, file contents and request order. The [cross-language run](./CROSS_LANGUAGE.md) has its own workloads and scoring rules.

## Reproduce

Use Git, Python 3.10 or later, Crystal 1.22.3, Shards and matching LLVM development files. The measurement host needs Linux procfs for memory sampling. The Python scripts use the standard library. Only run trusted sources and binaries. Crystal macros can execute commands at compile time.

From the repository root, build Marmennill if needed, put the other two servers on PATH and run the following.

```sh
shards install
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug
benchmarks/setup_corpora.sh
python3 benchmarks/sample_probes.py --check
python3 benchmarks/verify_probes.py
python3 benchmarks/run_benchmarks.py --context
python3 benchmarks/charts.py
python3 -m unittest discover -s benchmarks
```

Each `v1` fixture records the seed, Crystal version and commit, repository and revision, count and ordered probes. `--check` regenerates the entire fixture in memory and fails on any difference. Add `--project kemal` to check one project. Omit `--check` to write the regenerated fixtures. The verifier also compiles each edit separately. To reuse a compiled visitor across these steps, build it once with the following commands. Each job needs enough RAM for a separate compiler.

```sh
export BENCHMARK_FACTS="$(mktemp -d)/facts"
crystal build benchmarks/compiler_facts.cr -O2 --no-debug -o "$BENCHMARK_FACTS"
python3 benchmarks/sample_probes.py --check
python3 benchmarks/verify_probes.py --jobs 2
```

The runner writes `benchmarks/results/latest.json` and `latest.md`, prints tables to stdout and logs progress to stderr. The unit tests check the published report and frozen fixtures offline. Options include the following.

- `--server name=/absolute/path` selects a server. Repeat to set the order. The default names are `marmennill`, `microlite` and `crystalline`. The first uses `bin/marmennill` when available. Use a wrapper for extra arguments.
- `--project` selects one of the four projects in all three Python scripts. Set `BENCHMARK_CORPORA` to an absolute directory containing the checkouts to override `benchmarks/corpora`. The runner also accepts `--lavinmq-dir`, `--marmennill-dir`, `--kemal-dir` and `--crystal-db-dir`.
- `--output /tmp/run.json` changes both filenames. `--verbose` logs missed responses and server stderr excerpts locally.
- `--context` adds the independent CLI comparison. Use `--cli-only` for that table alone. It selects the first sampled method parameter hover whose line does not contain a method declaration. In a separate copy, warm the snapshot with `marmennill query status --wait --timeout-ms 120000 --json` and check its on-disk state with `marmennill --doctor .`. Time a new `marmennill query hover FILE:LINE:COLUMN --json` process, then `crystal tool context -f json -c FILE:LINE:COLUMN MAIN` in another copy. `marmennill query hover` must return successful JSON status; if `crystal tool context` returns a failed status, the raw record sets `context_ms` to `null` with `context_error` and the table prints `—`. The raw CLI record includes the hover source and whether hover information was present. Context reports variables in scope and hover reports a single token. The ratio is context time divided by hover time.

## Benchmark your own Crystal project

Install the project's dependencies and build Marmennill as above. Run these commands from this checkout.

```sh
python3 benchmarks/sample_probes.py --repo /path/to/my_app --output /tmp/my_probes.json
python3 benchmarks/verify_probes.py --repo /path/to/my_app --probes /tmp/my_probes.json
python3 benchmarks/run_benchmarks.py --repo /path/to/my_app --probes /tmp/my_probes.json
```

The scripts read `shard.yml` and try the shard's namesake target, the first remaining target with an existing main, then `src/<shard_name>.cr`. Pass the same `--main relative/path.cr` to all three commands to select a driver, for example to exercise library code. The scripts work in temporary copies. In this mode the runner defaults to Marmennill alone. Repeat `--server NAME=PATH` to select other servers.

The sampler uses seed `20261217` unless given `--seed INT`. It compiles the chosen entry point and each edit, and records the Git revision or `uncommitted`. The verifier replays the recorded seed. Projects with fewer eligible sites get fewer than 190 probes. Only typed sites under `src/` can be sampled.

## Inputs

| Project | Pinned revision | Compiler entry point |
|---|---|---|
| [LavinMQ](https://github.com/cloudamqp/lavinmq) | `21a0b1169a38f01b23eabb3743a8984d217475b1` | `src/lavinmq.cr` |
| [Marmennill](https://github.com/marmenlind/marmennill) | `44b539426cb5745591663a13b2b3f6b5cc8ceb93` | `src/marmennill.cr` |
| [Kemal](https://github.com/kemalcr/kemal) | `75d5ef10465f1d42e232d0454ff926cf004e3d4f` | [kemal_example.cr](./kemal_example.cr) |
| [crystal-db](https://github.com/crystal-lang/crystal-db) | `358bd4a58955bdaca2ece566fe11cf51ed33e792` | [db_example.cr](./db_example.cr) |

Setup checks out detached revisions and installs production dependencies. It uses a local detached worktree for Marmennill when the commit is available. Kemal ships without a lockfile. [kemal.lock](./kemal.lock) pins its three production dependencies for the frozen install.

Only compiler sampling, verification and the context command receive the two standalone drivers. They run semantic analysis without executing the application. The Kemal driver registers routes, configures handlers and dispatches an in-memory request. The database driver instantiates the project's dummy connection, transactions, queries and pool. Three multi-target calls in database source also resolve to methods in `spec/dummy_driver.cr`. Their answer keys retain those declarations alongside the production targets. Every LSP and cached hover sees the project as shipped with installed dependencies.

## Draw and answer keys

[compiler_facts.cr](./compiler_facts.cr) invokes the stock `Crystal::Compiler` semantic pass with code generation and cleanup disabled. It visits typed definitions, call targets and top-level nodes. It records source positions, method scopes, inferred types, assignments, resolved calls and paths. Only physical `src/**/*.cr` tokens matching the source text can become queries. Repeated instantiations at one source position are merged. Virtual files without a physical location are excluded.

[sample_probes.py](./sample_probes.py) starts a new Python `random.Random(20261217)` for each project. It sorts each feature's candidates by file, line, column and symbol, shuffles, takes the specified strata in encounter order and shuffles the 170 saved-file requests together. The 20 edits follow. No server response enters the draw. The fixed quotas weight features equally rather than modeling editor traffic.

Fixtures use one-based Crystal line and column numbers. [probe.py](./probe.py) converts character prefixes to zero-based UTF-16 offsets. [verify_probes.py](./verify_probes.py) checks the source identities, answer sets and each edited buffer in a separate temporary copy. These are the per-project counts and scoring rules.

| Feature | N | Selection and hit rule |
|---|---:|---|
| Definition | 35 | 10 cross-file calls, 8 type or constant paths, 7 standard library or dependency calls, 5 calls with multiple targets and 5 `&.` calls. At least one Location or LocationLink must start on an accepted declaration line in the correct file. `@crystal/` denotes the standard library root from `crystal env CRYSTAL_PATH`. Dependencies use project-relative `lib/` paths. |
| Type definition | 25 | 7 locals and 6 each of parameters, instance variables and calls. Accept a declaration of any non-Nil nominal arm in `src/` or `lib/`, including generic declarations. |
| Hover | 35 | 9 each of locals, parameters and calls, plus 8 instance variables. Require a single concrete compiler type at the sampled position. Accept a complete type line or a signature (including `private`, `protected` or `abstract` `def`) for the queried symbol with that type, including qualified method names. Ignore virtual dispatch markers, outer union parentheses, tuple shorthand (`{A, B}`), nilable shorthand (`T?`) and the Crystal 1.22 stdlib aliases `Mutex` / `Sync::Mutex` and `HTTP::Params` / `URI::Params`. Partial unknowns (`~T`) remain non-exact. |
| References | 20 | 10 cross-file symbols and 10 method-local bindings. Request `includeDeclaration: true`. Match every expected identifier range exactly once in `src/`. |
| Completion | 25 | Query immediately after the dot of a resolved member call. Require the exact member name in the returned list or CompletionList, ignoring label detail and arguments. |
| Rename | 15 | 8 cross-file symbols and 7 method locals. Preview WorkspaceEdit changes and documentChanges without applying them. Require the same exact `src/` range rule and requested newText on every edit (edits outside `src/` are ignored). Use `Renamed` before type names and `renamed_` before other names. |
| Inlay hint | 15 | Unannotated local assignments with a call on the right, excluding `new`. Require the inferred `: Type` at the end of the variable name. |
| Dirty | 20 | 14 insert `bench_tmp = receiver` and read the new local before an existing receiver use. Six insert two comment lines and query a shifted hover or definition. Send a full-text didChange before each query and restore the original buffer with a second didChange. |

Project sets include the physical declaration and all resolved calls to that method or resolved paths to that class or struct in the compiled source. A multi-target call contributes to each matching declaration. Local sets group typed occurrences by enclosing definition location and name, starting at an assignment. The score compares multisets of file, start and end offsets. Duplicate, missing and extra source ranges fail. Ranges outside `src/` are ignored. Uninstantiated methods, macro-generated code and other entry points can add uses outside the reference set. An index that includes those extra source ranges fails the exact match.

## Measurement

1. Run each server in a fresh temporary copy excluding Git metadata, starting with an empty XDG cache and snapshot directory. The Crystal installation, compiler cache and OS page cache persist. Marmennill runs in three modes: `lightweight` (AST-only, `MARMENNILL_SNAPSHOT_CACHE=0` and `MARMENNILL_WORKER_BIN=/nonexistent-worker`), `cold compile` (empty cache, full background compile), and `disk cache` (restarted immediately on the workspace and cache written by `cold compile`, requiring a recorded snapshot restore).
2. Initialize, send initialized and open the queried files in sorted order. Immediately pipeline the first ten saved definitions and first ten hovers over stdio. The reader timestamps replies by request ID. Latency includes time queued behind other requests or compilation. The opening batch can overlap analysis, start after analysis or extend beyond it. JSON records send offsets and observed progress.
3. For servers reporting `workspace/compile` or `microlite/indexing`, wait for the matching end. Analysis measures launch to end. Reopen measures launch to the first pre-compile `ready` or `warm_stale` status. A provisional restore can trigger a refresh. Without a progress signal, allow three seconds after the batch for progress to begin, or the startup timeout for Marmennill and Microlite.
4. Send saved queries and then edits serially for advertised providers. Dirty time starts just before didChange and ends at the query reply. Correct-only p50 and p95 use nearest rank. The under-200-ms numerator counts correct replies strictly below 200 ms. The denominators are all 20 opening and all 170 steady requests, including unsupported and unattempted cases. Feature accuracy uses the full scheduled count for each advertised feature. A dash in the accuracy table means no provider. Empty, wrong, malformed and error responses cannot contribute latency samples.
5. The defaults are `--startup-timeout 30` seconds for initialization and the pipelined batch, `--timeout 15` seconds per serial request and `--session-timeout 180` seconds overall. An opening timeout, three consecutive serial timeouts or the wall cap ends a session. Allow five seconds each for shutdown and exit within the cap. A status of `k/N` counts replies received in the interrupted phase over all scheduled cases there. The raw report distinguishes unsupported, interrupted, unattempted, timed out, error, empty, wrong and correct responses.
6. Read steady parent RSS after the saved queries. Every 25 ms, use Linux `/proc` to sum resident pages for the server, recursive descendants, process group and session members, counting each PID once. Peak tree RSS is the largest simultaneous sum, in decimal MB. Shared pages may count more than once across processes. Short-lived children and peaks can fall between samples.

The raw JSON includes fixture and binary SHA-256 digests, source digests, provider lists, one-based fixture IDs, request outcomes and timings, restore states, process exit codes and observed helper names. The source digest hashes sorted lines of project-relative path, NUL, file SHA-256 and newline for every `src/**/*.cr`. Pull requests with reproducible server flags, source revisions or scoring corrections are welcome.

# Crystal LSP benchmarks

> Documented by an AI assistant on behalf of Olle Marmenlind. The standalone benchmark suite and `lsp_audit` fuzzer also live in [marmennill-lsp-bench](https://github.com/marmenlind/marmennill-lsp-bench).

The [0.21.0 Crystal comparison](./RESULTS.md) replays 760 compiler-verified tasks across four pinned Crystal repositories. Every server receives the same files, fixture positions, and request order. The [cross-language comparison](./CROSS_LANGUAGE.md) uses its own six-language workload and scoring rules.

## Requirements

- Linux with `/proc` (used for process-tree memory sampling).
- Git, Python 3.10 or later (standard library only), Crystal 1.22.3, Shards, and matching LLVM 22 development files.
- Only run trusted sources and LSP binaries. Crystal compilation can execute macros and shell commands.

## Reproduce the pinned suite

From the repository root, build Marmennill, put any other Crystal language servers on `PATH` (or pass `--server NAME=/absolute/path`), and run:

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

Each `v1` fixture stores its seed, Crystal version and commit, repository and commit, probe count, and ordered probes. Running `sample_probes.py --check` regenerates the draw in memory and fails on any mismatch. Add `--project kemal` to check a single repository, or omit `--check` to overwrite fixtures.

`verify_probes.py` compiles each repository and each unsaved edit separately. To avoid recompiling `compiler_facts.cr` on every step, build the visitor once (each parallel job needs enough RAM for its own Crystal compiler instance):

```sh
export BENCHMARK_FACTS="$(mktemp -d)/facts"
crystal build benchmarks/compiler_facts.cr -O2 --no-debug -o "$BENCHMARK_FACTS"
python3 benchmarks/sample_probes.py --check
python3 benchmarks/verify_probes.py --jobs 2
```

### Runner options

`run_benchmarks.py` writes `benchmarks/results/latest.json` and `latest.md`, prints Markdown tables to stdout, and logs progress to stderr.

- `--server NAME=PATH` selects servers and sets their table order (repeatable). Defaults to `marmennill` (`bin/marmennill` when present), `microlite`, and `crystalline`; wrap extra flags in a small executable script.
- `--project NAME` runs a single pinned project across all three scripts. Override `benchmarks/corpora` with `BENCHMARK_CORPORA=/abs/path`, or pass `--lavinmq-dir`, `--marmennill-dir`, `--kemal-dir`, or `--crystal-db-dir`.
- `--output /tmp/run.json` changes both the JSON and Markdown output paths.
- `--verbose` prints missed probes and server stderr excerpts.
- `--context` adds the one-shot CLI timing table (`--cli-only` runs that table alone). It picks the first sampled method-parameter hover not on a `def` line, warms the snapshot via `marmennill query status --wait --timeout-ms 120000 --json`, and checks `marmennill --doctor .`. It then times a fresh `marmennill query hover FILE:LINE:COLUMN --json` against `crystal tool context -f json -c FILE:LINE:COLUMN MAIN` in separate copies. If `crystal tool context` fails, `context_ms` is recorded as `null` and printed as `—`.

## Benchmark another Crystal project

Install the project's shards, build `bin/marmennill` (or pass `--server NAME=PATH`), and run from this repository root:

```sh
python3 benchmarks/sample_probes.py --repo /path/to/my_app --output /tmp/my_probes.json
python3 benchmarks/verify_probes.py --repo /path/to/my_app --probes /tmp/my_probes.json
python3 benchmarks/run_benchmarks.py --repo /path/to/my_app --probes /tmp/my_probes.json
```

Entry point discovery checks `shard.yml` in order: the target matching the shard name, the first remaining target whose `main` exists, then `src/<shard_name>.cr`. Pass the same `--main relative/path.cr` to all three commands when testing a targetless library with a custom driver.

Sampling uses seed `20261217` by default (`--seed INT` overrides it) and records the Git commit or `uncommitted`. Repositories with fewer eligible typed sites under `src/` receive fewer than 190 probes.

## Pinned repositories

| Project | Pinned revision | Compiler entry point |
| :--- | :--- | :--- |
| [LavinMQ](https://github.com/cloudamqp/lavinmq) | `21a0b1169a38f01b23eabb3743a8984d217475b1` | `src/lavinmq.cr` |
| [Marmennill](https://github.com/marmenlind/marmennill) | `44b539426cb5745591663a13b2b3f6b5cc8ceb93` | `src/marmennill.cr` |
| [Kemal](https://github.com/kemalcr/kemal) | `75d5ef10465f1d42e232d0454ff926cf004e3d4f` | [kemal_example.cr](./kemal_example.cr) |
| [crystal-db](https://github.com/crystal-lang/crystal-db) | `358bd4a58955bdaca2ece566fe11cf51ed33e792` | [db_example.cr](./db_example.cr) |

`setup_corpora.sh` checks out detached commits (using a local detached worktree for Marmennill when the commit is present) and installs frozen production dependencies. Because Kemal ships without a lockfile, [kemal.lock](./kemal.lock) pins its three production shards.

Only compiler sampling, verification, and `crystal tool context` receive `kemal_example.cr` and `db_example.cr`. They run semantic analysis without executing application code. Every language server session opens the unmodified repository with installed shards. Three multi-target calls in `crystal-db` also resolve to `spec/dummy_driver.cr`, and those declarations remain accepted alongside production targets.

## Sampling and scoring rules

[compiler_facts.cr](./compiler_facts.cr) runs stock `Crystal::Compiler` semantic analysis with codegen and cleanup disabled. It walks typed definitions, call targets, and top-level nodes under physical `src/**/*.cr` files, merges repeated instantiations at the same source position, and excludes virtual files.

[sample_probes.py](./sample_probes.py) seeds a fresh `random.Random(20261217)` per project, sorts candidates by file, line, column, and symbol, shuffles them, fills each feature quota in order, and shuffles the 170 saved-file probes together followed by the 20 unsaved edits. No LSP output influences the draw.

Fixtures store one-based Crystal line and column coordinates, converted to zero-based UTF-16 offsets by [probe.py](./probe.py).

| Feature | Count | Selection and hit rule |
| :--- | ---: | :--- |
| Definition | 35 | 10 cross-file calls, 8 type or constant paths, 7 stdlib or `lib/` calls, 5 multi-target calls, and 5 `&.` calls. At least one `Location` or `LocationLink` must start on an accepted declaration line in the matching file (`@crystal/` resolves to stdlib via `crystal env CRYSTAL_PATH`). |
| Type definition | 25 | 7 locals and 6 each of parameters, instance variables, and calls. Accepts a declaration of any non-`Nil` nominal arm in `src/` or `lib/`, including generic declarations. |
| Hover | 35 | 9 each of locals, parameters, and calls, plus 8 instance variables, each with a single concrete compiler type. Accepts a standalone type line or signature (including `private`, `protected`, or `abstract` `def`) for the queried symbol with that type. Normalizes virtual `+`, outer union parentheses, tuple `{A, B}`, nilable `T?`, and Crystal 1.22 stdlib aliases (`Mutex` and `Sync::Mutex`, `HTTP::Params` and `URI::Params`). Partial unknowns (`~T`) fail. |
| References | 20 | 10 cross-file symbols and 10 local bindings with `includeDeclaration: true`. Must match the exact multiset of expected identifier ranges under `src/`. |
| Completion | 25 | Queried right after `.` on a resolved member call. Accepts the exact member name anywhere in the returned list or `CompletionList`, ignoring label details and arguments. |
| Rename | 15 | 8 cross-file symbols and 7 locals. Previews `WorkspaceEdit` (`changes` or `documentChanges`) without applying edits, requiring the exact `src/` range multiset and requested `newText` (`Renamed` prefix for types, `renamed_` for other symbols; edits outside `src/` are ignored). |
| Inlay hint | 15 | Unannotated local assignments with a non-`new` call on the right. Requires `: Type` at the end of the variable name, accepting full types or lexically valid scope-relative shortened types verified against Crystal scopes ([scope_info.cr](./scope_info.cr)) and optional full-type tooltips. |
| Dirty | 20 | 14 insert `bench_tmp = receiver` and query the new local before an existing use; 6 insert two `#` comment lines and query a shifted hover or definition. Sends full-text `didChange` before the query and restores the original buffer afterward. |

**Reference and rename caveat:** Project sets include the physical declaration and every resolved call or type path reached from the chosen compiler entry point. Local sets group typed occurrences within one enclosing method starting at an assignment. Because scoring compares exact `src/` multisets, a static analyzer that also finds valid uses in uncalled methods or macro-generated code fails exact-set matching.

## Measurement protocol

1. **Clean isolation:** Each server runs in a fresh temporary copy (without `.git`) with an empty XDG cache and snapshot directory. Installed Crystal, the compiler cache, and the OS page cache persist. Marmennill runs in three modes: `lightweight` (`MARMENNILL_SNAPSHOT_CACHE=0`, `MARMENNILL_WORKER_BIN=/nonexistent-worker`), `cold compile` (empty cache, full background compile), and `disk cache` (restarted on the snapshot cache from `cold compile`, requiring a recorded restore).
2. **Opening batch:** Initialize, send `initialized`, open all queried files in sorted order, and immediately pipeline the first 10 saved definitions and 10 hovers. Opening latency includes any queueing behind startup or analysis.
3. **Readiness wait:** Wait for `workspace/compile` or `microlite/indexing` progress to finish. Analysis runs from launch to progress end; reopen runs from launch to the first pre-compile `ready` or `warm_stale` state. Servers without a progress token get a 3-second quiet window after the opening batch.
4. **Serial steady and dirty passes:** Query all advertised providers serially, then replay the 20 edits. Dirty latency starts right before `didChange` and ends at the query reply. Percentiles (`p50`, `p95`, nearest rank) and `<200ms` numerators count correct replies only. Denominators cover all 20 opening or 170 steady probes, including unsupported or unattempted requests. A dash (`—`) marks an unadvertised provider.
5. **Timeouts:** Defaults are `--startup-timeout 30` s, `--timeout 15` s per serial request, and `--session-timeout 180` s overall. An opening timeout, three consecutive serial timeouts, or the wall cap ends a session (with 5 s each for `shutdown` and `exit`).
6. **Memory sampling:** Steady parent RSS is read after the saved queries. Every 25 ms, Linux `/proc` sums resident pages across the server, descendants, process group, and session members (counting each PID once). Peak tree RSS is the largest simultaneous sum in decimal MB; shared pages can count more than once, and brief spikes can fall between samples.

Raw JSON outputs record fixture and binary SHA-256 digests, sorted `src/**/*.cr` source digests, advertised providers, one-based probe IDs, per-request outcomes and timings, restore states, exit codes, and helper process names. Pull requests with server flags, revisions, or scoring fixes are welcome.

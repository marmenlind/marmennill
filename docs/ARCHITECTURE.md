# How Marmennill 0.21.0 answers a query

An editor can ask for the type of a variable while the project is compiling, or halfway through changing the method that defines it. Marmennill keeps the current source text and the last compiler result separate. Each request checks which compiler facts still describe the text under the cursor.

```text
Editor (LSP) ── Controller ─┐
                           ├─ Workspace ── Project ── ProjectSnapshot ⇄ SnapshotCache
Agent (MCP) ── Session ────┘      │             ▲
                                  │             │ commit a complete generation
                       TextDocument + ReadView  │
                                  │        CompileScheduler
                           Lightweight          │
                                          --analyze worker
```

## From the editor to the workspace

[The LSP reader](../src/marmennill/ext/lsp_server.cr) reads Content-Length framed JSON-RPC on stdin. Stdout carries protocol messages. Logs go to stderr or the configured file. The reader applies open, change, save, close, watcher and configuration notifications in order. A hover sent just after `didChange` therefore sees that edit. [Controller](../src/marmennill/controller.cr) dispatches requests concurrently and tracks cancellation by request ID. Shutdown and EOF release the workspace and its workers.

[Workspace](../src/marmennill/workspace.cr) owns the open buffers. Each opening gets a new token so reopening a file at version 1 cannot revive results for a previous version 1. `TextDocument`, `PositionUtils` and `DocumentFacts` translate between UTF-16 LSP coordinates, Crystal character columns and byte offsets. Watchers can invalidate dependencies on disk while an open editor buffer remains authoritative.

[Project](../src/marmennill/project.cr) selects the nearest shard, resolves its primary entrypoint and records compiler flags and dependency paths. Editor settings take precedence over `.marmennill.yml` and then manifest settings. Changes to project inputs can advance the project epoch. A generation records the epoch, target, flags and sources used for one analysis.

## Compiler boundary and publication

[CompileScheduler](../src/marmennill/compile_scheduler.cr) prioritizes interactive work, saves, dependency discovery and startup. Newer work for the same target can supersede an older generation. The parent starts the same executable with `--analyze` for prelude, top-level, full-project or overlay work. Only the worker builds the compiler's semantic graph. It can supply in-memory overrides for files in an overlay.

[WorkerProtocol](../src/marmennill/worker_protocol.cr) transports bounded binary chunks, provisional diagnostics, a `BeginSnapshot` size header (checked before allocating the receive buffer), a final commit, and one reserved terminal error frame exempt from normal stream quota (accepted even mid-continuation). A [ProjectSnapshot](../src/marmennill/lightweight/project_snapshot.cr) contains the declaration index, type summary, compiled cursor sites, references, dependency resolutions, detached source facts and call checks. These are values independent of the worker's `Crystal::Program`. The worker exits, releasing compiler memory to the OS. Process groups on Unix and job objects on Windows help clean up cancelled work.

[SnapshotCodec](../src/marmennill/lightweight/snapshot_codec.cr) writes **MPRJ v6** in little-endian order with a shared UTF-8 string pool and an interned dictionary for ordered definition-location lists. Indices replace repeated names and repeated span lists while preserving order and `nil` versus empty lists. Readers validate header bounds and counts against the configured `max_snapshot_mb` budget (default 256 MiB, range 1–512) and can defer decoding expensive tables until first use. The worker protocol (`MARW` v3) and disk wrapper (`MSNP` v5) carry their own format versions.

Before installing a result, the workspace checks the generation, configuration and outstanding invalidations. Under the project lock, it swaps the snapshot and associated dependency information together. An older generation or a late top-level result cannot replace a newer full analysis.

## Reopening a project

Startup attempts [SnapshotCache](../src/marmennill/lightweight/snapshot_cache.cr) restoration before scheduling fresh analysis. Only complete semantic results qualify for persistence. The writer checks that the snapshot is still current, writes a temporary file and renames it atomically. The store keeps up to 16 snapshots. Checksums and format checks reject damaged entries; valid files larger than a lower configured limit are skipped as `oversize` and left on disk.

The cache key includes the compiler and server versions, codec, root, entrypoint and flags. Validation also considers the manifest, lockfile, search paths, source digests, resolved requires (including globs), macro file reads, environment lookups and file-existence tests.

- An exact hit acquires a fresh session identity and skips the startup compile.
- A compatible snapshot that needs revalidation can enter `warm_stale`. For example, LavinMQ computes its version with a shell command. Verified navigation can become available before a background compiler finishes. Changed inputs prevent affected compiler facts from being trusted.
- A missing or incompatible entry starts with source indexing and dependency discovery. The prelude has a separate cache.

Clients can opt into `marmennill/projectStatus` with `initializationOptions.projectStatus`. Each notification includes `root`, increasing `seq`, `epoch`, `activeCompiles`, `dirtyDocs`, and `state`, along with `limitBytes`, `limitSource`, `snapshotBytes`, `lastFailure`, `bodySeeds`, `cacheLoad`, and `cacheSave`. [The benchmark](../benchmarks/README.md) measures the first restored state and the end of compilation separately.

## Typing inside a method

Suppose a developer adds `broker = amqp_server` inside a listener method and then hovers over `broker`. A saved cursor location cannot describe this new local. A method farther down the file may simply have shifted by one line.

1. [ReadView](../src/marmennill/workspace_read_view.cr) captures the operation, snapshot ID, epoch and each open buffer's token, version and digest. It checks disk inputs and overlays and rechecks the captured state before returning. A concurrent change can expire the request.
2. [DirtySnapshotReuse](../src/marmennill/lightweight/dirty_snapshot_reuse.cr) compares structural digests of the saved and live ASTs. It checks the ordered declaration surface, signatures, visibility and method bodies. A hash hit still requires structural equality. Changes to interfaces, macro-sensitive inputs or effects can rule out reuse.
3. [LineDeltaRemapper](../src/marmennill/lightweight/line_delta_remapper.cr) maps unchanged spans directly between the saved and live texts. It excludes edited bodies, verifies the authored token and maps navigation targets back into editor coordinates. A cursor inside a changed body cannot pick up the old token at that offset.
4. For one aligned body edit, [CompilerBodySeed](../src/marmennill/lightweight/compiler_body_seed.cr) can supply the receiver, argument types, generic bindings and field information from compiler specializations. Inference replays the **new** body with these inputs. It can infer the type of `broker` even if `amqp_server` has no annotation. The old return value is unsafe for the changed method. Ambiguous families and definitions with more than 12 distinct specializations are capped. If the seed table does not fit in the remaining snapshot budget, the whole table is omitted (rolling back its unique strings) and recorded as `omitted_size_limit`.

### Lightweight inference and library mode

[Lightweight::Query](../src/marmennill/lightweight/query.cr) combines the project index, live source overlays, prelude and eligible semantic summaries. The resolver follows assignments, branch narrowing, overloads and block arguments. For incomplete syntax, [BrokenSourceFixer](../src/marmennill/broken_source_fixer.cr) can repair a temporary parse for a query. The original source still drives syntax diagnostics. Features that require exact ranges, such as rename, have stricter checks.

A library such as crystal-db can have a `src/db.cr` root and no executable target. Compiling it discovers declarations without instantiating every generic method. Lightweight inference uses annotations, method bodies and a bounded search for callers. Pointing `main` at a program or spec that invokes the code gives the compiler concrete specializations.

## Diagnostics during edits

[DiagnosticStore](../src/marmennill/diagnostic_store.cr) separates saved compiler reports by target, syntax errors, locally proven errors and overlay results. A dispatch records the epoch and document tokens and versions. An overlay must match its opening and version. Provisional worker reports can be promoted on commit or rolled back on cancellation. Closing and reopening, switching targets or making another edit prevents a late report from overwriting newer diagnostics.

Syntax errors take precedence. After a repair, a matching overlay or still-valid saved reports can surface again. Live project call checks catch provable errors such as a wrong argument count. Saving refreshes full project type diagnostics.

## MCP and one-shot queries

`marmennill --mcp` runs a [stdio server](../src/marmennill/mcp/server.cr) with a [session](../src/marmennill/mcp/session.cr) backed by the same workspace. Before tool calls it compares disk content digests, updates changed files and schedules refreshes. It has no access to another editor process's unsaved buffers. MCP uses one-based positions or symbol names. `marmennill query` runs one tool in a new session and can reuse the same disk cache.

Where available, the source header distinguishes `compiled_snapshot`, `dirty_snapshot_reused`, `compiler_seeded_body` and `lightweight_fallback`. Use `wait_for_compile` when freshness matters. The [tool schema](../src/marmennill/mcp/schema.cr) defines the eight tools, argument types and limits.

# Architecture

> Documented by an AI assistant on behalf of Olle Marmenlind.

Crystal compiles a whole program at once to infer types. That makes the compiler accurate, and it also makes it heavy: a medium codebase like LavinMQ takes roughly 2 GB of RAM during semantic analysis, and Marmennill itself takes over 3 GB. If a language server keeps that `Crystal::Program` alive inside the editor process, every open window sits on gigabytes of memory forever and stalls whenever a file changes.

Marmennill splits the work in two. A short-lived worker process runs the real compiler, extracts plain facts into a snapshot, and exits so the OS gets the memory back. The long-lived server process holds open buffers, serves queries from that snapshot, and uses a lightweight AST analyzer whenever the code in front of you has moved ahead of the last build.

Types and modules below are named in backticks instead of hyperlinked so paths do not rot. Jump to them with workspace symbol search.

## Bird's-eye view

```text
Editor (LSP) ── Controller ─┐
                            ├─ Workspace ── Project ── ProjectSnapshot ⇄ SnapshotCache
Agent (MCP) ── Session ─────┘      │             ▲
                                   │             │ commit a complete generation
                        TextDocument + ReadView  │
                                   │        CompileScheduler
                            Lightweight          │
                                           --analyze worker
```

Requests arrive through `Controller` (for LSP clients) or `Mcp::Session` (for MCP and `marmennill query`). Both ask `Workspace` for a consistent `ReadView` of the open buffers and the latest `ProjectSnapshot`. When a save or project change requires a fresh type check, `CompileScheduler` runs `--analyze` in the background and swaps in the new snapshot once it finishes.

## Codemap

### Protocol and dispatch (`ext/lsp_server.cr`, `Controller`)

`ext/lsp_server.cr` reads Content-Length framed JSON-RPC messages from stdin and writes replies to stdout. Logs always go to stderr or `--log-file` so they never corrupt the protocol stream.

Notifications that mutate state (`didOpen`, `didChange`, `didSave`, `didClose`, file watchers, config changes) are applied strictly in order. A hover sent right after an edit always sees that edit. `Controller` dispatches read requests concurrently, tracks cancellations by request ID, and replies with `InvalidParams` (`-32602`) on malformed requests instead of crashing.

### Buffers and projects (`Workspace`, `TextDocument`, `Project`)

`Workspace` owns every open document in memory. Each time a file is opened, it gets a fresh opening token so closing and reopening a file at version 1 cannot mix with stale work from an earlier version 1. `TextDocument`, `PositionUtils`, and `DocumentFacts` handle converting between LSP's UTF-16 columns, Crystal character columns, and byte offsets.

`Project` finds the nearest `shard.yml`, resolves the build target and `-D` flags (editor settings first, then `.marmennill.yml`, then `shard.yml`), and tracks a monotonic project epoch whenever inputs change.

### Out-of-process compiler worker (`CompileScheduler`, `WorkerProtocol`)

`CompileScheduler` queues background compiles (prioritizing interactive work and saves over startup) and drops stale jobs when a newer edit arrives for the same target.

To run a compile, the parent launches the `marmennill` binary itself with `--analyze`. Only this child process builds a `Crystal::Program`. It streams diagnostics and a serialized snapshot back over `WorkerProtocol` (`MARW` v3), then exits so the OS reclaims the compiler heap. Cancelled workers are torn down cleanly using Unix process groups or Windows job objects.

### Snapshots and disk cache (`ProjectSnapshot`, `SnapshotCodec`, `SnapshotCache`)

A `ProjectSnapshot` holds everything extracted from a compile as plain Crystal values with zero AST pointers: declarations, type summaries, resolved call and cursor sites, references, require edges, and call checks.

`SnapshotCodec` encodes snapshots in `MPRJ` v6 format using a shared string pool and interned definition lists so large projects stay around 25–90 MiB on disk. `SnapshotCache` (`MSNP` v5) stores up to 16 validated snapshots atomically so reopening a project restores navigation in a few hundred milliseconds instead of waiting for a full compile.

On warm requests, `ProjectSnapshot` needs to confirm none of the project's files changed on disk. On POSIX systems, it caches verified `stat` metadata (`VerifiedStat`, skipping files modified within the last 2 seconds to avoid timestamp races) so unchanged warm requests avoid re-hashing hundreds of files on every hover.

### Answering while you type (`ReadView`, `DirtySnapshotReuse`, `LineDeltaRemapper`, `CompilerBodySeed`, `Lightweight::Query`)

Suppose you add a local variable inside a method and hover over it without saving, while another method lower down in the file shifts by two lines. Four small pieces handle that without running the compiler:

1. `ReadView` captures the active snapshot ID, project epoch, and each open buffer's token, version, and digest before a query runs. It checks the same state again before returning.
2. `DirtySnapshotReuse` compares structural AST digests of the saved file against your live buffer. If a declaration's signature or visibility changed, reuse is declined for that area.
3. `LineDeltaRemapper` maps unchanged spans across line shifts, so a method pushed down two lines still resolves straight from the compiled snapshot.
4. `CompilerBodySeed` handles edits inside a single method body. It feeds the compiler's recorded receiver, parameter, generic, and field types back into the new method body (capped at 12 specializations per definition) so new locals still get real types.

During cold startup, in targetless libraries, or when syntax is half-typed, queries fall back to `Lightweight::Query`. If the buffer does not parse yet, `BrokenSourceFixer` builds a temporary repaired parse for the query while keeping real syntax errors intact. `Lightweight` also drives `textDocument/implementation`, valid-`def` hover formatting, and scope-shortened inlay hints with full-type tooltips.

### Diagnostics (`DiagnosticStore`)

`DiagnosticStore` keeps saved compiler errors, live syntax errors, locally proven call-arity checks, and overlay results in separate buckets tagged with epoch and opening token. Syntax errors take priority while typing. Once syntax is valid again, still-valid saved compiler diagnostics can resurface until the next save refreshes full project checks.

### MCP and CLI (`Mcp::Server`, `Mcp::Session`)

`marmennill --mcp` and `marmennill query` run on top of the exact same `Workspace` and disk cache. Before each tool call, `Mcp::Session` checks file digests on disk and refreshes changed files. Because it runs in its own process, it cannot see unsaved buffers open in another editor.

## Invariants

- The parent process never builds or holds a `Crystal::Program`. Only `--analyze` compiles Crystal code.
- Stdout in `--stdio` and `--mcp` modes carries only protocol frames. Logs never write to stdout.
- A `ReadView` never mixes results across buffer edits or project epochs. If only the published snapshot swapped mid-read, it retries once cleanly; any other concurrent change expires the read.
- Existing disk cache files larger than a lowered `max_snapshot_mb` limit are skipped as `oversize` and never deleted.
- Startup cache reconciliation never overwrites an unsaved edit. It applies only to unedited first opens with trailing blank or `#` comment lines and unchanged inputs.
- Open, edit, save, close, watcher, and config notifications always apply in order before later read requests.

## Boundaries

- **Worker boundary:** Nothing from the compiler's live AST crosses `WorkerProtocol`. The snapshot is pure data, validated against the configured `max_snapshot_mb` budget before the parent allocates the receive buffer.
- **Cache boundary:** Cache keys include compiler and server versions, codec version, project root, entrypoint, and flags. Validation checks `shard.yml`, `shard.lock`, search paths, source digests, resolved requires and globs, macro file reads, and env lookups. Exact matches skip startup compile; compatible stale snapshots enter `warm_stale` and serve navigation while refreshing in the background. Saving a `.cr` file with unchanged bytes skips recompiling even when backtick macros like `` `shards version` `` are present.
- **Reuse boundary:** Interface, signature, visibility, or macro-input changes veto `DirtySnapshotReuse` and send the query to `Lightweight::Query`.

## Cross-cutting notes

- **Snapshot size budget (`max_snapshot_mb`):** Defaults to 256 MiB (range 1–512). If the base snapshot fits while optional `body_seeds` overflow, the seed table is dropped cleanly (`omitted_size_limit`) and rebuilt once a higher limit allows it.
- **Coordinates:** LSP uses zero-based UTF-16 code units, MCP and CLI queries use one-based lines and columns (or symbol lookup), and internal indexes use character and byte offsets.
- **Observability:** Editors can opt into `marmennill/projectStatus` (`initializationOptions.projectStatus`) for build state, snapshot sizes, and cache outcomes. `marmennill --doctor .`, `--log-file`, and MCP `[source: ...]` headers expose the same details directly.

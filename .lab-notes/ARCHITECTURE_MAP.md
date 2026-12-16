# Marmennill Architecture Map (`v6.5.0` / `v6.5.1`)

## System Overview
Marmennill pairs Crystal `1.22.3`'s semantic compiler—isolated inside a disposable `--analyze` child worker process—with a pointer-free `ProjectSnapshot` / `CompiledSiteIndex` layer, a persistent disk `SnapshotCache`, and a fast source-AST `Lightweight` query engine for cold-open, dirty-buffer, broken-syntax, and targetless-library (`crystal-db`) requests.

**Core Architectural Invariants:**
1. **Zero Parent `Crystal::Program` Retention:** The parent LSP server never runs `Crystal::Program` semantic passes in-process. All full/overlay semantic builds run in short-lived `marmennill --analyze` worker subprocesses (`worker_main.cr`) that serialize a pointer-free `ProjectSnapshot` over stdio (`worker_protocol.cr`, `snapshot_codec.cr`) and exit immediately, returning OS memory cleanly.
2. **Pure JSON-RPC `STDOUT` & UTF-16 Coordinates:** Server mode writes strictly framed `Content-Length` JSON-RPC 2.0 messages to `STDOUT` (logs go to `STDERR` or `--log-file`). Every LSP `Position` / `Range` converts between byte/character indices and UTF-16 code units via `PositionUtils` and `DocumentFacts`.
3. **Reader-Loop Serial Document Mutation:** `LSP::Server` (`ext/lsp_server.cr`) processes `didOpen`, `didChange`, `didClose`, `didSave`, and `didChangeWatchedFiles` serially on the reader loop while dispatching read requests concurrently with `$/cancelRequest` support (`controller.cr`).

---

## Module Map (`src/`)

### 1. Entrypoint, Lifecycle, Protocol & Worker Boundary
- `src/marmennill.cr` & `src/marmennill/cli.cr`: Binary entrypoint handling `--analyze` worker dispatch, `--version`, `--help`, `--doctor [dir]`, and `--log-file` / `--log-level` before `Marmennill.init`.
- `src/marmennill/main.cr`: `SERVER_CAPABILITIES` (19 LSP features), `EnvironmentConfig` (`crystal env` parsing without quote re-escaping), `default_crystal_flags` builtin-type table, and Win32 non-blocking stdin setup (`win32_stdin.cr`).
- `src/marmennill/controller.cr`: Request/notification router, atomic `@requests_lock` cancellation tracking (`-32800` `RequestCancelled`), opt-in `marmennill/projectStatus` sequence notifications, and startup orchestration (`restore_cached_snapshot` → `PreludeIndex.ensure_loaded` → `recalculate_dependencies` → initial `compile`).
- `src/marmennill/ext/lsp_server.cr` & `ext/lsp_protocol.cr`: Clean `EOF` handling, `@shutdown_hook` (`at_exit` + `shutdown` request), serial notification gate, and raw-JSON request/notification extensions (`typeDefinition`, `references`, `inlayHint`, `codeAction`, `prepareRename`/`rename`, `didChangeWatchedFiles`, `$/cancelRequest`) without patching `lib/lsp/`.
- `src/marmennill/ext/process_tree.cr`, `worker_client.cr`, `worker_main.cr`, `worker_protocol.cr`, `compile_scheduler.cr`, `compiler_queue.cr`: Cross-platform orphan-free `--analyze` process isolation (Win32 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, Linux `PR_SET_PDEATHSIG` + `PR_SET_CHILD_SUBREAPER`, POSIX negative-`pgid` group reaping), priority scheduling (`Interactive`, `Save`, `Dependency`, `Startup`), supersession cancellation, and framed binary snapshot IPC.
- `src/marmennill/ext/compiler.cr` & `analysis/analysis.cr`: Compiler monkey-patches for in-memory `file_overrides`, tolerant per-expression `CodeError` recovery (saving/restoring `@exp_nest`), per-site typed AST capture hooks, and macro input tracking (`interpret_read_file` source digests + full `macro_env` and `macro_file_exists` recording).

### 2. Workspace, Projects, Documents & Diagnostics
- `src/marmennill/workspace.cr`: Central coordinator owning open `TextDocument` buffers, discovered `Project` instances (including nested monorepo `shard.yml` subprojects), query assembly (`request_state`, `lightweight_query_for`), diagnostic publishing, formatting (`format`, half-open `format_range`), and feature dispatch.
- `src/marmennill/project.cr`, `require_graph.cr`, `relative_requires.cr`, `macro_cache.cr`: Project manifest/config discovery (`LSP settings > .marmennill.yml > shard.yml`), 3-tier entrypoint resolution (`:target` including fallback & lazy secondary `targets.*.main` -> `:library_root` `src/<shard>.cr` -> `:none`), dependency graph tracking, and snapshot freshness validation (`current_snapshot` vs. `editor_snapshot?`).
- `src/marmennill/text_document.cr`, `position_utils.cr`, `source_mask.cr`, `broken_source_fixer.cr`, `completion_context.cr`: Monotonic incremental UTF-16 buffer application, lexical comment/string/heredoc masking (preserving `#{...}` interpolations in non-literal heredocs), and syntax-error repair for mid-keystroke parsing.
- `src/marmennill/diagnostic_store.cr`, `diagnostics.cr`, `project_call_diagnostics.cr`: 4-lane per-URI diagnostic ownership (`saved_compiler`, `syntax`, `local_proved` + `tracking_local`, `overlay_compiler`) gated against `DispatchSnapshot` tokens/versions, outer user-callsite macro exception frame selection, and lightweight call-arity/undefined-method verification.
- `src/marmennill/analysis/symbols_visitor.cr`: Rich `textDocument/documentSymbol` outline visitor (`Class`, `Struct`, `Module`, `Enum`, `Method` vs `Function`, `Property` accessors, `record`, `Constant`, `FunDef`/`TypeDef`).

### 3. Compiled Snapshots & Persistent Disk Cache (`src/marmennill/lightweight/`)
- `project_snapshot.cr`, `compiled_site_extractor.cr`, `compiled_site_index.cr`: Extracts pointer-free compiled cursor facts (`hover`, `definition`, `typeDefinition`), `Summary` (`summary.cr`), `Index`, `DetachedSnapshot` (`detached_snapshot.cr`), `ReferenceIndex` (`reference_index.cr`), and `ProjectCallDiagnostics` inside the `--analyze` worker before exit.
- `snapshot_codec.cr`, `snapshot_deferred.cr`, `snapshot_cache.cr`, `cache_paths.cr`: Versioned binary codec (`MPRJ`) with lazy `SnapshotCodec::Deferred` section decoding and atomic LRU disk persistence (`up to 16` project snapshots under `CachePaths.root_dir/snapshots`, ~110–180 ms warm reopen on LavinMQ).
  - **Freshness & `WarmStale` Rules:** `Workspace#restore_cached_snapshot` validates compiler, server, codec, manifest, lockfile, flags, require resolutions, recorded `read_file` source digests, `macro_env`, and `macro_file_exists`. Any mismatch in `macro_env`, `macro_file_exists`, or `read_file` digests disqualifies the snapshot immediately; only genuinely unchanged opaque shell-out macros (`run`/`system`) enter temporary `WarmStale` mode while background re-verification runs.

### 4. Lightweight Source Engine & Daily-Driver IDE Features (`src/marmennill/lightweight/`)
- **Indexing & Query Assembly:**
  - `index.cr`, `source_accessors.cr`, `macro_source.cr`, `prelude_index.cr`: Builds `TypeInfo` / `MethodInfo` (distinguishing definitions, generated constructors, and accessors; tracking `declared_ivars`, `shorthand_ivars`, and `unverified_ivars`; bounded owner-aware member macro expansion) and caches the stdlib `PreludeIndex`.
  - `query.cr`, `query_dispatch.cr`, `query_hierarchy.cr`, `query_hierarchy_cache.cr`, `type_utils.cr`, `contracts.cr`: Immutable per-request merged view over `(project_index, dirty_overlay, prelude_index, semantic_summary)` sharing `Query::BaseHierarchyCache` across edits, handling generic specialization, virtual `+` preservation, ancestor/subtype traversal, and `resolve_type_name_deep`.
- **Type Inference & Flow Narrowing:**
  - `inference.cr`, `resolver.cr`, `document_facts.cr`, `type_evidence.cr`: AST cursor resolution (including binary operators via `OperatorCallFinder`), local assignment flow, field inheritance (`field_types_at_cursor`), and call return resolution.
  - `conditional_flow.cr`, `case_flow.cr`, `exact_receiver_tracking.cr`: Branch & loop flow narrowing (`is_a?`, `nil?`, truthiness, `responds_to?`, `while x = ...`, exhaustive `case`/`in` pattern splitting, and post-join exact vs. virtual receiver tracking).
  - `argument_seeding.cr`, `call_result.cr`, `overload_resolution.cr`, `forwarded_arguments.cr`, `member_bindings.cr`, `member_sources.cr`, `inference_block_arguments.cr`, `yield_body.cr`, `yield_inference.cr`: Bounded caller-witness parameter seeding (`MAX_WITNESS_FILES = 12`, `MAX_WITNESS_DEPTH = 2`, `MAX_WITNESS_SITES = 24`), abstract parent signature inheritance, unannotated method-body return inference, overload applicability ranking, and `yield` / `with ... yield` / `&.method` block argument typing.
- **Interactive & Refactoring Feature Handlers:**
  - Navigation & Inspection: `hover.cr`, `definitions.cr`, `type_definition.cr`, `references.cr`, `occurrences.cr`, `document_highlight.cr`, `workspace_symbol.cr`.
  - Editing & Assistance: `completion.cr`, `signature_help.cr`, `inlay_hints.cr` (`v6.5.0`), `code_actions.cr` (`v6.5.0` narrow compiler/diagnostic-backed quick fixes), `rename.cr` (`v6.5.0` workspace-ownership + UTF-16 exact-token-verified `prepareRename`/`rename`).
  - Structural Views: `semantic_tokens.cr`, `folding_range.cr`, `selection_range.cr`.

---

## Authoritative Crystal `1.22.3` Compiler Reference
Inside lab/worker containers, the exact Crystal `1.22.3` compiler and stdlib sources are available read-only at `/usr/share/crystal/src/compiler/crystal/` (`semantic/`, `syntax/`, `macros/`, `tools/`). Always verify subtle Crystal semantic rules (e.g., upper-bound return type restrictions in `semantic/call.cr`, `MacroInterpreter` methods in `macros/methods.cr`, parser token locations in `syntax/parser.cr`) directly against `/usr/share/crystal/src/compiler/crystal/` rather than guessing.

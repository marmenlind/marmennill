# Crystalline Architecture Map

## Codebase Overview
Crystalline pairs the official Crystal 1.22.3 parser and semantic compiler with a fast, index-backed lightweight query engine for interactive LSP requests.

### Core Server and Lifecycle
- `src/crystalline.cr` (9): Entrypoint (`Crystalline.init`).
- `src/crystalline/main.cr` (112): Server capabilities, `crystal env` setup, logger init.
- `src/crystalline/controller.cr` (188): LSP request router and startup warm-up (`PreludeIndex`, `recalculate_dependencies`, initial `compile`).
- `src/crystalline/workspace.cr` (839): Open document tracking, `didChange` and `didSave` cache invalidation, generation-checked query cache (`@query_cache`), compile/fallback orchestration.
- `src/crystalline/diagnostics.cr` (74): Diagnostic collection and `publishDiagnostics` formatting.
- `src/crystalline/project.cr` (155), `text_document.cr` (127), `result_cache.cr` (44), `broken_source_fixer.cr` (898).

### Official Compiler Integration
- `src/crystalline/analysis/analysis.cr` (289): Dedicated compile context (`@@compile_context`), `top_level_semantic` and `error_tolerant_compile`, AST cursor lookups.
- `src/crystalline/ext/compiler.cr` (226): In-memory `file_overrides` hook on `Crystal::Compiler`, `Program`, and `SemanticVisitor`.
- `src/crystalline/ext/boehm.cr` (13): Boehm GC tuning hooks (currently commented out defaults).

### Lightweight Query Engine (`src/crystalline/lightweight/`)
- `inference.cr` (2224): Per-def AST type inference walker, local/ivar seeding, call/block return inference, same-file fallback.
- `index.cr` (1227): Extracts `TypeInfo` and `MethodInfo` from both `Crystal::Program` and source ASTs.
- `query.cr` (825): Merges project index, per-file dirty overlay, secondary prelude index, and memoized method lookups.
- `resolver.cr` (834): Maps cursor tokens and receiver expressions to resolved receiver types.
- `definitions.cr` (543), `completion.cr` (375), `hover.cr` (249): Interactive LSP feature handlers built on `Query` + `Resolver` + `Inference`.
- `prelude_index.cr` (371), `contracts.cr` (302), `type_utils.cr` (292), `summary.cr` (132): Disk-cached stdlib index, enumerable/block contracts, type parsing, restriction summaries.
- Additional lightweight features: `semantic_tokens.cr` (399), `signature_help.cr` (393), `occurrences.cr` (284), `selection_range.cr` (192), `workspace_symbol.cr` (143), `folding_range.cr` (123), `document_highlight.cr` (24).

## Crystal 1.22.3 Reference Source
When fixing Crystal type lookup, method dispatch, generic instantiation, or macro rules, consult the authoritative Crystal compiler and stdlib source inside this container at `/usr/share/crystal/src/compiler/crystal/` (`semantic/`, `syntax/`, `macros/`, `tools/`).

## Compiler State Ownership

`Workspace` owns the latest compile result in `ResultCache`, the last successful semantic result in `@semantic_cache`, and `@project_generation`. Edits, closes, and saves invalidate `ResultCache` while keeping `@semantic_cache` guarded by dirty flags and source modification times. Document saves and closes also reset `Project#source_index`, increment `@project_generation`, and clear `@query_cache`. Publishing a top-level or full project snapshot updates `Project#semantic_summary` and `Project#lightweight_index`, increments `@project_generation`, clears `@query_cache`, and warms open-document queries.

## Startup Handoff and Prelude Publication

`Controller#when_ready` starts `PreludeIndex.ensure_loaded` on the compile context, runs `Workspace#recalculate_dependencies` (top-level semantic pass) per project, and then runs the full `Workspace#compile` per entry point.

Before `ensure_loaded` finishes loading the binary cache or generating the full prelude index, interactive requests call `PreludeIndex.available`. When `@@index` is still empty, `available` acquires `@@early_mutex` and parses `EARLY_SOURCE_FILES` plus `uri/**/*.cr` once, publishing that early index only if `@@index` is still nil so it can never overwrite a concurrently published full prelude. When `ensure_loaded` later publishes the full prelude index, `@@generation` increments. `Workspace#lightweight_query_for` keys `@query_cache` on document version, prelude generation, and `@project_generation`, and skips caching if `@project_generation` or the document version changed while building the query.

On a cold cache LavinMQ probe, the first request before startup compilation still runs `Project#source_index` across 487 files (measured at 287 ms total in a release probe and 415 ms unoptimized for `source_index` alone versus 78 ms for early prelude parsing), while subsequent cached lightweight requests stay under 16 ms. Targeted `prelude_index_spec.cr` and `workspace_interactive_spec.cr` pass all 26 examples after removing 89 net lines from `prelude_index.cr` and `workspace.cr`.

`Project` owns a parsed source index for cold requests, a compiler-derived index, and a semantic summary. Queries share those snapshots and overlay individual dirty documents. `PreludeIndex` owns the shared standard library index and its publication generation.

Each `Query` instance is immutable after construction and owns its per-query lookup caches (`@methods_cache`, `@contracts_cache`, `@all_type_names_cache`, `@generic_candidates_cache`, `@generic_candidates_by_size_cache`, `@subtype_methods_cache`, `@subtypes_index`, and `@untyped_arg_types`). `generic_candidate_names` scans `@index`, `@overlay`, `@secondary`, and `@summary` once per base name and preserves insertion order for `generic_specialization`. Shortest-name selection uses `min_by?(&.size)` in `preferred_type` and `resolve_type_name` without sorting, while `find_type_info` and `methods_for` reuse `generic_candidates_by_size`, which returns the cached array directly for zero or one candidate and caches `sort_by(&.size)` only when multiple candidates exist.

Lightweight indexes and summaries store source locations without compiler macro objects. A compiler `Location` can reference a `VirtualFile`, whose macro owner leads back to the compiler program. `Lightweight.source_location` replaces that link with the original filename while preserving line and column values, matching the existing disk cache format. Compiler AST locations remain intact for semantic fallback.

## Stage 1 Measurements

The retained state pass used independent LSP phase and compiler ownership probes on LavinMQ. Reproduce the ownership probe with `CRYSTAL_PATH=src:lib:/usr/share/crystal/src crystal run .lab-notes/retained_state_probe.cr`. Reproduce the LSP phase probe with `python3 .lab-notes/phase_probe.py`, which uses the installed `/harness/bench.py` client.

- Before detaching locations, two completed top-level compiles produced snapshots with 61,856 locations each, including 12,589 virtual macro locations. Both compiler programs remained reachable through the snapshots. Dropping snapshots in an isolated probe made the older program collectible.
- After detaching locations, snapshots contained zero virtual locations and the older program became collectible even with both snapshots retained. Approximate live GC heap fell from 402,546,688 to 255,721,472 bytes, about 140 MiB. The latest program can still remain on a recently used fiber stack, so the probe does not establish that every remaining program is cache-owned.
- Each top-level compile still allocated about 310 MB and completed in 2.2 to 2.5 seconds. Snapshot construction allocated about 72 MB. The change removes reachable compiler graphs rather than skipping compilation or snapshot construction.
- Full-project inference samples allocated 1.7 to 2.9 MB and took 22 to 64 ms in the unoptimized probe. Allocation stayed similar after the ownership change. This does not establish inference as the source of requests over 200 ms.
- A separate existing-binary LSP probe loaded the prelude cache at 0.34 seconds, completed dependency analysis at 1.96 seconds, and completed startup compilation at 8.50 seconds. There was no prelude generation overlap in this warm-cache case. Semantic fallback requests continued after compilation. A 90-request probe had a median of 89.8 ms, four requests over 200 ms, and peak RSS of 1381.7 MiB. These were repeated fallback requests at one position, not suite accuracy measurements.

The same 40-request phase probe after the change completed startup compilation at 7.45 seconds. Median fallback latency was 86.47 ms, two requests exceeded 200 ms, and peak RSS was 1325.27 MiB. The earlier 40-request probe measured 88.29 ms, three requests over 200 ms, and 1322.97 MiB peak RSS. These single runs do not establish a latency improvement, and peak RSS did not improve. The ownership fix reduces reachable memory, but the 10 percent RSS target remains unverified. Allocator behavior and repeated semantic visitor allocation still need investigation.

The production build command passed. The targeted result cache, workspace, query resources, and snapshot resources specs passed all 28 examples. A LavinMQ `bench.py --max-cases 20` smoke run reported definition, hover, and completion medians of 11.35, 6.77, and 16.38 ms, with no request errors or timeouts and one updated edit result with no stale result. Its 427.92 MiB peak occurred before startup compilation completed, so it cannot validate full workload memory or accuracy.

The focused snapshot regression checks generated method definitions, typed return values, nested macro locations, unchanged coordinates, and unchanged compiler AST locations. Existing workspace tests cover dirty buffers, edits, saved files, query publication, and semantic fallback. No redundant tests were found in the inspected result cache, workspace, or query resource specs. The API review removed a name-location capability check because both Crystal 1.22.3 `Def` and `Macro` provide that property.

Full-suite score and peak RSS remain the responsibility of Tier 0. The historical benchmark baseline was 1518.21 MB, with a target of at most 1366.39 MB. The live-heap probe measures ownership and must not be presented as a full-suite RSS result.

## Multi-Stage Roadmap
1. Stage 1 (Latency and Memory): Profile and bring LavinMQ `p50` latency below 30 ms (`p95` < 150 ms) and peak RSS below 800 MB while preserving accuracy.
2. Stage 2 (Consolidate): Simplify Stage 1 diffs, delete dead code, keep every file under 2,500 lines, and refresh this map.
3. Stage 3 (Diagnostics and Accuracy): Wire fast `didChange` diagnostics (target 80%+ broken detection with 0 false positives) and fix high-frequency semantic clusters (`new`, `raise`, `<<`, `==`, stdlib/shard lookup).
4. Stage 4 (Consolidate): Simplify touched modules, verify idiomatic Crystal API boundaries, and update this map.

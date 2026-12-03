# Crystalline Architecture Map

## Codebase Overview (12,956 lines across 42 files)
Crystalline pairs the official Crystal 1.22.3 parser and semantic compiler with a fast, index-backed lightweight query engine for interactive LSP requests.

### Core Server and Lifecycle
- `src/crystalline.cr` (9): Entrypoint (`Crystalline.init`).
- `src/crystalline/main.cr` (112): Server capabilities, `crystal env` setup, logger init.
- `src/crystalline/controller.cr` (188): LSP request router and startup warm-up (`PreludeIndex`, `recalculate_dependencies`, initial `compile`).
- `src/crystalline/workspace.cr` (877): Open document tracking, `didChange` cache invalidation, query cache (`@query_cache`), compile/fallback orchestration.
- `src/crystalline/diagnostics.cr` (74): Diagnostic collection and `publishDiagnostics` formatting.
- `src/crystalline/project.cr` (155), `text_document.cr` (127), `result_cache.cr` (44), `broken_source_fixer.cr` (898).

### Official Compiler Integration
- `src/crystalline/analysis/analysis.cr` (284): Dedicated compile context (`@@compile_context`), `top_level_semantic` and `error_tolerant_compile`, AST cursor lookups.
- `src/crystalline/ext/compiler.cr` (226): In-memory `file_overrides` hook on `Crystal::Compiler`, `Program`, and `SemanticVisitor`.
- `src/crystalline/ext/boehm.cr` (13): Boehm GC tuning hooks (currently commented out defaults).

### Lightweight Query Engine (`src/crystalline/lightweight/`)
- `inference.cr` (2224): Per-def AST type inference walker, local/ivar seeding, call/block return inference, same-file fallback.
- `index.cr` (1217): Extracts `TypeInfo` and `MethodInfo` from both `Crystal::Program` and source ASTs.
- `query.cr` (835): Merges project index, per-file dirty overlay, secondary prelude index, and memoized method lookups.
- `resolver.cr` (834): Maps cursor tokens and receiver expressions to resolved receiver types.
- `definitions.cr` (543), `completion.cr` (375), `hover.cr` (249): Interactive LSP feature handlers built on `Query` + `Resolver` + `Inference`.
- `prelude_index.cr` (359), `contracts.cr` (302), `type_utils.cr` (292), `summary.cr` (132): Disk-cached stdlib index, enumerable/block contracts, type parsing, restriction summaries.
- Additional lightweight features: `semantic_tokens.cr` (399), `signature_help.cr` (393), `occurrences.cr` (284), `selection_range.cr` (192), `workspace_symbol.cr` (143), `folding_range.cr` (123), `document_highlight.cr` (24).

## Crystal 1.22.3 Reference Source
When fixing Crystal type lookup, method dispatch, generic instantiation, or macro rules, consult the authoritative Crystal compiler and stdlib source inside this container at `/usr/share/crystal/src/compiler/crystal/` (`semantic/`, `syntax/`, `macros/`, `tools/`).

## Baseline Profile and Bottlenecks
After fixing the infinite recursion guard in `same_file_def_last_expression_types`:
- Raw accuracy on LavinMQ is strong out of the box (44% go-to-definition, 55% hover, 56.3% completion), and unseen Ameba starts at ~0.40 overall.
- Bottleneck #1 (Speed and RAM): On LavinMQ, median request latency is 116-172 ms (`p95 ~1s`) and peak RSS reaches ~1.63 GB, causing many already-accurate answers to miss the 200 ms budget. Likely culprits are background full-compile / GC contention in `workspace.cr` and `analysis.cr`, uncached query/inference walks, and Boehm GC configuration in `ext/boehm.cr`.
- Bottleneck #2 (Diagnostics): Broken-file detection is 0% because diagnostics are not published reliably after `didChange` / fast edits.
- Bottleneck #3 (Semantic Misses): Top remaining lookup/type gaps are constructors (`new`), prelude/macro calls (`raise`, `==`), operator forwarding (`<<`), and block return types.

## Multi-Stage Roadmap
1. Stage 1 (Latency and Memory): Profile and bring LavinMQ `p50` latency below 30 ms (`p95` < 150 ms) and peak RSS below 800 MB while preserving accuracy.
2. Stage 2 (Consolidate): Simplify Stage 1 diffs, delete dead code, keep every file under 2,500 lines, and refresh this map.
3. Stage 3 (Diagnostics and Accuracy): Wire fast `didChange` diagnostics (target 80%+ broken detection with 0 false positives) and fix high-frequency semantic clusters (`new`, `raise`, `<<`, `==`, stdlib/shard lookup).
4. Stage 4 (Consolidate): Simplify touched modules, verify idiomatic Crystal API boundaries, and update this map.

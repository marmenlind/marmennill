# Marmennill Architecture Map

## Codebase Overview
Marmennill pairs the official Crystal 1.22.3 parser and semantic compiler with a fast, index-backed lightweight query engine for interactive LSP requests.

### Core Server and Lifecycle
- `src/marmennill.cr` (9): Entrypoint (`Marmennill.init`).
- `src/marmennill/main.cr` (112): Server capabilities, `crystal env` setup, logger init.
- `src/marmennill/controller.cr` (188): LSP request router and startup warm-up (`PreludeIndex`, `recalculate_dependencies`, initial `compile`).
- `src/marmennill/workspace.cr` tracks open documents, assembles queries, invalidates caches on edits and saves, and coordinates compilation and fallback.
- `src/marmennill/diagnostics.cr` (74): Diagnostic collection and `publishDiagnostics` formatting.
- `src/marmennill/project.cr` owns the installed project snapshot and the separate source index. `text_document.cr` tracks an open buffer and `broken_source_fixer.cr` prepares incomplete code for parsing.

### Official Compiler Integration
- `src/marmennill/analysis/analysis.cr` (289): Dedicated compile context (`@@compile_context`), `top_level_semantic` and `error_tolerant_compile`, AST cursor lookups.
- `src/marmennill/ext/compiler.cr` (226): In-memory `file_overrides` hook on `Crystal::Compiler`, `Program`, and `SemanticVisitor`.
- GC initialization and collection policy come from Crystal’s standard `gc/boehm.cr`. The unused local GC wrapper and tuning declarations have been removed.

### Lightweight Query Engine (`src/marmennill/lightweight/`)
- `inference.cr`: Walks the syntax tree to infer variable types and call results, and shares `call_site_return_types` across hover and type definitions. Block locals and yield evidence live in `inference_block_arguments.cr`.
- `inference_block_arguments.cr`: Shares block-argument seeding across blocks and `&->` proc literals (`with_call_block`, `seed_block_arg_types`). Binds arguments from the selected method's yield body or block contract first, then uses receiver and collection fallbacks. Tuple unpacking and local scope cleanup are handled here.
- `argument_seeding.cr`: Infers method parameter types from restrictions, defaults, and calls in the same file. It also handles the fallback to nearby declarations and assignments with the same parameter name.
- `exact_receiver_tracking.cr`: Tracks when a receiver is known to be a particular concrete type, including after branches join.
- `conditional_flow.cr` handles `if`, `unless` and `select`. Its `merge_branch_states` combines locals, instance variables, class variables and exact receiver types for these branches, loops and `case`.
- `case_flow.cr` walks `case` statements for cursor queries and caller argument inference. It shares the branch order, pattern matching and type narrowing with `call_result.cr`, which infers the values returned by method bodies.
- `index.cr` builds and merges `TypeInfo` and `MethodInfo` from parsed source and compiler declarations. It records field declarations and writes on the owning type.
- `source_accessors.cr` reopens `Index` for `record`, getters, setters and properties. These calls share one method builder. `Lightweight.record_type_path` also tells inference and definition lookup when a block belongs to a record.
- `query.cr`: Merges project index, per-file dirty overlay, secondary prelude index, type name resolution, constructor synthesis, and method collection (`collect_methods`).
- `query_dispatch.cr`: Reopens `Query` with method lookup and virtual dispatch (`methods_for`, `methods_named`, `dispatch_methods`, `subtype_methods_for`, `applicable_block_methods`).
- `query_hierarchy.cr`: Reopens `Query` with hierarchy queries (`subtypes_for`, `type_hierarchy_depths`, `subtype_of?`, `type_family`, `var_owner_family`, `class_method_receiver_short_names`).
- `query_hierarchy_cache.cr` reopens `Query` to build the type hierarchy and check whether an editor change can reuse the project's cached hierarchy.
- `resolver.cr` maps cursor tokens, binary operators, and receiver expressions to receiver types. It uses `DocumentFacts` to recognize token characters and find token bounds.
- `definitions.cr`, `completion.cr`, `hover.cr`: Interactive LSP feature handlers built on `Query` + `Resolver` + `Inference`. Sigil completion (`@`) uses `Query#visible_fields_for` across the receiver hierarchy, including indexed field writes recorded by `Index`, and excludes unrelated owners and cursor-only tokens.
- `prelude_index.cr` loads and caches the standard library index. `contracts.cr` handles block contracts, `type_utils.cr` parses type names and `summary.cr` records compiled method and field types.
- Additional lightweight features: `semantic_tokens.cr` (399), `signature_help.cr` (393), `occurrences.cr` (284), `selection_range.cr` (192), `workspace_symbol.cr` (143), `folding_range.cr` (123), `document_highlight.cr` (24).

## Crystal 1.22.3 Reference Source
When fixing Crystal type lookup, method dispatch, generic instantiation, or macro rules, consult the authoritative Crystal compiler and stdlib source inside this container at `/usr/share/crystal/src/compiler/crystal/` (`semantic/`, `syntax/`, `macros/`, `tools/`).

## Local Assignment Flow

Crystal's `type_assign` visits the right-hand expression before binding its type to the local target. The lightweight walker shares type recording for plain and compound assignments. While the cursor is inside the right-hand expression, the walker visits it with the incoming local types. At the start of a plain local target, it infers the assigned type for hover and restores the incoming types. Hover uses the start of the selected token for this lookup. After the statement, reads use the recorded type when inference found one.

The walker visits conditions and case subjects with cursor bounds when the cursor is inside them. Branches continue to narrow the types they receive from a completed condition. A loop merges its body types with the incoming types after the cursor has left the body.

For `case`, `Inference#split_case_types` returns the types visible inside the arm and the types still possible in later arms. A full match removes a type from later arms. A subtype pattern can narrow a parent inside the arm while leaving the parent available later. An exact parent rules out that subtype. If a condition is unknown, the arm keeps its incoming types and only known matches are removed from later arms.

The cursor walk uses the subject as the implicit receiver in conditions such as `when .empty?`. When replaying callers it visits the subject first, then each reachable arm's conditions before narrowing the local for the body. `Inference#result_case` also handles fields. It checks subject effects and accepts only known type patterns, simple literals and verified enum members. It merges only branches that can continue. A reachable fallthrough without an explicit `else` contributes `Nil` for `when` and no value for exhaustive `in`.

Named array and hash literals use the named type's constructor. The lightweight walker uses the existing constructor lookup when the type is known and skips inference for named literals whose type arguments must be derived from the elements.

## Block Argument Inference

`Inference#with_call_block` and `Inference#seed_block_arg_types` assign inferred input types to block locals, `&->` proc block arguments, and tuple-unpacked names. `selected_block_inputs` reads evidence from the selected overload's yielded values or declared block restriction. Only when that evidence has no inputs does `fallback_block_inputs` use receiver and collection rules such as ordinary `tap`, `each_with_index`, and `reduce`. Seeded parameters are removed when the walker leaves their scope. Crystal's semantic visitor binds a block from its selected call and each yield site, including tuple unpacking, so this order preserves selected overload behavior when a method name also has a fallback rule.

## Compiler State Ownership

`Workspace` schedules compilation through `CompileScheduler`. The worker runs `Analysis.compile_worker` and builds a `ProjectSnapshot` from the compiler program. The server receives serialized data. `Project#install_snapshot` checks the epoch, target, flags and generation before publishing it. `Project#lightweight_index`, `semantic_summary` and `detached_snapshot` read from that same snapshot. Saves and closes clear the separate parsed source index.

### Saving with other files open

`Workspace#prepare_save_compile` reads the saved file from disk. Under the document lock, `capture_dispatch_locked` records each open document's token, version and unsaved state. The project worker reads disk sources, including new files selected by wildcard requires.

`Workspace#commit_dispatch` can accept a project save alongside an unsaved sibling when the worker read the saved file, the sibling still matches all three recorded fields and the worker read the sibling's last saved bytes. The compile fingerprint also checks the files and require paths again before publication. A clean file first discovered during compilation can still change version if the same open document contains the bytes the worker read.

The project snapshot describes disk contents. Queries apply open edits over that snapshot. The workspace skips direct compiler reports for unsaved buffers and refreshes their local diagnostics against the new snapshot. The save regression in `spec/v640_gate3b_spec.cr` checks hover, diagnostics and changes made between dispatch and compilation.

## Startup Handoff and Prelude Publication

`Controller#when_ready` attempts disk restoration for all projects before starting `PreludeIndex.ensure_loaded`. Cold projects run `Workspace#recalculate_dependencies`. Projects without an exact cache hit then compile their entry point.

Before a full project compile, `PreludeIndex.available` can publish an early source index under a lock. A full project snapshot already includes its compiled standard library, so those queries use `PreludeIndex.snapshot`. Publishing a prelude advances its generation. `Workspace#lightweight_query_for` checks the project snapshot ID, prelude generation and document lifetime before caching a query. Per-document entries also check the open token and version.

On a cold cache LavinMQ probe, the first request before startup compilation still runs `Project#source_index` across 487 files (measured at 287 ms total in a release probe and 415 ms unoptimized for `source_index` alone versus 78 ms for early prelude parsing), while subsequent cached lightweight requests stay under 16 ms. Targeted `prelude_index_spec.cr` and `workspace_interactive_spec.cr` pass all 26 examples after removing 89 net lines from `prelude_index.cr` and `workspace.cr`.

Before a project snapshot is available, `Workspace#relative_require_indexes` copies the open buffers under the document lock. `RelativeRequires` follows relative imports using open buffers ahead of disk contents. Opening, editing, saving or closing a document advances `@document_lifetime` and clears the document and clean project query caches.

`Project` owns a parsed source index for cold requests, a compiler-derived index, and a semantic summary. Queries share those snapshots and overlay individual dirty documents. `PreludeIndex` owns the shared standard library index and its publication generation. `Index.merge` copies type records and their mutable collections before merging reopened types, so combining indexes preserves the cached inputs across edits.

`Workspace#lightweight_query_for` assembles the project index, any editor overlay, and the prelude for both open and unopened files. Unopened references pass `cache: false`, and completion text that differs from the open buffer also bypasses the document cache. Both use the same setup for source method bodies and callers. Clean compiled files can still reuse the shared project query.

Each `Query` instance is immutable after construction and owns its per-query lookup caches (`@methods_cache`, `@contracts_cache`, `@all_type_names_cache`, `@generic_candidates_cache`, `@generic_candidates_by_size_cache`, `@subtype_methods_cache`, `@subtypes_index`, and `@untyped_arg_types`). `generic_candidate_names` scans `@index`, `@overlay`, `@secondary`, and `@summary` once per base name and preserves insertion order for `generic_specialization`. Shortest-name selection uses `min_by?(&.size)` in `preferred_type` and `resolve_type_name` without sorting, while `find_type_info` and `methods_for` reuse `generic_candidates_by_size`, which returns the cached array directly for zero or one candidate and caches `sort_by(&.size)` only when multiple candidates exist.

`Query#resolve_type_name_deep` owns relative type-name resolution for nested return and container types. Inference and hover share this API. Hover resolves declared return names against the method's original declaring type and keeps root-qualified names and unbound method type variables intact, so a same-named type in a caller cannot change the signature shown for the selected method.

Compiler aliases and summaries record virtual types with their `+` marker, including inside unions and containers. Crystal's default type printer omits the marker in those positions, so `TypeUtils.semantic_type_name` reads the members from the compiler types. Splitting a union or projecting a tuple field keeps the marker. `Query` uses the base name for member lookup. Inside a method, a compiler field type with a virtual member takes precedence over a type guessed from an initializer.

Lightweight indexes and summaries keep physical source locations. A compiler `VirtualFile` can hold the entire program through the macro owner. `Lightweight.source_location` follows the expansion back to the source file. `Lightweight.method_name_origin` returns the location, width and method origin. A direct standard library accessor uses the macro token at the call site. The original compiler locations stay intact.

## Accessors and Field Ownership

`MethodInfo#origin` distinguishes definitions, generated constructors and generated accessors. A handwritten reader can have a `backing_ivar`, and an accessor with an initializer or block can have none. `Index.merge` keeps the handwritten definition when it matches an accessor in another file. Editor replacements compare origin even when the location and backing field stay the same.

`TypeInfo#add_var` separates instance and class fields by their sigils. `Query#visible_fields_for` walks the receiver hierarchy and uses declarations, initializers and writes. `TypeInfo#defines_var?` also recognizes compiled accessors when checking which owners share a field. Reading a field alone does not declare it. `Query#fill_backing_ivar_returns` uses verified field types for both kinds of readers after substituting generic parameters.

Hover and type definition share `Inference#field_types_at_cursor`. A local assignment takes precedence. When there is no local type for an instance variable, `Query#instance_var_types_for` follows the same ancestors as expression inference and checks each owner's `backing_ivar_types`. Only expression inference can fall back to a method with the same name. After an edit it checks that the inherited reader still exists. Type definition keeps the name resolved in the declaring owner's namespace, even when the child has a different type with the same name. Class variables keep their separate lookup.

Crystal includes inherited fields in a child's compiled summary. When a parent file changes, `Query#current_instance_vars` filters that parent's old fields out of the child's summary for the current query. The next lookup reads the edited parent. The stored snapshot stays intact. The cross-file example in `spec/library_mode_spec.cr` checks both requests before and after compilation, including replacement, removal and restoration of the parent field.

Source indexing keeps member macros in a temporary owner-aware table while walking a file. Calls expand only when their arguments can be resolved as simple literal syntax, and the lookup stops when a same-name method blocks an inherited macro. Macro loops use the same member expansion for supported generated methods and keep the source-mapped parser path for other loop bodies. The table is cleared after the file walk so the index does not retain macro ASTs.

## Receiver Tracking and Method Lookup

`ExactReceiverTracking` is part of `Inference`. It records the concrete types known for a local or expression. A type stays exact after a branch join only if every branch that contributes that type supplies an exact receiver. When a branch can supply a descendant as well as an ancestor, the ancestor can require virtual dispatch. Definition lookup uses this evidence to limit a call on an exact parent to its own implementation and to follow reachable overrides for a virtual receiver.

`ArgumentSeeding` groups calls by the identity of their enclosing syntax node. Each caller gets its own local types, namespace, and class or instance context. The walk follows branches and nested expressions in source order. Two calls with the same text on the same line keep separate identities, so a reassignment between them can contribute two different argument types.

A call with an explicit receiver cannot supply arguments to a top-level method. For an owned method, inference checks the receiver at the call site. When inheritance, module inclusion, or extension affects the result, `Query#match_receiver_methods` follows the same parent order and overload rules used for `super`. A global call can reach the top level even inside a type that defines the same method. If all calls with that name belong elsewhere, the same-name fallback stays off.

When a required, untyped instance method parameter still has no type and the file has no matching call shape, argument seeding can use a single inherited abstract signature. The implementation and declaration must agree on their positional parameter names and have no competing overload. An implementation with a default or a restriction keeps its existing inference. The early standard library index includes `HTTP::Handler` so this lookup is available before compilation.

`Query#collect_methods` combines project declarations, secondary declarations, and editor replacements in that order. Both full and named lookup specialize methods and follow parents through this routine. Indexes and compiler summaries prepare method groups by name while keeping the original method order for full lookup. Concrete lookup applies editor replacements first, then removes abstract declarations at each level before merging inherited methods. Delegates keep using the raw target lookup and its cycle checks.

`Workspace` shares a `Query::BaseHierarchyCache` across edits for the same project snapshot and prelude generation. The cache checks the identity of both indexes and stores the known type names, direct subtypes and aliases together. Even when the first request has an edit, only a query without that edit builds the shared entry. Each query keeps its own result. A change to an alias, superclass or included module can require new links while leaving the set of names unchanged.

`Query#build_hierarchy` visits the overlay first, then the project and the prelude. When the project index contains `Object`, prelude aliases still count but prelude classes do not add inheritance links. The roots in `Query::NON_VIRTUAL_ROOT_TYPES` are excluded. The separate `subtypes_index` in `query.cr` keeps both written parent names and their last segments for abstract class narrowing and method lookup.

`Query#type_family` walks descendants for class method receivers and variable references. Class method lookups use `Query#class_method_receiver_short_names`, which also follows aliases. References skip receiver filtering for methods owned by `Class` or one of the root types. Variable references call `Query#var_owner_family`, which uses `TypeInfo#defines_var?`, includes the starting owner's ancestors, and includes the mixins reached through descendants. Starting from a module leads through a descendant's class ancestor to its other subclasses only when that ancestor defines the variable.

In LavinMQ stage timing runs after publication, `definition` handlers finished in 3 to 4 ms (1.6 ms warm), and a first `didChange` edit plus following `definition` finished in 2.3 ms for the edit and 42.1 ms for the request (40.1 ms in traversal, 1.3 ms in query preparation). Isolated `type_references_for` queries took 25 to 60 ms handler time (16 to 19 ms warm), while a 20-case LavinMQ smoke saw one `type_references_for` tail of 863.8 ms dominated by `workspace_files` preparation (`848.1 ms`) and non-type reference scans at 342 to 704 ms, plus one client-side `definition` tail (`p99 = 233.6 ms` vs `handler_ms <= 53.5 ms`) outside `Query`.

## Binary Operator Dispatch and Indexing Flow

Both `Definitions` and `Hover` reuse a single `SourceMask` per request and call `Resolver.binary_operator_at_cursor` before falling back to token lookup. When the cursor is on an operator character (or directly after one when there is no token under the cursor), `Resolver` runs `Inference.for` at the operator location and visits the parsed AST with `OperatorCallFinder` to locate the enclosing `Crystal::Call` or `Crystal::OpAssign`. Chained comparisons (`a < b < c`) share `Lightweight.call_receiver` between `Resolver` and `Inference` so the middle operand becomes the receiver for the right-hand comparison.

Once `OperatorCallFinder` returns a `BinaryOperatorCall`, `Resolver` infers the receiver and argument types and asks `Query#match_binary_operator` to pick the most specific matching overloads in the receiver's type hierarchy. Cold source indexing in `Index` adds primitive numeric operator signatures from `primitives.cr`, stdlib `raise` overloads from `raise.cr`, nested aliases as subtypes via `index_nested_type`, and lexical constant types. Source constant typing is intentionally restricted to literals and `.new` constructor calls so factory calls and method calls on literals never shadow compiled constant types with their receiver type. Non-macro `record` calls are ignored by `index_record_call` unless `node.obj` is nil and the first argument is a `Crystal::Path`.

For method bodies in source files, `Index#index_def_ivar_assignments` scans only the leading shorthand assignment prefix (`@x = x` or `@@x = x` whose target location matches the parameter location) directly against `definition.args` without allocating per-method sets, parameter maps, or single-node wrapper arrays, and then walks only the remaining body expressions for ordinary field writes (`IvarWrites`). Indexed field writes (`@map[key] = value` and `@map[key] ||= value`) record the field name on the owning `TypeInfo` without marking the field unverified. `TypeInfo` tracks `declared_ivars`, `shorthand_ivars`, and `unverified_ivars` separately from `ivars` and `class_vars`. `Query#sound_backing_ivar_types` resolves untyped getter return types by checking compiler summaries when not overlaid, then declared fields, rejecting any field with an unverified write, and otherwise using verified shorthand field and constructor types. Syntax-only queries recognize zero-argument standard library container constructors (`Array`, `Deque`, `Hash`, and `Set`) when no prelude or local shadow is present. Across LavinMQ's 487 source and shard files (4,208 indexed defs, 271 defs with 752 shorthand prefix assignments), removing the per-method scratch collections eliminated 14,817 scratch allocations per full pass (69.04 MB release parse bytes before vs 67.45 MB unoptimized parse bytes after). On the rebuilt binary, a 40-request LavinMQ hover phase probe loaded the prelude cache and 487-file project source index at 0.37 s, finished startup compilation at 7.30 s, and measured 78.73 ms median latency, 1 request over 200 ms (the cold first query at 358.84 ms), and 1146.75 MB peak RSS.

Repeated-open disk-index retention in `Workspace` did not help latency or memory in prior probes (runs `20261204-160030`, `20261204-161840`, and `20261204-163954`), and increased peak RSS. Keep the existing per-project index lifecycle unless new profiling shows a clear win.

## Historical Stage 1 Measurements

The retained state pass used independent LSP phase and compiler ownership probes on LavinMQ. Reproduce the ownership probe with `CRYSTAL_PATH=src:lib:/usr/share/crystal/src crystal run .lab-notes/retained_state_probe.cr`. Reproduce the LSP phase probe with `python3 .lab-notes/phase_probe.py`, which uses the installed `/harness/bench.py` client.

- Before detaching locations, two completed top-level compiles produced snapshots with 61,856 locations each, including 12,589 virtual macro locations. Both compiler programs remained reachable through the snapshots. Dropping snapshots in an isolated probe made the older program collectible.
- After detaching locations, snapshots contained zero virtual locations and the older program became collectible even with both snapshots retained. Approximate live GC heap fell from 402,546,688 to 255,721,472 bytes, about 140 MiB. The latest program can still remain on a recently used fiber stack, so the probe does not establish that every remaining program is cache-owned.
- Each top-level compile still allocated about 310 MB and completed in 2.2 to 2.5 seconds. Snapshot construction allocated about 72 MB. The change removes reachable compiler graphs rather than skipping compilation or snapshot construction.
- Full-project inference samples allocated 1.7 to 2.9 MB and took 22 to 64 ms in the unoptimized probe. Allocation stayed similar after the ownership change. This does not establish inference as the source of requests over 200 ms.
- A separate existing-binary LSP probe loaded the prelude cache at 0.34 seconds, completed dependency analysis at 1.96 seconds, and completed startup compilation at 8.50 seconds. There was no prelude generation overlap in this warm-cache case. Semantic fallback requests continued after compilation. A 90-request probe had a median of 89.8 ms, four requests over 200 ms, and peak RSS of 1381.7 MiB. These were repeated fallback requests at one position, not suite accuracy measurements.

The same 40-request phase probe after the change completed startup compilation at 7.45 seconds. Median fallback latency was 86.47 ms, two requests exceeded 200 ms, and peak RSS was 1325.27 MiB. The earlier 40-request probe measured 88.29 ms, three requests over 200 ms, and 1322.97 MiB peak RSS. These single runs do not establish a latency improvement, and peak RSS did not improve. The ownership fix reduces reachable memory, but the 10 percent RSS target remains unverified. Allocator behavior and repeated semantic visitor allocation still need investigation.

The production build command passed. The targeted result cache, workspace, query resources, and snapshot resources specs passed all 28 examples. A LavinMQ `bench.py --max-cases 20` smoke run reported definition, hover, and completion medians of 11.35, 6.77, and 16.38 ms, with no request errors or timeouts and one updated edit result with no stale result. Its 427.92 MiB peak occurred before startup compilation completed, so it cannot validate full workload memory or accuracy.

The focused snapshot regression checks generated method definitions, typed return values, nested macro locations, unchanged coordinates, and unchanged compiler AST locations. Existing workspace tests cover dirty buffers, edits, saved files, query publication, and semantic fallback. No redundant tests were found in the inspected result cache, workspace, or query resource specs. The API review removed a name-location capability check because both Crystal 1.22.3 `Def` and `Macro` provide that property.

The 586.59 MB LavinMQ peak RSS and weighted score 0.4956 were historical Stage 1 measurements and are not current suite baselines. The older 1518.21 MB baseline and the long fallback probes above used different workloads and must not be compared with suite measurements. Live GC heap, process RSS, and suite peak RSS are separate measurements.

## Startup GC consolidation

The startup GC pass removes the unused 13-line `ext/boehm.cr` extension. Its `GC.init` override only called `previous_def`, its tuning calls were disabled, and none of its three extra declarations had callers. Crystal now owns the complete GC initialization API. This is a source deletion with unchanged collection policy, not a measured memory optimization. No lifecycle behavior changed, so no new regression spec was added.

Reproduce the phase counters with `CRYSTAL_PATH=src:lib:/usr/share/crystal/src crystal run .lab-notes/startup_gc_probe.cr`. The probe waits up to 60 seconds for prelude publication, then measures dependency analysis, full compilation and snapshot publication, and ten semantic cursor queries. It replaces the client's progress acknowledgement with a direct callback because the standalone server has no connected client. It performs no forced collection. A warm prelude loaded in 80.49 ms with 29.64 MB allocated and four collections. Dependency publication took 2599.16 ms with 375.73 MB allocated and six collections. Full compilation and publication took 9193.03 ms with 1186.40 MB allocated and five collections. Process high-water RSS reached 1117.41 MiB at publication and 1148.85 MiB after the queries. Each query returned four nodes, allocated about 6.2 MB, took 106 to 119 ms, and caused no collection. Heap minus free bytes at these boundaries includes objects not yet reclaimed and does not establish retained graph size.

The existing binary's cold LSP phase probe completed startup compilation at 9.04 seconds. Across 40 requests it reported median 111.07 ms, 18 requests over 200 ms, and peak RSS 1232.00 MiB. The run overlapped compiler processes, so latency is confounded by contention. The one 20-case smoke on the rebuilt binary also overlapped compiler processes. It returned 9 exact definitions, 10 matching hovers, 16 completion hits, and one fresh edit with no stale results, errors, or timeouts. Completion median was 93.39 ms. Smoke peak RSS was 348.11 MB before completed startup and does not validate the current suite RSS target. No latency or RSS improvement is claimed. Full-suite score neutrality remains for Tier 0.

The optimized build passed and the snapshot resources, result cache, and workspace interactive specs passed all 27 examples. The five recent commits and the analysis, workspace, snapshot, query, and prelude paths were reviewed for simplification. No further safe deletion was identified in compiler publication guards or query fallback behavior. The inspected snapshot, result cache, and workspace specs protect distinct lifecycle or freshness behavior and were retained. No production names or signatures were added.

## Multi-Stage Roadmap
1. Stage 1 (Latency and Memory): Profile and bring LavinMQ `p50` latency below 30 ms (`p95` < 150 ms) and peak RSS below 800 MB while preserving accuracy.
2. Stage 2 (Consolidate): Simplify Stage 1 diffs, delete dead code, keep every file under 2,500 lines, and refresh this map.
3. Stage 3 (Diagnostics and Accuracy): Wire fast `didChange` diagnostics (target 80%+ broken detection with 0 false positives) and fix high-frequency semantic clusters (`new`, `raise`, `<<`, `==`, stdlib/shard lookup).
4. Stage 4 (Consolidate): Simplify touched modules, verify idiomatic Crystal API boundaries, and update this map.


## Gate 2 & Gate 3 Architectural Seams (`v6.3.0`)

### Reentrant Compiler Queue & 4-Lane Diagnostic Ownership (Gate 2)
- `src/marmennill/compiler_queue.cr` (`Marmennill::CompilerQueue`): Single exclusive admission slot protecting `Compiler#new_program` from concurrent execution while allowing nested prelude/macro work on the owning fiber to reenter safely (`owned_by_current?`), with priority scheduling (`Interactive`, `Save`, `Dependency`, `Startup`), coalesce keys, and starvation aging (`MAX_INTERACTIVE_STREAK = 3`).
- `src/marmennill/diagnostic_store.cr` (`Marmennill::DiagnosticStore`): Separates per-URI diagnostics into four explicit lanes (`saved_compiler`, `syntax`, `local_proved` + `tracking_local`, `overlay_compiler`) gated against `DispatchSnapshot` open tokens and dirty version vectors before publication.
- `src/marmennill/project_call_diagnostics.cr`: Adds `from_indexes` lightweight verification plus `LiteralCallCollector` for uncompiled/non-entry files while skipping metaprogrammed `method_missing` / `forward_missing_to` types.

### Shared Semantic Seams, Detached Snapshot & Library Mode (Gate 3)
- `src/marmennill/lightweight/document_facts.cr` owns token characters, cursor normalization between UTF-16 and character columns, and half-open token spans. It splits leading `!` from operands and identifies the selected segment of qualified paths. `Resolver`, navigation features, and compiler fallbacks share these rules.
- `src/marmennill/lightweight/type_evidence.cr` & `resolution.cr`: Value-typed `DetachedSpan`, `DetachedSymbolId`, `TypeEvidence`, `EvidenceProvenance`, and `ResolvedSymbol` separating `selected_declaration` from unknown return types.
- `src/marmennill/lightweight/detached_snapshot.cr`: Pointer-free `DetachedSnapshot` (`AnalysisGeneration`, `FileLexicalFacts`, `ResolvedEdge`, binary `MSNP\x01` serialization/deserialization) stored on `Project#detached_snapshot` and updated per edit/close/compile.
- `src/marmennill/project.cr` & `lightweight/argument_seeding.cr`: Strict 3-tier `entry_point?` precedence (`:target` -> `:library_root` conventional `src/<shard>.cr` -> `:none`), deterministic `MAX_WITNESS_FILES = 12` caller bound, depth/site-bounded caller replay (`MAX_WITNESS_DEPTH = 2`, `MAX_WITNESS_SITES = 24`), and owner-scoped `collect_same_name_arg_types`.


### Phase 2 Navigation (`textDocument/typeDefinition`, `textDocument/references`) & Cancellation (Gate 4)
- `src/marmennill/ext/lsp_protocol.cr`: Extends `LSP::RequestMessage` via raw-JSON `"method"` peek (`ReferencesRequest`, `TypeDefinitionRequest`) without modifying `lib/lsp/`, reusing `LSP::ServerCapabilities#references_provider` and `#type_definition_provider`.
- `src/marmennill/controller.cr`: Atomic `@requests_lock` guarding `@pending_requests` and bounded `@cancelled_requests`, honoring pre-spawn and in-flight `$/cancelRequest` cancellations with `-32800` (`RequestCancelled`).
- `src/marmennill/lightweight/type_definition.cr` & `Workspace#type_definitions`: Implements the 7-row `typeDefinition` contract (written alias declaration vs value-expanded union arms, `Array(Foo)` head vs arg, virtual/metaclass unwrapping, non-`Nil` union filtering, numeric/bool stdlib targets, comment/string empty `[]`) plus compiler fallback.
- `src/marmennill/lightweight/reference_index.cr` extracts compiled method reference edges for `DetachedSnapshot`. Each project keeps a `ReferenceIndex` for lookups and parsed source caching. `references.cr` reuses that index throughout a request and shares a bounded parsed source cache across requests without a project. References verify the live source for edited or uncompiled files and check for cancellation during the scan.

## Persistent Disk Snapshot Cache (`v6.4.1`)

`index.cr` loads `snapshot_deferred.cr` so standalone features can use the index without loading the project snapshot or the server. `SnapshotCodec::Deferred` guards the first read with a lock. Only `snapshot_codec.cr` decodes the validated bytes with a fresh reader. `Summary.from_result` keeps the compiler types it visits and its temporary method index local to extraction.

`SnapshotCache` stores up to 16 committed `CompleteSemantic` full-project snapshots under `CachePaths.root_dir/snapshots`. A background writer reuses the worker payload, checks the publication again under the store lock, and atomically replaces the file. The project keeps only decoded data. Set `MARMENNILL_SNAPSHOT_CACHE_DIR` to override the directory or `MARMENNILL_SNAPSHOT_CACHE=0` to disable reads and writes.

The project codec uses `MPRJ\x02` and the prelude cache uses version 28. Method origin occupies the former constructor flag byte. The previous encodings for definitions (0) and generated constructors (1) still decode. New accessors use 2. Readers accept the previous payload formats, which lack the accessor tag. The project disk cache keys include the codec version so older project entries are rebuilt.

`Workspace#restore_cached_snapshot` rejects corrupt entries and mismatches in compiler, server, codec, project settings, manifest, lockfile or search paths. It assigns a fresh snapshot ID in the current process, rebinds the snapshot and its detached view to the project epoch and clears editor versions. An exact hit requires matching source digests, require resolutions, tracked macro environment and GC probe, with no opaque macros or divergent open dependencies. Otherwise a compatible entry supplies a warm-stale index with live source overlays. Compiled sites, call diagnostics and compile reuse remain unavailable until a fresh publication.

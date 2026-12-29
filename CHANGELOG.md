# Changelog

All notable changes to Marmennill are documented in this file.
Entries are assembled from pull request `### Changelog` sections at release time.

## [Unreleased]

## [0.21.1] - 2026-12-22

### Changed

- Publish the VS Code extension to Visual Studio Marketplace automatically from the release workflow via OIDC trusted publishing.

### Fixed

- Allow `Require "..."` quick-fixes inside symlinked workspace roots and normalize Windows spec glob patterns ([#43](https://github.com/marmenlind/marmennill/pull/43)).
- Deduplicate Crystal search paths and isolate default environment discovery ([#44](https://github.com/marmenlind/marmennill/pull/44)).

## [0.21.0] - 2026-12-22

### Added

- Safe untrusted workspace mode (`--no-compile`) and VS Code Restricted Mode support, keeping syntax diagnostics and lightweight navigation working without executing compiler macros ([#37](https://github.com/marmenlind/marmennill/pull/37)).
- `textDocument/implementation` support for jumping from abstract methods and types to concrete implementations.
- Built-in MCP server (`marmennill mcp`) and one-shot query CLI (`marmennill query`) backed by disk snapshots and provenance metadata.
- Bundled Crystal and ECR TextMate syntax grammars and an inlay-hint cache in the standalone VS Code extension.
- Configurable snapshot memory and size budgets (`maxSnapshotMB`) with worker, seed, and cache status reporting.
- Windows release ZIP packaging with companion runtime DLLs, plus PowerShell installer (`scripts/install.ps1`) and VS Code auto-download support.

### Changed

- Format method hover signatures as valid Crystal `def` declarations ([#25](https://github.com/marmenlind/marmennill/pull/25)).
- Shorten inlay hint types relative to the enclosing namespace, render nilables as `T?`, and show full types in tooltips ([#29](https://github.com/marmenlind/marmennill/pull/29)).
- Skip no-op `.cr` save recompiles for opaque commands while keeping macro `run(...)` invalidation conservative ([#28](https://github.com/marmenlind/marmennill/pull/28)).
- Pin the VS Code extension to the workspace extension host (`extensionKind: ["workspace"]`).
- Intern ordered definition lists in `MPRJ` v6 snapshots and cache verified POSIX file and directory stats.

### Fixed

- Avoid spawning extra language server instances for out-of-workspace Crystal files ([#26](https://github.com/marmenlind/marmennill/pull/26)) and reuse the active client for stdlib and `lib/` files in Neovim ([#30](https://github.com/marmenlind/marmennill/pull/30)).
- Refresh closed-file syntax diagnostics on watched disk changes in `--no-compile` mode ([#40](https://github.com/marmenlind/marmennill/pull/40)) and include root-level standalone `.cr` scripts alongside nested shards ([#41](https://github.com/marmenlind/marmennill/pull/41)).
- Qualify unexecuted constant constructor types during snapshot extraction ([#34](https://github.com/marmenlind/marmennill/issues/34)).
- Return `InvalidParams` for malformed LSP requests instead of failing silently, and guard lightweight regex scanning against invalid UTF-8 strings.

[Unreleased]: https://github.com/marmenlind/marmennill/compare/v0.21.1...HEAD
[0.21.1]: https://github.com/marmenlind/marmennill/compare/v0.21.0...v0.21.1
[0.21.0]: https://github.com/marmenlind/marmennill/compare/v0.20.0...v0.21.0

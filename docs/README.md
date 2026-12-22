# Documentation

Reference guides for configuring, running, and understanding [Marmennill](../README.md).

## Guides

- **[Configuration and troubleshooting](./CONFIGURATION.md):** Entry points, `.marmennill.yml`, `-D` flags, snapshot limits, nested shards, `--no-compile` untrusted mode, Devbox, environment variables, and `--doctor`.
- **[MCP server and CLI queries](./MCP.md):** Client setup for Claude Code, Cursor, Antigravity, and Codex CLI, all eight MCP tools, `marmennill query` subcommands, and CLI flag references.
- **[Architecture](./ARCHITECTURE.md):** Out-of-process compiler worker, disk snapshot cache, unsaved edit reuse, AST analyzer fallback, diagnostics, and system invariants.

## Editors

- **[Editor setup and installers](../editors/README.md):** Linux, macOS, and Windows install scripts, offline archive installs, and environment checks.
- **[VS Code](../editors/vscode/README.md):** Extension setup, bundled Crystal and ECR syntax highlighting, Restricted Mode, and VS Code settings.
- **[Neovim](../editors/neovim/README.md):** Runtime path setup, Devbox auto-wrapping, and LSP configuration.
- **[Sublime Text](../editors/sublime/README.md):** `LSP` package settings for `source.crystal`.
- **[Zed](../editors/zed/README.md):** Dev extension setup and language server selection.

## Benchmarks and contributing

- **[Crystal LSP comparison](../benchmarks/RESULTS.md):** 1,265-probe `v2` comparison across four Crystal language servers and four pinned repositories.
- **[Cross-language benchmark](../benchmarks/CROSS_LANGUAGE.md):** Startup, verified latency, and process-tree memory across seven codebases in six languages.
- **[Benchmark methodology](../benchmarks/README.md):** Probe sampling, scoring rules, and CLI commands for reproducing or running benchmarks on another shard.
- **[Contributing](../CONTRIBUTING.md):** Building from source, running specs, and pull request workflow.

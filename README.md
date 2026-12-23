<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="./assets/logo-light.svg">
    <img alt="Marmennill logo" src="./assets/logo-light.svg" width="120">
  </picture>

  <h1>Marmennill</h1>

  <p>Fast and accurate Crystal language server with built-in MCP and one-shot CLI query modes.</p>

  <p>
    <a href="#about">About</a> /
    <a href="#install">Install</a> /
    <a href="#editors">Editors</a> /
    <a href="#mcp-and-cli">MCP and CLI</a> /
    <a href="#benchmarks">Benchmarks</a> /
    <a href="./docs/CONFIGURATION.md">Configuration</a> /
    <a href="./docs/ARCHITECTURE.md">Architecture</a> /
    <a href="./CONTRIBUTING.md">Contributing</a>
  </p>
</div>

## About
Marmennill is an LSP that performs full semantic analysis with high accuracy while staying fast and low on memory, even on large repos.

Available on Linux, macOS, and Windows—for your editor, terminal, or coding agent.

For more details, see [About Marmennill](https://marmennill.com/about).

**Project status:** Early 0.21 release. Install Crystal and your project's shards locally or in Devbox, and open trusted projects only (Crystal compilation can run macros and shell commands).

## Benchmarks

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./benchmarks/assets/readme-overview-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./benchmarks/assets/readme-overview-light.svg">
  <img alt="Marmennill 0.21.0 benchmark overview across Crystal LSPs and 6 languages" src="./benchmarks/assets/readme-overview-light.svg" width="100%">
</picture>

This project's benchmarking suite compares four Crystal language servers (Marmennill in `AST-only`, `cold compile`, and `disk cache` modes alongside `clear-ls` in hybrid and no-compiler modes, Microlite in static and `--macros` modes, and Crystalline) across four pinned repositories using 1,265 compiler-sampled probes (suite `v2`, seed `20261217`) covering all 18 standard LSP providers Marmennill currently advertises alongside 26 tracked providers and other metrics. Read more at [RESULTS.md](./benchmarks/RESULTS.md).

The [cross-language comparison](./benchmarks/CROSS_LANGUAGE.md) compares startup, verified latency, and whole-tree memory across seven 27.5k–37.4k nonblank LOC projects in six languages. The standalone audit fuzzer and benchmark suite also live in the separate [marmennill-lsp-bench](https://github.com/marmenlind/marmennill-lsp-bench) repo.

## Install (standalone server)
If you just want to use this in vscode, keep scrolling down to <a href="#editors">editors</a> or go to vscode <a href="https://marketplace.visualstudio.com/items?itemName=marmenlind.marmennill">marketplace</a> directly.

| Crystal                   | Marmennill |
| :------------------------ | :--------- |
| 1.22.x (tested on 1.22.3) | 0.21.x     |

Keep Marmennill and your local Crystal compiler on the same minor series.

### Linux x64 and macOS Apple silicon

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/main/scripts/install.sh -o install.sh
sh install.sh
export PATH="$HOME/.local/bin:$PATH"
```

### Windows x64 (PowerShell 5.1+)

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/main/scripts/install.ps1 -OutFile install.ps1
.\install.ps1
```

Prebuilt archives are published on [GitHub Releases](https://github.com/marmenlind/marmennill/releases/latest) (on Windows, keep the companion `.dll` files next to `marmennill.exe`). See [editors/README.md](./editors/README.md) for offline installs and installer flags.

### Build from source

Requires Crystal 1.22.x (tested on 1.22.3), Shards, and matching LLVM development files. Building takes a few minutes because it embeds the Crystal compiler. On macOS, point `LLVM_CONFIG` to Homebrew's `llvm-config` if it is not on `PATH`.

```sh
git clone https://github.com/marmenlind/marmennill.git
cd marmennill
shards install
shards build marmennill --release --no-debug
```

## Editors

Open the directory containing `shard.yml`, and disable other Crystal language servers for that workspace to avoid duplicate diagnostics, completions, and redundant builds.

| Editor                             | Setup                                                                                                                                                                                                                                                                                                   |
| :--------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| [VS Code](./editors/vscode/)       | Install from the [VS Code Marketplace](https://marketplace.visualstudio.com/items?itemName=marmenlind.marmennill) (`code --install-extension marmenlind.marmennill`) or the `.vsix` from Releases. Bundles Crystal and ECR syntax highlighting and downloads the server binary automatically, so disable the Crystal Language extension (`crystal-lang`) to avoid overlapping syntax and LSP features. |
| [Neovim](./editors/neovim/)        | Copy `editors/neovim/lua/marmennill` onto your runtime path and call `require("marmennill").setup({ devbox = "auto" })`.                                                                                                                                                                                |
| [Sublime Text](./editors/sublime/) | Install **LSP** and a Crystal syntax package, then merge the provided `source.crystal` entry into `LanguageServers.sublime-settings`.                                                                                                                                                                   |
| [Zed](./editors/zed/)              | Install Crystal syntax support, load `editors/zed` as a dev extension, and select `marmennill`.                                                                                                                                                                                                         |

Other LSP clients can launch `marmennill --stdio`. See [docs/CONFIGURATION.md](./docs/CONFIGURATION.md) for `.marmennill.yml` targets, `-D` flags, snapshot limits, nested shards, Devbox, and troubleshooting.

## MCP and CLI

Run `marmennill --mcp --workspace /path/to/repo` for a stdio MCP server, or `marmennill query <command>` for one-shot shell queries reusing the disk snapshot cache. Install `marmennill` on `PATH` for terminal and MCP use (VS Code's auto-downloaded binary stays inside extension storage). See [docs/MCP.md](./docs/MCP.md) for client configs, all eight tools, and CLI usage.

## Limitations

- **On-save type diagnostics:** Full project type diagnostics run on save. Syntax errors and provable call-arity checks run while typing.
- **Separate LSP, MCP, and CLI processes:** LSP, `--mcp`, and `marmennill query` run in separate processes that share the disk snapshot cache rather than live memory. MCP and CLI queries read saved files from disk, and shared targets or `-D` flags need to be in `.marmennill.yml` so all modes hit the same cache.
- **Temporary compile memory spikes:** Peak process-tree RAM still spikes during full analysis (around 2.0 GB on LavinMQ and 3.3 GB on Marmennill) before the worker exits and memory drops back to the parent process.
- **Uncalled library methods:** Unannotated, uncalled methods (`def add(x, y)`) have no concrete type in Crystal until called. Point `main` in `.marmennill.yml` at a program or spec to specialize a library.
- **Dynamic macros:** Macros that run external commands or read untracked environment variables require background revalidation on reopen (saving an unchanged `.cr` file skips redundant recompiles for opaque commands).
- **Missing LSP methods:** `callHierarchy` and `typeHierarchy` are not implemented yet.
- **Compiler coupling:** Marmennill embeds Crystal's semantic compiler, so keep Marmennill and your local Crystal compiler on the same minor series.

## Development and license

```sh
mkdir -p bin
crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug
bash scripts/spec-batches.sh
crystal tool format --check src spec
```

Read [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) for a walkthrough of the internals and [CONTRIBUTING.md](./CONTRIBUTING.md) before opening an issue or pull request.

Licensed under the [MIT License](./LICENSE). Forked from Julien Elbaz's [Crystalline](https://github.com/elbywan/crystalline) and inspired by [Scry](https://github.com/crystal-lang-tools/scry). Named after the prophetic sea-being of Old Norse folklore.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./assets/logo-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./assets/logo-light.svg">
  <img alt="Marmennill logo" src="./assets/logo-light.svg" width="160" align="right">
</picture>

# Marmennill 0.21.0

Marmennill is a Crystal language server with built-in MCP and CLI query modes. It provides definition, type definition, hover, references, completion, signature help, inlay hints, rename, formatting, symbols, semantic tokens, and code actions from a single binary.

Full semantic analysis runs in a short-lived `--analyze` subprocess that writes a compact snapshot and exits, returning compiler memory to the OS. During startup, unsaved edits, and targetless library sessions, the parent process reuses verified snapshot sites, infers edited method bodies from compiler specializations, and falls back to lightweight AST analysis when syntax is incomplete.

Install Crystal and your project's shards locally or in Devbox. Open trusted projects only, since Crystal compilation can run macros and shell commands.

## Install

Linux x64 and macOS Apple silicon:

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.sh -o install.sh
sh install.sh --version v0.21.0
export PATH="$HOME/.local/bin:$PATH"
```

Windows x64 (PowerShell 5.1+):

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.ps1 -OutFile install.ps1
.\install.ps1 -Version v0.21.0
```

You can also unpack a [release archive](https://github.com/marmenlind/marmennill/releases/tag/v0.21.0) onto `PATH` (on Windows, keep the companion `.dll` files beside `marmennill.exe`). See [editors/README.md](./editors/README.md) for offline installs and installer flags.

### Build from source

Requires Crystal 1.22.x (tested on 1.22.3), Shards, and matching LLVM development files. On macOS, set `LLVM_CONFIG` to Homebrew's `llvm-config` if it is not on `PATH`.

```sh
git clone --branch v0.21.0 https://github.com/marmenlind/marmennill.git
cd marmennill
shards install
shards build marmennill --release --no-debug
```

## Editors

Open the directory containing `shard.yml` and disable other Crystal language servers for the workspace.

| Editor | Setup |
| :--- | :--- |
| [VS Code](./editors/vscode/) | Install `marmennill-0.21.0.vsix` from Releases (`code --install-extension marmennill-0.21.0.vsix`). |
| [Neovim](./editors/neovim/) | Copy `editors/neovim/lua/marmennill` to your runtime path and call `require("marmennill").setup({ devbox = "auto" })`. |
| [Sublime Text](./editors/sublime/) | Install **LSP** and a Crystal syntax package, then merge the provided `source.crystal` entry into `LanguageServers.sublime-settings`. |
| [Zed](./editors/zed/) | Install Crystal syntax support, load `editors/zed` as a dev extension, and select `marmennill`. |

Other LSP clients can run `marmennill --stdio`. For `.marmennill.yml` targets, `-D` flags, nested shards, Devbox, and troubleshooting, see [docs/CONFIGURATION.md](./docs/CONFIGURATION.md).

## MCP and CLI

Run `marmennill --mcp --workspace /path/to/repo` for stdio MCP, or `marmennill query <command>` for one-shot shell queries reusing the disk snapshot cache. See [docs/MCP.md](./docs/MCP.md) for client configs, tools, and CLI usage.

## Benchmarks

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./benchmarks/assets/readme-overview-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./benchmarks/assets/readme-overview-light.svg">
  <img alt="Marmennill 0.21.0 benchmark overview across Crystal LSPs and 6 languages" src="./benchmarks/assets/readme-overview-light.svg" width="100%">
</picture>

The [Crystal comparison](./benchmarks/RESULTS.md) tests five Crystal language servers on four pinned projects using 760 randomly sampled, compiler-verified `v1` probes (`190` per project, seed `20261217`). Marmennill is measured in three modes (`lightweight`, `cold compile`, and `disk cache`), and latency percentiles cover correct replies only.

The [cross-language report](./benchmarks/CROSS_LANGUAGE.md) compares startup, correct-reply latency, and whole-tree memory across seven 25k–44k LOC projects in six languages. See also [benchmarking your own project](./benchmarks/README.md#benchmark-your-own-crystal-project) and [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md).

## Known limitations

- Full project type diagnostics run on save; syntax checks and provable call-arity checks run while typing.
- Uncalled, unannotated methods (`def add(x, y)`) have no single concrete type in Crystal until called. Marmennill shows instantiated types once called and leaves unconstrained library code symbolic; set `main` to a program or spec to specialize a library.
- Macros that run shell commands or read untracked environment state trigger background revalidation; affected requests fall back to source inference during refresh.
- `callHierarchy`, `typeHierarchy`, and `textDocument/implementation` are not implemented.

## Development

Build with `mkdir -p bin && crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug`, run `bash scripts/spec-batches.sh`, and format with `crystal tool format src spec`.

[MIT](./LICENSE). Built on Julien Elbaz's [Crystalline](https://github.com/elbywan/crystalline), inspired by [Scry](https://github.com/crystal-lang-tools/scry). Named after the prophetic sea-being of Old Norse folklore; header uses a public-domain woodcut.

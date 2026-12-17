<img src="assets/marmennill.jpg" width="160" align="right" alt="Marmennill woodcut">

# Marmennill 0.21.0

**Crystal compiler navigation for your editor, terminal and coding agent.** Jump from a call to its implementation, inspect inferred types, find references and preview renames. The same binary speaks LSP and MCP.

Marmennill runs the compiler in a disposable `--analyze` process. The editor keeps a compact snapshot when that process exits. During edits it reuses verified sites, infers new locals from compiler-provided method inputs and tolerates incomplete syntax. In the [Crystal LSP benchmark](./benchmarks/RESULTS.md), Marmennill restored a provisional snapshot of its own codebase in 448 ms.

## 1-minute install

Install Crystal and the project's shards in your shell or Devbox. Open trusted projects only. Crystal compilation can execute macros and shell commands.

**Linux x64 and macOS Apple silicon**

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.sh -o install.sh
sh install.sh --version v0.21.0
export PATH="$HOME/.local/bin:$PATH"
marmennill --version
```

**Windows x64** in PowerShell

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.ps1 -OutFile install.ps1
.\install.ps1 -Version v0.21.0
marmennill --version
```

From a checkout, run `sh scripts/install.sh` or `.\scripts\install.ps1`. You can also unpack a [GitHub Releases archive](https://github.com/marmenlind/marmennill/releases/tag/v0.21.0) onto your PATH (on Windows, keep the companion `.dll` files beside `marmennill.exe`). See [installer options and offline installation](./editors/README.md).

### Build from source

Use Crystal 1.22 or later in the 1.x series, Shards and LLVM development files matching Crystal. This release was tested with Crystal 1.22.3.

```sh
git clone --branch v0.21.0 https://github.com/marmenlind/marmennill.git
cd marmennill
shards install
shards build marmennill --release --no-debug
./bin/marmennill --version
```

To build every target, use `shards build --release --no-debug`. On macOS, set `LLVM_CONFIG` to the matching Homebrew `llvm-config` executable if it isn't on PATH.

## Editor setup

Open the folder containing `shard.yml` and a `.cr` file. Disable any other Crystal language server for that workspace. Alongside navigation, Marmennill offers completion, signature help, inlay hints, formatting, symbols, semantic tokens and code actions.

| Editor | Get started |
| --- | --- |
| [VS Code](./editors/vscode/) | Download the VSIX from Releases and run `code --install-extension marmennill-0.21.0.vsix`. The extension can download the server automatically. Use `marmennill.server.path` for a local build. |
| [Neovim 0.11+ and 0.10](./editors/neovim/) | Copy the Lua module to your runtime path and add `require("marmennill").setup({ devbox = "auto" })`. It uses native LSP configuration on 0.11+ and `vim.lsp.start` on 0.10. |
| [Sublime Text](./editors/sublime/) | Install LSP and a Crystal syntax package. Add the provided settings for `source.crystal` to `User/LanguageServers.sublime-settings`. |
| [Zed](./editors/zed/) | Install Crystal syntax support, load `editors/zed` as a dev extension and select `marmennill` for Crystal. |

Other LSP clients can launch `marmennill --stdio`. If the root contains `devbox.json`, VS Code and Neovim automatically use Devbox when it is on PATH and Crystal is missing. To prefer Devbox even with a host compiler, set `marmennill.devbox.mode` or Neovim's `devbox` to `"always"`. Other editors can run `devbox run -- marmennill --stdio`.

### Try it on LavinMQ

Run `shards install --production` in the checkout, then `marmennill --doctor .`. The server picks the `lavinmq` target and `src/lavinmq.cr` without configuration. Open that file and jump from `Launcher.new(config).run` to `Launcher#run`. To test unsaved inference, open `src/lavinmq/launcher.cr`, add `held_lock = lock` just before `lock.acquire` and hover over the new local.

### Project configuration

Marmennill prefers the target matching the shard name, then the first target with an existing main file. For libraries it tries `src/<shard_name>.cr`. To override the target locally, put `.marmennill.yml` beside `shard.yml`.

```yaml
target: lavinmqctl
flags: [patched_libgc]
```

Use `main: src/lavinmq.cr` in place of `target` to select a file directly. Supply flag names without `-D` and only enable flags supported by your build. Editor settings override the local file, which overrides `marmennill:` in the manifest. An explicit `flags: []` clears inherited flags. Legacy `crystalline:` settings remain a fallback.

Nested shards are discovered up to three directories deep. Set `marmennill.projects` in the root manifest to a list of relative globs such as `["packages/*"]` to choose them explicitly. Each file belongs to its nearest project.

## Built-in MCP for coding agents

Run `marmennill --mcp --workspace /path/to/repo` over stdio. Replace the example path with your checkout's absolute path. The session checks disk changes before each call. Save editor changes before asking an agent in a separate process to inspect them.

Use this JSON in [Claude Code](https://code.claude.com/docs/en/mcp) (`.mcp.json`), [Cursor](https://cursor.com/docs/context/mcp) (`.cursor/mcp.json`) or [Antigravity](https://antigravity.google/docs/mcp/) (**Manage MCP Servers → View raw config**).

```json
{
  "mcpServers": {
    "crystal": {
      "command": "marmennill",
      "args": ["--mcp", "--workspace", "/path/to/repo"]
    }
  }
}
```

[Codex CLI](https://developers.openai.com/codex/mcp/) stores MCP settings in TOML. Register the same command directly with `codex mcp add crystal -- marmennill --mcp --workspace /path/to/repo`, or paste this into `~/.codex/config.toml`.

```toml
[mcp_servers.crystal]
command = "marmennill"
args = ["--mcp", "--workspace", "/path/to/repo"]
```

<details>
<summary>Reuse the JSON configuration with Codex CLI</summary>

If you saved the JSON above as `.mcp.json`, you can import that entry instead. Run this from the directory containing the file.

```sh
python3 - <<'PY'
import json, subprocess
with open(".mcp.json") as config:
    server = json.load(config)["mcpServers"]["crystal"]
subprocess.run(["codex", "mcp", "add", "crystal", "--", server["command"], *server["args"]], check=True)
PY
```

</details>

### Eight tools, one workspace

Use symbol names to avoid counting columns. For example, send `{"file":"src/lavinmq/launcher.cr","line":119,"symbol":"lock"}` to `crystal_hover`. If needed the lookup checks three lines either side. Omit the line to search the whole file. For multiple matches, use the suggested one-based `occurrence`. Exact `line` and `column` coordinates also start at 1.

| Tool | What to ask for |
| --- | --- |
| `crystal_project_status` | Check targets, flags, snapshot freshness and diagnostic counts. Pass `{"wait_for_compile":true}` to wait. |
| `crystal_hover` | Get a type, signature or documentation at a symbol. |
| `crystal_definition` | Find declarations. Add `"kind":"type_definition"` for the type of a value. |
| `crystal_references` | Find uses with source lines. The default limit is 50, up to 500. |
| `crystal_symbols` | Search by `query` or outline one `file`. |
| `crystal_diagnostics` | Check the workspace or one file. Waits for analysis by default. |
| `crystal_rename_preview` | Check `new_name` for collisions and inspect proposed edits without writing them. |
| `crystal_inspect_range` | Get enclosing declarations, types and outgoing calls in one request. Pass a symbol or inclusive `start_line` and `end_line` covering up to 150 lines. |

Read the source and freshness headers where present. They distinguish compiler results, verified reuse, compiler-seeded inference and source-only fallback. See [how analysis works](./docs/ARCHITECTURE.md).

### One-shot queries for shells and CI

From the [benchmarked LavinMQ checkout](./benchmarks/README.md), try these commands. The first warms the cache. See [one-shot timings](./benchmarks/RESULTS.md#one-shot-cli) for cached hover and Crystal tool context.

```sh
marmennill query status --wait --timeout-ms 60000
marmennill query hover src/lavinmq/launcher.cr:119 --symbol lock
marmennill query definition src/lavinmq.cr:38 --symbol run
marmennill query definition src/lavinmq/launcher.cr:119:7 --type
marmennill query references src/lavinmq/launcher.cr:119 --symbol lock --limit 10
marmennill query symbols Launcher
marmennill query diagnostics --json --timeout-ms 60000
marmennill query rename-preview src/lavinmq/launcher.cr:119 --symbol lock --to directory_lock
marmennill query inspect src/lavinmq/launcher.cr:117-123
```

Queries discover the root from the file or current directory. Use `--workspace DIR` to override it. Diagnostics wait by default unless you pass `--no-wait`. Other commands use available results unless you pass `--wait`. With `--json`, stdout contains `ok` and `output`. Exit code 0 means the query succeeded, even if it lists diagnostics. Tool errors return 1 and usage errors return 2.

## Benchmarks

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./benchmarks/assets/readme-overview-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="./benchmarks/assets/readme-overview-light.svg">
  <img alt="Marmennill 0.21.0 benchmark overview across Crystal LSPs and 6 languages" src="./benchmarks/assets/readme-overview-light.svg" width="100%">
</picture>

The [Crystal LSP comparison](./benchmarks/RESULTS.md) runs five Crystal language servers on four projects using 760 `v1` probes randomly sampled from Crystal's typed AST (`190` per project, stratified, seed `20261217`), measuring Marmennill across three explicit modes: **`lightweight`** (pre-compile AST only, zero compiler wait), **`cold compile`** (first full build from empty cache), and **`disk cache`** (cached snapshot reopen). Latency percentiles include correct responses only; `Steady <200ms %` divides correct replies below 200 ms by all 170 steady requests across all eight tested features.

| Project | Lightweight `<200ms` | Compiled `<200ms` | Def / Hover (compiled) | Analysis s | Reopen ms | Steady p50 ms | Steady p95 ms | Parent MB | Peak tree MB |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `lavinmq` | 81.2% | 96.5% | 100% / 100% | 14.255 | 330.39 | 17.80 | 50.59 | 416.1 | 1,684.9 |
| `marmennill` | 79.4% | 95.3% | 100% / 100% | 26.775 | 448.39 | 26.01 | 69.56 | 549.5 | 3,415.8 |
| `kemal` *(library)* | 73.5% | 82.4% | 94.3% / 82.9% | 5.773 | 95.04 | 13.86 | 24.28 | 211.3 | 630.4 |
| `crystal-db` *(library)* | 80.0% | 81.2% | 97.1% / 62.9% | 4.788 | 104.45 | 9.36 | 22.09 | 204.7 | 550.8 |

The [cross-language benchmark](./benchmarks/CROSS_LANGUAGE.md) measures startup, correct-response latency and whole-tree memory across seven 25k–44k LOC workloads in six languages (`marmennill` on LavinMQ and Marmennill, `gopls` on CoreDNS, `rust-analyzer` on rumqtt, `zls` on ZLS, `typescript-language-server` on Hono, and `pyright` on aiohttp).

[Full 5-server Crystal tables](./benchmarks/RESULTS.md) · [Cross-language report](./benchmarks/CROSS_LANGUAGE.md) · [Benchmark your own Crystal project](./benchmarks/README.md#benchmark-your-own-crystal-project) · [Snapshot architecture](./docs/ARCHITECTURE.md)

## Troubleshooting

- Run `marmennill --doctor .` in the project root. Check the Crystal path, main file, flags, installed dependencies and cache. In Devbox, run `devbox run -- marmennill --doctor .`.
- Add `--log-file /path/to/marmennill.log --log-level debug` to the server command. The equivalents are `MARMENNILL_LOG_FILE` and `MARMENNILL_LOG_LEVEL`. Debug logs can contain source code. Review them before sharing.
- To investigate a cache issue, restart with `MARMENNILL_SNAPSHOT_CACHE=0`. Record the output of `marmennill --version` and the steps to reproduce the issue.

## Known limitations

- Full project type diagnostics refresh on save. Syntax and provable project call-arity checks run while you type.
- Uncalled, unannotated methods (`def add(x, y)`) have no single concrete type in Crystal until instantiated by a caller. Marmennill shows concrete types once called and keeps unconstrained library code symbolic rather than guessing; set `main` to a program or spec to specialize a library against concrete callers.
- Macros that run shell commands or read untracked environment state can require background revalidation. During refresh, affected requests fall back to source inference when compiler facts cannot be verified.
- `callHierarchy`, `typeHierarchy`, and `textDocument/implementation` are not implemented yet.

## Development and credits

After `shards install`, run `mkdir -p bin`, `crystal build src/marmennill.cr -o bin/marmennill -O2 --no-debug` and `bash scripts/spec-batches.sh` on Linux or macOS. Run `crystal tool format src spec` before contributing.

[MIT licensed](./LICENSE). Marmennill builds on Julien Elbaz's [Crystalline](https://github.com/elbywan/crystalline), inspired by [Scry](https://github.com/crystal-lang-tools/scry). The name comes from the prophetic sea-being of Old Norse and Icelandic folklore. The header uses a public-domain historical woodcut.

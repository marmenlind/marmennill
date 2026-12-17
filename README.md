<div align="center">
  <img src="assets/3-1 merman.jpg" alt="Marmennill woodcut" />
  <h1>Marmennill</h1>
  <p><strong>A semantic Language Server for Crystal.</strong></p>
  <a href="https://github.com/marmenlind/marmennill/blob/main/LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
</div>

---

**Marmennill** is a [Language Server Protocol (LSP)](https://microsoft.github.io/language-server-protocol/) implementation written in and for [Crystal](https://crystal-lang.org/). It pairs an incremental source and type-inference index with a disposable out-of-process `marmennill --analyze` compiler worker, atomic `ProjectSnapshot` publication, and persistent disk snapshot caching so navigation stays fast across edits, compiles, and project reopens.

## Features

- **Go to definition & type definition:** Jump to methods, classes, structs, modules, constants, macros, variable/expression types, and standard library targets across files.
- **Find references:** Locate project-wide and open-buffer references across call sites, type annotations, and declarations.
- **Hover:** Inspect inferred variable types, method signatures, and expanded macros.
- **Completion:** Complete methods, types, modules, constants, instance variables, and macros on `.`, `::`, `@`, or identifier input.
- **Signature help:** View active call parameters, splats, named tuples, and block arguments.
- **Diagnostics:** Report syntax and semantic compiler errors across saved files and unsaved edits without stalling interactive requests.
- **Formatting:** Format whole files or selected ranges.
- **Symbols & navigation:** Outline documents with document symbols, workspace symbol search, folding ranges, selection ranges, and document highlights.
- **Semantic tokens:** Refine editor syntax highlighting with parsed symbols.

## Architecture highlights

- **Isolated compiler worker (`--analyze`):** Full `Crystal::Compiler` runs execute in a short-lived child process that streams extracted semantic facts back to the main server and exits, returning compiler RAM to the OS.
- **Immutable `ProjectSnapshot` + persistent disk cache:** Semantic facts are published atomically per compile generation and cached on disk with structural validation, restoring warm project reopens without waiting on a full recompile (set `MARMENNILL_SNAPSHOT_CACHE=0` to disable disk snapshot caching).

## Build from source

Requires Crystal `>= 1.22.0` (`< 2.0.0`), LLVM development headers matching your Crystal toolchain, and `shards`.

```sh
git clone https://github.com/marmenlind/marmennill.git
cd marmennill
shards install
mkdir -p bin

# Fast multi-module build (Unix)
CRYSTAL_PATH=lib:/usr/share/crystal/src crystal build ./src/marmennill.cr -o ./bin/marmennill -O2 --no-debug

# Release build (Unix)
crystal build ./src/marmennill.cr -o ./bin/marmennill --release --no-debug --progress
```

On Windows (PowerShell):

```powershell
shards install
New-Item -ItemType Directory -Force -Path bin | Out-Null
crystal build src\marmennill.cr -o bin\marmennill.exe --release --no-debug
```

Check the compiled binary:

```sh
./bin/marmennill --version
```

If compilation fails because `llvm-config` is not on `PATH` (common on macOS Homebrew), pass `LLVM_CONFIG` explicitly:

```sh
export LLVM_CONFIG="$(ls -d "$(brew --prefix)"/opt/llvm*/bin/llvm-config 2>/dev/null | sort -V | tail -n 1)"
crystal build ./src/marmennill.cr -o ./bin/marmennill -O2 --no-debug
```

## Editor setup

Point your editor's Crystal LSP client at `./bin/marmennill` (`bin\marmennill.exe` on Windows, or place it on your `PATH`). Ensure `crystal` is also on your `PATH` so background compilation workers can run.

- **VS Code:** Install the Crystal Language extension and set the server executable path to `marmennill`.
- **Zed:** Use `zed-crystal` and configure it to launch `marmennill`.
- **Neovim:** Configure `nvim-lspconfig` or `coc.nvim` with `cmd = { "marmennill" }` for filetype `crystal`.
- **Emacs (`lsp-mode`):** Register `(lsp-stdio-connection '("marmennill"))` for `crystal-mode`.
- **JetBrains IDEs:** Works across all editions (including Community) via Red Hat's [LSP4IJ](https://plugins.jetbrains.com/plugin/23257-lsp4ij) plugin as a custom stdio server for `*.cr`, or via JetBrains' native LSP Client API (IntelliJ Platform `2026.2+` / `2026.1.4+`).

### Diagnostics and logging

Run `marmennill --doctor [dir]` to inspect Crystal, the nearest shard manifest, installed shards and the snapshot cache. The default directory is the current working directory.

Use `marmennill --log-file /path/to/server.log --log-level debug` to append timestamped logs. The corresponding environment variables are `MARMENNILL_LOG_FILE` and `MARMENNILL_LOG_LEVEL`. Flags take precedence. Supported levels are `debug`, `info` (default), `warn` and `error`. Debug logging includes message contents and can contain source code.

### File changes and project status

Clients with dynamic registration receive watchers for Crystal files, `shard.yml`, `shard.lock` and `.marmennill.yml`. Other clients can send `workspace/didChangeWatchedFiles` directly. Open buffers remain authoritative until save or close.

To receive `marmennill/projectStatus`, set `initializationOptions.projectStatus` or `initializationOptions.marmennill.projectStatus` to `true`. Each notification includes the project root path, a session-wide increasing `seq`, `activeCompiles`, the project `epoch`, `dirtyDocs` and a `state` of `starting`, `analyzing`, `ready`, `modified`, `warm_stale` or `limited`.

## Model Context Protocol

Run `marmennill --mcp --workspace /path/to/project` to give a coding agent access to the same Crystal analysis as the editor. The binary speaks MCP over standard input and output. For clients that use an `mcpServers` configuration, add an entry like this one.

```json
{
  "mcpServers": {
    "crystal": {
      "command": "marmennill",
      "args": ["--mcp", "--workspace", "/path/to/project"]
    }
  }
}
```

Without `--workspace`, Marmennill uses the first valid local root supplied during initialization or the current directory. Use a trusted project, since Crystal compilation can execute macros. The server checks disk changes before each tool call. File paths can be absolute or relative to the workspace. Lines and character columns start at 1.

- Call `crystal_project_status` with `{"wait_for_compile":true}` to wait for compiler results. Navigation can also use the source index during compilation.
- Use `crystal_hover`, `crystal_definition`, `crystal_references` and `crystal_rename_preview` with a symbol such as `{"file":"src/main.cr","line":12,"symbol":"deliver"}` or exact coordinates such as `{"file":"src/main.cr","line":12,"column":5}`. Symbol lookup checks the specified line, then up to three lines in either direction. Omit the line to search the whole file. For multiple matches, repeat the query with the suggested 1-based `occurrence`.
- Set `"kind":"type_definition"` on `crystal_definition` to navigate to a value's type. References default to 50 results and accept a `limit` up to 500.
- Call `crystal_inspect_range` with `file` and either `symbol` or inclusive `start_line` and `end_line` to see enclosing declarations, types and outgoing calls for up to 150 lines.
- Use `crystal_symbols` with a `query` to search the workspace or a `file` to outline a document.
- Call `crystal_diagnostics` after editing files. It waits for analysis by default and accepts an optional `file` filter.
- Pass a position and `new_name` to `crystal_rename_preview` to review proposed changes. It never writes the edits.

Hover, definition, references, inspection and diagnostics begin with a source and analysis header. `compiled_snapshot` identifies compiler results, `dirty_snapshot_reused` identifies verified sites mapped to the edited text, and `compiler_seeded_body` means inference replayed the edited method with compiler-provided inputs. `lightweight_fallback` indicates source-based results. Wait for refreshing or stale analysis with `"wait_for_compile":true`.

### One-shot queries

Use the same tools from a shell. The first command below waits for a build and saves the snapshot for later commands.

```sh
marmennill query status --wait
marmennill query hover src/main.cr:12 --symbol deliver
marmennill query definition src/main.cr:12:5 --type
marmennill query references src/main.cr --symbol Store --occurrence 1 --limit 10
marmennill query symbols Store
marmennill query inspect src/main.cr:10-45
marmennill query rename-preview src/main.cr:12 --symbol deliver --to dispatch
marmennill query diagnostics --json
```

Marmennill searches upward from the file or current directory for `shard.yml` or `.marmennill.yml`. Use `--workspace DIR` to set the root explicitly and resolve relative file paths from it. Diagnostics wait by default unless you pass `--no-wait`. Other queries restore a cached snapshot if available and return immediately unless you pass `--wait`. Use `--timeout-ms` to bound the wait. Only query trusted projects because compilation can run Crystal macros.

With `--json`, standard output contains `ok` and `output`. Exit codes are 0 for a successful query (including a diagnostics list containing errors), 1 for a tool error such as ambiguous matches, and 2 for invalid usage.

## Project configuration

Marmennill prefers the target matching the shard name, then the first declared target with an existing main file. A library can use `src/<shard_name>.cr`. Other binaries and specs are analyzed on demand. Run `marmennill --doctor` to see the primary entrypoint, targets and active compiler flags.

The server discovers nested shards up to three directories below the workspace root, skipping hidden and dependency directories. Each file belongs to its nearest project. Set `marmennill.projects` in the root `shard.yml` to choose subprojects explicitly. Glob patterns are relative to that root.

```yml
marmennill:
  main: .marmennill_main.cr
  flags:
    - execution_context
  projects:
    - packages/*
```

Legacy `crystalline:` keys in existing `shard.yml` files remain supported as fallbacks.

For local overrides, create `.marmennill.yml` beside `shard.yml`. In other repositories, add `.marmennill.yml` to `.git/info/exclude` to keep it local. Use `target` for a declared target name or `main` for a file path.

```yml
target: lavinmqctl
flags: [patched_libgc]
```

Editor settings override the local file, which overrides the manifest. Set `initializationOptions` or send `workspace/didChangeConfiguration` with the following `settings` object. Top-level keys also work. A supplied flag list replaces the inherited list, including when empty.

```json
{"marmennill": {"main": "src/lavinmq.cr", "flags": ["patched_libgc"]}}
```

For library shards whose code is only exercised by tests, pointing `main` at a spec entrypoint lets the background compiler analyze library code too:

```crystal
require "./spec/**"
```

## Development

```sh
# Build worker binary and run the test suite
mkdir -p bin
crystal build ./src/marmennill.cr -o ./bin/marmennill -O2 --no-debug
MARMENNILL_WORKER_BIN=$PWD/bin/marmennill crystal spec

# Format source files
crystal tool format
```

## Credits & name

- Builds on [elbywan/crystalline](https://github.com/elbywan/crystalline) (MIT) by Julien Elbaz, which drew early inspiration from [Scry](https://github.com/crystal-lang-tools/scry).
- Named after **Marmennill**, the prophetic sea-being (*marbendill* / *marmennill*) from Old Norse and Icelandic folklore.
- Header woodcut artwork: public-domain historical print (`assets/3-1 merman.jpg`).

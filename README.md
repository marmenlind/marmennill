<div align="center">
  <img src="assets/3-1 merman.jpg" alt="Marmennill woodcut" width="240" />
  <h1>Marmennill</h1>
  <p><strong>A semantic Language Server for Crystal.</strong></p>
  <a href="https://github.com/marmenlind/marmennill/blob/main/LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
</div>

---

**Marmennill** is a [Language Server Protocol (LSP)](https://microsoft.github.io/language-server-protocol/) implementation written in and for [Crystal](https://crystal-lang.org/). It pairs a fast incremental source and type-inference index with an asynchronous background `Crystal::Compiler` pass, so navigation and completion stay responsive while edits are in flight.

## Features

- **Go to definition:** Jump to methods, classes, structs, modules, constants, macros, and standard library targets across files.
- **Hover:** Inspect inferred variable types, method signatures, and expanded macros.
- **Completion:** Complete methods, types, modules, constants, instance variables, and macros on `.`, `::`, `@`, or identifier input.
- **Signature help:** View active call parameters, splats, named tuples, and block arguments.
- **Diagnostics:** Report syntax and semantic compiler errors across saved files and unsaved edits.
- **Formatting:** Format whole files or selected ranges.
- **Symbols & navigation:** Outline documents with document symbols, workspace symbol search, folding ranges, selection ranges, and document highlights.
- **Semantic tokens:** Refine editor syntax highlighting with parsed symbols.

## Build from source

Requires Crystal `>= 1.20.0` (`< 2.0.0`), LLVM development headers matching your Crystal toolchain, and `shards`.

```sh
git clone https://github.com/marmenlind/marmennill.git
cd marmennill
shards install
mkdir -p bin

# Fast multi-module build
CRYSTAL_PATH=lib:/usr/share/crystal/src crystal build ./src/marmennill.cr -o ./bin/marmennill -O2 --no-debug

# Or full single-module release build (slower to compile)
crystal build ./src/marmennill.cr -o ./bin/marmennill --release --no-debug --progress
```

Check the compiled binary:

```sh
./bin/marmennill --version
```

If compilation fails because `llvm-config` is not on `PATH` (common on macOS Homebrew), pass `LLVM_CONFIG` explicitly:

```sh
env LLVM_CONFIG=/usr/local/opt/llvm/bin/llvm-config crystal build ./src/marmennill.cr -o ./bin/marmennill -O2 --no-debug
```

## Editor setup

Point your editor's Crystal LSP client at `./bin/marmennill` (or place `marmennill` on your `PATH`).

- **VS Code:** Install the Crystal Language extension and set the server executable path to `marmennill`.
- **Zed:** Use `zed-crystal` and configure it to launch `marmennill`.
- **Neovim:** Configure `nvim-lspconfig` or `coc.nvim` with `cmd = { "marmennill" }` for filetype `crystal`.
- **Emacs (`lsp-mode`):** Register `(lsp-stdio-connection '("marmennill"))` for `crystal-mode`.
- **JetBrains IDEs:** Works across all editions (including Community) via Red Hat's [LSP4IJ](https://plugins.jetbrains.com/plugin/23257-lsp4ij) plugin as a custom stdio server for `*.cr`, or via JetBrains' native LSP Client API (IntelliJ Platform `2026.2+` / `2026.1.4+`).

## Project configuration (`shard.yml`)

By default, Marmennill uses the main target matching `name` in `shard.yml`. To override the entrypoint, workspace subprojects, or compiler flags:

```yml
marmennill:
  main: .marmennill_main.cr
  flags:
    - execution_context
  projects:
    - packages/*
```

Legacy `crystalline:` keys in existing `shard.yml` files remain supported as fallbacks.

For library shards whose code is only exercised by tests, pointing `main` at a spec entrypoint lets the background compiler analyze library code too:

```crystal
require "./spec/**"
```

## Development

```sh
# Run the test suite
CRYSTAL_PATH=src:lib:/usr/share/crystal/src crystal spec

# Format source files
crystal tool format
```

To enable debug LSP logging, compile with `-Ddebug`.

## Credits & name

- Builds on [elbywan/crystalline](https://github.com/elbywan/crystalline) (MIT) by Julien Elbaz, which drew early inspiration from [Scry](https://github.com/crystal-lang-tools/scry).
- Named after **Marmennill**, the prophetic sea-being (*marbendill* / *marmennill*) from Old Norse and Icelandic folklore.
- Header woodcut artwork: public-domain historical print (`assets/marmennill.jpg`).

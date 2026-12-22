# Marmennill for VS Code

Standalone VS Code extension for Crystal and ECR. It bundles syntax highlighting for `.cr` files, `.ecr` templates, and Markdown Crystal code blocks alongside completion, hover, navigation, implementation lookup, inlay hints, rename, formatting, and diagnostics from Marmennill.

Disable the Crystal Language extension (`crystal-lang`) and other Crystal language servers for the workspace. Because Marmennill already bundles Crystal and ECR syntax support alongside its own language server, keeping overlapping extensions enabled causes duplicate diagnostics, hover popups, completions, formatting conflicts, and redundant compilation.

Because Crystal compilation can run project macros and shell commands, Marmennill starts with `--no-compile` in untrusted workspaces (VS Code Restricted Mode) so navigation, syntax checks, and formatting stay available without running compiler workers, macros, or Devbox. Granting Workspace Trust restarts the server automatically with full compilation enabled.

## Quick start

1. Install `marmennill-0.21.0.vsix` via **Extensions: Install from VSIX...** or `code --install-extension marmennill-0.21.0.vsix`.
2. Open the folder containing `shard.yml`, with Crystal and your shards installed locally or in Devbox.
3. Open a `.cr` file and run **Marmennill: Run Environment Doctor** to check the compiler, active target, flags, and snapshot cache status in the Marmennill output channel.

The extension looks for `marmennill.server.path` first, then searches `PATH`. If neither finds a binary and `marmennill.server.autoDownload` is enabled, it downloads the matching [GitHub Release](https://github.com/marmenlind/marmennill/releases) (Linux x64, macOS Apple silicon, Windows x64) into VS Code's extension storage and unpacks it with `tar` (`bsdtar` on Windows). On other platforms, [build from source](https://github.com/marmenlind/marmennill#build-from-source) and set `marmennill.server.path`.

When a workspace folder is open, jumping into external files such as Crystal's standard library reuses the active workspace server instead of starting a new server per directory.

## Project status

Click the Crystal status item in the status bar to open Marmennill actions:

- **Starting:** Restoring a cached snapshot or checking macro inputs.
- **Analyzing:** Running the background `--analyze` compiler worker.
- **Modified:** You have unsaved edits; full project type diagnostics refresh on save.
- **Ready (check mark):** Analysis is up to date and all Crystal files are saved.
- **Limited:** Syntax checks and AST navigation are running; set `main` or `target` to enable full project checks.
- **Restricted:** Untrusted workspace running in source-only mode (`--no-compile`); trust the workspace to enable compiler checks, macros, and Devbox.

Run **Marmennill: Restart Language Server** after changing your toolchain or environment, and **Marmennill: Show Server Logs** to view server output.

## Settings

| Setting                          | Default                     | Effect                                                                                                  |
| :------------------------------- | :-------------------------- | :------------------------------------------------------------------------------------------------------ |
| `marmennill.server.path`         | `""`                        | Absolute or workspace-relative path to the `marmennill` binary.                                         |
| `marmennill.server.autoDownload` | `true`                      | Download the matching release when `marmennill` is not on `PATH`.                                       |
| `marmennill.devbox.mode`         | `"auto"`                    | Choose `auto`, `always`, or `never` for running commands through `devbox run --`.                       |
| `marmennill.logLevel`            | `"info"`                    | Set `debug`, `info`, `warn`, or `error`. Debug logs can include source code.                            |
| `marmennill.logFile`             | `""`                        | Write server logs to a file instead of the output channel.                                              |
| `marmennill.maxSnapshotMB`       | unset (`256` MiB on server) | Maximum project snapshot size in MiB (`1`–`512`); leave unset to inherit env or project config.         |
| `marmennill.flags`               | `[]`                        | Crystal compile flags without `-D`. Leave unset to inherit project flags; an explicit `[]` clears them. |
| `marmennill.main`                | `""`                        | Override the project entrypoint (for example, `src/app.cr`).                                            |
| `marmennill.target`              | `""`                        | Select a named target from `shard.yml`.                                                                 |

In `"auto"` mode, the extension wraps the server with `devbox run --` when `devbox.json` exists, `devbox` is on `PATH`, and `crystal` is missing. Set `"always"` to prefer Devbox even when Crystal is installed globally.

## Build the VSIX

Requires Node.js 22 or later. From `editors/vscode`:

```sh
npm ci
npm test
npm run package
```

Packaging typechecks the TypeScript code, bundles `dist/extension.js`, and runs `vsce package --no-dependencies`. Set `SOURCE_DATE_EPOCH` to a Unix timestamp if you want reproducible archive timestamps.

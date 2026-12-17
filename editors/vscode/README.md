# Marmennill for VS Code

Open a trusted Crystal project and a `.cr` file for completion, hover, navigation,
rename, formatting and live diagnostics. Disable any other Crystal language
server for this workspace. Crystal compilation can execute project macros.

## Quick start

1. Install `marmennill-0.21.0.vsix` with **Extensions: Install from VSIX…** or
   `code --install-extension marmennill-0.21.0.vsix`.
2. Open the folder containing `shard.yml`. Have Crystal and your shards available
   in your shell or in the project's Devbox environment.
3. Open a Crystal file. Run **Marmennill: Run Environment Doctor** to check
   the compiler, active target, flags and dependencies in the Marmennill output channel.

The extension uses `marmennill.server.path` first, then searches `PATH`. If neither
is configured, it downloads the matching [GitHub release](https://github.com/marmenlind/marmennill/releases)
into VS Code's global extension storage. Linux x64, macOS Apple silicon and
Windows x64 have prebuilt binaries. Extraction uses `tar` (Windows includes
bsdtar). On other systems, [build from source](https://github.com/marmenlind/marmennill#build-from-source)
and set the executable path.

## Project status

Click the language status indicator to see Marmennill actions. **Starting**
restores analysis or refreshes macro inputs. **Analyzing** means the compiler
is running. **Modified** means checks are pending a save. A check mark means
the server reports current full checks and there are no unsaved Crystal files.
**Limited** keeps syntax checks and navigation available. Set a main file or
target to enable full project checks when possible.

Use **Marmennill: Restart Language Server** after changing the environment and
**Marmennill: Show Server Logs** to inspect startup and server messages.

## Settings

| Setting | Default | Effect |
| --- | --- | --- |
| `marmennill.server.path` | `""` | Absolute or workspace-relative server path |
| `marmennill.server.autoDownload` | `true` | Download the release if the executable is missing |
| `marmennill.devbox.mode` | `"auto"` | Select `auto`, `always` or `never` for the server and doctor |
| `marmennill.logLevel` | `"info"` | Choose `debug`, `info`, `warn` or `error`. Debug logs can contain source code |
| `marmennill.logFile` | `""` | Redirect server logs to a file |
| `marmennill.flags` | `[]` | Supply names without `-D`. Omit to inherit project flags. An explicit `[]` clears them |
| `marmennill.main` | `""` | Override the entrypoint, e.g. `src/app.cr` |
| `marmennill.target` | `""` | Select a target from `shard.yml` |

Auto mode runs `devbox run -- <server> …` in a folder containing `devbox.json`
when `devbox` is on the host PATH and `crystal` is absent. Use `always` to
prefer a project's Devbox toolchain even if Crystal is installed globally.

## Build the VSIX

With Node.js 22 or later, run the following in `editors/vscode`.

```sh
npm ci
npm test
npm run package
```

Packaging typechecks the source, bundles the client into `dist/extension.js`
and runs VSCE without dependencies. Set `SOURCE_DATE_EPOCH` to a fixed Unix
timestamp for reproducible archive timestamps.

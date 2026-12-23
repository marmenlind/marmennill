# Editor setup

> Documented by an AI assistant on behalf of Olle Marmenlind.

**[VS Code](vscode/README.md)** ([VS Code Marketplace](https://marketplace.visualstudio.com/items?itemName=marmenlind.marmennill)) downloads the server binary automatically and bundles Crystal and ECR syntax highlighting (install `marmennill` on `PATH` below as well if you want to run `--mcp` or `marmennill query` from a terminal, since VS Code keeps its auto-downloaded binary inside extension storage). For **[Neovim](neovim/README.md)**, **[Sublime Text](sublime/README.md)**, or **[Zed](zed/README.md)**, install the server binary once, then follow the editor guide.

Crystal compilation can execute macros and shell commands. In VS Code, untrusted workspaces automatically run in Restricted Mode (`--no-compile`) for source-only navigation, syntax checks, and formatting without running compiler workers or Devbox. In other editors, pass `--no-compile` for untrusted repositories or open trusted projects only. Keep Crystal and the project's shards available locally or in Devbox.

## Linux x64 and macOS Apple silicon

From a source checkout, run `sh scripts/install.sh`, or download and run the installer for the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/main/scripts/install.sh -o install.sh
sh install.sh
export PATH="$HOME/.local/bin:$PATH"
marmennill --doctor .
```

Add the `PATH` export to your shell profile if needed. Pass `--version TAG` to pin a release, set `MARMENNILL_INSTALL_DIR` to change the destination, or pass `--from-archive /path/to/release.tar.gz` to install offline.

## Windows x64

From a source checkout, run `.\scripts\install.ps1`, or use PowerShell 5.1+ to install the latest release:

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/main/scripts/install.ps1 -OutFile install.ps1
.\install.ps1
marmennill --doctor .
```

The installer adds `%LOCALAPPDATA%\Programs\marmennill\bin` to your user `PATH`. Pass `-Version TAG` to pin a release, `-InstallDir` for a custom location, `-NoPathUpdate` to leave `PATH` unchanged, or `-FromArchive C:\Downloads\release.zip` to install offline.

## Verify the environment

Restart any running editor after updating `PATH`. In a Devbox workspace, run `devbox run -- marmennill --doctor .` in the folder containing `devbox.json` and check that the reported Crystal path and primary `main` match your project (for untrusted repositories, add `--no-compile`). Note that `--doctor` reads `shard.yml`, `.marmennill.yml`, and environment variables only, not editor-only LSP settings.

Both installers default to the latest [GitHub Release](https://github.com/marmenlind/marmennill/releases/latest) and honor `MARMENNILL_VERSION`, `MARMENNILL_INSTALL_DIR`, and `MARMENNILL_RELEASE_BASE_URL` for pinned versions, custom destinations, or trusted mirrors. On other platforms, [build from source](../README.md#build-from-source). See [docs/CONFIGURATION.md](../docs/CONFIGURATION.md) for `.marmennill.yml`, snapshot limits, and troubleshooting.

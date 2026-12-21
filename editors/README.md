# Editor setup

> Documented by an AI assistant on behalf of Olle Marmenlind.

**[VS Code](vscode/README.md)** downloads the server binary automatically and bundles Crystal and ECR syntax highlighting. For **[Neovim](neovim/README.md)**, **[Sublime Text](sublime/README.md)**, or **[Zed](zed/README.md)**, install the server binary once, then follow the editor guide.

Open trusted projects only because Crystal compilation can execute macros. Keep Crystal and the project's shards available locally or in Devbox.

## Linux x64 and macOS Apple silicon

From a source checkout, run `sh scripts/install.sh`, or download the installer for a pinned release:

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.sh -o install.sh
sh install.sh --version v0.21.0
export PATH="$HOME/.local/bin:$PATH"
marmennill --doctor .
```

Add the `PATH` export to your shell profile if needed. Set `MARMENNILL_INSTALL_DIR` to change the destination, or pass `--from-archive /path/to/release.tar.gz` to install offline.

## Windows x64

From a source checkout, run `.\scripts\install.ps1`, or use PowerShell 5.1+ to install a pinned release:

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.ps1 -OutFile install.ps1
.\install.ps1 -Version v0.21.0
marmennill --doctor .
```

The installer adds `%LOCALAPPDATA%\Programs\marmennill\bin` to your user `PATH`. Pass `-InstallDir` for a custom location, `-NoPathUpdate` to leave `PATH` unchanged, or `-FromArchive C:\Downloads\release.zip` to install offline.

## Verify the environment

Restart any running editor after updating `PATH`. In a Devbox workspace, run `devbox run -- marmennill --doctor .` in the folder containing `devbox.json` and check that the reported Crystal path and primary `main` match your project.

Both installers default to the latest [GitHub Release](https://github.com/marmenlind/marmennill/releases) and honor `MARMENNILL_VERSION` and `MARMENNILL_RELEASE_BASE_URL` for pinned versions or trusted mirrors. On other platforms, [build from source](../README.md#build-from-source).

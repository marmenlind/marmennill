# Marmennill 0.21.0 editor setup

**[VS Code](vscode/README.md)** can download the server automatically. For
**[Neovim](neovim/README.md)**, **[Sublime Text](sublime/README.md)** or
**[Zed](zed/README.md)**, install the server once, then follow the editor link.

Use a trusted project. Crystal compilation can execute macros. Have Crystal
and the project's dependencies available locally or in its Devbox environment.

## Linux x64 and macOS Apple silicon

From the repository root, run `sh scripts/install.sh`. Alternatively, download
the installer and run it with a pinned release.

```sh
curl -fsSL https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.sh -o install.sh
sh install.sh --version v0.21.0
export PATH="$HOME/.local/bin:$PATH"
marmennill --doctor .
```

Add the PATH line to your shell profile if needed. Set `MARMENNILL_INSTALL_DIR`
to change the destination. Use `--from-archive /path/to/release.tar.gz` for
a local archive.

## Windows x64

Run `.\scripts\install.ps1` from the repository root, or use PowerShell 5.1+
to download the script and install a pinned release.

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/marmenlind/marmennill/v0.21.0/scripts/install.ps1 -OutFile install.ps1
.\install.ps1 -Version v0.21.0
marmennill --doctor .
```

The installer adds `%LOCALAPPDATA%\Programs\marmennill\bin` to your user PATH.
Use `-InstallDir` for a different directory, `-NoPathUpdate` to leave PATH alone
or `-FromArchive C:\Downloads\release.zip` to install offline.

## Check the environment

Restart an already running editor after changing PATH. In a Devbox project,
run `devbox run -- marmennill --doctor .` in the folder containing `devbox.json`.
Check that the reported Crystal path and primary main match your project.

Both installers default to the latest [GitHub release](https://github.com/marmenlind/marmennill/releases).
They accept `MARMENNILL_VERSION` and `MARMENNILL_RELEASE_BASE_URL` for a pinned
version or a trusted mirror with the same layout as GitHub's `releases` URL.
Only use archives from sources you trust. On other platforms,
[build from source](../README.md#build-from-source).

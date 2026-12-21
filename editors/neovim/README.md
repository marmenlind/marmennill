# Marmennill for Neovim

> Documented by an AI assistant on behalf of Olle Marmenlind.

[Install the server binary](../README.md), then copy `editors/neovim/lua/marmennill` onto your Neovim runtime path (or run from the repository root):

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/lua"
cp -R editors/neovim/lua/marmennill "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/lua/"
```

## Neovim 0.11+

Add this to `init.lua`. `setup` calls `vim.lsp.config("marmennill", ...)` and `vim.lsp.enable("marmennill")`:

```lua
local marmennill = require("marmennill")
marmennill.setup({
  cmd = { "marmennill", "--stdio" },
  devbox = "auto",
  settings = {
    -- target = "app",
    -- main = "src/app.cr",
    -- flags = { "my_feature" },
  },
})
```

## Neovim 0.10

The same snippet falls back to `vim.lsp.start` on Neovim 0.10 without external plugins.

## Usage

Open a `.cr` file. The nearest `.marmennill.yml`, `shard.yml`, or `.git` selects the workspace root. Files inside `lib/` and external standard library files reuse an active workspace client instead of spawning extra servers.

In `devbox = "auto"` mode, the module wraps the server and doctor command with `devbox run --` when the root contains `devbox.json`, `devbox` is on `PATH`, and `crystal` is absent. Use `devbox = "always"` to prefer Devbox or `"never"` to run directly.

- `:MarmennillDoctor` prints the compiler environment and selected `main`.
- `:MarmennillStatus` prints the latest project state and diagnostic counts.
- `:MarmennillRestart` restarts the server and reattaches open buffers.

For lualine, add this function to a statusline section (the full notification payload is also stored in `vim.b.marmennill_status`):

```lua
function()
  local status = require("marmennill").status()
  return status and ("Crystal " .. status.state) or ""
end
```

To run the headless integration test against a local build from the repository root:

```sh
nvim --headless -u NONE -l editors/neovim/test/headless.lua
```

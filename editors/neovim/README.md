# Marmennill for Neovim

[Install the server](../README.md). Place the module on your runtime path
by copying `editors/neovim/lua/marmennill` into your Neovim configuration's
`lua/` directory, or run this command from the repository root.

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/lua"
cp -R editors/neovim/lua/marmennill "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/lua/"
```

## Neovim 0.11+

Add this to `init.lua`. Setup calls `vim.lsp.config("marmennill", ...)` and
`vim.lsp.enable("marmennill")` for you.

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

The same snippet uses `vim.lsp.start` on 0.10 without plugins. If you already
use lazy.nvim and prefer nvim-lspconfig, use this plugin spec instead.

```lua
{
  "neovim/nvim-lspconfig",
  tag = "v1.8.0",
  ft = "crystal",
  config = function()
    require("marmennill").setup({
      lspconfig = true, devbox = "auto",
    })
  end,
}
```

## Usage

Open a `.cr` file. The nearest `.marmennill.yml`, `shard.yml` or `.git`
selects the root. Auto mode runs the server and doctor through Devbox when
that root contains `devbox.json`, Devbox is on PATH and Crystal is missing.
Use `devbox = "always"` to prefer Devbox or `"never"` to run directly.

- `:MarmennillDoctor` shows the compiler environment and selected main.
- `:MarmennillStatus` shows the latest project state and counts.
- `:MarmennillRestart` restarts the server and reattaches its open buffers.

For lualine, add this function to a section. The full notification is also
available in `vim.b.marmennill_status`.

```lua
function()
  local status = require("marmennill").status()
  return status and ("Crystal " .. status.state) or ""
end
```

To test against a local build, run
`nvim --headless -u NONE -l editors/neovim/test/headless.lua` at the repository root.
Set `NVIM_LSPCONFIG` to the plugin directory to test its 0.10 adapter.

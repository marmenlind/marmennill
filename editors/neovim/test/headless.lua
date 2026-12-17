-- From the repository root, run nvim --headless -u NONE -l editors/neovim/test/headless.lua
local api = vim.api
local root = vim.fn.tempname()
local binary = vim.fn.fnamemodify("bin/marmennill", ":p")
vim.opt.runtimepath:prepend(vim.fn.fnamemodify("editors/neovim", ":p"))
if vim.env.NVIM_LSPCONFIG then vim.opt.runtimepath:prepend(vim.env.NVIM_LSPCONFIG) end
vim.cmd("filetype on")

local function client()
  return vim.lsp.get_clients({ name = "marmennill", bufnr = 0 })[1]
end

local function run()
  assert(vim.fn.executable(binary) == 1, "Build bin/marmennill first")
  vim.fn.mkdir(root .. "/src", "p")
  vim.fn.writefile({
    "name: example", "version: 0.1.0", "targets:", "  example:", "    main: src/main.cr",
  }, root .. "/shard.yml")
  if vim.env.MARMENNILL_TEST_DEVBOX then vim.fn.writefile({ "{}" }, root .. "/devbox.json") end
  local file = root .. "/src/main.cr"
  vim.fn.writefile({ "count = 1", "puts count" }, file)
  local server = require("marmennill")
  server.setup({ cmd = { binary, "--stdio" }, lspconfig = vim.env.NVIM_LSPCONFIG ~= nil })
  vim.cmd.edit(vim.fn.fnameescape(file))
  assert(vim.wait(15000, function() return client() and server.status() ~= nil end), "no project status")
  local id = client().id
  assert(client().config.root_dir == root)
  assert(client().server_capabilities.textDocumentSync.change == vim.lsp.protocol.TextDocumentSyncKind.Incremental)
  local initial = server.status()
  local tick = vim.b.changedtick
  api.nvim_buf_set_text(0, 0, 0, 0, 5, { "number" })
  api.nvim_buf_set_text(0, 1, 5, 1, 10, { "number" })
  assert(vim.b.changedtick >= tick + 2)
  assert(vim.wait(15000, function()
    local s = server.status()
    return s and s.root == root and s.seq > initial.seq and s.dirtyDocs == 1
  end), "missing unsaved edit status")
  assert(vim.fn.execute("MarmennillStatus"):find(server.status().state, 1, true))

  local uri = vim.uri_from_fname(file)
  local function request(method, replacement)
    local result, err = vim.lsp.buf_request_sync(0, method, {
      textDocument = { uri = uri }, position = { line = 1, character = 7 }, newName = replacement,
    }, 10000)
    assert(result, err)
    assert(result[id] and type(result[id].result) == "table", vim.inspect(result))
    return result[id].result
  end
  local hover = request("textDocument/hover")
  assert(vim.inspect(hover.contents):find("number"), vim.inspect(hover))
  local edits = request("textDocument/rename", "total").changes[uri]
  assert(#edits == 2 and edits[1].newText == "total" and edits[1].range["end"].character
    - edits[1].range.start.character == 6, vim.inspect(edits))
  print("hover", vim.inspect(hover.contents), "rename edits", #edits, "status", server.status().state)

  vim.cmd.MarmennillDoctor()
  assert(vim.wait(10000, function()
    return vim.fn.execute("messages"):find(file, 1, true) ~= nil
  end), "doctor did not report the main file")

  vim.cmd.MarmennillRestart()
  assert(vim.wait(15000, function()
    return client() and client().id ~= id and server.status() ~= nil
  end), "restart failed")
end

local ok, err = xpcall(run, debug.traceback)
vim.lsp.stop_client(vim.lsp.get_clients({ name = "marmennill" }))
assert(vim.wait(10000, function() return not client() end), "shutdown timed out")
vim.fn.delete(root, "rf")
assert(ok, err)
vim.cmd("qa!")

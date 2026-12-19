-- From the repository root, run nvim --headless -u NONE -l editors/neovim/test/headless.lua
local api = vim.api
local tmp = vim.fn.tempname()
local root = tmp .. "/project"
local binary = vim.fn.fnamemodify("bin/marmennill", ":p")
vim.opt.runtimepath:prepend(vim.fn.fnamemodify("editors/neovim", ":p"))
if vim.env.NVIM_LSPCONFIG then vim.opt.runtimepath:prepend(vim.env.NVIM_LSPCONFIG) end
vim.cmd("filetype on")

local function client(buf)
  return vim.lsp.get_clients({ name = "marmennill", bufnr = buf or 0 })[1]
end

local function clients()
  return vim.lsp.get_clients({ name = "marmennill" })
end

local function shutdown()
  vim.lsp.stop_client(clients())
  return vim.wait(10000, function() return #clients() == 0 end)
end

local function edit_file(file)
  vim.fn.mkdir(vim.fs.dirname(file), "p")
  vim.fn.writefile({ "puts 1" }, file)
  vim.cmd.edit(vim.fn.fnameescape(file))
  return api.nvim_get_current_buf()
end

local function open_file(file)
  local buf = edit_file(file)
  assert(vim.wait(15000, function() return client(buf) ~= nil end), "no client for " .. file)
  return buf
end

local function check_doctor(file)
  vim.cmd("messages clear")
  vim.cmd.MarmennillDoctor()
  assert(vim.wait(10000, function()
    return vim.fn.execute("messages"):find(file, 1, true) ~= nil
  end), "doctor did not report " .. file)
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
  vim.fn.mkdir(root .. "/lib/dep", "p")
  vim.fn.writefile({ "name: dep", "version: 0.1.0" }, root .. "/lib/dep/shard.yml")
  local server = require("marmennill")
  server.setup({ cmd = { binary, "--stdio" }, lspconfig = vim.env.NVIM_LSPCONFIG ~= nil })

  -- Restore a session without waiting for the first client to initialize.
  vim.cmd.edit(vim.fn.fnameescape(file))
  local main = api.nvim_get_current_buf()
  local dep = edit_file(root .. "/lib/dep/src/dep.cr")
  local stdlib = edit_file(tmp .. "/stdlib/http/client.cr")
  assert(vim.wait(15000, function()
    return client(main) and client(dep) and client(stdlib) and server.status(main) ~= nil
  end), "missing client or project status")
  assert(#clients() == 1, "session restore started " .. #clients() .. " clients")
  api.nvim_set_current_buf(main)
  local id = client().id
  assert(client(dep).id == id and client(stdlib).id == id)
  assert(client().config.root_dir == root)
  assert(client().server_capabilities.textDocumentSync.change == vim.lsp.protocol.TextDocumentSyncKind.Incremental)
  local initial = server.status()
  assert(vim.deep_equal(server.status(stdlib), initial), "missing restored stdlib status")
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

  check_doctor(file)

  local parser = open_file(tmp .. "/stdlib/json/parser.cr")
  assert(client().id == id and #clients() == 1, "extra client for stdlib")
  local status = vim.fn.execute("MarmennillStatus")
  assert(vim.deep_equal(server.status(), server.status(main)), status)
  assert(status:find(server.status().state, 1, true), status)

  api.nvim_set_current_buf(main)
  vim.cmd.MarmennillRestart()
  assert(vim.wait(15000, function()
    return client() and client().id ~= id and server.status() ~= nil
  end), "restart failed")
  local restarted = client()
  assert(restarted.config.root_dir == root and #clients() == 1)
  for _, buf in ipairs({ dep, stdlib, parser }) do
    assert(restarted.attached_buffers[buf], "restart lost " .. api.nvim_buf_get_name(buf))
  end

  local other = tmp .. "/other"
  vim.fn.mkdir(other, "p")
  vim.fn.writefile({ "name: other", "version: 0.1.0" }, other .. "/shard.yml")
  local other_buf = open_file(other .. "/src/other.cr")
  assert(client().id ~= restarted.id and client().config.root_dir == other)
  assert(#clients() == 2)

  local other_id = client().id
  api.nvim_set_current_buf(stdlib)
  assert(client().id == restarted.id and vim.fn.bufnr("#") == other_buf)
  check_doctor(file)

  api.nvim_set_current_buf(other_buf)
  open_file(tmp .. "/stdlib/io/file.cr")
  assert(client().id == other_id and #clients() == 2, "did not reuse the alternate buffer's client")

  assert(shutdown(), "shutdown timed out")
  local standalone = tmp .. "/scratch/standalone.cr"
  open_file(standalone)
  assert(client().config.root_dir == vim.fs.dirname(standalone) and #clients() == 1)
end

local ok, err = xpcall(run, debug.traceback)
local stopped = shutdown()
vim.fn.delete(tmp, "rf")
assert(stopped, "shutdown timed out")
assert(ok, err)
vim.cmd("qa!")

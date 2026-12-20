local api = vim.api
local tmp = vim.fn.tempname()
local root = tmp .. "/project"
local binary = vim.fn.fnamemodify("bin/marmennill", ":p")
vim.opt.runtimepath:prepend(vim.fn.fnamemodify("editors/neovim", ":p"))
local native = vim.fn.has("nvim-0.11") == 1
local managed = vim.env.NVIM_LSPCONFIG ~= nil and not native
if managed then
  vim.opt.runtimepath:prepend(vim.env.NVIM_LSPCONFIG)
  vim.cmd("runtime plugin/lspconfig.lua")
end
vim.cmd("filetype on")

local function client(buf)
  return vim.lsp.get_clients({ name = "marmennill", bufnr = buf or 0 })[1]
end

local function clients()
  return vim.lsp.get_clients({ name = "marmennill", _uninitialized = true })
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

local function check_lspconfig()
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/managed"
  vim.fn.mkdir(workspace, "p")
  vim.fn.writefile({ "name: example", "version: 0.1.0" }, workspace .. "/shard.yml")
  open_file(workspace .. "/src/main.cr")
  local get_managed = require("lspconfig.util").get_managed_clients
  local id = client().id
  assert(#get_managed() == 1 and get_managed()[1].id == id, "unmanaged client")
  vim.cmd.LspStart()
  assert(#clients() == 1 and client().id == id, "LspStart duplicated the server")
  for _, command in ipairs({ "MarmennillRestart", "LspRestart" }) do
    vim.cmd(command)
    assert(vim.wait(15000, function() return client() and client().id ~= id end), command .. " failed")
    id = client().id
    assert(#clients() == 1 and #get_managed() == 1 and get_managed()[1].id == id, command .. " lost management")
  end
  vim.cmd("LspStop marmennill")
  assert(vim.wait(10000, function() return #clients() == 0 and #get_managed() == 0 end), "LspStop failed")
end

local function check_restart(scenario)
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/" .. scenario
  local src = workspace .. "/src"
  local paths = {
    module = src .. "/lib/helper.cr",
    sibling = workspace .. "/spec/foo_spec.cr",
    external = tmp .. "/stdlib/closed.cr",
  }
  local original
  if scenario == "moved" then
    local cwd = vim.fn.getcwd()
    vim.fn.mkdir(src, "p")
    vim.fn.chdir(src)
    vim.cmd.enew()
    vim.bo.filetype = "crystal"
    assert(vim.wait(15000, function() return client() ~= nil end))
    original = client()
    vim.cmd.saveas(vim.fn.fnameescape(workspace .. "/app.cr"))
    vim.fn.chdir(cwd)
    assert(client().id == original.id)
  elseif paths[scenario] then
    local main = open_file(src .. "/main.cr")
    original = client()
    open_file(paths[scenario])
    assert(client().id == original.id)
    vim.cmd.bdelete(main)
  elseif scenario == "queued" then
    edit_file(src .. "/main.cr")
    assert(#clients() == 0)
  elseif scenario == "stopping" then
    open_file(src .. "/main.cr")
    original = client()
    vim.cmd.MarmennillRestart()
  else
    if scenario == "initializing" then
      edit_file(src .. "/main.cr")
    else
      open_file(src .. "/main.cr")
      vim.cmd.MarmennillRestart()
    end
    assert(vim.wait(10000, function()
      original = clients()[1]
      return original and not original.initialized
    end, 1), "missed initialization for " .. scenario)
  end
  if original then assert(original.config.root_dir == src) end
  vim.fn.writefile({ "name: example", "version: 0.1.0" }, workspace .. "/shard.yml")
  vim.cmd.MarmennillRestart()
  assert(vim.wait(15000, function()
    return client() and (not original or client().id ~= original.id)
  end), scenario .. " restart did not replace the client")
  assert(#clients() == 1 and client().config.root_dir == workspace, scenario .. " used " .. client().config.root_dir)
end

local function check_nested_status(server, shards)
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/nested" .. #shards
  vim.fn.mkdir(workspace .. "/.git", "p")
  for _, shard in ipairs(shards) do
    vim.fn.mkdir(workspace .. "/" .. shard, "p")
    vim.fn.writefile({ "name: " .. shard, "version: 0.1.0" }, workspace .. "/" .. shard .. "/shard.yml")
  end
  local reports = {}
  local startup, on_status
  api.nvim_create_autocmd("LspAttach", {
    once = true,
    callback = function(event)
      local handlers = vim.lsp.get_client_by_id(event.data.client_id).handlers
      on_status = handlers["marmennill/projectStatus"]
      handlers["marmennill/projectStatus"] = function(err, status, ctx)
        startup = startup or vim.fn.execute("MarmennillStatus")
        reports[status.root] = status
        on_status(err, status, ctx)
      end
    end,
  })
  local tools = edit_file(workspace .. "/tools.cr")
  local external = edit_file(tmp .. "/stdlib/nested" .. #shards .. ".cr")
  assert(vim.wait(15000, function()
    return client(tools) and client(external) and vim.tbl_count(reports) == math.max(1, #shards)
  end), "missing nested project reports")
  client(tools).handlers["marmennill/projectStatus"] = on_status
  assert(client().config.root_dir == workspace and client().id == client(tools).id and #clients() == 1)
  assert(startup:find("waiting for project status", 1, true), startup)
  local message = vim.fn.execute("MarmennillStatus")
  if #shards <= 1 then
    local report = reports[#shards == 0 and workspace or workspace .. "/app"]
    assert(report and vim.deep_equal(server.status(), report) and message:find(report.state, 1, true), message)
  else
    assert(message:find("external", 1, true) and server.status().state == "external", message)
  end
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
  server.setup({ cmd = { binary, "--stdio" }, lspconfig = managed })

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
  local workspace = tmp .. "/workspace"
  local standalone = open_file(workspace .. "/src/main.cr")
  local original = client()
  assert(original.config.root_dir == workspace .. "/src" and #clients() == 1)
  local dependency = open_file(workspace .. "/lib/dep/src/dep.cr")
  local external = open_file(tmp .. "/stdlib/net/socket.cr")
  assert(client(dependency).id == original.id and client(external).id == original.id)
  vim.fn.writefile({ "name: example", "version: 0.1.0" }, workspace .. "/shard.yml")
  vim.fn.writefile({ "name: dep", "version: 0.1.0" }, workspace .. "/lib/dep/shard.yml")
  api.nvim_set_current_buf(standalone)
  vim.cmd.MarmennillRestart()
  assert(vim.wait(15000, function()
    return client() and client().id ~= original.id and client(dependency) and client(external)
  end), "standalone restart failed")
  assert(client().config.root_dir == workspace, "restart used " .. client().config.root_dir)
  assert(client(dependency).id == client().id and client(external).id == client().id and #clients() == 1)

  check_nested_status(server, {})
  check_nested_status(server, { "app" })
  check_nested_status(server, { "app", "worker" })
  if managed then check_lspconfig() end
  for _, scenario in ipairs({ "module", "moved", "sibling", "external", "initializing", "stopping", "rapid" }) do
    check_restart(scenario)
  end
  if native then check_restart("queued") end
end

local ok, err = xpcall(run, debug.traceback)
local stopped = shutdown()
vim.fn.delete(tmp, "rf")
assert(stopped, "shutdown timed out")
assert(ok, err)
vim.cmd("qa!")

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

local function write_shard(dir, name)
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "name: " .. (name or "example"), "version: 0.1.0" }, dir .. "/shard.yml")
end

local function check_lspconfig()
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/managed"
  write_shard(workspace)
  local main = open_file(workspace .. "/src/main.cr")
  write_shard(workspace .. "/lib/dep", "dep")
  local dep = open_file(workspace .. "/lib/dep/src/dep.cr")
  local stdlib = open_file(tmp .. "/stdlib/http/managed.cr")
  local get_managed = require("lspconfig.util").get_managed_clients
  local id = client().id
  assert(client(main).id == id and client(dep).id == id)
  assert(#get_managed() == 1 and get_managed()[1].id == id, "unmanaged client")
  vim.cmd.LspStart()
  assert(#clients() == 1 and client().id == id, "LspStart duplicated the server")
  vim.lsp.buf_detach_client(stdlib, id)
  vim.cmd.LspStart()
  assert(vim.wait(5000, function() return client(stdlib) ~= nil end), "LspStart skipped stdlib")
  assert(#clients() == 1 and client(stdlib).id == id)
  local function restart(command)
    vim.cmd(command)
    assert(vim.wait(15000, function() return client(main) and client(main).id ~= id end), command .. " failed")
    id = client(main).id
    assert(#clients() == 1 and #get_managed() == 1 and get_managed()[1].id == id, command .. " lost management")
    assert(client(main).config.root_dir == workspace)
    assert(client(dep) and client(dep).id == id, command .. " lost dependency")
    assert(client(stdlib) and client(stdlib).id == id, command .. " lost stdlib")
  end
  restart("MarmennillRestart")
  restart("LspRestart")
  local get_buffers = vim.lsp.get_buffers_by_client_id
  vim.lsp.get_buffers_by_client_id = function(client_id)
    local buffers = get_buffers(client_id)
    table.sort(buffers, function(a, b) return a == dep and b ~= dep end)
    return buffers
  end
  restart("LspRestart")
  vim.lsp.get_buffers_by_client_id = get_buffers
  local stopping = client(main)
  vim.cmd("LspStop marmennill")
  local next_buf = edit_file(workspace .. "/src/next.cr")
  assert(not stopping.attached_buffers[next_buf], "attached to a stopping client")
  assert(vim.wait(10000, function() return client(next_buf) and #clients() == 1 end))
  assert(client(next_buf).id ~= stopping.id and get_managed()[1].id == client(next_buf).id)
  vim.cmd("LspStop marmennill")
  assert(vim.wait(10000, function() return #clients() == 0 and #get_managed() == 0 end), "LspStop failed")
end

local function check_lsp_start()
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/relaunch"
  write_shard(workspace)
  write_shard(workspace .. "/lib/dep", "dep")
  local main = open_file(workspace .. "/src/main.cr")
  local helper = open_file(workspace .. "/src/helper.cr")
  local dep = open_file(workspace .. "/lib/dep/src/dep.cr")
  api.nvim_set_current_buf(main)
  vim.cmd("LspStop marmennill")
  assert(vim.wait(10000, function() return #clients() == 0 end), "LspStop failed")
  vim.cmd.LspStart()
  assert(vim.wait(15000, function() return client(main) ~= nil end), "LspStart skipped main")
  api.nvim_set_current_buf(helper)
  assert(client(helper) == client(main), "LspStart skipped helper")
  assert(client(dep) == client(main) and #clients() == 1, "LspStart lost dependency")

  local nested = workspace .. "/packages/other"
  write_shard(nested, "other")
  local other = open_file(nested .. "/src/other.cr")
  local separate = client(other)
  local external = open_file(tmp .. "/stdlib/relaunch.cr")
  assert(client(external) == separate)
  api.nvim_set_current_buf(main)
  vim.lsp.buf_detach_client(helper, client(main).id)
  vim.cmd("LspStart marmennill")
  assert(client(helper) == client(main), "named LspStart skipped helper")
  assert(#clients() == 2 and client(other) == separate and not client(main).attached_buffers[other])
  assert(client(external) == separate and not client(main).attached_buffers[external])
end

local function restart_at(original, expected, command)
  vim.cmd(command or "MarmennillRestart")
  assert(vim.wait(15000, function()
    return client() and (not original or client().id ~= original.id)
  end), "restart did not replace the client for " .. expected)
  assert(#clients() == 1, (command or "MarmennillRestart") .. " started " .. #clients() .. " clients")
  assert(client().config.root_dir == expected,
    "expected " .. expected .. ", got " .. client().config.root_dir)
  if managed then
    local active = require("lspconfig.util").get_managed_clients()
    assert(#active == 1 and active[1].id == client().id, "restart lost management")
  end
end

local function new_crystal_buffer(immediate_save)
  vim.cmd.enew()
  vim.bo.filetype = "crystal"
  if immediate_save then
    assert(not client(), "client already initialized before saveas")
    vim.cmd.saveas(vim.fn.fnameescape(immediate_save))
  end
  assert(vim.wait(15000, function() return client() ~= nil end), "no client for unnamed buffer")
  return api.nvim_get_current_buf()
end

local function check_unnamed_root()
  assert(shutdown(), "shutdown timed out")
  local cwd = vim.fn.getcwd()
  vim.fn.chdir(root .. "/src")
  vim.cmd.enew()
  check_doctor(root .. "/shard.yml")
  local directory = vim.fn.execute("messages"):match("Directory%s+([^\n]+)")
  assert(directory == root, "Doctor used " .. tostring(directory))
  local buf = new_crystal_buffer()
  vim.fn.chdir(cwd)
  assert(client(buf).config.root_dir == root, "unnamed buffer used " .. client(buf).config.root_dir)
  assert(vim.b[buf].marmennill_source_root == root)
end

local function save_as(dir, file, immediate)
  assert(shutdown(), "shutdown timed out")
  local cwd = vim.fn.getcwd()
  vim.fn.mkdir(dir, "p")
  vim.fn.mkdir(vim.fs.dirname(file), "p")
  vim.fn.chdir(dir)
  new_crystal_buffer(immediate and file)
  local original = client()
  assert(original.config.root_dir == dir)
  assert(vim.b.marmennill_source_root == vim.fs.normalize(dir))
  if not immediate then vim.cmd.saveas(vim.fn.fnameescape(file)) end
  vim.fn.chdir(cwd)
  assert(client().id == original.id)
  return original
end

local function check_dependency_first()
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/dependency_first"
  write_shard(workspace)
  write_shard(workspace .. "/lib/dep", "dep")
  local dep = edit_file(workspace .. "/lib/dep/src/dep.cr")
  local main = edit_file(workspace .. "/src/main.cr")
  local stdlib = edit_file(tmp .. "/stdlib/dependency_first/uri.cr")
  assert(vim.wait(15000, function() return client(dep) and client(main) and client(stdlib) end))
  assert(#clients() == 1, "dependency-first restore started " .. #clients() .. " clients")
  assert(client(dep).config.root_dir == workspace and client(dep) == client(main) and client(dep) == client(stdlib))
end

local function check_installed_dependency()
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/installed"
  local main = open_file(workspace .. "/src/main.cr")
  local original = client()
  assert(original.config.root_dir == workspace .. "/src")
  write_shard(workspace)
  write_shard(workspace .. "/lib/dep", "dep")
  local dep = open_file(workspace .. "/lib/dep/src/dep.cr")
  api.nvim_set_current_buf(main)
  restart_at(original, workspace)
  assert(client(dep) == client(main), "restart split the installed dependency")
end

local function check_saveas_reload(command, reload)
  local target = tmp .. "/unmarked_" .. command .. "_" .. reload
  local original = save_as(tmp .. "/scratch", target .. "/main.cr")
  vim.cmd(reload)
  assert(vim.wait(5000, function() return client() == original end), reload .. " lost the original client")
  restart_at(original, target, command)
end

local function check_promoted_dependency(command, scenario)
  local repo = tmp .. "/" .. command .. "_" .. scenario
  local app = repo .. "/app"
  local file = app .. "/src/main.cr"
  local dependency = app .. "/lib/dep/src/dep.cr"
  local dep
  if scenario == "saved" then
    save_as(tmp .. "/scratch", file)
  else
    assert(shutdown(), "shutdown timed out")
    if scenario == "git" then
      vim.fn.mkdir(repo .. "/.git", "p")
    else
      dep = open_file(dependency)
    end
    open_file(file)
    assert(client().config.root_dir == (dep and vim.fs.dirname(dependency) or repo))
  end
  local main = api.nvim_get_current_buf()
  dep = dep or open_file(dependency)
  assert(client(dep) == client(main))
  write_shard(app)
  write_shard(app .. "/lib/dep", "dep")
  restart_at(client(), app, command)
  assert(client(main) == client(dep), command .. " split the promoted dependency")
end

local function check_external_restart()
  assert(shutdown(), "shutdown timed out")
  local src = tmp .. "/local_lib/src"
  local main = open_file(src .. "/main.cr")
  assert(client().config.root_dir == src)
  local helper = open_file(src .. "/lib/helper.cr")
  local uri = open_file(tmp .. "/stdlib/uri.cr")
  vim.cmd.bdelete(main)
  api.nvim_set_current_buf(helper)
  restart_at(client(), src)
  assert(client(uri).id == client().id)

  local app = tmp .. "/saved"
  local original = save_as(tmp .. "/scratch", app .. "/main.cr")
  local saved = api.nvim_get_current_buf()
  open_file(tmp .. "/stdlib/json.cr")
  restart_at(original, app)
  assert(client(saved).id == client().id)

  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/standalone"
  main = open_file(workspace .. "/src/main.cr")
  assert(client().config.root_dir == workspace .. "/src")
  local base64 = open_file(tmp .. "/stdlib/base64.cr")
  local sibling = open_file(workspace .. "/app.cr")
  vim.cmd.bdelete(main)
  api.nvim_set_current_buf(base64)
  restart_at(client(), workspace)
  api.nvim_set_current_buf(sibling)
  restart_at(client(), workspace)
  assert(client(base64).id == client().id)
  vim.cmd.bdelete(sibling)
  api.nvim_set_current_buf(base64)
  restart_at(client(), workspace)
end

local function check_managed_promotion(order)
  assert(shutdown(), "shutdown timed out")
  local suffix = table.concat(order or {})
  local workspace = tmp .. "/promote" .. suffix
  local main = open_file(workspace .. "/src/main.cr")
  local original = client()
  assert(original.config.root_dir == workspace .. "/src")
  local buffers = { main }
  local get_buffers = vim.lsp.get_buffers_by_client_id
  if order then
    buffers[2] = open_file(workspace .. "/lib/dep/src/dep.cr")
    buffers[3] = open_file(tmp .. "/stdlib/socket" .. suffix .. ".cr")
    write_shard(workspace .. "/lib/dep", "dep")
    vim.lsp.get_buffers_by_client_id = function(id)
      assert(id == original.id and #get_buffers(id) == 3)
      return vim.tbl_map(function(index) return buffers[index] end, order)
    end
  end
  write_shard(workspace)
  restart_at(original, workspace, "LspRestart")
  vim.lsp.get_buffers_by_client_id = get_buffers
  for _, buf in ipairs(buffers) do assert(client(buf).id == client().id) end
end

local function check_pair(main_file, helper, project_after_close)
  assert(shutdown(), "shutdown timed out")
  local main = open_file(main_file)
  local original = client()
  local dir = vim.fs.dirname(main_file)
  assert(original.config.root_dir == dir)
  open_file(helper)
  assert(client().id == original.id)
  if project_after_close then
    vim.cmd.bdelete(main)
    write_shard(project_after_close)
    restart_at(original, project_after_close)
  else
    restart_at(original, dir)
    assert(client(main).id == client().id)
  end
end

local function check_restart_roots()
  local getcwd = vim.fn.getcwd
  vim.fn.getcwd = function() return getcwd() .. "/." end
  local target = tmp .. "/normalized"
  local saved = save_as(tmp .. "/scratch", target .. "/main.cr", true)
  vim.fn.getcwd = getcwd
  restart_at(saved, target)

  local project = tmp .. "/save_project"
  write_shard(project)
  restart_at(save_as(tmp .. "/scratch", project .. "/src/main.cr"), project)

  local parent = tmp .. "/parent"
  restart_at(save_as(parent .. "/src", parent .. "/app.cr"), parent)

  local moved = tmp .. "/moved"
  local original = save_as(moved .. "/src", moved .. "/app.cr")
  write_shard(moved)
  restart_at(original, moved)

  local app = tmp .. "/abandoned/app"
  check_pair(tmp .. "/abandoned/scripts/run.cr", app .. "/src/main.cr", app)
  local module = tmp .. "/module"
  check_pair(module .. "/src/main.cr", module .. "/src/lib/helper.cr", module)
  local sibling = tmp .. "/sibling"
  check_pair(sibling .. "/src/main.cr", sibling .. "/spec/foo_spec.cr", sibling)
  local external = tmp .. "/external"
  check_pair(external .. "/src/main.cr", tmp .. "/stdlib/closed.cr", external)

  local workspace = tmp .. "/dependency"
  write_shard(workspace .. "/lib/dep", "dep")
  check_pair(workspace .. "/app.cr", workspace .. "/lib/dep/src/dep.cr")
  check_pair(tmp .. "/subdir/src/main.cr", tmp .. "/subdir/src/sub/helper.cr")
end

local function check_open_during_restart(command)
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/during_" .. command
  write_shard(workspace)
  write_shard(workspace .. "/lib/dep", "dep")
  local main = open_file(workspace .. "/src/main.cr")
  local original = client()
  vim.cmd(command)
  if command == "LspRestart" then vim.wait(100) end
  local stdlib = edit_file(tmp .. "/stdlib/during_" .. command .. ".cr")
  local dep = edit_file(workspace .. "/lib/dep/src/dep.cr")
  local attached = original.attached_buffers[dep] or original.attached_buffers[stdlib]
  for _, active in ipairs(clients()) do
    assert(active.config.root_dir == workspace, command .. " started a client at " .. active.config.root_dir)
  end
  assert(vim.wait(15000, function()
    return client(main) and client(main).id ~= original.id
  end), command .. " did not replace the client")
  local replacement = client(main)
  assert(not attached, command .. " attached a new buffer to the stopping client")
  assert(#clients() == 1 and replacement.config.root_dir == workspace, command .. " duplicated the server")
  assert(client(dep) == replacement and client(stdlib) == replacement, command .. " lost new buffers")
  if managed then
    local active = require("lspconfig.util").get_managed_clients()
    assert(#active == 1 and active[1] == replacement, command .. " lost management")
  end
end

local function check_new_project(command, keep_open)
  assert(shutdown(), "shutdown timed out")
  local dir = tmp .. "/" .. command .. (keep_open and "_split" or "_move")
  local project, workspace = dir .. "/projB", dir .. "/wsA"
  write_shard(project)
  local main = open_file(project .. "/src/b.cr")
  local original = client()
  local dep, stdlib
  if keep_open then
    write_shard(project .. "/lib/dep", "dep")
    dep = open_file(project .. "/lib/dep/src/dep.cr")
    stdlib = open_file(dir .. "/stdlib/uri.cr")
  end
  local standalone = open_file(workspace .. "/src/a.cr")
  assert(client(standalone) == original)
  local installed = open_file(workspace .. "/lib/dep/src/dep.cr")
  assert(client(installed) == original)
  api.nvim_set_current_buf(standalone)
  write_shard(workspace)
  write_shard(workspace .. "/lib/dep", "dep")
  if not keep_open then vim.cmd.bdelete(main) end
  vim.cmd(command)
  local added = edit_file(workspace .. "/lib/dep/src/new.cr")
  assert(vim.wait(15000, function()
    return client(standalone) and client(standalone) ~= original and (not keep_open or client(main))
  end), command .. " did not reattach the project buffers")
  local promoted = client(standalone)
  assert(promoted.config.root_dir == workspace, command .. " kept " .. promoted.config.root_dir)
  assert(client(installed) == promoted, command .. " split the new project's dependency")
  assert(client(added) == promoted, command .. " lost the new project's dependency")
  assert(#clients() == (keep_open and 2 or 1))
  if keep_open then
    local previous = client(main)
    assert(previous.config.root_dir == project and previous ~= original)
    assert(client(dep) == previous and client(stdlib) == previous)
    api.nvim_set_current_buf(stdlib)
    vim.cmd.MarmennillRestart()
    assert(vim.wait(15000, function() return client(main) and client(main) ~= previous end))
    assert(client(main).config.root_dir == project and client(dep) == client(main) and client(stdlib) == client(main))
    assert(#clients() == 2 and client(standalone) == promoted and client(added) == promoted)
  end
end

local function restart_split(command, main, project, other, target)
  local original = client(main)
  assert(client(other) == original and original.config.root_dir == project and #clients() == 1)
  vim.cmd(command)
  assert(vim.wait(15000, function()
    return client(main) and client(main) ~= original and client(other) and client(other) ~= original
  end), command .. " did not reattach both buffers")
  assert(client(main).config.root_dir == project, command .. " moved main to " .. client(main).config.root_dir)
  assert(client(other).config.root_dir == target, "expected " .. target .. ", got " .. client(other).config.root_dir)
  assert(#clients() == 2, command .. " started " .. #clients() .. " clients")
end

local function check_nested_restart(command, from_main)
  assert(shutdown(), "shutdown timed out")
  local dir = tmp .. "/" .. command .. (from_main and "_from_main" or "_from_sub")
  local repo = dir .. "/repo"
  local sub = repo .. "/packages/sub"
  write_shard(repo)
  write_shard(repo .. "/lib/dep", "dep")
  local main = open_file(repo .. "/src/main.cr")
  local dep = open_file(repo .. "/lib/dep/src/dep.cr")
  local stdlib = open_file(dir .. "/stdlib/http.cr")
  local nested = open_file(sub .. "/src/sub.cr")
  assert(client(dep) == client(main) and client(stdlib) == client(main))
  write_shard(sub, "sub")
  if from_main then api.nvim_set_current_buf(main) end
  restart_split(command, main, repo, nested, sub)
  assert(client(dep) == client(main) and client(stdlib) == client(main))
end

local function check_saveas_restart(command, from_template)
  assert(shutdown(), "shutdown timed out")
  local dir = tmp .. "/" .. command .. (from_template and "_template" or "_enew")
  local project, target = dir .. "/projA", dir .. "/projB"
  write_shard(project)
  write_shard(target)
  vim.fn.mkdir(target .. "/src", "p")
  local main = open_file(project .. "/src/a.cr")
  local saved = from_template and open_file(project .. "/src/template.cr") or new_crystal_buffer()
  assert(client(saved) == client(main))
  vim.cmd.saveas(vim.fn.fnameescape(target .. "/src/b.cr"))
  restart_split(command, main, project, saved, target)
end

local function check_abandoned_project(command, scenario)
  assert(shutdown(), "shutdown timed out")
  local dir = tmp .. "/" .. command .. "_" .. scenario
  local original, stdlib, target
  if scenario == "rename" then
    target = dir .. "/projB"
    write_shard(dir .. "/projA")
    write_shard(target)
    vim.fn.mkdir(target .. "/src", "p")
    local main = open_file(dir .. "/projA/src/a.cr")
    original = client()
    stdlib = open_file(dir .. "/stdlib/json.cr")
    api.nvim_set_current_buf(main)
    vim.cmd.saveas(vim.fn.fnameescape(target .. "/src/b.cr"))
  else
    local project = dir .. "/projB"
    target = scenario == "nested" and project .. "/src/wsA" or dir .. "/wsA"
    if scenario == "close" then write_shard(project) end
    local main = open_file(project .. "/src/b.cr")
    original = client()
    stdlib = open_file(dir .. "/stdlib/uri.cr")
    open_file(target .. "/src/a.cr")
    vim.cmd.bdelete(main)
    write_shard(target)
  end
  assert(client() == original and client(stdlib) == original and #clients() == 1)
  restart_at(original, target, command)
  assert(client(stdlib) == client(), command .. " lost stdlib")
end

local function check_standalone_save(command, immediate)
  local dir = tmp .. "/" .. command
  local source = dir .. (immediate and "/scratch" or "/projA")
  local target = dir .. (immediate and "/saved_fast" or "/my_script")
  if not immediate then write_shard(source) end
  restart_at(save_as(source, target .. "/main.cr", immediate), target, command)
end

local function check_saved_notes(command)
  assert(shutdown(), "shutdown timed out")
  local dir = tmp .. "/" .. command .. "_notes"
  local project = dir .. "/projA"
  write_shard(project)
  write_shard(project .. "/lib/dep", "dep")
  vim.fn.mkdir(dir .. "/notes", "p")
  local main = open_file(project .. "/src/a.cr")
  local dep = open_file(project .. "/lib/dep/src/dep.cr")
  local notes = new_crystal_buffer()
  assert(client(notes) == client(main) and client(dep) == client(main))
  vim.cmd.saveas(vim.fn.fnameescape(dir .. "/notes/notes.cr"))
  vim.cmd.bdelete(main)
  api.nvim_set_current_buf(dep)
  restart_at(client(dep), project, command)
  assert(client(notes) == client(dep))
end

local function check_restart_timing(scenario)
  assert(shutdown(), "shutdown timed out")
  local workspace = tmp .. "/" .. scenario
  local src = workspace .. "/src"
  local original
  if scenario == "queued" then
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
  write_shard(workspace)
  restart_at(original, workspace)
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
  check_dependency_first()
  check_installed_dependency()
  check_unnamed_root()
  if managed then
    check_lsp_start()
    check_lspconfig()
    check_managed_promotion()
    for _, order in ipairs({
      { 1, 2, 3 }, { 1, 3, 2 }, { 2, 1, 3 }, { 2, 3, 1 }, { 3, 1, 2 }, { 3, 2, 1 },
    }) do
      check_managed_promotion(order)
    end
    local project = tmp .. "/managed_save"
    write_shard(project)
    restart_at(save_as(tmp .. "/scratch", project .. "/src/main.cr"), project, "LspRestart")
  end
  check_external_restart()
  check_restart_roots()
  for _, command in ipairs(managed and { "MarmennillRestart", "LspRestart" } or { "MarmennillRestart" }) do
    check_promoted_dependency(command, "git")
    check_promoted_dependency(command, "saved")
    check_promoted_dependency(command, "dep_first")
    check_open_during_restart(command)
    check_new_project(command, false)
    check_new_project(command, true)
    check_nested_restart(command, false)
    check_nested_restart(command, true)
    check_saveas_restart(command, true)
    check_saveas_restart(command, false)
    check_abandoned_project(command, "close")
    check_abandoned_project(command, "nested")
    check_abandoned_project(command, "rename")
    check_standalone_save(command, false)
    check_standalone_save(command, true)
    check_saveas_reload(command, "edit")
    if managed then check_saveas_reload(command, "LspStart") end
    check_saved_notes(command)
  end
  for _, scenario in ipairs({ "initializing", "stopping", "rapid" }) do check_restart_timing(scenario) end
  if native then check_restart_timing("queued") end
end

local ok, err = xpcall(run, debug.traceback)
local stopped = shutdown()
vim.fn.delete(tmp, "rf")
assert(stopped, "shutdown timed out")
assert(ok, err)
vim.cmd("qa!")

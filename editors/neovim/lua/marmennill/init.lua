local M = {}
local api = vim.api
local name = "marmennill"
local markers = { ".marmennill.yml", "shard.yml", ".git" }
local projects = {}
local external_status = { state = "external" }
local scheduled_roots = {}
local restart = {}

local function dir_prefix(path)
  return vim.fs.normalize(path):gsub("/+$", "") .. "/"
end

local function project_root(path)
  local root = vim.fs.root(path, markers)
  return root and vim.fs.normalize(root)
end

local function owning_project(path)
  local project = project_root(path)
  if not project or not project:find("/lib/", 1, true) then return project end
  for dir in vim.fs.parents(project) do
    if vim.fs.basename(dir) == "lib" then
      local owner = vim.fs.dirname(dir)
      if project_root(owner) == owner then project = owner end
    end
  end
  return project
end

local function root_for(file, buf)
  local path = file and file ~= "" and vim.fs.normalize(file) or nil
  local clients = vim.lsp.get_clients({ name = name, _uninitialized = true })
  table.sort(clients, function(a, b) return a.id < b.id end)
  local alternate = vim.fn.bufnr("#")
  if alternate <= 0 or not api.nvim_buf_is_valid(alternate) then alternate = nil end
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local cwd_prefix = dir_prefix(cwd)
  local lib_root, lib_length = nil, 0
  local alternate_root, cwd_root, first_root

  local function consider(root, is_alternate)
    local prefix = dir_prefix(root)
    if path and #prefix > lib_length and vim.startswith(path, prefix .. "lib/") then
      lib_root, lib_length = root, #prefix
    end
    if is_alternate then alternate_root = alternate_root or root end
    if vim.startswith(cwd_prefix, prefix) then cwd_root = cwd_root or root end
    first_root = first_root or root
  end

  for _, client in ipairs(clients) do
    local root = client.config and client.config.root_dir
    local stopping = restart[client.id] or (client.is_stopped and client.is_stopped(client))
    if type(root) == "string" and root ~= "" and not stopping then
      if client.attached_buffers[buf] then return root end
      consider(root, client.attached_buffers[alternate])
    end
  end
  for _, pending in pairs(restart) do
    if pending.roots[buf] then return pending.roots[buf] end
    for target, root in pairs(pending.roots) do consider(root, target == alternate) end
  end
  for _, entry in ipairs(scheduled_roots) do
    if entry.buf == buf then return entry.root end
    consider(entry.root, entry.buf == alternate)
  end

  return lib_root or (path and owning_project(path)) or alternate_root or cwd_root or first_root
    or (path and vim.fs.dirname(path)) or owning_project(cwd) or cwd
end

local function buffer_root(buf)
  if buf == 0 then buf = api.nvim_get_current_buf() end
  return root_for(api.nvim_buf_get_name(buf), buf)
end

local function restart_roots(root, buffers)
  local workspace = owning_project(root) or root
  local prefix = dir_prefix(workspace)
  local lib = prefix .. "lib/"
  local roots = {}
  local preferred, saved, parent
  table.sort(buffers)
  for _, buf in ipairs(buffers) do
    local file = api.nvim_buf_is_loaded(buf) and vim.fs.normalize(api.nvim_buf_get_name(buf))
    if file and file ~= "" then
      local project = not vim.startswith(file, lib) and owning_project(file)
      local dir = vim.fs.dirname(file)
      if project then
        roots[buf] = project
        if project == workspace or not preferred then preferred = project end
      elseif vim.startswith(file, prefix) then
        preferred = workspace
      elseif vim.b[buf].marmennill_source_root == root then
        saved = saved or dir
      elseif dir == vim.fs.dirname(root) then
        parent = dir
      end
    end
  end
  local fallback = preferred or saved or parent or workspace
  for _, buf in ipairs(buffers) do roots[buf] = roots[buf] or fallback end
  return roots
end

local function prepare_restart(client, via_lspconfig)
  local root = client.config.root_dir
  restart[client.id] = {
    root = root,
    roots = restart_roots(root, vim.tbl_keys(client.attached_buffers)),
    via_lspconfig = via_lspconfig,
  }
end

local function command(opts, root, doctor)
  local cmd = vim.deepcopy(opts.cmd or { name, "--stdio" })
  local executable = vim.fn.exepath(cmd[1])
  if executable ~= "" then cmd[1] = executable end
  if doctor then cmd = { cmd[1], "--doctor", root } end

  local mode = opts.devbox or "auto"
  local auto = mode == "auto" and vim.uv.fs_stat(vim.fs.joinpath(root, "devbox.json"))
    and vim.fn.executable("crystal") == 0 and vim.fn.executable("devbox") == 1
  if mode == "always" or auto then
    return vim.list_extend({ "devbox", "run", "--" }, cmd)
  end
  return cmd
end

local function publish(client, buf)
  local file = vim.fs.normalize(api.nvim_buf_get_name(buf))
  local roots = projects[client.id] or {}
  local closest, fallback
  for root, status in pairs(roots) do
    fallback = fallback and external_status or status
    if (root == "" or vim.startswith(file, dir_prefix(root))) and (not closest or #root > #closest.root) then
      closest = status
    end
  end
  local root = client.config.root_dir
  vim.b[buf].marmennill_status = closest or (type(root) == "string" and roots[vim.fs.normalize(root)]) or fallback
end

local function on_status(err, status, ctx)
  local client = vim.lsp.get_client_by_id(ctx.client_id)
  if err or not status or not client then return end
  local roots = projects[client.id] or {}
  local root = status.root == "" and "" or vim.fs.normalize(status.root)
  local previous = roots[root]
  if previous and status.seq < previous.seq then return end
  roots[root] = status
  projects[client.id] = roots
  for buf in pairs(client.attached_buffers) do
    if api.nvim_buf_is_valid(buf) then publish(client, buf) end
  end
  vim.cmd.redrawstatus()
end

function M.status(buf)
  return vim.b[buf or 0].marmennill_status
end

function M.setup(opts)
  opts = opts or {}
  local native = vim.fn.has("nvim-0.11") == 1
  local group = api.nvim_create_augroup("Marmennill", { clear = true })
  local start
  local config = {
    name = name,
    filetypes = { "crystal" },
    init_options = { projectStatus = true, marmennill = opts.settings or vim.empty_dict() },
    handlers = { ["marmennill/projectStatus"] = on_status },
    on_attach = publish,
    on_exit = function(_, _, id)
      projects[id] = nil
      local pending = restart[id]
      if not pending then return end
      if pending.via_lspconfig then
        vim.defer_fn(function() restart[id] = nil end, 1000)
        return
      end
      local function reattach()
        if vim.lsp.get_client_by_id(id) then return vim.schedule(reattach) end
        restart[id] = nil
        for buf, root in pairs(pending.roots) do
          if api.nvim_buf_is_loaded(buf) then start(buf, root) end
        end
      end
      vim.schedule(reattach)
    end,
  }

  local function configure(client_config, root)
    client_config.cmd = command(opts, root)
    client_config.cmd_cwd = root
  end

  local function start_root(buf, target)
    local root = target or buffer_root(buf)
    local file = vim.fs.normalize(api.nvim_buf_get_name(buf))
    local owned = file == "" or vim.startswith(file, dir_prefix(root))
      or vim.b[buf].marmennill_source_root == root
    vim.b[buf].marmennill_source_root = owned and vim.fs.normalize(root) or nil
    if target then return root end
    for _, pending in pairs(restart) do
      if not pending.via_lspconfig and vim.tbl_contains(pending.roots, root) then
        pending.roots[buf] = root
        return
      end
    end
    return root
  end

  local manager
  start = function(buf, root)
    root = start_root(buf, root)
    if not root then return end
    if manager then
      manager:try_add_wrapper(buf, root)
      return root
    end
    local client_config = vim.deepcopy(config)
    client_config.root_dir = root
    configure(client_config, root)
    vim.lsp.start(client_config, { bufnr = buf })
  end

  api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(event)
      local client = vim.lsp.get_client_by_id(event.data.client_id)
      if client and client.name == name then vim.b[event.buf].marmennill_status = nil end
    end,
  })

  api.nvim_create_user_command("MarmennillStatus", function()
    local status = M.status()
    if not status then return vim.notify("Marmennill: waiting for project status") end
    if status.state == "external" then return vim.notify("Marmennill: external buffer (multiple projects)") end
    vim.notify(("Marmennill: %s (%d compiling, %d modified)"):format(
      status.state, status.activeCompiles, status.dirtyDocs))
  end, {})

  api.nvim_create_user_command("MarmennillDoctor", function()
    local root = buffer_root(0)
    vim.system(command(opts, root, true), { cwd = root, text = true }, vim.schedule_wrap(function(result)
      vim.notify((result.stdout or "") .. (result.stderr or ""),
        result.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
    end))
  end, {})

  local function restart_buffer(buf)
    if not api.nvim_buf_is_loaded(buf) then return end
    if #scheduled_roots > 0 then
      return vim.schedule(function() restart_buffer(buf) end)
    end
    for _, pending in pairs(restart) do
      if pending.roots[buf] then
        pending.roots = restart_roots(pending.root, vim.tbl_keys(pending.roots))
        return
      end
    end
    local clients = vim.lsp.get_clients({ name = name, bufnr = buf, _uninitialized = true })
    if #clients == 0 then return start(buf) end
    for _, client in ipairs(clients) do
      prepare_restart(client)
      if native then client:stop() else client.stop() end
    end
  end

  api.nvim_create_user_command("MarmennillRestart", function()
    if vim.bo.filetype ~= "crystal" then return vim.notify("Open a Crystal buffer first") end
    restart_buffer(api.nvim_get_current_buf())
  end, {})

  if native then
    config.root_dir = function(buf, on_dir)
      local root = start_root(buf)
      if not root then return end
      on_dir(root)
      scheduled_roots[#scheduled_roots + 1] = { buf = buf, root = root }
      vim.schedule(function() table.remove(scheduled_roots, 1) end)
    end
    config.cmd = function(dispatchers, client_config)
      local root = client_config and client_config.root_dir or buffer_root(0)
      return vim.lsp.rpc.start(command(opts, root), dispatchers, { cwd = root })
    end
    vim.lsp.config("marmennill", config)
    vim.lsp.enable("marmennill")
  elseif opts.lspconfig then
    local configs = require("lspconfig.configs")
    config.root_dir = root_for
    config.on_new_config = configure
    configs.marmennill = { default_config = config }
    require("lspconfig").marmennill.setup({ autostart = false, single_file_support = true })
    manager = configs.marmennill.manager
    function manager:add(root, single_file, buf, silent)
      root = vim.fs.normalize(root)
      local client = (self._clients[root] or {})[name]
      if client and not (client.is_stopped and client.is_stopped(client)) then
        return vim.lsp.buf_attach_client(buf, client.id)
      end
      local scoped = require("lspconfig.manager").new(self.config, self.make_config)
      scoped:add(root, single_file, buf, silent)
      local cache = scoped._clients[root]
      self._clients[root] = cache
      local created = cache and cache[name]
      if created then
        local stop = created.stop
        created.stop = function(...)
          cache[name] = nil
          if not restart[created.id] and select("#", ...) == 0 then
            prepare_restart(created, true)
          end
          return stop(...)
        end
      end
    end
    configs.marmennill.launch = function(buf)
      if not buf then
        local current = api.nvim_get_current_buf()
        local root = start(current)
        if not root then return end
        for _, other in ipairs(api.nvim_list_bufs()) do
          if other ~= current and api.nvim_buf_is_loaded(other) and vim.bo[other].filetype == "crystal"
            and buffer_root(other) == root then
            start(other, root)
          end
        end
        return
      end
      if api.nvim_buf_is_loaded(buf) then start(buf) end
      for id, pending in pairs(restart) do
        if pending.via_lspconfig then
          pending.roots[buf] = nil
          if not next(pending.roots) then restart[id] = nil end
        end
      end
    end
  end

  if not native then
    api.nvim_create_autocmd("FileType", {
      group = group, pattern = "crystal", callback = function(event) start(event.buf) end,
    })

    for _, buf in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "crystal" then start(buf) end
    end
  end
end

return M

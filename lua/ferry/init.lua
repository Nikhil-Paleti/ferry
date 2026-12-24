-- ferry: edit a repo on another machine from this Neovim. Files open under the same path they have
-- there; reading, saving, searching, version control and language servers all run there.
local M = {}

M.mounts = {} -- list of { host, root, link }

function M.setup(opts)
  require("ferry.config").set(opts)
end

--- The mount a path belongs to, or nil for a path on this computer.
function M.mount_of(path)
  if type(path) == "string" then
    for _, m in ipairs(M.mounts) do
      if path == m.root or path:sub(1, #m.root + 1) == m.root .. "/" then
        return m
      end
    end
  end
end

--- The VM's name for a path, or nil for a path on this computer.
function M.host(path)
  local m = M.mount_of(path)
  return m and m.host
end

local function pattern(path)
  return (path:gsub("[%*%?%[%]{},\\ ]", "\\%0"))
end

local hooked = {}
local function hook(link)
  if hooked[link] then
    return
  end
  hooked[link] = true
  local file = require("ferry.file")
  link:listen("changed", function(path, h, data)
    file.changed(link, path, h, data, link.now)
  end)
  link:listen("up", function()
    if link.was_down then
      link.was_down = false
      vim.notify("ferry: connected to " .. link.host .. " again")
    end
    file.resume(link)
    require("ferry.proc").learn(link)
    require("ferry.lsp").restart(link)
  end)
  link:listen("down", function(reason, was_up, fatal)
    require("ferry.lsp").lost(link)
    require("ferry.proc").lost(link)
    if was_up then
      link.was_down = true
      vim.notify(("ferry: lost the connection to %s (%s). Keep typing; saves go out when it is back."):format(link.host, reason), vim.log.levels.WARN)
    elseif fatal then
      vim.notify(("ferry: can't connect to %s: %s"):format(link.host, reason), vim.log.levels.ERROR)
    end
  end)
end

--- Lets plugins see the VM's files and run their programs there. Not before a VM's repo is open,
--- so it costs nothing for local work.
function M.tools()
  if not M.has_tools then
    M.has_tools = true
    require("ferry.fs").install()
    vim.uv.spawn = require("ferry.proc").spawn
    require("ferry.job").install()
    require("ferry.lsp").install()
    require("ferry.cwd").install()
  end
end

--- Makes `root` on `host` editable here.
function M.mount(host, root)
  local known = M.mount_of(root)
  if known and known.root == root then
    assert(known.host == host, ("ferry: %s is already open from %s"):format(root, known.host))
    return known
  end
  if not require("ferry.config").options.same_machine and vim.uv.fs_stat(root) then
    error(("ferry: %s also exists on this computer, so opening the VM's copy could mix them up"):format(root), 0)
  end
  local link = require("ferry.link").get(host)
  local m = { host = host, root = root, link = link }
  table.insert(M.mounts, m)
  hook(link)
  M.tools()
  require("ferry.fs").cache(link)
  link:connect()

  local file = require("ferry.file")
  local group = vim.api.nvim_create_augroup("ferry:" .. host .. ":" .. root, {})
  local pat = { pattern(root), pattern(root) .. "/*" }
  vim.api.nvim_create_autocmd("BufReadCmd", { group = group, pattern = pat, nested = true, callback = function(ev)
    vim.api.nvim_exec_autocmds("BufReadPre", { buffer = ev.buf, modeline = false })
    local what = file.open(ev.buf, link, root, ev.match)
    if what == "dir" then
      M.open_dir(ev.buf, ev.match)
    elseif what then
      vim.api.nvim_exec_autocmds(what == "new" and "BufNewFile" or "BufReadPost", { buffer = ev.buf })
    end
  end })
  vim.api.nvim_create_autocmd("BufWriteCmd", { group = group, pattern = pat, nested = true, callback = function(ev)
    file.write(ev.buf, link, ev.match, vim.v.cmdbang == 1)
  end })
  vim.api.nvim_create_autocmd("FileWriteCmd", { group = group, pattern = pat, nested = true, callback = function(ev)
    file.write(ev.buf, link, ev.match, vim.v.cmdbang == 1)
  end })
  vim.api.nvim_create_autocmd("FileAppendCmd", { group = group, pattern = pat, callback = function()
    error("ferry: :w >> doesn't work on the VM's files", 0)
  end })
  if not M.ready then
    M.ready = true
    file.setup(vim.api.nvim_create_augroup("ferry", {}))
  end
  return m
end

--- `:Ferry host path`: opens a repo, folder or file of the VM. The repo around it becomes editable.
function M.open(host, path)
  local link = require("ferry.link").get(host)
  require("ferry.fs").cache(link)
  local at, err, seq
  local give_up = vim.uv.now() + 30000
  repeat
    err = nil
    link:connect()
    link:request("locate", { path, true }, function(res, e, n)
      at, err, seq = res, e or "none", n
    end, true)
    vim.wait(math.max(0, give_up - vim.uv.now()), function()
      return err
    end, 5, true)
    if err == "offline" and not link.fatal then
      vim.wait(250) -- it may be back in a moment
    end
  until err ~= "offline" or link.fatal or vim.uv.now() > give_up
  if err == nil or err == "offline" then
    error(("ferry: can't connect to %s: %s"):format(host, link.reason or "no answer in time"), 0)
  elseif not at then
    error(("ferry: %s: %s"):format(path, err ~= "none" and err or "not found on " .. host), 0)
  end
  local m = M.mount(host, at.root)
  M.remember(host, at.root)
  if at.file and at.file.dirs then
    link:emit("listing", at.file.dirs)
  end
  if not at.dir then
    at.file.seq = seq
    require("ferry.file").ahead(at.path, at.file)
  end
  vim.api.nvim_set_current_dir(at.root)
  if not at.dir or at.path ~= at.root then
    vim.cmd.edit(vim.fn.fnameescape(at.path))
  end
  return m
end

-- The last repos opened, newest first, as { host, root }.
local function recent_file()
  return vim.fn.stdpath("state") .. "/ferry/recent.json"
end

function M.recent()
  local fd = io.open(recent_file(), "r")
  local ok, list = pcall(vim.json.decode, fd and fd:read("*a") or "[]")
  if fd then
    fd:close()
  end
  return ok and list or {}
end

function M.remember(host, root)
  local list = { { host, root } }
  for _, r in ipairs(M.recent()) do
    if #list < 20 and not (r[1] == host and r[2] == root) then
      list[#list + 1] = r
    end
  end
  vim.fn.mkdir(vim.fs.dirname(recent_file()), "p", 448)
  local fd = io.open(recent_file(), "w")
  if fd then
    fd:write(vim.json.encode(list))
    fd:close()
  end
end

--- `:Ferry` alone: a repo opened before, or a machine from the ssh config.
function M.pick()
  local items = {}
  for _, r in ipairs(M.recent()) do
    items[#items + 1] = { host = r[1], path = r[2], text = r[1] .. ":" .. r[2] }
  end
  for _, host in ipairs(require("ferry.hosts").list()) do
    items[#items + 1] = { host = host, text = host .. ": another folder ..." }
  end
  vim.ui.select(items, { prompt = "Open on a VM", format_item = function(i)
    return i.text
  end }, function(item)
    if item and item.path then
      M.open(item.host, item.path)
    elseif item then
      vim.ui.input({ prompt = "Folder on " .. item.host .. ": ", default = "~/" }, function(path)
        if path and path ~= "" then
          M.open(item.host, path)
        end
      end)
    end
  end)
end

function M.command(args)
  local first, second = args[1], args[2]
  if not first then
    return M.pick()
  elseif first == "diff" and not second then
    return require("ferry.file").diff()
  end
  local host, path = first:match("^([^/:]+):(.+)$")
  M.open(host or first, path or second or "~")
end

--- Completes machines, then the folders on the chosen one (once it is connected).
function M.complete(lead, line)
  local words = vim.split(line, "%s+", { trimempty = true })
  local n = #words - (lead ~= "" and 1 or 0)
  if n <= 1 then
    local list = require("ferry.hosts").list()
    list[#list + 1] = "diff"
    return vim.tbl_filter(function(h)
      return vim.startswith(h, lead)
    end, list)
  end
  local link = require("ferry.link").links[words[2]]
  if not link or link.state ~= "up" then
    return {}
  end
  local dir, name = lead:match("^(.*/)([^/]*)$")
  local at = link:call("locate", { dir or "~" }, 2000)
  local found = at and at.dir and link:call("ls", { at.path }, 2000)
  local out = {}
  for entry, info in pairs(found or {}) do
    if info[2] == "directory" and vim.startswith(entry, name or lead) then
      out[#out + 1] = (dir or "~/") .. entry .. "/"
    end
  end
  table.sort(out)
  return out
end

--- `:e folder`: the file tree when snacks.nvim is there, otherwise a plain list.
function M.open_dir(buf, path)
  vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
  if _G.Snacks and Snacks.explorer then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      Snacks.explorer.open({ cwd = path })
    end)
    return
  end
  local names = {}
  for name, kind in vim.fs.dir(path) do
    names[#names + 1] = kind == "directory" and name .. "/" or name
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, names)
  vim.bo[buf].modified, vim.bo[buf].modifiable = false, false
  vim.keymap.set("n", "<CR>", function()
    vim.cmd.edit(vim.fn.fnameescape(vim.fs.joinpath(path, (vim.api.nvim_get_current_line():gsub("/$", "")))))
  end, { buffer = buf, desc = "Open" })
end

return M

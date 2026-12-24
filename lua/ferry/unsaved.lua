-- Unsaved text, kept on this computer until the VM has it, and undo history that outlives Neovim.
-- Swap files can't do this job: they don't know which VM text the changes were made to.
local uv = vim.uv
local M = {}

local function options()
  return require("ferry.config").options
end

local function short(path)
  return vim.fn.fnamemodify(path, ":t")
end

local function warn(text)
  vim.notify("ferry: " .. text, vim.log.levels.WARN)
end

local function state_dir(name)
  local dir = vim.fn.stdpath("state") .. "/ferry/" .. name
  if not uv.fs_stat(dir) then
    vim.fn.mkdir(dir, "p", 448)
  end
  return dir
end

local function key(host, path)
  return vim.fn.sha256(host .. ":" .. path):sub(1, 32)
end

local function copy_name(s)
  return ("%s/%s-%d"):format(state_dir("unsaved"), key(s.link.host, s.path), uv.os_getpid())
end

--- Writes the copy now, if there is anything unsaved.
function M.keep(buf, s)
  if not s.bases or not options().recovery or not vim.api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modified then
    return
  end
  local started = uv.hrtime()
  local bo = vim.bo[buf]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local meta = vim.json.encode({
    host = s.link.host, path = s.path, bases = s.bases, pid = uv.os_getpid(), time = os.time(),
    fileformat = bo.fileformat, fileencoding = bo.fileencoding, bomb = bo.bomb, endofline = bo.endofline, binary = bo.binary,
  })
  local name = copy_name(s)
  local fd = uv.fs_open(name .. ".new", "w", 384)
  if fd then
    local all = meta .. "\n" .. table.concat(lines, "\n")
    local whole = uv.fs_write(fd, all, 0) == #all
    uv.fs_close(fd)
    if whole then
      uv.fs_rename(name .. ".new", name)
      s.copied = vim.api.nvim_buf_get_changedtick(buf)
    else
      uv.fs_unlink(name .. ".new") -- an older whole copy beats a new half one
    end
    fd = whole
  end
  if not fd and not s.copy_failed then
    s.copy_failed = true
    warn("can't keep a copy of your unsaved text on this computer. Is the disk full?")
  end
  s.copy_cost = (uv.hrtime() - started) / 1e6
end

function M.drop(s)
  if s.copied then
    uv.fs_unlink(copy_name(s))
    s.copied = nil
  end
end

--- Soon after a change, and at least every second and a half while typing. Rarer for huge files.
function M.soon(buf, s)
  if not options().recovery then
    return
  end
  local now = uv.now()
  s.dirty_since = s.dirty_since or now
  s.timer = s.timer or uv.new_timer()
  local slow = (s.copy_cost or 0) > 8
  local wait = slow and 4000 or math.max(20, math.min(300, 1500 - (now - s.dirty_since)))
  if slow and s.timer:is_active() then
    return
  end
  s.timer:start(wait, 0, vim.schedule_wrap(function()
    s.dirty_since = nil
    if s.closed or not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    if vim.bo[buf].modified then
      M.keep(buf, s)
    elseif not s.saving then
      M.drop(s) -- undone back to the saved text
      if s.under then
        s.bases, s.conflict, s.under = { s.under }, nil, nil
      end
    end
  end))
end

--- Text left behind by a Neovim that died: the newest.
function M.find(link, path)
  local dir, k = state_dir("unsaved"), key(link.host, path)
  local best
  for name in vim.fs.dir(dir) do
    local pid = name:match("^" .. k .. "%-(%d+)$")
    if pid and (tonumber(pid) == uv.os_getpid() or uv.kill(tonumber(pid), 0) ~= 0) then
      local fd = uv.fs_open(dir .. "/" .. name, "r", 0)
      local all = fd and uv.fs_read(fd, uv.fs_fstat(fd).size, 0) or ""
      if fd then
        uv.fs_close(fd)
      end
      local head, text = all:match("^([^\n]*)\n(.*)$")
      local ok, meta = pcall(vim.json.decode, head or "")
      if ok and meta.path == path and (not best or meta.time > best.meta.time) then
        best = { meta = meta, text = text, file = dir .. "/" .. name }
      end
    end
  end
  return best
end

function M.restore(buf, s, found)
  local meta = found.meta
  local lines = vim.split(found.text, "\n", { plain = true })
  if vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false)) then
    uv.fs_unlink(found.file)
    return
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for _, o in ipairs({ "fileformat", "fileencoding", "bomb", "endofline", "binary" }) do
    pcall(function()
      vim.bo[buf][o] = meta[o]
    end)
  end
  vim.bo[buf].modified = true
  if not vim.tbl_contains(meta.bases, s.bases[1]) then
    s.conflict = "changed"
  end
  s.under = s.bases[1]
  s.bases = meta.bases -- so a save is refused if the VM's file moved on since
  M.keep(buf, s)
  if s.copied then
    uv.fs_unlink(found.file)
  end
  warn(("unsaved text from %s is back in %s. Undo (u) shows the VM's version.%s"):format(
    os.date("%H:%M", meta.time), short(s.path), s.conflict and " The file also changed on the VM since." or ""))
end

-- Undo history that outlives Neovim, as 'undofile' does for local files.
local function undo_name(s)
  return state_dir("undo") .. "/" .. key(s.link.host, s.path)
end

--- `what` is "r" to read the history, "w" to write it.
function M.undo(buf, s, what)
  if vim.bo[buf].undofile then
    pcall(vim.api.nvim_buf_call, buf, function()
      vim.cmd(("silent! noautocmd %sundo%s %s"):format(what, what == "w" and "!" or "", vim.fn.fnameescape(undo_name(s))))
    end)
  end
end

return M

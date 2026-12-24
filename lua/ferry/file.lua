-- Opening files that live on the VM.
local uv = vim.uv
local M = {}

---@class ferry.File
---@field link table
---@field path string
---@field unread? string why it could not be read
local files = {} ---@type table<integer, ferry.File>
M.files = files

local function options()
  return require("ferry.config").options
end

local function warn(text)
  vim.notify("ferry: " .. text, vim.log.levels.WARN)
end

-- Text in and out -----------------------------------------------------------------------------
-- Neovim's own reader and writer do the work, through a private temp file, so encodings, line
-- endings, byte order marks and a missing last newline come out as they would for a local file.

local function temp_file(data)
  local tmp = vim.fn.tempname()
  local fd = assert(uv.fs_open(tmp, "wx", 384))
  local at = 0
  while at < #data do
    at = at + assert(uv.fs_write(fd, at == 0 and data or data:sub(at + 1), at))
  end
  uv.fs_close(fd)
  return tmp
end

--- Puts `data` in the empty current buffer.
local function fill(data)
  local tmp = temp_file(data)
  local ok, err = pcall(vim.cmd, "silent noautocmd keepalt lockmarks 0read ++edit " .. vim.fn.fnameescape(tmp))
  uv.fs_unlink(tmp)
  if not ok then
    error(err, 0)
  end
  if data ~= "" then
    vim.cmd("silent noautocmd lockmarks keepjumps $delete _")
  end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
end

-- Opening -------------------------------------------------------------------------------------

--- Loads `path` from the VM into the current buffer. Runs inside BufReadCmd, so it waits.
function M.open(buf, link, root, path)
  local s = { link = link, path = path }
  local bo = vim.bo[buf]
  bo.swapfile = false -- it would not know which VM text it belongs to
  bo.buftype = ""
  if link.state ~= "up" then
    link:connect()
    link:wait_up(options().read_ms)
  end
  local res, err = link:call("read", { path, root }, options().read_ms)
  if not res then
    -- Leave no empty buffer that could be saved over the real file.
    files[buf] = s
    s.unread = err
    bo.modified = false
    bo.modifiable = false
    warn(("could not open %s: %s"):format(path, err))
    return false
  end
  if res.dirs then
    link:emit("listing", res.dirs)
  end
  if res.dir then
    files[buf] = nil
    return "dir"
  end
  files[buf] = s
  bo.modifiable = true
  local levels = vim.bo[buf].undolevels
  bo.undolevels = -1
  if vim.api.nvim_buf_line_count(buf) > 1 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  end
  local ok, ferr = pcall(fill, res.data or "")
  bo.undolevels = levels
  bo.modified = false
  if not ok then
    s.unread = ferr
    bo.modifiable = false
    warn(("could not show %s: %s"):format(path, ferr))
    return false
  end
  bo.readonly = res.ro == true
  return res.data and "read" or "new"
end

return M

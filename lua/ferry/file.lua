-- Opening and saving files that live on the VM.
--
-- The rules every change here has to keep:
--   1. A save never replaces text on the VM that this Neovim hasn't seen.
--   2. A buffer counts as saved only when the VM has exactly its text.
--   3. Unsaved text is always on this computer too, until it is saved or thrown away on purpose.
local disk = require("ferry.disk")
local unsaved = require("ferry.unsaved")
local uv = vim.uv
local M = {}

---@class ferry.File
---@field link table
---@field path string
---@field bases? string[] hashes of the VM's text we may replace; nil = never loaded, so never save
---@field saving? table { data, force, tick, done, res, err, offline }
---@field next? table a save asked for while one was under way
---@field under? string hash of the VM's text below unsaved text that was brought back
local files = {} ---@type table<integer, ferry.File>
M.files = files

local function options()
  return require("ferry.config").options
end

local function say(text, hl, keep)
  vim.api.nvim_echo({ { text, hl } }, keep or false, {})
end

local function warn(text)
  vim.notify("ferry: " .. text, vim.log.levels.WARN)
end

local function hash(data)
  return vim.fn.sha256(vim.base64.encode(data))
end

local function short(path)
  return vim.fn.fnamemodify(path, ":t")
end

-- Text in and out -----------------------------------------------------------------------------
-- Neovim's own reader and writer do the work, through a private temp file, so encodings, line
-- endings, byte order marks and a missing last newline come out as they would for a local file.

--- Puts `data` in the empty current buffer.
local function fill(data)
  local tmp = disk.temp(data)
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

--- The bytes Neovim would write for `buf`. Without `force`, text its encoding can't hold is an error.
local function bytes(buf, force, line1, line2)
  local fenc = vim.bo[buf].fileencoding
  if not force and fenc ~= "" and not fenc:find("^utf") and not fenc:find("^ucs") then
    -- Neovim would write a "?" for each of them and go on.
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if text:find("[\128-\255]") and vim.iconv(vim.iconv(text, "utf-8", fenc) or "", fenc, "utf-8") ~= text then
      return nil, ("it has characters that %s can't hold. Use :set fileencoding=utf-8, or :w! to lose them"):format(fenc)
    end
  end
  local tmp = vim.fn.tempname()
  local range = line1 and ("%d,%d"):format(line1, line2) or ""
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd(("silent noautocmd keepalt lockmarks %swrite%s %s"):format(range, force and "!" or "", vim.fn.fnameescape(tmp)))
  end)
  local data, rerr
  if ok then
    data, rerr = disk.read(tmp)
  end
  uv.fs_unlink(tmp)
  if not data then
    return nil, (tostring(rerr or err):gsub("^.-(E%d+:)", "%1"))
  end
  return data
end

-- True while the command being run also closes the window or Neovim. Then :w has to wait for the
-- VM's answer, because Neovim decides right after the write whether it may close.
local quitting = false
local quit_commands = { wq = true, wqall = true, xit = true, exit = true, xall = true }
local function plan_to_quit()
  quitting = true
  vim.schedule(function()
    quitting = false
  end)
end

-- :wq from a mapping leaves no trace but this flag of Neovim's own.
local ffi_ok, ffi = pcall(require, "ffi")
if ffi_ok then
  ffi_ok = pcall(function()
    ffi.cdef("extern bool exiting;")
    return ffi.C.exiting
  end)
end
local function is_quitting()
  return quitting or (ffi_ok and ffi.C.exiting)
end

-- Opening -------------------------------------------------------------------------------------

local function forget(buf)
  local s = files[buf]
  if not s then
    return
  end
  files[buf], s.closed = nil, true
  if s.timer then
    s.timer:close()
  end
  if not s.saving then
    unsaved.drop(s) -- else settle() decides
  end
  s.link:send("untrack", s.path)
end

local function attach(buf)
  if vim.fn.maparg("ZZ", "n") == "" then
    vim.keymap.set("n", "ZZ", function()
      plan_to_quit()
      vim.cmd("xit")
    end, { buffer = buf, desc = "Save and close" })
  end
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if not files[buf] then
        return true
      end
      if not files[buf].filling then
        unsaved.soon(buf, files[buf])
      end
    end,
    on_detach = function()
      vim.schedule(function()
        if files[buf] and not vim.api.nvim_buf_is_loaded(buf) then
          forget(buf)
        end
      end)
    end,
  })
end

local ahead = {} -- path -> the VM's answer, for a file that is about to be opened

--- Fetches a few files that are probably opened next, so opening one doesn't wait again.
function M.prefetch(link, paths, fn)
  local left = #paths
  for _, path in ipairs(paths) do
    link:request("read", { path, require("ferry").mount_of(path).root, true }, function(res, _, seq)
      if res then
        res.seq = seq
      end
      ahead[path] = res
      left = left - 1
      if left == 0 then
        vim.schedule(function()
          fn(ahead)
        end)
      end
    end)
  end
  vim.defer_fn(function()
    for _, path in ipairs(paths) do
      if ahead[path] then
        ahead[path] = nil
        link:send("untrack", path)
      end
    end
  end, 5000)
end

--- `path` is opened next, and this is its text.
function M.ahead(path, res)
  ahead[path] = res
end

--- Loads `path` from the VM into the current buffer. Runs inside BufReadCmd, so it waits.
function M.open(buf, link, root, path)
  local old = files[buf]
  if old and old.saving and not old.saving.done then
    -- :e right after :w: let the save finish, or this would read the text it replaces.
    M.wait({ buf })
  end
  local s = { link = link, path = path }
  local bo = vim.bo[buf]
  bo.swapfile = false -- our own copy does this job, and knows which VM text it belongs to
  bo.buftype = ""
  if link.state ~= "up" then
    link:connect()
    link:wait_up(options().read_ms)
  end
  local res, err, seq = ahead[path], nil, (ahead[path] or {}).seq
  ahead[path] = nil
  if not res or link.state ~= "up" then
    res, err, seq = link:call("read", { path, root, true }, options().read_ms)
  end
  if not res then
    -- Leave no empty buffer that could be saved over the real file.
    if old then
      files[buf] = nil
    end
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
  if old then
    old.closed = true
    if old.timer then
      old.timer:close()
    end
    unsaved.drop(old)
  end
  files[buf] = s
  s.filling = true
  bo.modifiable = true
  local levels = vim.bo[buf].undolevels
  bo.undolevels = -1
  if vim.api.nvim_buf_line_count(buf) > 1 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  end
  local ok, ferr = pcall(fill, res.data or "")
  bo.undolevels = levels
  bo.modified = false
  s.filling = nil
  if not ok then
    s.unread = ferr
    bo.modifiable = false
    warn(("could not show %s: %s"):format(path, ferr))
    return false
  end
  s.bases, s.seq = { res.hash }, seq
  bo.readonly = res.ro == true
  attach(buf)
  unsaved.undo(buf, s, "r")
  local found = options().recovery and unsaved.find(link, path)
  if found then
    unsaved.restore(buf, s, found)
  end
  return res.data and "read" or "new"
end

--- Shows a file of the VM to read only, for files outside the opened repo.
function M.show(buf, link, path)
  local res, err = link:call("read", { path }, options().read_ms)
  local bo = vim.bo[buf]
  bo.swapfile = false
  bo.modifiable = true
  bo.buftype = "nowrite" -- before the filetype, or Neovim starts a server here for it
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  if not res or not res.data then
    warn(("could not open %s: %s"):format(path, err or "not a file"))
  else
    vim.api.nvim_buf_call(buf, function()
      fill(res.data)
    end)
    bo.filetype = vim.filetype.match({ filename = path, buf = buf }) or ""
  end
  bo.modified = false
  bo.modifiable = false
end

-- Saving --------------------------------------------------------------------------------------

local function send_save(buf, s)
  local job = s.saving
  job.offline = nil
  s.link:request("save", { s.path, job.data, s.bases, job.force or nil }, function(res, err, seq)
    if s.saving ~= job then
      return
    end
    if err == "offline" then
      job.offline = true
    else
      job.done, job.res, job.err, job.seq = true, res, err, seq
    end
    vim.schedule(function()
      M.settle(buf, s)
    end)
  end)
end

--- Starts a save and returns at once. Typing goes on; the buffer stays modified until the VM has it.
function M.save(buf, force)
  local s = files[buf]
  if not s or not s.bases then
    error("ferry: this file was never loaded from the VM, so it can't be saved. Try :e", 0)
  end
  if s.saving and s.saving.done then
    M.settle(buf, s) -- the answer is here but not acted on yet: it has the new hash
  end
  local data, err = bytes(buf, force)
  if not data then
    error("ferry: not saved: " .. err, 0)
  end
  local job = { data = data, force = force, tick = vim.api.nvim_buf_get_changedtick(buf) }
  if s.saving and not s.saving.offline then
    s.next = job -- the text as it is now, not as it will be when its turn comes
    return
  end
  if s.saving then
    -- The earlier try may have reached the VM before the connection broke, so its text is ours too.
    table.insert(s.bases, hash(s.saving.data))
    s.next = nil
  end
  s.saving = job
  unsaved.keep(buf, s)
  send_save(buf, s)
end

--- Marks the buffer as saved. Through :write, because only that makes undoing back past this point
--- count as a change again.
local function mark_saved(buf, s)
  s.marking = true
  pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("silent keepalt keepjumps lockmarks write!")
  end)
  s.marking = nil
  vim.bo[buf].modified = false
end

--- Acts on the VM's answer. Safe to call twice.
function M.settle(buf, s)
  local job = s.saving
  if not job then
    return
  end
  local here = files[buf] == s and vim.api.nvim_buf_is_loaded(buf)
  if job.offline then
    if not job.told then
      job.told = true
      warn(("%s is not saved yet: no connection. It will be saved as soon as it is back."):format(short(s.path)))
    end
    return
  end
  if not job.done then
    return
  end
  s.saving = nil
  local next_job = s.next
  s.next = nil
  local function go_on()
    s.saving = next_job
    send_save(buf, s)
  end
  if job.err then
    warn(("%s is NOT saved: %s"):format(short(s.path), job.err))
    return
  end
  if job.res.conflict then
    s.conflict = job.res.conflict
    if next_job and next_job.force then
      return go_on() -- :w! was the answer to this already
    end
    warn(("%s is NOT saved: it was %s on the VM. Your text is kept.\n:Ferry diff compares, :w! keeps yours, :e! takes the VM's."):format(
      short(s.path), s.conflict == "gone" and "deleted" or "changed"))
    return
  end
  s.bases, s.conflict, s.under, s.seq = { job.res.hash }, nil, nil, job.seq
  require("ferry.fs").forget(s, s.path)
  if job.res.copy then
    warn("the VM's text you replaced is kept there in " .. job.res.copy)
  end
  if here then
    if vim.api.nvim_buf_get_changedtick(buf) == job.tick then
      mark_saved(buf, s)
      unsaved.drop(s)
      unsaved.undo(buf, s, "w")
      say(('"%s" %dL, %dB saved'):format(vim.fn.fnamemodify(s.path, ":~:."), vim.api.nvim_buf_line_count(buf), job.res.size))
    else
      -- Changed since, also when that was an undo to the text before this save.
      mark_saved(buf, s)
      vim.bo[buf].modified = true
      unsaved.keep(buf, s)
    end
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
    if s.external then
      local e = s.external
      s.external = nil
      M.changed(s.link, s.path, e[1], e[2], e[3])
    end
  end
  if next_job then
    go_on()
  elseif not here then
    unsaved.drop(s)
  end
end

--- Waits for saves under way, up to the read limit. Ctrl-C stops waiting; nothing is lost.
function M.wait(bufs)
  local function busy()
    for _, b in ipairs(bufs) do
      local s = files[b]
      if s and s.saving and not s.saving.done and not s.saving.offline then
        return true
      end
    end
    return false
  end
  for _ = 1, 3 do -- a save can have one more queued behind it
    if not busy() then
      break
    end
    say("Saving to the VM ...")
    vim.cmd.redraw()
    if not vim.wait(options().read_ms, function()
      return not busy()
    end, 5, true) then
      break
    end
    for _, b in ipairs(bufs) do
      if files[b] then
        M.settle(b, files[b])
      end
    end
  end
end

--- :w. `target` can be another file (:w other, :saveas) and the range less than the whole buffer.
function M.write(buf, link, target, bang)
  local s = files[buf]
  if s and s.marking then
    vim.bo[buf].modified = false
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local line1, line2 = vim.api.nvim_buf_get_mark(buf, "[")[1], vim.api.nvim_buf_get_mark(buf, "]")[1]
  local whole = line1 <= 1 and line2 >= vim.api.nvim_buf_line_count(buf)
  if target == name and whole then
    if not s or s.path ~= name then
      -- A new name for the buffer: it must not exist on the VM yet, unless forced.
      if s then
        forget(buf)
      end
      s = { link = link, path = name, bases = { "" } }
      files[buf] = s
      attach(buf)
      link:request("read", { name, nil, true }, function() end)
    end
    vim.api.nvim_exec_autocmds("BufWritePre", { buffer = buf, modeline = false })
    M.save(buf, bang)
    if is_quitting() then
      M.wait({ buf })
    end
    return
  end
  local data, err = bytes(buf, bang, line1, line2)
  if not data then
    error("ferry: not saved: " .. err, 0)
  end
  local res
  res, err = link:call("save", { target, data, { "" }, bang or nil }, options().read_ms)
  if not res then
    error("ferry: not saved: " .. err, 0)
  elseif res.conflict then
    error("ferry: not saved: " .. target .. " exists on the VM (add ! to replace it)", 0)
  end
  say(('"%s" %dB saved'):format(target, res.size))
end

-- Changes made on the VM ----------------------------------------------------------------------

local function find(link, path)
  for buf, s in pairs(files) do
    if s.link == link and s.path == path then
      return buf, s
    end
  end
end

--- Changes only the lines that differ, so the cursor, marks and folds stay put. One undo step.
local function reload(buf, s, data, h)
  local scratch = vim.api.nvim_create_buf(false, true)
  local ok = pcall(vim.api.nvim_buf_call, scratch, function()
    vim.bo.undolevels = -1
    fill(data)
  end)
  if ok then
    local new = vim.api.nvim_buf_get_lines(scratch, 0, -1, false)
    local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", { result_type = "indices" })
    s.filling = true
    for i = #hunks, 1, -1 do
      local a, an, b, bn = unpack(hunks[i])
      local from = an == 0 and a or a - 1
      vim.api.nvim_buf_set_lines(buf, from, from + an, false, vim.list_slice(new, b, b + bn - 1))
    end
    s.filling = nil
    for _, o in ipairs({ "fileformat", "fileencoding", "bomb", "endofline" }) do
      if vim.bo[buf][o] ~= vim.bo[scratch][o] then
        vim.bo[buf][o] = vim.bo[scratch][o]
      end
    end
    s.bases, s.conflict = { h }, nil
    mark_saved(buf, s)
    vim.api.nvim_exec_autocmds("FileChangedShellPost", { buffer = buf, modeline = false })
  end
  vim.api.nvim_buf_delete(scratch, { force = true })
end

--- The VM says `path` now has the text with hash `h` ("" = deleted).
function M.changed(link, path, h, data, seq)
  if ahead[path] and (seq or 0) > (ahead[path].seq or 0) then
    ahead[path] = nil
  end
  local buf, s = find(link, path)
  if s and seq and seq < (s.seq or 0) then
    return -- from before the text we have was read or saved, and told only now
  end
  if not buf or not s.bases or vim.tbl_contains(s.bases, h) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  if s.saving then
    s.external = { h, data, seq } -- decide once the save under way has its answer
    return
  end
  if h == "" then
    s.conflict = "gone"
    warn(short(path) .. " was deleted on the VM. Its text is still here; :w! puts it back.")
  elseif vim.bo[buf].modified then
    if s.conflict ~= "changed" then
      s.conflict = "changed"
      warn(("%s changed on the VM and here. Your text is kept.\n:Ferry diff compares, :w! keeps yours, :e! takes the VM's."):format(short(path)))
    end
  elseif data and data ~= vim.NIL then
    reload(buf, s, data, h)
  else
    link:request("read", { path }, function(res, _, n)
      if res and res.data then
        vim.schedule(function()
          if files[buf] == s and not vim.bo[buf].modified and not s.saving then
            reload(buf, s, res.data, res.hash)
            s.seq = n
          end
        end)
      end
    end)
  end
end

--- After a reconnect: send what is waiting, then ask what changed while we were away.
function M.resume(link)
  local track = {}
  for buf, s in pairs(files) do
    if s.link == link then
      if s.saving and s.saving.offline then
        send_save(buf, s)
      end
      if s.bases then
        track[s.path] = s.bases[1]
      elseif s.unread and vim.api.nvim_buf_is_loaded(buf) then
        vim.api.nvim_buf_call(buf, function()
          vim.cmd("silent! edit!")
        end)
      end
    end
  end
  if next(track) then
    link:send("track", track)
  end
end

--- Shows the VM's version beside the buffer.
function M.diff()
  local buf = vim.api.nvim_get_current_buf()
  local s = files[buf]
  if not s then
    return warn("this file isn't on a VM")
  end
  local res, err = s.link:call("read", { s.path })
  if not res then
    return warn(err)
  end
  local ft = vim.bo[buf].filetype
  vim.cmd("diffthis")
  vim.cmd("leftabove vertical new")
  fill(res.data or "")
  vim.bo.buftype, vim.bo.bufhidden, vim.bo.swapfile, vim.bo.filetype, vim.bo.modifiable = "nofile", "wipe", false, ft, false
  vim.api.nvim_buf_set_name(0, ("ferry-diff://%s%s"):format(s.link.host, s.path))
  vim.cmd("diffthis")
  vim.cmd("wincmd p")
end

function M.setup(group)
  vim.api.nvim_create_autocmd("CmdlineLeave", { group = group, pattern = ":", callback = function()
    local ok, cmd = pcall(vim.api.nvim_parse_cmd, vim.fn.getcmdline(), {})
    if ok and quit_commands[cmd.cmd] then
      plan_to_quit()
    end
  end })
  vim.api.nvim_create_autocmd("QuitPre", { group = group, callback = function()
    M.wait(vim.tbl_keys(files))
  end })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
    for buf, s in pairs(files) do
      if vim.v.dying > 0 then
        unsaved.keep(buf, s) -- the window or the machine is going away
      elseif not s.saving then
        unsaved.drop(s) -- :q! means it
      end
    end
  end })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(ev)
    forget(ev.buf)
  end })
end

return M

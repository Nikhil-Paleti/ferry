local uv = vim.uv
local T = { failed = 0, passed = 0 }
local tests = vim.env.FERRY_TESTS
-- The "VM" is this computer, so the tests touch its files with functions ferry hasn't replaced.
local open, mkdir, rename = io.open, vim.fn.mkdir, uv.fs_rename
vim.opt.rtp:prepend(vim.fs.dirname(tests))
T.dir = uv.fs_realpath(vim.fs.dirname(vim.env.XDG_STATE_HOME)) .. "/vm" -- run.sh makes this folder and removes it
vim.fn.mkdir(T.dir .. "/repo/.git", "p")
T.root = T.dir .. "/repo"
T.control = T.dir .. "/control"
vim.env.FERRY_CONTROL = T.control
require("ferry").setup({ ssh = tests .. "/ssh", same_machine = true, stall_ms = 1500 })
vim.api.nvim_echo = function() end
T.notes = {}
vim.notify = function(m)
  T.notes[#T.notes + 1] = m
end
function T.put(name, text)
  local path = name:sub(1, 1) == "/" and name or T.root .. "/" .. name
  mkdir(vim.fs.dirname(path), "p")
  local f = assert(open(path, "wb"))
  f:write(text)
  f:close()
  return path
end
function T.get(path)
  local f = open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end
T.rename = rename
function T.wait(fn, ms)
  return (vim.wait(ms or 5000, fn, 5))
end
function T.sleep(ms)
  vim.wait(ms, function() return false end, 5)
end
function T.mode(s)
  if s then
    T.put(T.control, s)
  else
    os.remove(T.control)
  end
end
function T.eq(got, want, what)
  if not vim.deep_equal(got, want) then
    error(("%s\n    got:  %s\n    want: %s"):format(what or "", vim.inspect(got):sub(1, 300), vim.inspect(want):sub(1, 300)), 2)
  end
end
function T.ok(v, what)
  if not v then
    error((what or "failed") .. "\n    notes: " .. vim.inspect(T.notes):sub(-600), 2)
  end
end
function T.said(text)
  for _, n in ipairs(T.notes) do
    if n:find(text, 1, true) then
      return true
    end
  end
  return false
end
function T.link()
  return require("ferry").mounts[1].link
end
function T.mount()
  local m = require("ferry").mount("vm", T.root)
  T.ok(m.link:wait_up(8000), "connect: " .. tostring(m.link.reason))
  return m
end
function T.edit(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end
function T.set(buf, a, b, lines)
  vim.api.nvim_buf_set_lines(buf, a, b, false, lines)
end
function T.saved(buf, ms)
  return T.wait(function() return not vim.bo[buf].modified end, ms)
end
function T.temps()
  local n = {}
  for _, name in ipairs(vim.fn.glob(T.root .. "/**/.ferry-*", true, true)) do
    n[#n + 1] = name
  end
  for _, name in ipairs(vim.fn.glob(T.root .. "/.git/.ferry-*", true, true)) do
    n[#n + 1] = name
  end
  return n
end
function T.test(name, fn)
  if vim.env.ONLY and not name:find(vim.env.ONLY, 1, true) then
    return
  end
  T.notes = {}
  T.mode(nil)
  local ok, err = xpcall(fn, function(e)
    return type(e) == "string" and e .. (vim.env.TRACE and debug.traceback("", 2) or "") or vim.inspect(e)
  end)
  if not T.keep then
    pcall(vim.cmd, "silent! %bwipeout!")
  end
  if ok then
    T.passed = T.passed + 1
    io.stdout:write("ok   " .. name .. "\n")
  else
    T.failed = T.failed + 1
    io.stdout:write("FAIL " .. name .. "\n    " .. err .. "\n")
  end
end
function T.finish()
  for _, link in pairs(require("ferry.link").links) do
    link:close()
  end
  io.stdout:write(("%d passed, %d failed\n"):format(T.passed, T.failed))
  io.stdout:flush()
  vim.cmd("cquit " .. (T.failed > 0 and 1 or 0))
end
return T

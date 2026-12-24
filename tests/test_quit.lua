local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
-- Real Neovims, driven from outside, so they can be quit and killed.
local function start(...)
  local ch = vim.fn.jobstart({ "nvim", "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-c",
    "lua vim.o.hidden = true; vim.o.undofile = true; vim.opt.rtp:prepend(vim.fs.dirname(vim.env.FERRY_TESTS)); notes = {}; vim.notify = function(m) notes[#notes+1] = m end;"
      .. "require('ferry').setup({ ssh = vim.env.FERRY_TESTS .. '/ssh', same_machine = true, stall_ms = 1500, read_ms = 3000 });"
      .. ("assert(require('ferry').mount('vm', %q).link:wait_up(8000))"):format(T.root),
  }, { rpc = true, on_exit = function(_, c) T.exit = c end })
  T.exit = nil
  T.eq(vim.rpcrequest(ch, "nvim_eval", "1"), 1)
  return {
    lua = function(code, ...) return vim.rpcrequest(ch, "nvim_exec_lua", code, { ... }) end,
    keys = function(k) vim.rpcnotify(ch, "nvim_input", k) end,
    pid = vim.fn.jobpid(ch),
    ch = ch,
  }
end
local function gone(ms)
  return T.wait(function() return T.exit ~= nil end, ms)
end
local function stop(n)
  if T.exit == nil then
    vim.fn.jobstop(n.ch)
    gone()
  end
end

for _, how in ipairs({ ":wq<CR>", "ZZ", ":w<CR>:q<CR>", ":wqa<CR>", ":x<CR>", "<Cmd>wq<CR>" }) do
  T.test("saves before it quits: " .. how, function()
    local p = T.put("quit.txt", "one\n")
    local n = start()
    n.lua("vim.cmd.edit(...)", p)
    n.keys("cctwo<Esc>" .. how)
    T.ok(gone(), "quits")
    T.eq(T.get(p), "two\n")
  end)
end

T.test(":wq in a split closes only that window", function()
  local p = T.put("split.txt", "one\n")
  local n = start()
  n.lua("vim.cmd.edit(...) vim.cmd('new') vim.cmd('wincmd p')", p)
  n.keys("cctwo<Esc>:wq<CR>")
  T.ok(T.wait(function() return n.lua("return #vim.api.nvim_list_wins()") == 1 end), "window closed")
  T.eq(T.get(p), "two\n")
  stop(n)
end)

T.test("doesn't quit when the save was refused", function()
  local p = T.put("refused.txt", "one\n")
  local n = start()
  n.lua("vim.cmd.edit(...)", p)
  n.keys("ccmine<Esc>")
  n.lua("return 1")
  T.put(p, "theirs\n")
  n.keys(":wq<CR>")
  T.sleep(500)
  T.eq(T.exit, nil, "still running")
  T.eq(T.get(p), "theirs\n")
  T.eq(n.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "mine" })
  stop(n)
end)

T.test("doesn't quit with a save that can't get out", function()
  local p = T.put("stuck.txt", "one\n")
  local n = start()
  n.lua("vim.cmd.edit(...)", p)
  T.mode("hang")
  n.keys("ccmine<Esc>:wq<CR>")
  T.sleep(4000)
  T.eq(T.exit, nil, "still running")
  T.mode(nil)
  T.ok(T.wait(function() return T.get(p) == "mine\n" end, 12000), "saved once the network is back")
  stop(n)
end)

local function killed(signal, changed)
  local p = T.put("crash.txt", "one\ntwo\n")
  local n = start()
  n.lua("vim.cmd.edit(...)", p)
  n.keys("ccunsaved work<Esc>")
  T.sleep(500)
  vim.uv.kill(n.pid, signal)
  T.ok(gone())
  T.eq(T.get(p), "one\ntwo\n")
  if changed then
    T.put(p, "theirs\n")
  end
  n = start()
  n.lua("vim.cmd.edit(...)", p)
  T.eq(n.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "unsaved work", "two" })
  T.eq(n.lua("return vim.bo.modified"), true)
  T.eq(#n.lua("return notes"), 1, "says so")
  n.keys(":w<CR>")
  if changed then
    T.ok(T.wait(function() return #n.lua("return notes") > 1 end), "refused")
    T.eq(T.get(p), "theirs\n")
    n.keys("u")
    T.eq(n.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "theirs" })
  else
    T.ok(T.wait(function() return T.get(p) == "unsaved work\ntwo\n" end), "can be saved")
  end
  T.sleep(200)
  n.keys(":qa!<CR>")
  T.ok(gone(), "quits")
  n = start()
  n.lua("vim.cmd.edit(...)", p)
  T.eq(n.lua("return notes"), {}, "brought back only once")
  stop(n)
end
T.test("unsaved text survives kill -9", function() killed("sigkill") end)
T.test("unsaved text survives a closed window", function() killed("sighup") end)
T.test("unsaved text comes back but can't overwrite newer text", function() killed("sigkill", true) end)

T.test(":q! really throws text away", function()
  local p = T.put("discard.txt", "one\n")
  local n = start()
  n.lua("vim.cmd.edit(...)", p)
  n.keys("ccnonsense<Esc>")
  T.sleep(500)
  n.keys(":q!<CR>")
  T.ok(gone())
  n = start()
  n.lua("vim.cmd.edit(...)", p)
  T.eq(n.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "one" })
  stop(n)
end)

T.test("undo still works after a restart", function()
  local p = T.put("undo.txt", "one\n")
  local n = start()
  n.lua("vim.cmd.edit(...)", p)
  n.keys("cctwo<Esc>:wq<CR>")
  T.ok(gone())
  n = start()
  n.lua("vim.cmd.edit(...)", p)
  n.keys("u")
  T.eq(n.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "one" })
  stop(n)
end)
T.finish()

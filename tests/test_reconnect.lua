local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
vim.o.hidden = true
require("ferry.config").options.retry_ms = 10
T.mount()

-- The heart of it: break the connection after every few bytes of a save, going out and coming
-- back. Whatever the moment, the VM has the whole old text or the whole new one, never a mix, the
-- buffer never counts as saved too early, and the save completes by itself afterwards.
local function cut_everywhere(way, upto, step)
  local p = T.put("cut.txt", "start\n")
  local b = T.edit(p)
  local before = "start\n"
  local kept_old, had_new = 0, 0
  for n = 0, upto, step do
    local after = ("round %s %d %s\n"):format(way, n, ("x"):rep(190))
    T.ok(T.wait(function() return T.link().state == "up" end), "up before cut at " .. n)
    T.set(b, 0, 1, { (after:gsub("\n", "")) })
    T.mode(way .. " " .. n)
    vim.cmd("write")
    T.ok(T.wait(function() return T.link().state ~= "up" end), "the connection breaks at " .. n)
    local now = T.get(p)
    T.ok(now == before or now == after, ("a mix on the VM after %d bytes: %s"):format(n, vim.inspect(now)))
    T.ok(vim.bo[b].modified or now == after, "counts as saved too early at " .. n)
    if now == before then kept_old = kept_old + 1 else had_new = had_new + 1 end
    T.mode(nil)
    T.ok(T.saved(b), ("not saved after reconnecting (cut at %d)"):format(n))
    T.eq(T.get(p), after)
    before = after
  end
  T.eq(T.said("NOT saved"), false, "no false conflicts")
  T.eq(T.temps(), {}, "no temp files left")
  return kept_old, had_new
end

T.test("connection cut at every point of sending a save", function()
  local old = cut_everywhere("in", 330, 6)
  T.ok(old >= 45, "the cuts really hit the save: " .. old)
end)

T.test("connection cut at every point of the answer", function()
  local _, new = cut_everywhere("out", 90, 3)
  T.ok(new >= 20, "the save had already landed: " .. new)
end)

T.test("typing goes on without a connection, and is saved when it is back", function()
  local p = T.put("offline.txt", "one\n")
  local b = T.edit(p)
  T.mode("refuse")
  T.link():drop("test")
  T.set(b, 0, 1, { "two" })
  vim.cmd("write")
  T.ok(T.wait(function() return T.said("not saved yet") end))
  T.set(b, 0, 1, { "three" })
  vim.cmd("write")
  T.set(b, 0, 1, { "four" })
  T.sleep(200)
  T.eq(T.get(p), "one\n")
  T.mode(nil)
  T.ok(T.wait(function() return T.get(p) == "three\n" end, 12000), "the last :w goes out")
  T.sleep(100)
  T.eq(vim.bo[b].modified, true, "what came after :w stays unsaved")
  T.eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "four" })
end)

T.test("a file that changed on the VM meanwhile is not overwritten", function()
  local p = T.put("away.txt", "one\n")
  local b = T.edit(p)
  T.mode("refuse")
  T.link():drop("test")
  T.set(b, 0, 1, { "mine" })
  vim.cmd("write")
  T.put(p, "theirs\n")
  T.mode(nil)
  T.ok(T.wait(function() return T.said("NOT saved") end, 12000))
  T.eq(T.get(p), "theirs\n")
  T.eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "mine" })
end)

T.test("a stalled network is noticed, and typing and :w never wait for it", function()
  local p = T.put("stall.txt", "one\n")
  local b = T.edit(p)
  T.mode("hang")
  local worst, last = 0, vim.uv.hrtime()
  local stop
  local t = vim.uv.new_timer()
  t:start(0, 5, vim.schedule_wrap(function()
    local now = vim.uv.hrtime()
    worst, last = math.max(worst, (now - last) / 1e6), now
  end))
  T.set(b, 0, 1, { "two" })
  vim.cmd("write")
  T.ok(T.wait(function() return T.link().state ~= "up" end, 8000), "noticed")
  t:close()
  -- Waiting for this network would take seconds. A busy test machine stops us for a moment too.
  T.ok(worst < 300, "the editor stood still for " .. worst .. " ms")
  T.mode(nil)
  T.ok(T.saved(b, 12000))
  T.eq(T.get(p), "two\n")
end)

T.test("a save stuck in an old connection can't undo a newer one", function()
  local p = T.put("late.txt", "base\n")
  local b = T.edit(p)
  local old = T.link()
  -- An agent of an earlier generation, still alive, gets its save only now.
  local late = setmetatable({ host = "vm", state = "off", waiting = {}, next_id = 1, tries = 0, on = {}, gen = 0 }, getmetatable(old))
  late:connect()
  T.ok(late:wait_up())
  T.ok(late.gen < old.gen, "older generation")
  local res, err = late:call("save", { p, "stale\n", { vim.fn.sha256(vim.base64.encode("base\n")) } })
  T.eq(res, nil)
  T.ok(err:find("newer connection"), err)
  T.eq(T.get(p), "base\n")
  late:close()
  T.eq(vim.bo[b].modified, false)
end)

T.test("a save that lands twice is no conflict", function()
  local p = T.put("twice.txt", "one\n")
  local b = T.edit(p)
  local line = ("x"):rep(20000000)
  T.put("same.txt", line .. "\n")
  T.set(b, 0, 1, { line })
  vim.cmd("write")
  -- The process of the lost connection finishes this save while the new one is at it.
  T.ok(T.wait(function() return #T.temps() > 0 end, 10000), "being saved")
  vim.uv.fs_rename(T.root .. "/same.txt", p)
  T.ok(T.saved(b, 10000))
  T.eq(T.said("NOT saved"), false)
end)
T.finish()

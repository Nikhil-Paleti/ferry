local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
vim.o.hidden = true
require("ferry.config").options.retry_ms = 10
T.mount()

-- The heart of it: break the connection after every few bytes of a save, going out and coming
-- back. Whatever the moment, the VM has the whole old text or the whole new one, never a mix, the
-- buffer never counts as saved too early, and the save completes by itself afterwards.
local function cut_everywhere(way, upto, step)
  -- What was asked and answered, for the message when it fails.
  local log, names, link = {}, {}, T.link()
  local function name(h)
    return names[h] or tostring(h):sub(1, 6)
  end
  local request = link.request
  link.request = function(self, op, args, cb)
    if op ~= "save" then
      return request(self, op, args, cb)
    end
    log[#log + 1] = "save " .. args[2]:sub(1, 12) .. " over " .. table.concat(vim.tbl_map(name, args[3]), ",")
    return request(self, op, args, function(res, err)
      log[#log + 1] = "answer " .. (err or res.conflict and res.conflict .. " to " .. name(res.now) or name(res.hash))
      cb(res, err)
    end)
  end
  link:listen("changed", function(_, h)
    log[#log + 1] = "changed " .. name(h)
  end)
  local function what(p, b)
    local s = require("ferry.file").files[b]
    return ("\n    log: %s\n    there: %q, may replace: %s"):format(table.concat(log, "; "):sub(-500), tostring(T.get(p)):sub(1, 12),
      table.concat(vim.tbl_map(name, s.bases or {}), ","))
  end
  local function known(text)
    names[vim.fn.sha256(vim.base64.encode(text))] = text:sub(1, 12):gsub("\n", "")
    return text
  end
  local p = T.put("cut.txt", known("start\n"))
  local b = T.edit(p)
  local before = "start\n"
  local kept_old, had_new = 0, 0
  for n = 0, upto, step do
    local after = known(("round %s %d %s\n"):format(way, n, ("x"):rep(190)))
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
    T.ok(T.saved(b), ("not saved after reconnecting (cut at %d)%s"):format(n, vim.bo[b].modified and what(p, b) or ""))
    T.eq(T.get(p), after)
    before = after
  end
  link.request = request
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
  -- How many depends on the system: a Mac reports the changed folder before it answers.
  T.ok(new >= 10, "the save had already landed: " .. new)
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

T.test("clean files catch up with the VM after a break", function()
  local p = T.put("catchup.txt", "one\n")
  local b = T.edit(p)
  T.mode("refuse")
  T.link():drop("test")
  T.put(p, "newer\n")
  T.sleep(100)
  T.mode(nil)
  T.ok(T.wait(function() return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "newer" end, 12000))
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

T.test("a report from before a file was read or saved says nothing about it", function()
  local p, link = T.put("report.txt", "one\n"), T.link()
  T.edit(p)
  local receive = link.receive
  local held
  link.receive = function(self, msg)
    if msg[2] == "changed" then
      held = msg
    elseif held and type(msg[3]) == "table" and msg[3].hash then
      -- Report and answer come out of the network together.
      receive(self, held)
      held = nil
      receive(self, msg)
    else
      receive(self, msg)
    end
  end
  T.put(p, "two\n")
  T.ok(T.wait(function() return held end))
  T.put(p, "three\n")
  T.sleep(200)
  held[4], held[5] = vim.fn.sha256(vim.base64.encode("two\n")), "two\n"
  vim.cmd("bwipeout!")
  local b = T.edit(p)
  T.set(b, 0, 1, { "mine" })
  vim.cmd("write")
  T.ok(T.saved(b))
  T.sleep(50)
  link.receive = receive
  T.eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "mine" })
  T.set(b, 0, 1, { "mine again" })
  vim.cmd("write")
  T.ok(T.saved(b))
  T.eq(T.get(p), "mine again\n")
end)

-- These two write big files. The system can stop us for a moment while it works on those, so they
-- come after the test that measures pauses.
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

T.test("an old change that arrives late doesn't undo a newer save", function()
  local function big(n)
    return ((tostring(n)):rep(999) .. "\n"):rep(1900)
  end
  for n = 1, 8 do
    T.edit(T.put("big" .. n, big(n)))
  end
  local p = T.put("late.txt", "one\n")
  local b = T.edit(p)
  -- Changes to big files fill the line, and one to this file waits behind them.
  local relay = T.link().proc:get_pid()
  vim.uv.kill(relay, "sigstop")
  for n = 1, 8 do
    T.put("big" .. n, big(9 - n))
  end
  T.put(p, "theirs\n")
  T.sleep(500)
  vim.uv.kill(relay, "sigcont")
  vim.cmd("edit!")
  T.eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "theirs" })
  T.set(b, 0, 1, { "mine" })
  vim.cmd("write")
  T.ok(T.saved(b, 8000))
  T.sleep(500)
  T.eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "mine" })
  T.eq(T.get(p), "mine\n")
end)
T.finish()

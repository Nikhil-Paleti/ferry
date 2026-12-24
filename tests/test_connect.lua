local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
local L = require("ferry.link")
require("ferry.config").options.retry_ms = 10
local n = 0
local function fresh()
  n = n + 1
  local link = L.get("vm" .. n)
  link:connect()
  return link
end

T.test("connects and answers", function()
  local link = fresh()
  T.ok(link:wait_up(8000))
  T.eq(link:call("ping", {}), true)
  T.eq(link.info.home, vim.uv.os_homedir())
  local _, err = link:call("nonsense", {})
  T.ok(err:find("no such op"), err)
  link:close()
end)

T.test("a login shell that prints things doesn't disturb it", function()
  local sh = T.put(T.dir .. "/noisy", "#!/bin/sh\necho Welcome to the VM\nexec /bin/sh \"$@\"\n")
  vim.uv.fs_chmod(sh, 493)
  local old = vim.env.SHELL
  vim.env.SHELL = sh
  local link = fresh()
  T.ok(link:wait_up(8000), link.reason)
  vim.env.SHELL = old
  link:close()
end)

T.test("finds the repo around a path", function()
  local link = fresh()
  T.ok(link:wait_up(8000))
  T.put("a/b/c.txt", "x")
  T.eq(link:call("locate", { T.root .. "/a/b/c.txt" }), { path = T.root .. "/a/b/c.txt", dir = false, root = T.root })
  T.eq(link:call("locate", { T.root .. "/a" }).root, T.root)
  T.eq(link:call("locate", { T.root .. "/nope" }), false)
  link:close()
end)

T.test("says what ssh said, and keeps trying until it works", function()
  T.mode("refuse")
  local reason
  local link = L.get("vm-refused")
  link:listen("down", function(why) reason = why end)
  link:connect()
  T.ok(T.wait(function() return reason end))
  T.ok(reason:find("Connection refused"), reason)
  T.mode(nil)
  T.ok(T.wait(function() return link.state == "up" end), "connects once it can")
  link:close()
end)

T.test("a request fails at once when the connection breaks", function()
  local link = fresh()
  T.ok(link:wait_up(8000))
  T.mode("hang")
  local err
  link:request("ping", {}, function(_, e) err = e end)
  link:drop("test")
  T.eq(err, "offline")
  T.mode(nil)
  T.ok(T.wait(function() return link.state == "up" end), "and it comes back")
  T.eq(link:call("ping", {}), true)
  link:close()
end)
T.test("a machine that asks for more than a key: uses the connection you have open", function()
  vim.env.FERRY_ASKS = "1"
  local link = fresh()
  T.ok(link:wait_up(8000), link.reason)
  T.eq(link:call("ping", {}), true)
  vim.env.FERRY_ASKS = nil
  link:close()
end)
T.finish()

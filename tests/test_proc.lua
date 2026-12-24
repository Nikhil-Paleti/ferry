-- Programs that run on the VM, called the way plugins call them.
local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
local m = T.mount()
local count = 0
local remote = require("ferry.proc").remote
require("ferry.proc").remote = function(...)
  count = count + 1
  return remote(...)
end
local function there(fn)
  local before = count
  local r = fn()
  T.ok(count > before, "ran on the VM")
  return r
end

T.test("vim.system: output, errors, exit code", function()
  local r = there(function()
    return vim.system({ "sh", "-c", "pwd; echo oops >&2; exit 3" }, { cwd = T.root, text = true }):wait()
  end)
  T.eq({ r.code, r.stdout, r.stderr }, { 3, T.root .. "\n", "oops\n" })
end)

T.test("vim.system: input", function()
  local r = vim.system({ "cat" }, { cwd = T.root, stdin = ("line\n"):rep(50000) }):wait()
  T.eq(#r.stdout, 250000)
  T.eq(r.code, 0)
end)

T.test("vim.system: a lot of output, every byte", function()
  local r = vim.system({ "sh", "-c", "head -c 30000000 /dev/zero" }, { cwd = T.root }):wait()
  T.eq(#r.stdout, 30000000)
end)

T.test("vim.system: environment and timeout", function()
  local r = vim.system({ "sh", "-c", "echo $FERRY_X" }, { cwd = T.root, env = { FERRY_X = "yes" }, text = true }):wait()
  T.eq(r.stdout, "yes\n")
  r = vim.system({ "sleep", "20" }, { cwd = T.root, timeout = 200 }):wait()
  T.eq(r.code, 124)
end)

T.test("a program that isn't there fails like a local one", function()
  local r = vim.system({ "no-such-program" }, { cwd = T.root, text = true }):wait()
  T.eq(r.code, 127)
end)

T.test("vim.uv.spawn with pipes", function()
  local out, code = "", nil
  local pipe = vim.uv.new_pipe(false)
  local h, pid = there(function()
    return vim.uv.spawn("sh", { args = { "-c", "echo hi; sleep 0.1; echo there" }, cwd = T.root, stdio = { nil, pipe, nil } }, function(c) code = c end)
  end)
  T.ok(h and h:is_active())
  pipe:read_start(function(_, d) out = out .. (d or "") end)
  T.ok(T.wait(function() return code == 0 and out == "hi\nthere\n" end), vim.inspect({ code, out, pid }))
end)

T.test("kill works", function()
  local code, sig
  local h = vim.uv.spawn("sleep", { args = { "20" }, cwd = T.root }, function(c, s) code, sig = c, s end)
  h:kill("sigterm")
  T.ok(T.wait(function() return code end))
  T.eq(sig, 15)
end)

T.test("temp files named in arguments and variables go along and come back", function()
  local a, b, c = vim.fn.tempname() .. "-in", vim.fn.tempname() .. "-out", vim.fn.tempname() .. "-edit.sh"
  T.put(a, "from here\n")
  T.put(c, 'echo edited >> "$1"\n')
  -- The names must not reach the "VM", which in this test could simply open them.
  local r = vim.system({ "sh", "-c", 'cat "$1" > "$2"; sh ${ED#sh } "$1"; echo "$1 $2 $ED"', "sh", a, b }, { cwd = T.root, env = { ED = "sh " .. c }, text = true }):wait()
  T.eq(r.stderr, "")
  T.eq(r.stdout:find(vim.fs.dirname(a), 1, true), nil)
  T.eq(T.get(b), "from here\n")
  T.eq(T.get(a), "from here\nedited\n")
end)

T.test("a path as argument is enough, other programs stay here", function()
  there(function() return vim.system({ "ls", T.root }):wait() end)
  local before = count
  vim.system({ "ls", "/" }):wait()
  vim.system({ "pwd" }, { cwd = "/" }):wait()
  T.eq(count, before)
end)

T.test("a lost connection ends its programs", function()
  local r
  vim.system({ "sleep", "20" }, { cwd = T.root, text = true }, function(x) r = x end)
  T.sleep(50)
  m.link:drop("test")
  T.ok(T.wait(function() return r end))
  T.eq(r.code, 255)
  T.ok(r.stderr:find("connection was lost"))
  T.ok(T.wait(function() return m.link.state == "up" end))
  T.eq(vim.system({ "echo", "ok" }, { cwd = T.root, text = true }):wait().stdout, "ok\n")
end)

T.test("knows which programs the VM has", function()
  local P = require("ferry.proc")
  T.eq(P.executable(m.link, "sh"), true)
  T.eq(P.executable(m.link, "no-such-program"), false)
  T.eq(P.executable(m.link, "/bin/sh"), true)
  T.eq(P.executable(m.link, "/nowhere/sh"), true)
end)
T.finish()

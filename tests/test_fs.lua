-- Questions about files on the VM, asked the way plugins ask.
local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
T.put("a/b/one.txt", "one\n")
T.put("a/run.sh", "#!/bin/sh\n")
vim.uv.fs_chmod(T.root .. "/a/run.sh", 493)
vim.uv.fs_symlink(T.root .. "/a/b", T.root .. "/link")
vim.uv.fs_symlink(T.root .. "/nowhere", T.root .. "/dead")
-- What Neovim itself says, before ferry steps in. Tests run with the "VM" on this computer.
local paths = { "", "/a", "/a/", "/a/b/one.txt", "/a//b/../b/one.txt", "/a/run.sh", "/link", "/link/one.txt", "/dead", "/nope", "/a/nope/x", "/.git" }
local function ask(p)
  local st, lst = vim.uv.fs_stat(p), vim.uv.fs_lstat(p)
  local names = {}
  for name, kind in vim.fs.dir(p) do
    names[name] = kind
  end
  return {
    stat = st and { st.type, st.type == "file" and st.size, st.mtime.sec, p ~= T.root and st.mode }, lstat = lst and lst.type,
    real = vim.uv.fs_realpath(p) or false, names = names,
    dir = vim.fn.isdirectory(p), readable = vim.fn.filereadable(p), size = vim.fn.getfsize(p) > 0, kind = vim.fn.getftype(p),
    text = vim.fn.filereadable(p) == 1 and vim.fn.readfile(p), root = vim.fs.root(p, ".git") or false,
    find = vim.fs.find({ "one.txt", "run.sh" }, { path = p, limit = 9 }),
  }
end
local want = {}
for _, p in ipairs(paths) do
  want[p] = ask(T.root .. p)
end
local m = T.mount()
want[""].stat[3] = 0 -- the root's own time isn't known

T.test("gives the same answers as for local files", function()
  for _, p in ipairs(paths) do
    T.eq(ask(T.root .. p), want[p], p)
  end
end)

T.test("asks the VM once", function()
  local before = m.link.requests
  for _ = 1, 3 do
    vim.fs.root(T.root .. "/a/b/one.txt", { ".git", "nothing" })
    vim.uv.fs_stat(T.root .. "/a/b/one.txt")
  end
  T.eq(m.link.requests, before)
end)

T.test("opening a file brings its folders along", function()
  local link = m.link
  local heard
  link:listen("dir", function(dir) heard = heard or dir == T.root end)
  T.put("x/y/z/deep.txt", "deep\n")
  T.ok(T.wait(function() return heard end), "the VM reports the new folder")
  T.edit(T.root .. "/x/y/z/deep.txt")
  T.sleep(20)
  local before = link.requests
  T.eq(vim.fs.root(0, "nothing"), nil)
  T.eq(vim.fs.root(0, ".git"), T.root)
  T.eq(link.requests, before, "requests")
end)

T.test("sees changes on the VM", function()
  T.eq(vim.fn.filereadable(T.root .. "/a/new.txt"), 0)
  local seen
  local ev = vim.uv.new_fs_event()
  ev:start(T.root .. "/a", {}, function() seen = true end)
  T.put("a/new.txt", "x")
  T.ok(T.wait(function() return vim.fn.filereadable(T.root .. "/a/new.txt") == 1 end))
  T.ok(T.wait(function() return seen end), "watchers hear it")
  ev:stop()
  ev:close()
end)

T.test("reads, writes, makes, renames and deletes", function()
  local d = T.root .. "/w"
  T.eq(vim.fn.mkdir(d .. "/deep/er", "p"), 1)
  T.eq(vim.fn.isdirectory(d .. "/deep/er"), 1)
  T.eq(vim.fn.writefile({ "a", "b" }, d .. "/f"), 0)
  T.eq(T.get(d .. "/f"), "a\nb\n")
  T.eq(vim.fn.writefile({ "c" }, d .. "/f", "a"), 0)
  T.eq(vim.fn.readfile(d .. "/f"), { "a", "b", "c" })
  local out = io.open(d .. "/g", "w")
  out:write("one", 2)
  out:close()
  local inp = io.open(d .. "/g")
  T.eq(inp:read("*a"), "one2")
  inp:close()
  T.eq(vim.fn.rename(d .. "/g", d .. "/h"), 0)
  T.eq(vim.fn.filereadable(d .. "/g"), 0)
  T.eq(vim.uv.fs_rename(d .. "/h", d .. "/f"), true, "replaces a file, as it does here")
  T.eq(io.open(d .. "/f"):read("*a"), "one2")
  T.eq(vim.fn.delete(d .. "/f"), 0)
  T.eq(T.get(d .. "/f"), nil)
  T.eq(io.open(d .. "/none"), nil)
end)

T.test("our own changes count at once, also before the VM reports them", function()
  local heard = m.link.fast.dir
  m.link.fast.dir = function() end
  local d = T.root .. "/late"
  T.eq(vim.fn.isdirectory(d), 0)
  T.eq(vim.fn.mkdir(d .. "/deep/er", "p"), 1)
  T.eq(vim.fn.isdirectory(d .. "/deep/er"), 1)
  local f = d .. "/f"
  T.eq(vim.fn.writefile({ "a" }, f), 0)
  T.eq(vim.fn.readfile(f), { "a" })
  -- Adding to a file starts from what it has now, not from what we know of it.
  T.put(f, "theirs\n")
  T.eq(vim.fn.writefile({ "b" }, f, "a"), 0)
  T.eq(T.get(f), "theirs\nb\n")
  T.put(d .. "/new", "theirs\n")
  local out = io.open(d .. "/new", "a")
  out:write("mine\n")
  T.ok(out:close())
  T.eq(T.get(d .. "/new"), "theirs\nmine\n")
  T.eq(vim.fn.delete(d, "rf"), 0)
  T.eq(vim.fn.isdirectory(d .. "/deep/er"), 0)
  m.link.fast.dir = heard
end)

T.test("with callbacks too", function()
  local got
  vim.uv.fs_stat(T.root .. "/a", function(err, st) got = { err, st and st.type } end)
  T.ok(T.wait(function() return got end))
  T.eq(got[2], "directory")
  got = nil
  vim.uv.fs_stat(T.root .. "/nope", function(err, st) got = { err, st } end)
  T.ok(T.wait(function() return got end))
  T.ok(got[1]:find("ENOENT"))
end)

T.test("local files are left alone", function()
  local p = vim.fn.tempname()
  vim.fn.writefile({ "x" }, p)
  T.eq(vim.fn.readfile(p), { "x" })
  T.eq(vim.uv.fs_stat(p).size, 2)
  T.eq(vim.fn.isdirectory("/"), 1)
  T.eq(vim.fn.delete(p), 0)
end)
T.finish()

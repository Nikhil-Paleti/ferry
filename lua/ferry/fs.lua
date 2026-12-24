-- Answers questions about files on the VM the way vim.uv, vim.fn and io answer them for local
-- ones. Folder listings come with every opened file and are kept until the VM reports a change,
-- so walking up to find a repo's root, or drawing a file tree, costs no round trip.
local disk = require("ferry.disk")
local uv = vim.uv
local M = {}

local real = {} -- the functions as they were
M.real = real
local primed = {} -- path -> text or false, for the next few seconds
local caches = {} -- link -> { dir -> { name -> { kind, target kind, size, mtime, mode, nsec } } }

local function cache(link)
  local c = caches[link]
  if not c then
    c = {}
    caches[link] = c
    link:listen("listing", function(dirs)
      for dir, list in pairs(dirs) do
        c[dir] = list
      end
    end)
    link.fast = link.fast or {}
    link.fast.dir = function(dir)
      c[dir] = nil
      vim.schedule(function()
        link:emit("dir", dir)
      end)
    end
    link.fast.hello = function()
      for dir in pairs(c) do
        c[dir] = nil -- changes may have been missed
      end
    end
  end
  return c
end
M.cache = cache

local function mount_of(path)
  return type(path) == "string" and path:byte(1) == 47 and require("ferry").mount_of(path) or nil
end

--- One tidy absolute path: no "//", "/./", "/../" or last "/".
local function tidy(path)
  if path:find("//", 1, true) or path:find("/.", 1, true) or path:sub(-1) == "/" then
    path = vim.fs.normalize(path, { expand_env = false })
  end
  return path
end

--- The listing of a folder on the VM, or nil when there is none.
function M.list(link, dir)
  local c = cache(link)
  if c[dir] == nil then
    local up, name = dir:match("^(.*)/([^/]+)$")
    if c[up] and (not c[up][name] or c[up][name][2] ~= "directory") then
      return -- its parent's listing says it isn't a folder
    end
    if vim.in_fast_event() then
      return
    end
    local list = link:call("ls", { dir }, 10000)
    if list == nil then
      return -- no answer: ask again next time
    end
    c[dir] = list
  end
  return c[dir] or nil
end

--- What the parent's listing says about `path`. The root's own parent isn't on the mount, so the
--- root is known to be a folder.
local function info(m, path)
  if path == m.root then
    return { "directory", "directory", 4096, 0, 16877 }
  end
  local dir, name = path:match("^(.*)/([^/]+)$")
  local list = M.list(m.link, dir == "" and "/" or dir)
  local e = list and list[name]
  if e and not e[3] then -- a huge folder comes without the details
    local st = not vim.in_fast_event() and m.link:call("stat", { path, true }, 10000)
    if st then
      e[2], e[3], e[4], e[5], e[6] = st[2], st[3], st[4], st[5], st[6]
    end
  end
  return e
end

local function missing(path)
  return nil, "ENOENT: no such file or directory: " .. path, "ENOENT"
end

local type_bits = { file = 32768, directory = 16384, link = 40960 }
local function as_stat(e, kind)
  local time = { sec = e[4] or 0, nsec = e[6] or 0 }
  local mode = e[5] or 420
  if kind == "link" then
    mode = 511
  end
  return {
    type = kind, size = e[3] or 0, mode = (type_bits[kind] or 32768) + mode % 4096, mtime = time, ctime = time, atime = time,
    birthtime = time, uid = 0, gid = 0, ino = 0, dev = 0, nlink = 1, rdev = 0, blksize = 4096, blocks = 0, flags = 0, gen = 0,
  }
end

-- uv functions take an optional callback as their last argument.
local function answer(cb, ...)
  if not cb then
    return ...
  end
  local value, err = ...
  vim.schedule(function()
    cb(value == nil and err or nil, value)
  end)
  return true
end

local uv_fs = {}

function uv_fs.fs_stat(m, path, cb)
  local e = info(m, path)
  if not e or e[2] == "link" then
    return answer(cb, missing(path))
  end
  return answer(cb, as_stat(e, e[2]))
end

function uv_fs.fs_lstat(m, path, cb)
  local e = info(m, path)
  if not e then
    return answer(cb, missing(path))
  end
  return answer(cb, as_stat(e, e[1]))
end

function uv_fs.fs_access(m, path, mode, cb)
  local e = info(m, path)
  if not e then
    return answer(cb, missing(path))
  end
  return answer(cb, not (tostring(mode):upper():find("X") and e[2] == "file" and bit.band(e[5] or 0, 73) == 0))
end

function uv_fs.fs_realpath(m, path, cb)
  local e = info(m, path)
  if not e then
    return answer(cb, missing(path))
  end
  -- Folders above it inside the mount could be links as well.
  local at = path
  while #at > #m.root do
    local i = info(m, at)
    if not i or i[1] == "link" then
      local got = m.link:call("realpath", { path }, 10000)
      if got then
        return answer(cb, got)
      end
      return answer(cb, missing(path))
    end
    at = vim.fs.dirname(at)
  end
  return answer(cb, path)
end

function uv_fs.fs_readlink(m, path, cb)
  local got = m.link:call("realpath", { path }, 10000)
  if got and got ~= path then
    return answer(cb, got)
  end
  return answer(cb, nil, "EINVAL: invalid argument: " .. path, "EINVAL")
end

function uv_fs.fs_scandir(m, path, cb)
  local list = M.list(m.link, path)
  if not list then
    return answer(cb, missing(path))
  end
  local names = vim.tbl_keys(list)
  table.sort(names)
  return answer(cb, { ferry = list, names = names, at = 0 })
end

function uv_fs.fs_unlink(m, path, cb)
  local ok, err = m.link:call("delete", { path, "" }, 10000)
  M.forget(m, path)
  return answer(cb, ok, err)
end

function uv_fs.fs_rmdir(m, path, cb)
  local ok, err = m.link:call("delete", { path, "d" }, 10000)
  M.forget(m, path)
  return answer(cb, ok, err)
end

function uv_fs.fs_mkdir(m, path, _, cb)
  local ok, err = m.link:call("mkdir", { path }, 10000)
  M.forget(m, path)
  return answer(cb, ok, err)
end

--- Our listings around `path` are out of date after we changed something there. The VM's own word
--- about it can come later than the next question.
function M.forget(m, path)
  local c = cache(m.link)
  c[vim.fs.dirname(path)], c[path], primed[path] = nil, nil, nil
  for dir in pairs(c) do
    if vim.startswith(dir, path .. "/") then
      c[dir] = nil
    end
  end
  -- Folders above it that were made just now are missing from their parent's listing.
  local up, name = vim.fs.dirname(path):match("^(.*)/([^/]+)$")
  while up and up ~= "" do
    if c[up] and not (c[up][name] and c[up][name][2] == "directory") then
      c[up] = nil
    end
    up, name = up:match("^(.*)/([^/]+)$")
  end
end

--- A local copy of a file on the VM, for code that wants to read it with io or uv.
local copies = {} -- path -> { stamp, tmp }

--- Has the text of `paths` at hand for a few seconds, in one round trip instead of one each, then
--- calls `fn`. With `open`, opening one of them doesn't take another.
function M.prime(link, paths, open, fn)
  local function ready(got)
    for path, data in pairs(got) do
      primed[path] = data
    end
    fn()
    vim.defer_fn(function()
      for path in pairs(got) do
        primed[path] = nil
      end
    end, 3000)
  end
  if open then
    require("ferry.file").prefetch(link, paths, function(ahead)
      local got = {}
      for _, path in ipairs(paths) do
        local res = ahead[path]
        got[path] = res and res.data or false
        if res and res.dirs then
          link:emit("listing", res.dirs)
        end
      end
      ready(got)
    end)
  else
    link:request("readmany", { paths, 8388608 }, function(got)
      vim.schedule(function()
        ready(got or {})
      end)
    end)
  end
end

function M.fetch(m, path)
  if primed[path] == false then
    return missing(path)
  elseif primed[path] then
    return disk.temp(primed[path])
  end
  local e = info(m, path)
  if not e or e[2] ~= "file" then
    return missing(path)
  end
  local stamp = ("%s:%s.%s:%s"):format(m.host, e[4], e[6], e[3])
  local c = copies[path]
  if c and c.stamp == stamp and real.fs_stat(c.tmp) then
    return c.tmp
  end
  local res, err = m.link:call("read", { path }, 20000)
  if not res or not res.data then
    return nil, err or "ENOENT: no such file or directory: " .. path, "ENOENT"
  end
  local tmp = disk.temp(res.data)
  copies[path] = { stamp = stamp, tmp = tmp }
  return tmp
end

function uv_fs.fs_open(m, path, flags, mode, cb)
  if flags ~= "r" and flags ~= 0 then
    return answer(cb, nil, "ENOTSUP: ferry only opens files for reading here: " .. path, "ENOTSUP")
  end
  local tmp, err, name = M.fetch(m, path)
  if not tmp then
    return answer(cb, nil, err, name)
  end
  return real.fs_open(tmp, flags, mode, cb)
end

local function put(m, path, data)
  local ok, err = m.link:call("save", { path, data, {}, true }, 20000)
  M.forget(m, path)
  return ok and not ok.conflict, err
end

--- Adds to what the file has now, whatever our listing says, and never replaces a text we didn't read.
local function append(m, path, data)
  for _ = 1, 3 do
    local old, err = m.link:call("read", { path }, 20000)
    if not old or old.dir then
      return nil, err or "it's a folder"
    end
    local res
    res, err = m.link:call("save", { path, (old.data or "") .. data, { old.hash } }, 20000)
    M.forget(m, path)
    if not res then
      return nil, err
    elseif not res.conflict then
      return true
    end
  end
  return nil, "it keeps changing"
end

--- A stand-in for a file opened with io.open for writing: sent to the VM as a whole on close.
local Out = {}
Out.__index = Out
function Out:write(...)
  for _, s in ipairs({ ... }) do
    self.parts[#self.parts + 1] = tostring(s)
  end
  return self
end
function Out:flush()
  return true
end
function Out:close()
  if self.m then
    local m = self.m
    self.m = nil
    local ok, err = (self.append and append or put)(m, self.path, table.concat(self.parts))
    return ok or nil, err
  end
end

-- vim.fn functions: (mount, tidy path, other arguments) -> result
local fn = {}
function fn.isdirectory(m, path)
  local e = info(m, path)
  return e and e[2] == "directory" and 1 or 0
end
function fn.filereadable(m, path)
  local e = info(m, path)
  return e and e[2] == "file" and 1 or 0
end
function fn.filewritable(m, path)
  local e = info(m, path)
  return not e and 0 or e[2] == "directory" and 2 or 1
end
function fn.getftime(m, path)
  local e = info(m, path)
  return e and e[4] or -1
end
function fn.getfsize(m, path)
  local e = info(m, path)
  return not e and -1 or e[2] == "directory" and 0 or e[3] or 0
end
function fn.getftype(m, path)
  local e = info(m, path)
  return not e and "" or e[1] == "directory" and "dir" or e[1]
end
function fn.resolve(m, path)
  return (uv_fs.fs_realpath(m, path)) or path
end
function fn.readfile(m, path, ...)
  local tmp, err = M.fetch(m, path)
  if not tmp then
    error("Vim:E484: Can't open file " .. path .. ": " .. tostring(err), 0)
  end
  return real.readfile(tmp, ...)
end
function fn.readblob(m, path, ...)
  local tmp, err = M.fetch(m, path)
  if not tmp then
    error("Vim:E484: Can't open file " .. path .. ": " .. tostring(err), 0)
  end
  return real.readblob(tmp, ...)
end
function fn.mkdir(m, path, flags)
  local e = info(m, path)
  if e then
    if (flags or ""):find("p") then
      return 1
    end
    error("Vim:E739: Cannot create directory " .. path .. ": file already exists", 0)
  end
  local ok, err = m.link:call("mkdir", { path }, 10000)
  M.forget(m, path)
  if not ok then
    error("Vim:E739: Cannot create directory " .. path .. ": " .. tostring(err), 0)
  end
  return 1
end
function fn.delete(m, path, flags)
  local ok = m.link:call("delete", { path, flags or "" }, 30000)
  M.forget(m, path)
  return ok and 0 or -1
end

local function wrap(tbl, name, make)
  real[name] = real[name] or tbl[name]
  tbl[name] = make(real[name])
end

function M.install()
  for name, f in pairs(uv_fs) do
    wrap(uv, name, function(orig)
      return function(path, ...)
        local m = mount_of(path)
        if m then
          return f(m, tidy(path), ...)
        end
        return orig(path, ...)
      end
    end)
  end
  wrap(uv, "fs_scandir_next", function(orig)
    return function(fs)
      if type(fs) == "table" and fs.ferry then
        fs.at = fs.at + 1
        local name = fs.names[fs.at]
        if name then
          return name, fs.ferry[name][1]
        end
        return
      end
      return orig(fs)
    end
  end)
  wrap(uv, "fs_rename", function(orig)
    return function(from, to, cb)
      local a, b = mount_of(from), mount_of(to)
      if not a and not b then
        return orig(from, to, cb)
      elseif a and b and a.link == b.link then
        local ok, err = a.link:call("rename", { tidy(from), tidy(to) }, 10000)
        M.forget(a, tidy(from))
        M.forget(b, tidy(to))
        return answer(cb, ok, err)
      elseif b then -- a local file made to be moved into place
        local fd = orig and io.open(from, "rb")
        local data = fd and fd:read("*a")
        if not data then
          return answer(cb, missing(from))
        end
        fd:close()
        local ok, err = put(b, tidy(to), data)
        if ok then
          real.fs_unlink(from)
        end
        return answer(cb, ok or nil, err)
      end
      return answer(cb, nil, "EXDEV: cross-device link not permitted", "EXDEV")
    end
  end)
  wrap(uv, "fs_copyfile", function(orig)
    return function(from, to, ...)
      local a, b = mount_of(from), mount_of(to)
      if not a and not b then
        return orig(from, to, ...)
      end
      local args = { ... }
      local cb = type(args[#args]) == "function" and args[#args] or nil
      local src = a and M.fetch(a, tidy(from)) or from
      if b then
        local fd = io.open(src, "rb")
        local data = fd and fd:read("*a")
        if not data then
          return answer(cb, missing(from))
        end
        fd:close()
        return answer(cb, put(b, tidy(to), data))
      end
      return orig(src, to, ...)
    end
  end)

  for name, f in pairs(fn) do
    wrap(vim.fn, name, function(orig)
      return function(path, ...)
        local m = mount_of(path)
        if m then
          return f(m, tidy(path), ...)
        end
        return orig(path, ...)
      end
    end)
  end
  for _, name in ipairs({ "executable", "exepath" }) do
    wrap(vim.fn, name, function(orig)
      return function(cmd)
        -- Tools for a file or folder on the VM have to be there, not here.
        local ferry = require("ferry")
        local m = not vim.in_fast_event() and (ferry.mount_of(uv.cwd()) or ferry.mount_of(vim.api.nvim_buf_get_name(0)))
        if not m or require("ferry.proc").here[cmd] or m.link.state ~= "up" then
          return orig(cmd)
        end
        local yes = require("ferry.proc").executable(m.link, cmd)
        if name == "exepath" then
          return yes and cmd or ""
        end
        return yes and 1 or 0
      end
    end)
  end
  wrap(vim.fn, "writefile", function(orig)
    return function(lines, path, ...)
      local m = mount_of(path)
      if not m then
        return orig(lines, path, ...)
      end
      local flags = ... or ""
      path = tidy(path)
      local tmp = vim.fn.tempname()
      orig(lines, tmp, flags)
      local fd = assert(io.open(tmp, "rb"))
      local ok = (flags:find("a") and append or put)(m, path, fd:read("*a"))
      fd:close()
      real.fs_unlink(tmp)
      return ok and 0 or -1
    end
  end)
  wrap(vim.fn, "rename", function(orig)
    return function(from, to)
      if mount_of(from) or mount_of(to) then
        return uv.fs_rename(from, to) and 0 or -1
      end
      return orig(from, to)
    end
  end)

  real.io_open = real.io_open or io.open
  io.open = function(path, mode)
    local m = mount_of(path)
    if not m then
      return real.io_open(path, mode)
    end
    path, mode = tidy(path), mode or "r"
    if mode:sub(1, 1) == "r" and not mode:find("+", 1, true) then
      local tmp, err = M.fetch(m, path)
      if not tmp then
        return nil, path .. ": " .. tostring(err), 2
      end
      return real.io_open(tmp, mode)
    end
    return setmetatable({ m = m, path = path, parts = {}, append = mode:sub(1, 1) == "a" }, Out)
  end
  real.io_lines = real.io_lines or io.lines
  io.lines = function(path, ...)
    local m = mount_of(path)
    if m then
      local tmp, err = M.fetch(m, tidy(path))
      if not tmp then
        error(path .. ": " .. tostring(err), 2)
      end
      return real.io_lines(tmp, ...)
    end
    return real.io_lines(path, ...)
  end

  -- Watching a folder on the VM: the VM already tells us when one we have listed changes.
  local meta = getmetatable(uv.new_fs_event())
  local index = meta.__index
  real.event_start = real.event_start or index.start
  local watchers = setmetatable({}, { __mode = "k" })
  local hooked = {}
  index.start = function(ev, path, flags, cb)
    local m = mount_of(path)
    if not m then
      return real.event_start(ev, path, flags, cb)
    end
    path = tidy(path)
    if not hooked[m.link] then
      hooked[m.link] = true
      m.link:listen("dir", function(dir)
        for e, w in pairs(watchers) do
          if w.path == dir and not e:is_closing() then
            w.cb(nil, "", { change = true })
          end
        end
      end)
    end
    watchers[ev] = { path = path, cb = cb }
    return 0
  end
  real.event_stop = real.event_stop or index.stop
  index.stop = function(ev)
    watchers[ev] = nil
    return real.event_stop(ev)
  end
end

return M

-- Runs programs on the VM for plugins that think they run them here. `vim.uv.spawn` is replaced
-- once a VM's repo is open; a program whose folder is on the VM then starts there. Its input and
-- output go through ordinary local pipes, so callers can't tell.
local uv = vim.uv
local M = {}

-- These only make sense on this computer, whatever folder they start in.
local here = {}
for name in ([[ssh scp sftp ssh-add ssh-keygen open xdg-open wslview explorer.exe cmd.exe powershell.exe
  pbcopy pbpaste wl-copy wl-paste xclip xsel osascript win32yank.exe tmux]]):gmatch("%S+") do
  here[name] = true
end
M.here = here

local next_id, live = 1, {} -- live: "<gen>:<id>" of a link -> process
local spawn = require("ferry.link").spawn

local ffi = require("ffi")
pcall(ffi.cdef, "int fcntl(int fd, int cmd, ...);")
--- A copy of a file descriptor that programs started later don't inherit.
local function dup(fd)
  local copy = ffi.C.fcntl(fd, jit.os == "Linux" and 1030 or 67, ffi.new("int", 0))
  return copy >= 0 and copy or nil
end

-- Variables that this computer's shell set stay here. What a plugin sets, now or later, goes along.
local own_env = uv.os_environ()
local function changed_env(list)
  local out = {}
  for _, kv in ipairs(list or {}) do
    local k, v = kv:match("^([^=]+)=(.*)$")
    if k and own_env[k] ~= v and k ~= "NVIM" and k ~= "NVIM_LISTEN_ADDRESS" and k ~= "PATH" and k ~= "PWD" then
      out[k] = v
    end
  end
  return out
end

--- The mount a program belongs to: its folder's, or that of a path it is given.
function M.mount_for(cmd, cwd, args)
  if here[cmd] then
    return
  end
  local ferry = require("ferry")
  if cwd then
    return ferry.mount_of(cwd), cwd
  end
  cwd = uv.cwd()
  local m = ferry.mount_of(cwd)
  if m then
    return m, cwd
  end
  for _, a in ipairs(args or {}) do
    m = ferry.mount_of(a)
    if m then
      return m, m.root
    end
  end
end

-- Plugins write a temp file and name it in an argument or a variable, for the program to read or
-- to fill in. Such files go along, and come back when the program changed them.
local temp_dir
local function temp_files(o)
  temp_dir = temp_dir or vim.fs.dirname(vim.fn.tempname())
  local files = {}
  local function look(s)
    local at = 1
    while true do
      local from, to = s:find(temp_dir, at, true)
      if not from then
        return
      end
      local path = temp_dir .. (s:sub(to + 1):match("^[%w%._%-/]+") or "")
      if path ~= temp_dir and files[path] == nil then
        local st = uv.fs_stat(path)
        files[path] = st and st.type == "file" and { require("ferry.disk").read(path) or "", st.mode % 512 } or false
      end
      at = to + 1
    end
  end
  for _, a in ipairs(o.args or {}) do
    look(a)
  end
  for _, v in pairs(o.env or {}) do
    look(v)
  end
  if next(files) then
    o.files, o.temp = files, temp_dir
  end
end

-- Handles that look like uv_process_t to plugins.
local Handle = {}
Handle.__index = Handle
function Handle:kill(signal)
  if self.ended then
    return nil, "ESRCH: no such process", "ESRCH"
  end
  self.link:send("kill", self.id, signal or "sigterm")
  return 0
end
function Handle:close(cb)
  self.closed = true
  if cb then
    vim.schedule(cb)
  end
end
function Handle:is_closing()
  return self.closed == true
end
function Handle:is_active()
  return not self.ended
end
function Handle:get_pid()
  return self.pid
end
function Handle:ref() end
function Handle:unref() end
function Handle:has_ref()
  return true
end

-- Our end of stdio slot `n` (0 = stdin): the caller keeps the other end.
local function our_end(slot, n)
  if slot == nil then
    return
  end
  local pipe = uv.new_pipe(false)
  if type(slot) == "number" then
    local fd = slot > 2 and dup(slot)
    if not fd then
      pipe:close()
      return
    end
    assert(pipe:open(fd))
  else
    local fds = assert(uv.pipe({ nonblock = true }, { nonblock = true }))
    assert(slot:open(n == 0 and fds.write or fds.read))
    assert(pipe:open(n == 0 and fds.read or fds.write))
  end
  return pipe
end

local function end_pipe(p)
  if p and not p:is_closing() then
    p:shutdown(function()
      if not p:is_closing() then
        p:close()
      end
    end)
  end
end

local function finish(h, code, signal)
  if h.ended then
    return
  end
  h.ended = true
  live[h.key] = nil
  if h.stdin and not h.stdin:is_closing() then
    h.stdin:close()
  end
  if h.on_exit then
    h.on_exit(code, signal)
  end
end

local hooked = {}
local function hook(link)
  if hooked[link] then
    return
  end
  hooked[link] = true
  link.fast = link.fast or {}
  local function find(id)
    return live[link.gen .. ":" .. id]
  end
  link.fast.out = function(id, n, data)
    local h = find(id)
    if h then
      local p = h.out[n]
      if p and not p:is_closing() then
        p:write(data)
      elseif h.on_data then
        h.on_data(data, n)
      end
    end
  end
  link.fast.eof = function(id, n)
    local h = find(id)
    if h then
      if h.on_eof then
        h.on_eof()
      end
      end_pipe(h.out[n])
      h.out[n] = nil
      if h.ended and not next(h.out) and (h.eof or 2) >= 2 then
        live[h.key] = nil
      end
    end
  end
  link.fast.exit = function(id, code, signal, files)
    local h = find(id)
    if h then
      for path, data in pairs(files or {}) do
        require("ferry.disk").write(path, data)
      end
      finish(h, code, signal)
      if next(h.out) or (h.eof and h.eof < 2) then
        live[h.key] = h -- its output is still coming
      end
    end
  end
end

--- Every program on a lost connection has ended there too.
function M.lost(link)
  for key, h in pairs(live) do
    if h.link == link then
      live[key] = nil
      for n, p in pairs(h.out) do
        if n == 2 and not p:is_closing() and not h.ended then
          p:write("ferry: the connection was lost\n")
        end
        end_pipe(p)
      end
      h.out = {}
      finish(h, 255, 0)
    end
  end
end

--- Starts a program on the VM with the arguments of uv.spawn.
function M.remote(m, cwd, cmd, opts, on_exit)
  local link = m.link
  if link.state ~= "up" then
    return nil, "ENOTCONN: no connection to " .. m.host, "ENOTCONN"
  end
  hook(link)
  local id = next_id
  next_id = id + 1
  local stdio = opts.stdio or {}
  local h = setmetatable({ link = link, id = id, key = link.gen .. ":" .. id, pid = 1000000000 + id, on_exit = on_exit, out = {} }, Handle)
  h.stdin = our_end(stdio[1], 0)
  h.out[1], h.out[2] = our_end(stdio[2], 1), our_end(stdio[3], 2)
  live[h.key] = h
  local o = {
    cmd = cmd, args = opts.args, cwd = cwd, env = changed_env(opts.env), detached = opts.detached or nil, home = uv.os_homedir(),
    stdin = h.stdin and true, stdout = h.out[1] and true, stderr = h.out[2] and true,
  }
  if not vim.in_fast_event() then
    temp_files(o)
  end
  link:send("spawn", id, o)
  if h.stdin then
    h.stdin:read_start(function(err, data)
      if h.ended then
        return
      elseif err or not data then
        link:send("close", id)
        h.stdin:close()
      else
        link:send("write", id, data)
      end
    end)
  end
  return h, h.pid
end

--- Runs what a relay (job.lua) asks for. `send` answers it.
function M.attach(w, send)
  local link = w.mount.link
  if link.state ~= "up" then
    send("out", 2, "ferry: no connection to " .. w.mount.host .. "\r\n")
    send("exit", 1)
    return { ended = true }
  end
  hook(link)
  local id = next_id
  next_id = id + 1
  local h = setmetatable({ link = link, id = id, key = link.gen .. ":" .. id, out = {} }, Handle)
  h.on_data = function(data, n)
    send("out", n, data)
  end
  h.on_exit = function(code)
    if link.state ~= "up" then
      send("out", 2, "\r\nferry: the connection was lost\r\n")
    end
    h.code = code
    if w.term or h.eof == 2 or link.state ~= "up" then
      send("exit", code)
    end
  end
  live[h.key] = h
  local cmd = w.cmd and vim.deepcopy(w.cmd)
  if w.term then
    link:send("term", id, { cmd = cmd, cwd = w.cwd, env = w.env, width = w.width, height = w.height, home = uv.os_homedir() })
  else
    h.eof = 0
    h.on_eof = function()
      h.eof = h.eof + 1
      if h.eof == 2 and h.code then
        send("exit", h.code)
      end
    end
    link:send("spawn", id, {
      cmd = table.remove(cmd, 1), args = cmd, cwd = w.cwd, env = w.env, home = uv.os_homedir(), stdin = true, stdout = true, stderr = true,
    })
  end
  return {
    input = function(data)
      if data then
        link:send(w.term and "keys" or "write", id, data)
      elseif not w.term then
        link:send("close", id)
      end
    end,
    resize = function(width, height)
      link:send("resize", id, width, height)
    end,
    kill = function()
      if not h.ended then
        link:send(w.term and "hangup" or "kill", id, "sigterm")
      end
    end,
  }
end

function M.spawn(cmd, opts, on_exit)
  local m, cwd = M.mount_for(cmd, opts and opts.cwd, opts and opts.args)
  if m then
    return M.remote(m, cwd, cmd, opts, on_exit)
  end
  return spawn(cmd, opts, on_exit)
end

local function take(link, list)
  link.programs = {}
  for p in list:gmatch("[^\n]+") do
    link.programs[p] = true
  end
end

--- Asks for the names of the VM's programs in the background.
function M.learn(link)
  link:request("programs", {}, function(list)
    if list then
      take(link, list)
    end
  end)
end

--- Is there a program `name` on the VM?
function M.executable(link, name)
  if name:find("/", 1, true) then
    local st = link:call("stat", { name, true }, 5000)
    if st then
      return st[1] == "file" and bit.band(st[5], 73) ~= 0
    end
    name = vim.fs.basename(name)
  end
  if not link.programs and not vim.in_fast_event() then
    local list = link:call("programs", {}, 5000)
    if list then
      take(link, list)
    end
  end
  return link.programs ~= nil and link.programs[name] == true
end

return M

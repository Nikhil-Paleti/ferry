-- The VM half. ssh runs this file with the VM's own `nvim -l`, so nothing is installed there.
-- Frames both ways: 4-byte length, then msgpack { id, op, ... }. Ids made here are never used;
-- { 0, "event", ... } goes to the laptop unasked.
local uv = vim.uv
local home = uv.os_homedir()
local op = {} -- op[name](args...) returns the reply, or (nil, error)
local done = false

-- Frames out: one write in flight, and replies pass bulky process output.
local stdin, stdout = uv.new_pipe(false), uv.new_pipe(false)
stdin:open(0)
stdout:open(1)
local urgent, bulk, writing = {}, {}, false
local function pump()
  if writing then
    return
  end
  local frame = table.remove(urgent, 1) or table.remove(bulk, 1)
  if not frame then
    return
  end
  writing = true
  stdout:write(frame, function(err)
    writing = false
    if err then
      done = true
    else
      pump()
    end
  end)
end
local function send(msg, is_bulk)
  local body = vim.mpack.encode(msg)
  local n = #body
  local head = string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
  table.insert(is_bulk and bulk or urgent, head .. body)
  pump()
end

-- Files ---------------------------------------------------------------------------------------

-- base64 first: Neovim's sha256 takes no NUL bytes.
local function hash(data)
  return vim.fn.sha256(vim.base64.encode(data))
end

local function read_all(path)
  local fd, err = uv.fs_open(path, "r", 0)
  if not fd then
    return nil, err
  end
  local st = uv.fs_fstat(fd)
  local parts, at = {}, 0
  while true do
    local chunk, rerr = uv.fs_read(fd, 4194304, at)
    if not chunk then
      uv.fs_close(fd)
      return nil, rerr
    end
    if chunk == "" then
      break
    end
    parts[#parts + 1] = chunk
    at = at + #chunk
  end
  uv.fs_close(fd)
  return table.concat(parts), nil, st
end

-- Folders -------------------------------------------------------------------------------------

local watched, sent = {}, {} -- dir -> fs_event; dir -> true once the laptop has its listing

local function list(dir)
  local fs = uv.fs_scandir(dir)
  if not fs then
    return nil
  end
  local out, n = {}, 0
  while true do
    local name, kind = uv.fs_scandir_next(fs)
    if not name then
      break
    end
    n = n + 1
    local st = n <= 4000 and uv.fs_stat(dir .. "/" .. name)
    kind = kind or (st and st.type) or "file"
    out[name] = st and { kind, st.type, st.size, st.mtime.sec, st.mode } or { kind, kind }
  end
  return out
end

local function watch(dir)
  if watched[dir] then
    return
  end
  local ev = uv.new_fs_event()
  if not ev or not ev:start(dir, {}, vim.schedule_wrap(function()
    if sent[dir] then
      sent[dir] = nil
      send({ 0, "dir", dir })
    end
  end)) then
    return
  end
  watched[dir] = ev
end

--- Listings of `path`'s folders up to `root` that the laptop doesn't have yet.
local function parents(path, root)
  local out, dir = {}, vim.fs.dirname(path)
  while dir and (dir == root or vim.startswith(dir, root == "/" and "/" or root .. "/")) do
    if not sent[dir] then
      watch(dir)
      out[dir] = list(dir)
      sent[dir] = out[dir] and true or nil
    end
    if dir == root or dir == "/" then
      break
    end
    dir = vim.fs.dirname(dir)
  end
  return next(out) and out or nil
end

function op.ls(dir)
  local out = list(dir)
  if out then
    watch(dir)
    sent[dir] = true
  end
  return out or false
end

--- Text, hash and folders of a file.
function op.read(path, root)
  local st = uv.fs_stat(path)
  local reply = { dirs = root and parents(path, root) }
  if st and st.type == "directory" then
    reply.dir = true
    return reply
  end
  if st then
    local data, err = read_all(path)
    if not data then
      return nil, err
    end
    reply.data, reply.hash = data, hash(data)
    reply.ro = not uv.fs_access(path, "W")
  else
    reply.hash = ""
  end
  return reply
end

--- Where a path given to :Ferry leads: absolute, and the repo it is in.
function op.locate(path)
  path = path:gsub("^~", home)
  if path:sub(1, 1) ~= "/" then
    path = home .. "/" .. path
  end
  path = uv.fs_realpath(path)
  if not path then
    return false
  end
  local is_dir = (uv.fs_stat(path) or {}).type == "directory"
  local root = vim.fs.root(is_dir and path .. "/x" or path, { ".jj", ".git" })
  return { path = path, dir = is_dir, root = root or (is_dir and path or vim.fs.dirname(path)) }
end

function op.ping()
  return true
end

-- Loop ----------------------------------------------------------------------------------------

local heard = uv.now()
local function handle(msg)
  local id, name = msg[1], msg[2]
  local fn = op[name]
  if not fn then
    return send({ id, "error", "no such op: " .. tostring(name) })
  end
  local n = table.maxn(msg)
  for i = 3, n do
    if msg[i] == vim.NIL then
      msg[i] = nil
    end
  end
  local ok, res, err = pcall(fn, unpack(msg, 3, n))
  if not ok then
    send({ id, "error", tostring(res) })
  elseif res == nil then
    send({ id, "error", tostring(err or "failed") })
  elseif id ~= 0 then
    send({ id, "ok", res })
  end
end

-- One message at a time, in order: a save must never run inside another one.
local inbox, busy = {}, false
local function drain()
  if busy then
    return
  end
  busy = true
  while #inbox > 0 do
    handle(table.remove(inbox, 1))
  end
  busy = false
end

local parts, have, need = {}, 0, nil
stdin:read_start(function(err, chunk)
  if err or not chunk then
    done = true
    return
  end
  heard = uv.now()
  parts[#parts + 1] = chunk
  have = have + #chunk
  while have >= (need or 4) do
    local data = #parts == 1 and parts[1] or table.concat(parts)
    if need then
      inbox[#inbox + 1] = vim.mpack.decode(data:sub(1, need))
      data, need = data:sub(need + 1), nil
      vim.schedule(drain)
    else
      local a, b, c, d = data:byte(1, 4)
      need = ((a * 256 + b) * 256 + c) * 256 + d
      data = data:sub(5)
    end
    parts, have = { data }, #data
  end
end)

-- A way out when the laptop is gone.
local tick = uv.new_timer()
tick:start(3000, 3000, vim.schedule_wrap(function()
  if uv.now() - heard > 90000 then
    done = true
  end
end))

local v = vim.version()
send({ 0, "hello", { nvim = ("%d.%d.%d"):format(v.major, v.minor, v.patch), home = home } })
while not done do
  vim.wait(3600000, function()
    return done
  end, 1000)
end
os.exit(0)

-- The VM half. ssh runs this file with the VM's own `nvim -l`, so nothing is installed there.
-- Frames both ways: 4-byte length, then msgpack { id, op, ... }. Ids made here are never used;
-- { 0, "event", ... } goes to the laptop unasked.
local uv = vim.uv
local home = uv.os_homedir()
local state_dir = (vim.env.XDG_STATE_HOME or (home .. "/.local/state")) .. "/ferry"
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

local function write_all(fd, data)
  local at = 0
  while at < #data do
    local n, err = uv.fs_write(fd, at == 0 and data or data:sub(at + 1), at)
    if not n then
      return nil, err
    end
    at = at + n
  end
  return uv.fs_fsync(fd)
end

local function same_file(a, b)
  return a and b and a.ino == b.ino and a.size == b.size and a.mtime.sec == b.mtime.sec and a.mtime.nsec == b.mtime.nsec
end

-- The file a symlink ends at, also when that file doesn't exist yet.
local function resolve(path)
  local real = uv.fs_realpath(path)
  if real then
    return real
  end
  local link = uv.fs_readlink(path)
  if link then
    return vim.fs.normalize(link:sub(1, 1) == "/" and link or vim.fs.joinpath(vim.fs.dirname(path), link))
  end
  return path
end

-- A half-written temp file must not be seen by jj, git or a file watcher, so it goes inside the
-- repo's own .jj or .git folder when that is on the same disk.
local function temp_dir(path)
  local dir = vim.fs.dirname(path)
  local dev = (uv.fs_stat(dir) or {}).dev
  for _, name in ipairs({ ".jj", ".git" }) do
    local found = vim.fs.find(name, { path = dir, upward = true, type = "directory", limit = 1 })[1]
    local st = found and uv.fs_stat(found)
    if st and st.dev == dev and uv.fs_access(found, "W") then
      return found
    end
  end
  return dir
end

local seq = 0
local function temp_name(dir)
  seq = seq + 1
  return ("%s/.ferry-%d-%d"):format(dir, uv.os_getpid(), seq)
end

local tracked = {} -- path -> { hash, st }: files open on the laptop

local function remember(path, h, st)
  if tracked[path] then
    tracked[path] = { hash = h, st = st }
  end
end

--- Keeps a copy of text that is about to be replaced on purpose.
local function keep_copy(path, data)
  local dir = state_dir .. "/replaced"
  vim.fn.mkdir(dir, "p", 448)
  local copy = ("%s/%s.%s-%d"):format(dir, vim.fs.basename(path), os.date("%Y%m%d-%H%M%S"), uv.hrtime() % 1000000)
  local fd = uv.fs_open(copy, "w", 384)
  if fd then
    write_all(fd, data)
    uv.fs_close(fd)
    return copy
  end
end

-- For a file that can't be swapped (hard links, a folder we can't write to): the whole new text is
-- here already, the old text goes back if the disk refuses the new one, and a copy of it stays
-- until the write is done, in case the VM dies half way.
local function write_in_place(path, data, old, st)
  local copy = keep_copy(path, old)
  local fd, err = uv.fs_open(path, "r+", 0)
  if not fd then
    if copy then
      uv.fs_unlink(copy)
    end
    return nil, err
  end
  local ok
  if not same_file(st, uv.fs_stat(path)) then
    uv.fs_close(fd)
    if copy then
      uv.fs_unlink(copy)
    end
    return nil, "changed" -- the last look, as in swap_in
  end
  ok, err = write_all(fd, data)
  if ok then
    ok, err = uv.fs_ftruncate(fd, #data)
  end
  if not ok then
    write_all(fd, old)
    uv.fs_ftruncate(fd, #old)
  end
  uv.fs_close(fd)
  if ok and copy then
    uv.fs_unlink(copy)
  end
  return ok, err
end

local umask
local function new_mode()
  umask = umask or tonumber(vim.trim(vim.fn.system("umask")), 8) or 18
  return bit.band(438, bit.bnot(umask))
end

--- Swaps two files in one step. False where the system or the disk can't.
local exchange
do
  local ok, ffi = pcall(require, "ffi")
  if ok and jit.os == "OSX" then
    pcall(ffi.cdef, "int renamex_np(const char *, const char *, unsigned int);")
    exchange = function(a, b)
      return ffi.C.renamex_np(a, b, 2) == 0
    end
  elseif ok then
    pcall(ffi.cdef, "int renameat2(int, const char *, int, const char *, unsigned int);")
    exchange = function(a, b)
      return ffi.C.renameat2(-100, a, -100, b, 2) == 0
    end
  end
end
local function swap(a, b)
  local ok, done = pcall(exchange, a, b)
  return ok and done
end

--- Moves `tmp` to `path`, where the file with `st` and the text `old` was a moment ago (nil: no
--- file). Another program can write there at any moment, also right now. Its text is never lost: a
--- swap gives us the file that was there, and if its text isn't the one we know, it goes back.
local function put_in_place(tmp, path, st, old)
  local now = uv.fs_stat(path)
  if (st and not same_file(st, now)) or (not st and now) then
    return nil, "changed"
  end
  if not st then
    local ok, err, name = uv.fs_link(tmp, path) -- refuses when there is a file now
    if ok then
      uv.fs_unlink(tmp)
      return true
    elseif name == "EEXIST" then
      return nil, "changed"
    end
    return uv.fs_rename(tmp, path)
  end
  local mine = uv.fs_stat(tmp)
  if not swap(tmp, path) then
    return uv.fs_rename(tmp, path)
  end
  if read_all(tmp) == old then
    uv.fs_unlink(tmp)
    return true
  end
  swap(tmp, path)
  if not same_file(mine, uv.fs_stat(tmp)) then
    keep_copy(path, read_all(tmp) or "") -- and one more came in between
  end
  return nil, "changed"
end

local function swap_in(path, data, st, old)
  local dirs = { temp_dir(path), vim.fs.dirname(path) }
  local err
  for i, dir in ipairs(dirs) do
    if i == 1 or dir ~= dirs[1] then
      local tmp = temp_name(dir)
      local fd
      fd, err = uv.fs_open(tmp, "wx", 384)
      if fd then
        local ok
        ok, err = write_all(fd, data)
        if ok and st then
          -- Owner, access lists and attributes, where cp can; the mode always.
          pcall(function()
            vim.system({ "cp", "--attributes-only", "--preserve=ownership,xattr,context", path, tmp }, { stderr = false }):wait(2000)
          end)
          ok, err = uv.fs_fchmod(fd, st.mode % 4096)
        elseif ok then
          ok, err = uv.fs_fchmod(fd, new_mode())
        end
        if ok and st then
          local new = uv.fs_fstat(fd)
          if new.uid ~= st.uid or new.gid ~= st.gid then
            ok, err = nil, "owner"
          end
        end
        uv.fs_close(fd)
        if ok then
          ok, err = put_in_place(tmp, path, st, old)
          if err == "changed" then
            uv.fs_unlink(tmp)
            return nil, err
          elseif ok then
            local dfd = uv.fs_open(vim.fs.dirname(path), "r", 0)
            if dfd then
              uv.fs_fsync(dfd)
              uv.fs_close(dfd)
            end
            return true
          end
        end
        uv.fs_unlink(tmp)
      end
    end
  end
  return nil, err
end

-- Each reconnect starts a new agent. A save that was stuck in the old connection can still arrive
-- after newer ones, so an agent stops writing once a later one has announced itself.
local session, generation = vim.env.FERRY_SESSION, tonumber(vim.env.FERRY_GENERATION)
local session_file = session and ("%s/session-%s"):format(state_dir, session)
local function superseded()
  if not session_file then
    return false
  end
  local now = read_all(session_file)
  return now ~= nil and (tonumber(now) or 0) > generation
end
if session_file then
  vim.fn.mkdir(state_dir, "p", 448)
  if not superseded() then
    local fd = uv.fs_open(session_file, "w", 384)
    if fd then
      write_all(fd, tostring(generation))
      uv.fs_close(fd)
    end
  end
end

--- Saves `data` only if the file still has a text the laptop knows (`bases`: hashes, "" = no file).
--- Old text stays whole until the new text is on disk.
function op.save(path, data, bases, force, again)
  if superseded() then
    return nil, "a newer connection took over"
  end
  local real = resolve(path)
  local old, rerr, st = read_all(real)
  if not old and uv.fs_stat(real) then
    return nil, rerr
  end
  local want, now = hash(data), old and hash(old) or ""
  local copy
  if now == want then
    -- Already there: the reply to an earlier try got lost.
    remember(path, want, st)
    return { hash = want, size = #data }
  end
  if not vim.tbl_contains(bases, now) then
    if not force then
      return { conflict = old and "changed" or "gone", now = now }
    end
    copy = old and keep_copy(path, old)
  end
  if old and not uv.fs_access(real, "W") then
    return nil, "EACCES: read-only on the VM"
  end
  local ok, err
  if st and st.nlink > 1 then
    ok, err = write_in_place(real, data, old, st)
  else
    ok, err = swap_in(real, data, st, old)
    if not ok and err ~= "changed" and old then
      ok, err = write_in_place(real, data, old, st)
    end
  end
  if not ok then
    if err == "changed" then
      -- Look at what is there now. After a lost connection it can be this same save, by the process
      -- before this one.
      if again == 3 then
        return { conflict = "changed" }
      end
      return op.save(path, data, bases, force, (again or 0) + 1)
    end
    return nil, err
  end
  remember(path, want, uv.fs_stat(path))
  return { hash = want, size = #data, copy = copy }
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
    out[name] = st and { kind, st.type, st.size, st.mtime.sec, st.mode, st.mtime.nsec } or { kind, kind }
  end
  return out
end

local function check(path, sure)
  local seen = tracked[path]
  if not seen then
    return
  end
  local st = uv.fs_stat(path)
  if same_file(seen.st, st) or (not st and seen.hash == "") then
    return
  end
  local data, _, rst = nil, nil, nil
  if st then
    data, _, rst = read_all(path)
  end
  if data == "" and not sure then
    -- Many programs empty a file before they write it. Wait for the text.
    vim.defer_fn(function()
      check(path, true)
    end, 100)
    return
  end
  local h = data and hash(data) or ""
  local changed = h ~= seen.hash
  tracked[path] = { hash = h, st = rst }
  if changed then
    -- In line with the replies: a change from before a save must not be heard after it.
    send({ 0, "changed", path, h, data and #data <= 2097152 and data or nil })
  end
end

local function watch(dir)
  if watched[dir] then
    return
  end
  local ev = uv.new_fs_event()
  if not ev or not ev:start(dir, {}, vim.schedule_wrap(function(_, name)
    if sent[dir] then
      sent[dir] = nil
      send({ 0, "dir", dir })
    end
    if name then
      check(dir .. "/" .. name)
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

--- Text, hash and folders of a file. `track` reports later changes to it.
function op.read(path, root, track)
  local st = uv.fs_stat(path)
  local reply = { dirs = root and parents(path, root) }
  if st and st.type == "directory" then
    reply.dir = true
    return reply
  end
  if st then
    local data, err, rst = read_all(path)
    if not data then
      return nil, err
    end
    reply.data, reply.hash = data, hash(data)
    reply.ro = not uv.fs_access(path, "W")
    st = rst
  else
    reply.hash = ""
  end
  if track then
    tracked[path] = { hash = reply.hash, st = st }
    watch(vim.fs.dirname(path))
  end
  return reply
end

--- Many files at once, for lists of code locations. Stops when the total gets too big.
function op.readmany(paths, budget)
  local out = {}
  for _, path in ipairs(paths) do
    local st = uv.fs_stat(path)
    if st and st.type == "file" and st.size <= budget then
      out[path] = read_all(path)
      budget = budget - st.size
    else
      out[path] = false
    end
  end
  return out
end

--- After a reconnect: which of the laptop's open files changed meanwhile.
function op.track(files)
  for path, h in pairs(files) do
    tracked[path] = { hash = h, st = false }
    watch(vim.fs.dirname(path))
    check(path)
  end
  return true
end

function op.untrack(path)
  tracked[path] = nil
  return true
end

--- Where a path given to :Ferry leads: absolute, and the repo it is in. With `read`, a file's text
--- comes along.
function op.locate(path, read)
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
  root = root or (is_dir and path or vim.fs.dirname(path))
  return { path = path, dir = is_dir, root = root, file = read and op.read(is_dir and path .. "/." or path, root, not is_dir) or nil }
end

function op.ping()
  return true
end

-- Programs ------------------------------------------------------------------------------------

local procs = {} -- id -> { handle, stdin, paused }

--- A program by name, by its path here, or by the path it would have under the laptop's home.
local function find_program(cmd, laptop_home)
  if not cmd:find("/", 1, true) then
    return cmd
  end
  if uv.fs_access(cmd, "X") then
    return cmd
  end
  if laptop_home and vim.startswith(cmd, laptop_home .. "/") then
    local there = home .. cmd:sub(#laptop_home + 1)
    if uv.fs_access(there, "X") then
      return there
    end
  end
  return vim.fs.basename(cmd)
end

-- Reading stops while the laptop is behind, so a search with endless results can't fill memory.
local function relay(id, n, pipe)
  local function on_data(err, data)
    if err or not data then
      if not pipe:is_closing() then
        pipe:close()
      end
      send({ 0, "eof", id, n }, true)
      return
    end
    send({ 0, "out", id, n, data }, true)
    if #bulk > 200 and not pipe:is_closing() then
      pipe:read_stop()
      local t = uv.new_timer()
      t:start(20, 20, function()
        if done or pipe:is_closing() then
          t:close()
        elseif #bulk < 50 then
          t:close()
          pipe:read_start(on_data)
        end
      end)
    end
  end
  pipe:read_start(on_data)
end

--- Puts the laptop's temp files (`o.files`) in a folder here and changes their names in `o` to
--- match. Returns a function that gives back the ones the program changed, and cleans up.
local function borrow(o)
  local dir = vim.fn.tempname()
  local names = {}
  for path, file in pairs(o.files) do
    local at = dir .. path:sub(#o.temp + 1)
    names[path] = at
    vim.fn.mkdir(vim.fs.dirname(at), "p", 448)
    if file then
      local fd = assert(uv.fs_open(at, "w", file[2]))
      write_all(fd, file[1])
      uv.fs_close(fd)
    end
  end
  local function swap(s)
    local out, at = {}, 1
    while true do
      local from, to = s:find(o.temp, at, true)
      if not from then
        break
      end
      out[#out + 1] = s:sub(at, from - 1) .. dir
      at = to + 1
    end
    out[#out + 1] = s:sub(at)
    return table.concat(out)
  end
  for i, a in ipairs(o.args or {}) do
    o.args[i] = swap(a)
  end
  for k, v in pairs(o.env or {}) do
    o.env[k] = swap(v)
  end
  return function()
    local changed
    for path, at in pairs(names) do
      local data = read_all(at)
      if data and data ~= (o.files[path] and o.files[path][1] or nil) then
        changed = changed or {}
        changed[path] = data
      end
    end
    vim.fn.delete(dir, "rf")
    return changed
  end
end

--- opts: { cmd, args, cwd, env = { K = V }, stdin, stdout, stderr, detached, home, files, temp }
function op.spawn(id, o)
  local give_back = o.files and borrow(o)
  local env
  if o.env and next(o.env) then
    env = {}
    for k, v in pairs(vim.tbl_extend("force", uv.os_environ(), o.env)) do
      env[#env + 1] = k .. "=" .. v
    end
  end
  local pipes = { o.stdin and uv.new_pipe(false) or nil, o.stdout and uv.new_pipe(false) or nil, o.stderr and uv.new_pipe(false) or nil }
  local p = {}
  local handle, err = uv.spawn(find_program(o.cmd, o.home), {
    args = o.args, cwd = o.cwd, env = env, detached = o.detached, stdio = { pipes[1], pipes[2], pipes[3] },
  }, function(code, signal)
    if give_back then
      vim.schedule(function()
        send({ 0, "exit", id, code, signal, give_back() }, true)
      end)
    else
      send({ 0, "exit", id, code, signal }, true)
    end
    if p.stdin and not p.stdin:is_closing() then
      p.stdin:close()
    end
    p.handle:close()
    procs[id] = nil
  end)
  if not handle then
    for i = 1, 3 do
      if pipes[i] then
        pipes[i]:close()
      end
    end
    send({ 0, "out", id, 2, ("%s: %s\n"):format(o.cmd, err) }, true)
    send({ 0, "eof", id, 1 }, true)
    send({ 0, "eof", id, 2 }, true)
    send({ 0, "exit", id, 127, 0 }, true)
    return true
  end
  p.handle, p.stdin, p.keep = handle, pipes[1], o.detached
  procs[id] = p
  for n = 1, 2 do
    if pipes[n + 1] then
      relay(id, n, pipes[n + 1])
    end
  end
  return true
end

function op.write(id, data)
  local p = procs[id]
  if p and p.stdin and not p.stdin:is_closing() then
    p.stdin:write(data)
  end
  return true
end

function op.close(id)
  local p = procs[id]
  if p and p.stdin and not p.stdin:is_closing() then
    p.stdin:shutdown(function()
      if not p.stdin:is_closing() then
        p.stdin:close()
      end
    end)
  end
  return true
end

function op.kill(id, signal)
  local p = procs[id]
  if p then
    p.handle:kill(signal)
  end
  return true
end

--- Programs in a terminal of their own.
local terms = {} -- id -> job
function op.term(id, o)
  local cmd = o.cmd or { vim.env.SHELL or "sh", "-l" }
  if type(cmd) == "table" then
    cmd[1] = find_program(cmd[1], o.home)
  end
  local ok, job = pcall(vim.fn.jobstart, cmd, {
    cwd = o.cwd, env = vim.tbl_extend("force", { TERM = "xterm-256color" }, o.env or {}), pty = true, width = o.width, height = o.height,
    on_stdout = function(_, data)
      send({ 0, "out", id, 1, (table.concat(data, "\n"):gsub("%z", "\n")) }, true)
    end,
    on_exit = function(_, code)
      terms[id] = nil
      send({ 0, "exit", id, code, 0 }, true)
    end,
  })
  if not ok or job <= 0 then
    send({ 0, "out", id, 1, "ferry: can't start " .. vim.inspect(cmd) .. "\r\n" }, true)
    send({ 0, "exit", id, 127, 0 }, true)
  else
    terms[id] = job
  end
  return true
end

function op.keys(id, data)
  if terms[id] then
    vim.fn.chansend(terms[id], data)
  end
  return true
end

function op.resize(id, width, height)
  if terms[id] then
    vim.fn.jobresize(terms[id], width, height)
  end
  return true
end

function op.hangup(id)
  if terms[id] then
    vim.fn.jobstop(terms[id])
  end
  return true
end

--- Names of all programs on the PATH, so the laptop can answer executable() by itself.
function op.programs()
  local names, seen = {}, {}
  for dir in (vim.env.PATH or ""):gmatch("[^:]+") do
    local fs = not seen[dir] and uv.fs_scandir(dir)
    seen[dir] = true
    while fs do
      local name = uv.fs_scandir_next(fs)
      if not name then
        break
      end
      if not seen["/" .. name] and uv.fs_access(dir .. "/" .. name, "X") then
        seen["/" .. name] = true
        names[#names + 1] = name
      end
    end
  end
  return table.concat(names, "\n")
end

-- Single files, for tools that ask about paths no listing covers ------------------------------

function op.stat(path, follow)
  local st = (follow and uv.fs_stat or uv.fs_lstat)(path)
  return st and { st.type, st.type, st.size, st.mtime.sec, st.mode, st.mtime.nsec } or false
end

function op.realpath(path)
  return uv.fs_realpath(path) or false
end

function op.mkdir(path)
  return vim.fn.mkdir(path, "p") == 1 or nil, "can't make " .. path
end

function op.rename(from, to)
  local ok, err = uv.fs_rename(from, to)
  return ok, err
end

--- `flags` as for Vim's delete(): "" a file, "d" an empty folder, "rf" everything below.
function op.delete(path, flags)
  return vim.fn.delete(path, flags) == 0 or nil, "can't delete " .. path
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

-- A slow fallback for folders without change events, and a way out when the laptop is gone.
local tick = uv.new_timer()
tick:start(3000, 3000, vim.schedule_wrap(function()
  for path in pairs(tracked) do
    check(path)
  end
  if uv.now() - heard > 90000 or superseded() then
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
for _, p in pairs(procs) do
  if not p.keep then
    p.handle:kill("sigterm")
  end
end
if session_file and not superseded() then
  uv.fs_unlink(session_file)
end
os.exit(0)

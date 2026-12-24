-- One ssh process per VM, kept alive. Replies are read in a fast callback, so a caller that has to
-- wait never runs other editor code meanwhile and always has a time limit.
local uv = vim.uv
local M = {}
M.links = {} -- host -> link

local Link = {}
Link.__index = Link

-- Tells this Neovim's connections apart from those of any other.
local session = vim.fn.sha256(("%s:%d:%d"):format(vim.uv.os_gethostname(), vim.uv.os_getpid(), vim.uv.hrtime())):sub(1, 16)

local agent
local function agent_source()
  if not agent then
    local file = vim.api.nvim_get_runtime_file("lua/ferry/agent.lua", false)[1]
    local fd = assert(io.open(file, "rb"))
    agent = fd:read("*a")
    fd:close()
  end
  return agent
end

local function quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- PATH comes from an interactive login shell, because that is where people set it. `sh` reads the
-- command, so it works whatever the login shell is.
local function remote_command(session, generation)
  local script = ([[
p=$("${SHELL:-sh}" -lic 'printf "\n@ferry@%%s\n" "$PATH"' </dev/null 2>/dev/null | sed -n 's/^@ferry@//p' | tail -n 1)
PATH="${p:-$PATH}:$HOME/.local/share/nvim/mason/bin"; export PATH
command -v nvim >/dev/null 2>&1 || { echo 'ferry: nvim is not on the PATH of the VM' >&2; exit 127; }
export FERRY_SESSION=%s FERRY_GENERATION=%d
exec nvim -u NONE -i NONE -n -l /dev/fd/3 3<<'FERRY_AGENT'
%s
FERRY_AGENT
]]):format(session, generation, agent_source())
  return "exec sh -c " .. quote(script)
end

--- A connection of our own, so a stall in another one can't hold it up. With `shared`, one that
--- your ssh config keeps open is used instead.
function M.ssh_args(host, extra, shared)
  local args = { "-o", "Compression=yes", "-o", "ControlMaster=no", "-o", "ConnectTimeout=15" }
  if not shared then
    vim.list_extend(args, { "-o", "ControlPath=none" })
  end
  vim.list_extend(args, extra or {})
  args[#args + 1] = host
  return args
end

local function encode(msg)
  local body = vim.mpack.encode(msg)
  local n = #body
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) .. body
end

function M.get(host)
  local link = M.links[host]
  if not link then
    link = setmetatable({ host = host, state = "off", waiting = {}, next_id = 1, tries = 0, on = {}, gen = 0 }, Link)
    M.links[host] = link
  end
  return link
end

--- Calls fn(...) on "up", "down", "changed", "dir" and process events. Runs on the main loop.
function Link:listen(event, fn)
  self.on[event] = self.on[event] or {}
  table.insert(self.on[event], fn)
end

function Link:emit(event, ...)
  for _, fn in ipairs(self.on[event] or {}) do
    local ok, err = pcall(fn, ...)
    if not ok then
      vim.notify("ferry: " .. tostring(err), vim.log.levels.ERROR)
    end
  end
end

-- Fast context: no editor calls here.
function Link:receive(msg)
  self.heard = uv.now()
  self.seq = (self.seq or 0) + 1 -- says which of two answers or reports is the newer one
  local id, kind = msg[1], msg[2]
  if type(msg[3]) == "table" then
    msg[3].seq = self.seq
  end
  if id ~= 0 then
    local cb = self.waiting[id]
    self.waiting[id] = nil
    if cb then
      if kind == "ok" then
        cb(msg[3], nil)
      else
        cb(nil, msg[3] or "failed")
      end
    end
  elseif kind == "hello" then
    self.info, self.state, self.tries, self.reason = msg[3], "up", 0, nil
    if self.fast and self.fast.hello then
      self.fast.hello()
    end
    vim.schedule(function()
      self:emit("up", self.info)
    end)
  elseif self.fast and self.fast[kind] then
    self.fast[kind](unpack(msg, 3, table.maxn(msg)))
  else
    local seq = self.seq
    vim.schedule(function()
      self.now = seq -- the one being told
      self:emit(kind, unpack(msg, 3, table.maxn(msg)))
      self.now = nil
    end)
  end
end

function Link:reader(gen)
  local parts, have, need = {}, 0, nil
  return function(err, chunk)
    if gen ~= self.gen then
      return
    end
    if err or not chunk then
      return self:drop("the connection closed", gen)
    end
    parts[#parts + 1] = chunk
    have = have + #chunk
    while have >= (need or 4) do
      local data = #parts == 1 and parts[1] or table.concat(parts)
      if need then
        local ok, msg = pcall(vim.mpack.decode, data:sub(1, need))
        data, need = data:sub(need + 1), nil
        if not ok then
          return self:drop("the VM sent something unreadable", gen)
        end
        self:receive(msg)
      else
        local a, b, c, d = data:byte(1, 4)
        need = ((a * 256 + b) * 256 + c) * 256 + d
        if need > 1073741824 then
          return self:drop("the VM sent something unreadable: is a login script printing text?", gen)
        end
        data = data:sub(5)
      end
      parts, have = { data }, #data
    end
  end
end

--- Starts ssh. Safe to call at any time; does nothing while connecting or up.
function Link:connect()
  if self.state == "up" or self.state == "connecting" then
    return
  end
  self.state, self.wanted = "connecting", true
  self.gen = self.gen + 1
  local gen = self.gen
  local config = require("ferry.config").options
  local stdin, stdout, stderr = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
  local errs = {}
  local args = M.ssh_args(self.host, { "-T", "-o", "BatchMode=yes" }, self.shared)
  args[#args + 1] = remote_command(session, gen)
  local proc, perr
  proc, perr = M.spawn(config.ssh, { args = args, stdio = { stdin, stdout, stderr }, cwd = uv.os_homedir(), hide = true }, function(code)
    proc:close()
    if gen == self.gen then
      -- ssh's last words are the best explanation; give them a moment to arrive.
      local t = uv.new_timer()
      t:start(20, 0, function()
        t:close()
        local text = table.concat(errs)
        if not self.shared and text:find("Permission denied", 1, true) then
          -- It wants a password or a second factor. You may have a connection open already.
          self.shared = true
          self:drop(vim.trim(text), gen)
          return
        end
        self.fatal = code == 127 or text:find("Permission denied", 1, true) ~= nil or text:find("Could not resolve", 1, true) ~= nil
        self:drop(text ~= "" and vim.trim(text) or ("ssh ended with code " .. code), gen)
      end)
    end
  end)
  self.proc, self.stdin, self.heard = proc, stdin, uv.now()
  if not proc then
    return self:drop("could not start ssh: " .. tostring(perr), gen)
  end
  stderr:read_start(function(_, chunk)
    if chunk then
      errs[#errs + 1] = chunk
    else
      stderr:close()
    end
  end)
  local feed = self:reader(gen)
  stdout:read_start(function(err, chunk)
    if err or not chunk then
      stdout:read_stop()
      stdout:close()
      -- The exit callback has the reason, so let it speak first.
      local t = uv.new_timer()
      t:start(100, 0, function()
        t:close()
        self:drop("the connection closed", gen)
      end)
      return
    end
    feed(err, chunk)
  end)
  self:heartbeat()
end

--- The connection is gone: every waiting caller hears about it, then we try again.
function Link:drop(reason, gen)
  if gen and gen ~= self.gen then
    return
  end
  if self.state == "off" or self.state == "down" then
    return
  end
  local was = self.state
  self.gen = self.gen + 1
  self.state, self.reason = "down", reason
  if self.proc and not self.proc:is_closing() then
    self.proc:kill("sigkill")
  end
  if self.stdin and not self.stdin:is_closing() then
    self.stdin:close()
  end
  local waiting = self.waiting
  self.waiting = {}
  for _, cb in pairs(waiting) do
    cb(nil, "offline")
  end
  local fatal = self.fatal
  vim.schedule(function()
    self:emit("down", reason, was == "up", fatal)
  end)
  if self.wanted and not fatal then
    -- A plain timer, so it also runs while an open is waiting for the connection.
    self.tries = self.tries + 1
    local t = uv.new_timer()
    t:start(math.min(10000, require("ferry.config").options.retry_ms * 2 ^ math.min(self.tries - 1, 6)), 0, function()
      t:close()
      if self.wanted and self.state == "down" then
        self:connect()
      end
    end)
  end
end

function Link:close()
  self.wanted = false
  if self.state ~= "off" then
    self:drop("closed")
    self.state = "off"
  end
  if self.beat then
    self.beat:close()
    self.beat = nil
  end
end

--- Finds a stalled connection in seconds rather than minutes, and a laptop waking from sleep at once.
function Link:heartbeat()
  if self.beat then
    return
  end
  local limit = require("ferry.config").options.stall_ms
  local last, asked = uv.now(), nil
  self.beat = uv.new_timer()
  self.beat:start(1000, 1000, function()
    local now = uv.now()
    local slept = now - last > 5000
    last = now
    if self.state == "connecting" and now - self.heard > 60000 then
      return self:drop("no answer from the VM")
    end
    if self.state ~= "up" then
      asked = nil
      return
    end
    if slept then
      self.heard = now - limit
    end
    if asked and self.heard < asked and now - asked > limit then
      asked = nil
      return self:drop("no answer from the VM")
    end
    if asked and self.heard >= asked then
      asked = nil
    end
    if not asked and now - self.heard > 2500 then
      asked = now
      self:request("ping", {}, function() end)
    end
  end)
end

--- Sends a request; cb(reply, err) runs in a fast callback. err is "offline" without a connection.
--- An `early` one may go out while still connecting, so its answer comes with the first bytes.
function Link:request(name, args, cb, early)
  if self.state ~= "up" and not (early and self.state == "connecting") then
    return cb(nil, "offline")
  end
  local id = self.next_id
  self.next_id = id + 1
  self.waiting[id] = cb
  local msg = { id, name }
  for i = 1, table.maxn(args) do
    msg[i + 2] = args[i] == nil and vim.NIL or args[i]
  end
  self.requests = (self.requests or 0) + 1
  self.stdin:write(encode(msg))
  return id
end

--- Sends without expecting a reply.
function Link:send(name, ...)
  if self.state ~= "up" then
    return false
  end
  self.stdin:write(encode({ 0, name, ... }))
  return true
end

--- Like request, and waits. Keys typed meanwhile are kept; Ctrl-C stops the wait.
function Link:call(name, args, timeout)
  if vim.in_fast_event() then
    return nil, "ferry can't wait for the VM here"
  end
  local done, res, err
  local id = self:request(name, args, function(r, e)
    done, res, err = true, r, e
  end)
  if not done then
    local ok, why = vim.wait(timeout or 15000, function()
      return done
    end, 5, true)
    if not ok then
      self.waiting[id] = nil
      return nil, why == -2 and "interrupted" or "no answer in time"
    end
  end
  return res, err
end

--- Waits until the link is up.
function Link:wait_up(timeout)
  vim.wait(timeout or 30000, function()
    return self.state == "up" or (self.state == "down" and self.fatal) or self.state == "off"
  end, 10, true)
  return self.state == "up", self.reason
end

-- The real uv.spawn, even after ferry.proc has put its own in place.
M.spawn = uv.spawn

return M

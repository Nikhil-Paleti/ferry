-- The local process behind a terminal or job on the VM: `nvim -l relay.lua SOCKET KEY`. Neovim
-- treats it as any other job; it passes everything on to the Neovim that started it, which has
-- the connection.
local uv = vim.uv
local socket, key = _G.arg[1], _G.arg[2]
local sock = uv.new_pipe(false)
local tty = uv.guess_handle(0) == "tty" and uv.new_tty(0, true)
local input = tty
if not tty then
  input = uv.new_pipe(false)
  if not pcall(function() assert(input:open(0)) end) then
    input = nil
  end
end
local code

local function send(...)
  local body = vim.mpack.encode({ ... })
  sock:write(("%08x"):format(#body) .. body)
end

local function write_all(fd, data)
  local at = 1
  while at <= #data do
    local n, _, name = uv.fs_write(fd, data:sub(at))
    if n then
      at = at + n
    elseif name == "EAGAIN" then
      uv.sleep(1)
    else
      return
    end
  end
end

local function size()
  if tty then
    local w, h = uv.tty_get_winsize(tty)
    return w or 80, h or 24
  end
end

assert(sock:connect(socket, function(err)
  if err then
    code = 1
    return
  end
  send("start", key, size())
  if tty then
    uv.tty_set_mode(tty, 1)
    local sig = uv.new_signal()
    sig:start("sigwinch", function()
      send("resize", size())
    end)
  end
  if input then
    input:read_start(function(_, data)
      if data then
        send("in", data)
      else
        send("eof")
      end
    end)
  end
  local buf = ""
  sock:read_start(function(_, data)
    if not data then
      code = code or 1
      return
    end
    buf = buf .. data
    while #buf >= 8 do
      local n = tonumber(buf:sub(1, 8), 16)
      if #buf < 8 + n then
        break
      end
      local msg = vim.mpack.decode(buf:sub(9, 8 + n))
      buf = buf:sub(9 + n)
      if msg[1] == "out" then
        write_all(msg[2], msg[3])
      elseif msg[1] == "exit" then
        code = msg[2]
      end
    end
  end)
end))

for _, name in ipairs({ "sighup", "sigterm", "sigint" }) do
  uv.new_signal():start(name, function()
    send("hangup")
    code = 143
  end)
end
while not code do
  vim.wait(3600000, function()
    return code ~= nil
  end, 200)
end
if tty then
  pcall(uv.tty_reset_mode)
end
vim.wait(20)
os.exit(code)

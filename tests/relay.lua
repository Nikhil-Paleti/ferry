-- stdin -> sh -c CMD -> stdout. $FERRY_CONTROL can hold:
--   "refuse"   end at once          "hang"   pass nothing on, either way
--   "in N"     pass N more bytes to the VM, then break the connection
--   "out N"    pass N more bytes back, then break the connection
local uv = vim.uv
local control = vim.env.FERRY_CONTROL
local function read()
  local fd = uv.fs_open(control, "r", 0)
  if not fd then
    return ""
  end
  local s = uv.fs_read(fd, 100, 0) or ""
  uv.fs_close(fd)
  return vim.trim(s)
end
if read() == "refuse" then
  io.stderr:write("ssh: connect to host: Connection refused\n")
  os.exit(255)
end
local delay = tonumber(vim.env.FERRY_DELAY or 0)
local i, o = uv.new_pipe(false), uv.new_pipe(false)
i:open(0)
o:open(1)
local ci, co = uv.new_pipe(false), uv.new_pipe(false)
local code
local child = uv.spawn("sh", { args = { "-c", _G.arg[1] }, stdio = { ci, co, 2 } }, function(c)
  code = c
end)
local over
local left = {}
local function pass(way, from, to)
  from:read_start(function(err, chunk)
    if err or not chunk then
      if way == "in" then
        ci:close()
      else
        over = true
      end
      return
    end
    local mode = read()
    if mode == "hang" then
      return -- a dead network: bytes go nowhere and nobody is told
    end
    local which, n = mode:match("^(%a+) (%d+)$")
    if which == way then
      left[way] = left[way] or tonumber(n)
      if #chunk >= left[way] then
        local part = chunk:sub(1, left[way])
        if #part > 0 then
          to:write(part, function() over = true end)
        else
          over = true
        end
        from:read_stop()
        return
      end
      left[way] = left[way] - #chunk
    end
    if delay > 0 then
      local t = uv.new_timer()
      t:start(delay, 0, function()
        t:close()
        to:write(chunk)
      end)
    else
      to:write(chunk)
    end
  end)
end
pass("in", i, ci)
pass("out", co, o)
while not over do
  vim.wait(60000, function() return over end, 200)
end
-- The VM sees the connection close; it isn't killed.
if not ci:is_closing() then
  ci:close()
end
vim.wait(1500, function() return code ~= nil end, 5)
os.exit(code or 255)

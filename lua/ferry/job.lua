-- Terminals and jobs on the VM. jobstart() is part of Neovim's core, so it can't be sent there;
-- it starts relay.lua here instead, which hands its input and output to us.
local uv = vim.uv
local M = {}

local server, socket
local wanted, next_key = {}, 1 -- key -> what a relay should run

local function serve(client)
  local buf, job, send = "", nil, nil
  function send(...)
    if not client:is_closing() then
      local body = vim.mpack.encode({ ... })
      client:write(("%08x"):format(#body) .. body)
    end
  end
  local function finish()
    if job and not job.ended then
      job.kill()
    end
    if not client:is_closing() then
      client:close()
    end
  end
  client:read_start(function(_, data)
    if not data then
      return finish()
    end
    buf = buf .. data
    while #buf >= 8 do
      local n = tonumber(buf:sub(1, 8), 16)
      if #buf < 8 + n then
        break
      end
      local msg = vim.mpack.decode(buf:sub(9, 8 + n))
      buf = buf:sub(9 + n)
      local what = msg[1]
      if what == "start" then
        local w = wanted[msg[2]]
        wanted[msg[2]] = nil
        if not w then
          return finish()
        end
        w.width, w.height = msg[3], msg[4]
        job = require("ferry.proc").attach(w, send)
      elseif not job then
        return finish()
      elseif what == "in" then
        job.input(msg[2])
      elseif what == "eof" then
        job.input(nil)
      elseif what == "resize" then
        job.resize(msg[2], msg[3])
      elseif what == "hangup" then
        job.kill()
      end
    end
  end)
end

local function listen()
  if not server then
    server = uv.new_pipe(false)
    socket = vim.fn.tempname()
    assert(server:bind(socket))
    uv.fs_chmod(socket, 384)
    server:listen(16, function()
      local client = uv.new_pipe(false)
      server:accept(client)
      serve(client)
    end)
  end
  return socket
end

--- The local command that stands for running `cmd` (a list, a shell line, or nil for a shell).
local function relay(m, cwd, cmd, opts)
  local key = tostring(next_key)
  next_key = next_key + 1
  wanted[key] = { mount = m, cwd = cwd, cmd = cmd, env = opts.env, term = opts.term or opts.pty }
  local file = vim.api.nvim_get_runtime_file("lua/ferry/relay.lua", false)[1]
  return { vim.v.progpath, "-u", "NONE", "-i", "NONE", "-n", "-l", file, listen(), key }
end

function M.install()
  local start = vim.fn.jobstart
  local function jobstart(cmd, opts)
    opts = opts or vim.empty_dict()
    local first = type(cmd) == "table" and cmd[1] or cmd:match("^%S+")
    local m, cwd = require("ferry.proc").mount_for(first, opts.cwd, type(cmd) == "table" and cmd or nil)
    if not m then
      return start(cmd, opts)
    end
    local shell = opts.term and (cmd == vim.o.shell or (type(cmd) == "table" and #cmd == 1 and cmd[1] == vim.o.shell))
    local list = cmd
    if shell then
      list = nil -- your shell there, which may be another one
    elseif type(cmd) == "string" then
      list = { "sh", "-c", cmd }
    end
    opts = vim.tbl_extend("force", {}, opts)
    local line = relay(m, cwd, list, opts)
    opts.cwd, opts.env, opts.clear_env = nil, nil, nil
    return start(line, opts)
  end
  vim.fn.jobstart = jobstart
  vim.fn.termopen = function(cmd, opts)
    return jobstart(cmd, vim.tbl_extend("force", opts or {}, { term = true }))
  end

  local system = vim.fn.system
  -- v:shell_error can't be set, so a tiny local command leaves the same code behind.
  local function leave_code(code)
    if code ~= vim.v.shell_error then
      system({ "sh", "-c", "exit " .. code })
    end
  end
  for _, name in ipairs({ "system", "systemlist" }) do
    local orig = vim.fn[name]
    vim.fn[name] = function(cmd, input, ...)
      local first = type(cmd) == "table" and cmd[1] or cmd:match("^%S+")
      local m, cwd = require("ferry.proc").mount_for(first, nil, type(cmd) == "table" and cmd or nil)
      if not m then
        if input == nil then
          return orig(cmd)
        end
        return orig(cmd, input, ...)
      end
      local list = type(cmd) == "table" and cmd or { "sh", "-c", cmd }
      local r = vim.system(list, { cwd = cwd, stdin = type(input) == "table" and table.concat(input, "\n") .. "\n" or input }):wait()
      local out = (r.stdout or "") .. (r.stderr or "")
      leave_code(r.code)
      if name == "system" then
        return (out:gsub("%z", "\1"))
      end
      local lines = vim.split(out, "\n", { plain = true })
      if lines[#lines] == "" then
        lines[#lines] = nil
      end
      return lines
    end
  end
end

return M

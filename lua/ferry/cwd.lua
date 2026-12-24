-- Makes a folder on the VM the working folder. This process can't really go there, so it goes to
-- an empty stand-in folder of its own, and everything that asks for the working folder is told
-- the VM's. Tabs and windows can have their own, as always.
local uv = vim.uv
local M = {}

local base -- the stand-ins live here
local real_cwd = uv.cwd

local function anchor(host, path)
  base = base or uv.fs_realpath(vim.fn.stdpath("state")) .. "/ferry/cwd"
  return ("%s/%s%s"):format(base, host, path)
end

--- Host and path behind a stand-in folder (or a file name made from one).
function M.behind(path)
  if base and path and vim.startswith(path, base .. "/") then
    return path:sub(#base + 2):match("^([^/]+)(/.*)$")
  end
end

local function map(path)
  local _, there = M.behind(path)
  return there or path
end

local function enter(change, path)
  local m = require("ferry").mount_of(path)
  if not m then
    return change(path)
  end
  local dir = anchor(m.host, vim.fs.normalize(path))
  require("ferry.fs").real.mkdir(dir, "p", 448)
  return change(dir)
end

function M.install()
  anchor("x", "/")
  uv.cwd = function()
    local cwd, err, name = real_cwd()
    if cwd then
      return map(cwd)
    end
    return cwd, err, name
  end
  local getcwd = vim.fn.getcwd
  vim.fn.getcwd = function(...)
    return map(getcwd(...))
  end
  local chdir, set, uv_chdir = vim.fn.chdir, vim.api.nvim_set_current_dir, uv.chdir
  vim.fn.chdir = function(path, ...)
    local rest = { n = select("#", ...), ... }
    return map(enter(function(p)
      return chdir(p, unpack(rest, 1, rest.n))
    end, path))
  end
  vim.api.nvim_set_current_dir = function(path)
    return enter(set, path)
  end
  uv.chdir = function(path)
    return enter(uv_chdir, path)
  end
  -- ":." makes a path relative to the working folder.
  local modify = vim.fn.fnamemodify
  vim.fn.fnamemodify = function(path, mods)
    if type(path) == "string" and type(mods) == "string" and mods:find(":.", 1, true) then
      local cwd = uv.cwd()
      if vim.startswith(path, cwd .. "/") and require("ferry").mount_of(cwd) then
        return modify(path:sub(#cwd + 2), (mods:gsub(":%.", ""):gsub(":~", ""):gsub(":p", "")))
      end
    end
    return modify(path, mods)
  end
  -- `:e name` in such a folder means the file on the VM.
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = vim.api.nvim_create_augroup("ferry.cwd", {}),
    pattern = (base:gsub("[%*%?%[%]{},\\ ]", "\\%0")) .. "/*",
    nested = true,
    callback = function(ev)
      local _, path = M.behind(ev.match)
      if not path then
        return
      end
      local known = vim.fn.bufnr("^" .. vim.fn.escape(path, "\\*?[]{},^$") .. "$")
      if known > 0 and known ~= ev.buf then
        vim.schedule(function()
          if vim.api.nvim_get_current_buf() == ev.buf then
            vim.cmd.buffer(known)
          end
          pcall(vim.api.nvim_buf_delete, ev.buf, { force = true })
        end)
        return
      end
      vim.api.nvim_buf_set_name(ev.buf, path)
      vim.cmd.edit()
    end,
  })
end

return M

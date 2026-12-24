#!/bin/sh
# Lists global names the code uses that aren't Lua's or Neovim's: typos and missing locals.
cd "$(dirname "$0")/.." || exit 1
nvim -u NONE -l - <<'L'
local known = {}
for k in pairs(_G) do known[k] = true end
known.Snacks = true
local bad = false
for _, f in ipairs(vim.fn.glob("lua/**/*.lua", false, true)) do
  local fn = assert(loadfile(f))
  local list = {}
  require("jit.bc").dump(fn, { write = function(_, ...) list[#list + 1] = table.concat({ ... }) end, close = function() end, flush = function() end }, true)
  for op, name in table.concat(list):gmatch("(G[GS]ET)[^\n]-\"([%w_]+)\"") do
    if not known[name] or op == "GSET" then
      print(f .. ": global " .. name)
      bad = true
    end
  end
end
os.exit(bad and 1 or 0)
L

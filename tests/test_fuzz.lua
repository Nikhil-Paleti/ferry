-- Random typing, saving, breaks and edits on the VM. SEED=n repeats a run, STEPS=n makes it longer.
local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
vim.o.hidden = true
local o = require("ferry.config").options
o.retry_ms = 5
o.stall_ms = 1100
T.mount()
local seed = tonumber(vim.env.SEED) or (vim.uv.hrtime() % 1000000)
T.test("nothing is lost in a random session, seed " .. seed, function()
  math.randomseed(seed)
  local F = require("ferry.file")
  local p = T.put("fuzz.txt", "v0\nend\n")
  local b = T.edit(p)
  -- Texts this Neovim has had in front of the user, or saved: only those may be replaced.
  local seen = { ["v0\nend\n"] = true }
  local theirs, mine, log = {}, {}, {}
  local cur = T.get(p)
  local function text()
    return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") .. "\n"
  end
  local function look()
    if F.files[b].bases and not vim.bo[b].modified then
      seen[text()] = true
    end
    local now = T.get(p)
    if now ~= cur then
      T.ok(seen[cur] or mine[cur], "replaced a text it never saw: " .. vim.inspect(cur) .. " by " .. vim.inspect(now) .. "\n" .. table.concat(log, " "))
      T.ok(mine[now], "a text nobody wrote: " .. vim.inspect(now) .. "\n" .. table.concat(log, " "))
      cur = now
    end
  end
  for step = 1, tonumber(vim.env.STEPS) or 250 do
    local r = math.random(100)
    if not vim.bo[b].modifiable then
      T.sleep(20) -- reopened without a connection: it loads when that is back
    elseif r <= 40 then
      log[#log + 1] = "type"
      T.set(b, 0, 1, { "mine " .. step })
    elseif r <= 68 then
      log[#log + 1] = "save"
      if F.files[b].bases then
        mine[text()] = true
        vim.cmd("write")
      end
    elseif r <= 78 then
      log[#log + 1] = "vm"
      look()
      cur = T.get(p)
      look()
      local new = "theirs " .. step .. "\nend\n"
      theirs[new] = true
      local f = io.open(p .. ".tmp", "wb")
      f:write(new)
      f:close()
      look()
      vim.uv.fs_rename(p .. ".tmp", p)
      cur = new
    elseif r <= 86 then
      log[#log + 1] = "cut"
      T.mode((math.random(2) == 1 and "in " or "out ") .. math.random(0, 300))
      vim.defer_fn(function() T.mode(nil) end, math.random(1, 80))
    elseif r <= 90 then
      log[#log + 1] = "drop"
      T.link():drop("test")
    elseif r <= 94 then
      log[#log + 1] = "undo"
      vim.cmd("silent! undo")
    elseif vim.bo[b].modified and F.files[b].conflict and not F.files[b].saving then
      log[#log + 1] = "reopen"
      vim.cmd("edit!")
    end
    look()
    for _ = 1, math.random(0, 6) do
      T.sleep(math.random(0, 6))
      look()
    end
    if vim.bo[b].modifiable and not vim.bo[b].modified and not F.files[b].saving and T.link().state == "up" then
      -- Counts as saved: then this is the last text the VM is known to have had.
      local h = vim.fn.sha256(vim.base64.encode(text()))
      T.ok(vim.tbl_contains(F.files[b].bases, h) or F.files[b].under, "counts as saved but isn't: " .. vim.inspect(text()) .. table.concat(log, " "))
    end
  end
  T.mode(nil)
  T.ok(T.wait(function() return T.link().state == "up" and not F.files[b].saving end, 15000), "settles")
  T.sleep(300)
  if vim.bo[b].modified then
    vim.cmd("write")
    mine[text()] = true
    T.wait(function() return not F.files[b].saving end)
  end
  T.ok(T.get(p) == text() or F.files[b].conflict, "ends equal, or says there is a conflict: " .. vim.inspect({ T.get(p), text() }) .. table.concat(log, " "))
  T.eq(T.temps(), {})
end)
T.finish()

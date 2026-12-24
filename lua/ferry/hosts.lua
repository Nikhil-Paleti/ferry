-- The machines named in ~/.ssh/config, for completion and the picker.
local M = {}

local function read(file, seen, out)
  if seen[file] then
    return
  end
  seen[file] = true
  local fd = io.open(file, "r")
  if not fd then
    return
  end
  for line in fd:lines() do
    local key, value = line:match("^%s*(%a+)[%s=]+(.-)%s*$")
    key = key and key:lower()
    if key == "host" then
      for name in value:gmatch('[^%s"]+') do
        if not name:find("[*?!]") and not out[name] then
          out[name] = true
          out[#out + 1] = name
        end
      end
    elseif key == "include" then
      for pattern in value:gmatch('[^%s"]+') do
        if not pattern:find("^[/~]") then
          pattern = "~/.ssh/" .. pattern
        end
        for _, f in ipairs(vim.fn.glob(pattern, true, true)) do
          read(f, seen, out)
        end
      end
    end
  end
  fd:close()
end

function M.list(file)
  local out = {}
  read(vim.fs.normalize(file or "~/.ssh/config"), {}, out)
  local names = {}
  for i, name in ipairs(out) do
    names[i] = name
  end
  return names
end

return M

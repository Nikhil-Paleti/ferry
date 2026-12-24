-- Whole files on this computer. One read or write call may handle only a part, so these repeat it.
local uv = vim.uv
local open = uv.fs_open -- the real one, also after ferry.fs has put its own in place
local M = {}

function M.read(path)
  local fd, err = open(path, "r", 0)
  if not fd then
    return nil, err
  end
  local parts, at = {}, 0
  while true do
    local chunk
    chunk, err = uv.fs_read(fd, 4194304, at)
    if not chunk or chunk == "" then
      break
    end
    parts[#parts + 1] = chunk
    at = at + #chunk
  end
  uv.fs_close(fd)
  if err then
    return nil, err
  end
  return table.concat(parts)
end

--- Creates or replaces `path`, readable only by you. True once all of it is written.
function M.write(path, data)
  local fd, err = open(path, "w", 384)
  if not fd then
    return nil, err
  end
  local at, n = 0, nil
  while at < #data do
    n, err = uv.fs_write(fd, at == 0 and data or data:sub(at + 1), at)
    if not n then
      break
    end
    at = at + n
  end
  uv.fs_close(fd)
  return err == nil or nil, err
end

--- A new temp file with this text.
function M.temp(data)
  local tmp = vim.fn.tempname()
  assert(M.write(tmp, data))
  return tmp
end

return M

local M = {}

M.options = {
  ssh = "ssh",
  --- No answer for this long means the connection is dead.
  stall_ms = 8000,
  --- Wait before connecting again; doubles each time, up to 10 seconds.
  retry_ms = 250,
  --- How long opening a file may keep you waiting.
  read_ms = 20000,
  --- Keep unsaved text on this computer, so a crash loses nothing.
  recovery = true,
  --- Only for ferry's own tests: allow a folder that also exists on this computer.
  same_machine = false,
}

function M.set(opts)
  M.options = vim.tbl_extend("force", M.options, opts or {})
end

return M

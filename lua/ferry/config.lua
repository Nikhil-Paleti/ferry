local M = {}

M.options = {
  ssh = "ssh",
  --- No answer for this long means the connection is dead.
  stall_ms = 8000,
  --- Wait before connecting again; doubles each time, up to 10 seconds.
  retry_ms = 250,
}

function M.set(opts)
  M.options = vim.tbl_extend("force", M.options, opts or {})
end

return M

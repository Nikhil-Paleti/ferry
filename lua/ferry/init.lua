-- ferry: edit a repo on another machine from this Neovim. Files open under the same path they have
-- there; reading, saving, searching, version control and language servers all run there.
local M = {}

function M.setup(opts)
  require("ferry.config").set(opts)
end

return M

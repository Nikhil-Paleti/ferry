if vim.g.loaded_ferry then
  return
end
vim.g.loaded_ferry = true

vim.api.nvim_create_user_command("Ferry", function(cmd)
  local ok, err = pcall(function()
    require("ferry").command(cmd.fargs)
  end)
  if not ok then
    vim.notify(tostring(err), vim.log.levels.ERROR)
  end
end, {
  nargs = "*",
  desc = "Open a repo on another machine",
  complete = function(lead, line)
    return require("ferry").complete(lead, line)
  end,
})

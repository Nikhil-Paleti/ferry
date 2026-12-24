local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
local ferry = require("ferry")

T.test(":Ferry opens a file and its repo", function()
  local p = T.put("src/a.lua", "return 1\n")
  ferry.command({ "vm", p })
  T.eq(ferry.mount_of(p).root, T.root)
  T.eq(ferry.host(p), "vm")
  T.eq(ferry.host("/etc/passwd"), nil)
  T.eq(vim.api.nvim_buf_get_name(0), p)
  T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "return 1" })
  T.eq(ferry.recent()[1], { "vm", T.root })
end)

T.test("host:path works too, and a missing path is an error", function()
  T.put("b.txt", "b\n")
  ferry.command({ "vm:" .. T.root .. "/b.txt" })
  T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "b" })
  T.ok(not pcall(ferry.command, { "vm", T.root .. "/nope/x" }))
end)

T.test("a machine that can't be reached is an error, not a freeze", function()
  T.mode("refuse")
  local link = require("ferry.link").get("gone")
  T.sleep(10)
  local t = vim.uv.now()
  link:listen("down", function() T.mode(nil) link.fatal = true end)
  local ok, err = pcall(ferry.command, { "gone", T.root })
  T.ok(not ok and err:find("Connection refused"), err)
  T.ok(vim.uv.now() - t < 3000)
end)

T.test("the first file comes with the connection", function()
  local link = require("ferry.link").get("fresh")
  local p = T.put(T.dir .. "/other/first.txt", "first\n")
  local asked = {}
  local request = link.request
  link.request = function(self, name, ...) asked[#asked + 1] = name return request(self, name, ...) end
  ferry.command({ "fresh", p })
  T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "first" })
  T.eq(asked[1], "locate")
  T.ok(not vim.tbl_contains(asked, "read"), vim.inspect(asked))
end)

T.test("a repo that also exists here is refused", function()
  local o = require("ferry.config").options
  o.same_machine = false
  local ok, err = pcall(ferry.mount, "vm", vim.fs.dirname(T.dir))
  o.same_machine = true
  T.ok(not ok and err:find("also exists on this computer"), err)
end)

T.test("a file that can't be read isn't shown as empty", function()
  local p = T.put("c.txt", "c\n")
  require("ferry.config").options.read_ms = 200
  T.mode("hang")
  vim.cmd("edit " .. p)
  T.eq(vim.bo.modifiable, false)
  T.ok(T.said("could not open"))
  T.mode(nil)
end)

T.test("a folder opens as a list", function()
  T.put("dir/in/x", "")
  local p = T.put("dir/file", "text\n")
  vim.cmd("edit " .. T.root .. "/dir")
  T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "file", "in/" })
  vim.cmd("normal \r")
  T.eq(vim.api.nvim_buf_get_name(0), p)
end)

T.test("reads machine names from an ssh config", function()
  local dir = T.dir .. "/ssh"
  T.put(dir .. "/more", "Host three\n")
  T.put(dir .. "/config", "Host one two\n  HostName x\nhost=four\nHost *.example !five\nInclude " .. dir .. "/mo*\n")
  T.eq(require("ferry.hosts").list(dir .. "/config"), { "one", "two", "four", "three" })
end)

T.test("completes machines and folders", function()
  T.put("deep/down/x", "")
  local list = ferry.complete(T.root .. "/de", "Ferry vm " .. T.root .. "/de")
  T.eq(list, { T.root .. "/deep/" })
end)
T.finish()

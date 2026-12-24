-- A language server on the VM, started by Neovim's own vim.lsp.enable.
local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
vim.o.hidden = true
require("ferry.config").options.retry_ms = 10
local m = T.mount()
T.keep = true -- the tests share one buffer
T.put(T.dir .. "/outside dir/sys.h", "first\nsecond\n")
local log = T.dir .. "/lsp.log"
vim.cmd("filetype on")
vim.filetype.add({ extension = { tst = "tst" }, filename = { ["sys.h"] = "tst" } })
vim.lsp.config("fake", {
  cmd = { "nvim", "-l", vim.env.FERRY_TESTS .. "/lsp_server.lua", log },
  cmd_env = { FERRY_OUTSIDE = vim.uri_from_fname(T.dir .. "/outside dir/sys.h"):sub(8) },
  filetypes = { "tst" }, root_markers = { ".git" },
})
vim.lsp.enable("fake")
local function clients(buf)
  return vim.lsp.get_clients({ bufnr = buf, name = "fake" })
end
local function ask(buf, method, params)
  local r = vim.lsp.buf_request_sync(buf, method, vim.tbl_extend("force", { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 0, character = 0 } }, params or {}), 3000)
  local _, one = next(r or {})
  return one and one.result
end

local b
T.test("starts in the repo on the VM, and isn't told our process id", function()
  local p = T.put("a.tst", "text\n")
  b = T.edit(p)
  T.ok(T.wait(function() return clients(b)[1] and clients(b)[1].initialized end), "attached")
  local init = T.get(log):match("^initialize ([^\n]*)")
  T.eq(vim.json.decode(init).processId, vim.NIL)
  T.ok(T.wait(function() return #vim.diagnostic.get(b) == 1 end))
  T.eq(vim.diagnostic.get(b)[1].message, "from " .. T.root)
end)

T.test("a file outside the repo opens to read, and the server knows it", function()
  local loc = ask(b, "textDocument/definition")
  T.eq(loc.uri:sub(1, 11), "ferry://vm/")
  T.ok(vim.lsp.util.show_document(loc, "utf-16"))
  local o = vim.api.nvim_get_current_buf()
  T.eq(vim.api.nvim_buf_get_lines(o, 0, -1, false), { "first", "second" })
  T.eq(vim.api.nvim_win_get_cursor(0)[1], 2)
  T.eq(vim.bo[o].modifiable, false)
  T.ok(T.wait(function() return clients(o)[1] end))
  T.sleep(300)
  T.eq(vim.tbl_map(function(c) return c.id end, vim.lsp.get_clients()), { clients(b)[1].id }, "the same server")
  T.eq(ask(o, "textDocument/hover").contents, vim.uri_from_fname(T.dir .. "/outside dir/sys.h"))
end)

T.test("a list of places takes one more round trip, not one per file", function()
  T.put("one.txt", "one one\n")
  T.put("two.txt", "\ntwo two\n")
  T.put("three.txt", "three\n")
  local got = ask(b, "textDocument/references", { context = { includeDeclaration = true } })
  local before = m.link.requests
  local items = vim.lsp.util.locations_to_items(got, "utf-16")
  local text = {}
  for _, i in ipairs(items) do text[#text + 1] = i.text end
  table.sort(text)
  T.eq(text, { "one one", "three", "two two" })
  T.eq(m.link.requests, before)
end)

T.test("a jump doesn't wait for the file again", function()
  T.put("jump.txt", "one\ntwo\n")
  local L = require("ferry.fs")
  local ready
  L.prime(m.link, { T.root .. "/jump.txt" }, true, function() ready = true end)
  T.ok(T.wait(function() return ready end))
  local reads = 0
  local request = m.link.request
  m.link.request = function(self, name, ...) reads = reads + (name == "read" and 1 or 0) return request(self, name, ...) end
  local j = T.edit(T.root .. "/jump.txt")
  m.link.request = nil
  T.eq(reads, 0)
  T.eq(vim.api.nvim_buf_get_lines(j, 0, -1, false), { "one", "two" })
  T.set(j, 0, 1, { "ONE" })
  vim.cmd("write")
  T.ok(T.saved(j), "and it saves as usual")
end)

T.test("a file that changes after it was fetched ahead opens with its new text", function()
  local p = T.put("soon.txt", "old\n")
  local got
  require("ferry.file").prefetch(m.link, { p }, function() got = true end)
  T.ok(T.wait(function() return got end))
  T.put(p, "new\n")
  T.sleep(300)
  T.edit(p)
  T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "new" })
end)

T.test("comes back after a lost connection, without an error", function()
  local old = clients(b)[1].id
  T.notes = {}
  m.link:drop("test")
  T.ok(T.wait(function() return clients(b)[1] and clients(b)[1].id ~= old and clients(b)[1].initialized end, 8000), "a new one")
  for _, n in ipairs(T.notes) do
    T.ok(not n:find("exit"), n)
  end
  T.eq(ask(b, "textDocument/hover").contents, vim.uri_from_bufnr(b))
end)
T.finish()

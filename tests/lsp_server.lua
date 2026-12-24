-- A small language server for the tests: nvim -l lsp_server.lua LOGFILE
local log = assert(io.open(_G.arg[1], "a"))
log:setvbuf("line")
local function send(msg)
  msg.jsonrpc = "2.0"
  local body = vim.json.encode(msg)
  io.stdout:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
  io.stdout:flush()
end
local at = function(uri, line)
  return { uri = uri, range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 3 } } }
end
local root
while true do
  local n
  while true do
    local line = io.read("*l")
    if not line then
      os.exit(0)
    end
    line = line:gsub("\r$", "")
    if line == "" then
      break
    end
    n = tonumber(line:match("^Content%-Length: (%d+)")) or n
  end
  local text = io.read(n)
  local msg = vim.json.decode(text)
  log:write(msg.method or "reply", " ", vim.json.encode(msg.params or vim.empty_dict()), "\n")
  if msg.method == "initialize" then
    root = msg.params.rootUri
    send({ id = msg.id, result = { capabilities = { definitionProvider = true, referencesProvider = true, hoverProvider = true, textDocumentSync = 1 } } })
  elseif msg.method == "textDocument/definition" then
    send({ id = msg.id, result = at("file://" .. vim.env.FERRY_OUTSIDE, 1) })
  elseif msg.method == "textDocument/references" then
    send({ id = msg.id, result = { at(root .. "/one.txt", 0), at(root .. "/two.txt", 1), at(root .. "/three.txt", 0) } })
  elseif msg.method == "textDocument/hover" then
    send({ id = msg.id, result = { contents = msg.params.textDocument.uri } })
  elseif msg.method == "textDocument/didOpen" then
    send({ method = "textDocument/publishDiagnostics", params = { uri = msg.params.textDocument.uri, diagnostics = {
      { range = at("", 0).range, message = "from " .. vim.uv.cwd() },
    } } })
  elseif msg.method == "exit" then
    os.exit(0)
  elseif msg.id then
    send({ id = msg.id, result = vim.NIL })
  end
end

-- Language servers that run on the VM. Neovim starts them as usual; `vim.uv.spawn` takes them
-- there. This file does the rest: what a server must not hear about this computer, files outside
-- the repo, and starting again after a lost connection.
local M = {}

local SCHEME = "ferry://"
local rpcs = {} -- running servers: { link, root, dispatchers, lost }

--- The name a file outside the repo gets here, where the same path may be another file.
function M.uri_in(host, uri)
  if type(uri) == "string" and uri:sub(1, 8) == "file:///" and not require("ferry").mount_of(vim.uri_to_fname(uri)) then
    return SCHEME .. host .. uri:sub(8)
  end
  return uri
end

function M.uri_out(host, uri)
  local start = SCHEME .. host .. "/"
  if type(uri) == "string" and uri:sub(1, #start) == start then
    return "file:///" .. uri:sub(#start + 1)
  end
  return uri
end

local uri_keys = { uri = true, targetUri = true, target = true }
--- Changes every address in a message with `fn`, and lists the files it names.
local function walk(t, fn, seen)
  for k, v in pairs(t) do
    if type(v) == "table" then
      walk(v, fn, seen)
    elseif uri_keys[k] then
      t[k] = fn(v)
      if seen and type(t[k]) == "string" and t[k]:sub(1, 8) == "file:///" then
        seen[t[k]] = true
      end
    end
  end
end

-- Replies that name other files. The rest are left alone: walking a long completion list costs time.
local places = {}
for name in ([[textDocument/definition textDocument/declaration textDocument/typeDefinition
  textDocument/implementation textDocument/references textDocument/documentLink workspace/symbol
  workspaceSymbol/resolve textDocument/prepareCallHierarchy callHierarchy/incomingCalls
  callHierarchy/outgoingCalls textDocument/prepareTypeHierarchy typeHierarchy/supertypes
  typeHierarchy/subtypes textDocument/rename textDocument/documentSymbol]]):gmatch("%S+") do
  places[name] = true
end

--- Files in `uris` whose text isn't here yet.
local function unopened(uris)
  local paths = {}
  for uri in pairs(uris) do
    local path = vim.uri_to_fname(uri)
    if vim.fn.bufloaded(path) == 0 and require("ferry").mount_of(path) then
      paths[#paths + 1] = path
    end
  end
  return paths
end

function M.wrap(link, client)
  local host = link.host
  local function out(uri)
    return M.uri_out(host, uri)
  end
  local function inn(uri)
    return M.uri_in(host, uri)
  end
  local request, notify = client.request, client.notify

  client.request = function(method, params, callback, ...)
    if method == "initialize" then
      -- A server stops when this process is gone, and on the VM it never was there.
      params.processId = vim.NIL
      local ws = params.capabilities and params.capabilities.workspace
      if ws and ws.didChangeWatchedFiles then
        ws.didChangeWatchedFiles.dynamicRegistration = false
      end
    elseif type(params) == "table" and params.textDocument and vim.startswith(params.textDocument.uri or "", SCHEME) or not (params or {}).textDocument then
      if type(params) == "table" then
        params = vim.deepcopy(params)
        walk(params, out)
      end
    end
    if callback and places[method] then
      local inner = callback
      callback = function(err, result, ...)
        if type(result) ~= "table" then
          return inner(err, result, ...)
        end
        local uris, rest = {}, { n = select("#", ...), ... }
        walk(result, inn, uris)
        local function done()
          inner(err, result, unpack(rest, 1, rest.n))
        end
        local paths = method ~= "textDocument/documentSymbol" and unopened(uris) or {}
        if #paths > 0 then
          require("ferry.fs").prime(link, paths, #paths <= 3, done)
        else
          done()
        end
      end
    end
    return request(method, params, callback, ...)
  end

  client.notify = function(method, params, ...)
    local doc = type(params) == "table" and params.textDocument
    if doc and vim.startswith(doc.uri or "", SCHEME) then
      params = vim.tbl_extend("force", params, { textDocument = vim.tbl_extend("force", doc, { uri = out(doc.uri) }) })
    end
    return notify(method, params, ...)
  end
  return client
end

function M.install()
  local rpc = require("vim.lsp.rpc")
  local start = rpc.start
  rpc.start = function(cmd, dispatchers, extra)
    local m = require("ferry.proc").mount_for(cmd[1], extra and extra.cwd, cmd)
    if not m then
      return start(cmd, dispatchers, extra)
    elseif m.link.state ~= "up" then
      return nil -- it starts once the connection is back
    end
    local server = { link = m.link }
    dispatchers = vim.tbl_extend("force", {}, dispatchers or {})
    local on_exit, notification = dispatchers.on_exit, dispatchers.notification
    dispatchers.on_exit = function(code, signal, ...)
      rpcs[server] = nil
      if server.lost then
        code, signal = 0, 0 -- we know why, and it will be back
      end
      if on_exit then
        on_exit(code, signal, ...)
      end
    end
    dispatchers.notification = function(method, params, ...)
      if method == "textDocument/publishDiagnostics" and type(params) == "table" then
        params.uri = M.uri_in(m.host, params.uri)
      end
      if notification then
        return notification(method, params, ...)
      end
    end
    local client = start(cmd, dispatchers, extra)
    if client then
      rpcs[server] = true
      M.wrap(m.link, client)
    end
    return client
  end

  -- Files outside the repo, like system headers and installed packages: to read, not to change.
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = vim.api.nvim_create_augroup("ferry.outside", {}),
    pattern = SCHEME .. "*",
    callback = function(ev)
      local host, path = ev.match:match("^ferry://([^/]+)(/.*)$")
      if not host then
        return
      end
      path = vim.uri_decode(path)
      require("ferry.file").show(ev.buf, require("ferry.link").get(host), path)
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(ev.buf) then
          M.join(ev.buf, host)
        end
      end)
    end,
  })
end

--- Lets the server that led here answer questions about a file outside the repo too.
function M.join(buf, host)
  local ft = vim.bo[buf].filetype
  for _, client in ipairs(vim.lsp.get_clients()) do
    local root = client.root_dir
    if root and require("ferry").host(root) == host and vim.tbl_contains(client.config.filetypes or {}, ft) then
      vim.lsp.buf_attach_client(buf, client.id)
    end
  end
end

function M.lost(link)
  for server in pairs(rpcs) do
    server.lost = server.lost or server.link == link
  end
end

--- Starts the servers again for every open file of the VM.
function M.restart(link)
  for buf, s in pairs(require("ferry.file").files) do
    if s.link == link and s.bases and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype ~= "" then
      pcall(vim.api.nvim_exec_autocmds, "FileType", { group = "nvim.lsp.enable", buffer = buf, modeline = false })
    end
  end
end

return M

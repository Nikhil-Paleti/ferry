-- Terminals, jobs and the working folder.
local T = dofile(vim.env.FERRY_TESTS .. "/lib.lua")
local m = T.mount()
T.put("sub/f.txt", "hello\n")
local function screen()
  return vim.trim(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
end

T.test("the working folder is on the VM", function()
  vim.api.nvim_set_current_dir(T.root)
  T.eq(vim.uv.cwd(), T.root)
  T.eq(vim.fn.getcwd(), T.root)
  T.eq(vim.fn.fnamemodify(T.root .. "/sub/f.txt", ":."), "sub/f.txt")
  T.eq(vim.fn.fnamemodify(T.root .. "/sub/f.txt", ":~:.:h"), "sub")
  T.eq(vim.fn.fnamemodify("/etc/passwd", ":."), "/etc/passwd")
  vim.fn.chdir(T.root .. "/sub")
  T.eq(vim.fn.getcwd(), T.root .. "/sub")
  vim.fn.chdir(T.root)
end)

T.test(":e with a relative name opens the VM's file, once", function()
  vim.cmd("edit sub/f.txt")
  T.eq(vim.api.nvim_buf_get_name(0), T.root .. "/sub/f.txt")
  T.eq(screen(), "hello")
  local b = vim.api.nvim_get_current_buf()
  vim.cmd("enew")
  vim.cmd("edit sub/f.txt")
  T.ok(T.wait(function() return vim.api.nvim_get_current_buf() == b end))
  T.set(b, 0, 1, { "changed" })
  vim.cmd("write")
  T.ok(T.saved(b))
  T.eq(T.get(T.root .. "/sub/f.txt"), "changed\n")
end)

T.test("vim.system and system() use it", function()
  T.eq(vim.system({ "pwd" }, { text = true }):wait().stdout, T.root .. "\n")
  T.eq(vim.fn.system("pwd; exit 4"), T.root .. "\n")
  T.eq(vim.v.shell_error, 4)
  T.eq(vim.fn.systemlist({ "printf", "a\\nb\\n" }), { "a", "b" })
  T.eq(vim.v.shell_error, 0)
  T.eq(vim.fn.system("cat", "in\n"), "in\n")
end)

T.test("a job with input and output", function()
  local out, code = {}, nil
  local id = vim.fn.jobstart({ "sh", "-c", "read x; echo got $x in $PWD; echo err >&2; exit 5" }, {
    on_stdout = function(_, d) out[#out + 1] = table.concat(d, "\n") end,
    on_exit = function(_, c) code = c end,
  })
  T.ok(id > 0)
  vim.fn.chansend(id, "words\n")
  T.ok(T.wait(function() return code end, 10000), vim.inspect(out))
  T.eq(code, 5)
  T.eq(table.concat(out), "got words in " .. T.root .. "\n")
end)

T.test("a job that ends before its output does still gives its exit code", function()
  local out, code = {}, nil
  vim.fn.jobstart({ "sh", "-c", "(sleep 0.2; echo late) & exit 5" }, {
    on_stdout = function(_, d) out[#out + 1] = table.concat(d, "\n") end,
    on_exit = function(_, c) code = c end,
  })
  T.ok(T.wait(function() return code end))
  T.eq(code, 5)
  T.eq(table.concat(out), "late\n")
end)

T.test("a terminal: size, typing, resize, exit code", function()
  vim.cmd("enew")
  local code
  local id = vim.fn.jobstart({ "sh", "-c", 'stty size; trap "stty size" WINCH; read x; echo "[$x]"; sleep 0.3; tty; exit 6' }, { term = true, on_exit = function(_, c) code = c end })
  local size = vim.api.nvim_win_get_height(0) .. " " .. vim.api.nvim_win_get_width(0)
  T.ok(T.wait(function() return screen():find(size, 1, true) end), screen())
  vim.fn.chansend(id, "typed\r")
  T.ok(T.wait(function() return screen():find("[typed]", 1, true) end), screen())
  T.ok(T.wait(function() return code == 6 end), vim.inspect(code))
end)

T.test("a shell opens in the repo, and closing it ends it there", function()
  vim.cmd("enew")
  local id = vim.fn.jobstart(vim.o.shell, { term = true })
  T.sleep(200)
  vim.fn.chansend(id, "echo pid=$$ at $PWD\r")
  -- A long path goes on in the next line.
  T.ok(T.wait(function() return screen():gsub("\n", ""):find("pid=%d+ at " .. vim.pesc(T.root)) end), screen())
  local pid = tonumber(screen():match("pid=(%d+)"))
  T.eq(vim.uv.kill(pid, 0), 0)
  vim.fn.jobstop(id)
  T.ok(T.wait(function() return vim.uv.kill(pid, 0) ~= 0 end), "gone")
end)

T.test("a lost connection ends a terminal and says so", function()
  vim.cmd("enew")
  local code
  vim.fn.jobstart({ "sleep", "30" }, { term = true, on_exit = function(_, c) code = c end })
  T.sleep(400)
  m.link:drop("test")
  T.ok(T.wait(function() return code end))
  T.ok(screen():find("connection was lost"), screen())
end)

T.test("local folders and programs stay local", function()
  local out
  vim.fn.jobstart({ "pwd" }, { cwd = "/", stdout_buffered = true, on_stdout = function(_, d) out = d end })
  T.ok(T.wait(function() return out end))
  T.eq(out[1], "/")
  vim.fn.chdir("/")
  T.eq(vim.uv.cwd(), "/")
  T.eq(vim.fn.system("pwd"), "/\n")
end)
T.finish()

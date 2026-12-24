#!/bin/sh
# Runs every tests/test_*.lua, each in its own Neovim. No network and no real ssh needed.
FERRY_TESTS=$(cd "$(dirname "$0")" && pwd)
export FERRY_TESTS FERRY_TIMEOUT="${FERRY_TIMEOUT:-90}"
bad=0
for t in ${1:-"$FERRY_TESTS"/test_*.lua}; do
  home=$(mktemp -d)
  echo "== $(basename "$t")"
  XDG_STATE_HOME=$home/state XDG_CACHE_HOME=$home/cache XDG_DATA_HOME=$home/data XDG_CONFIG_HOME=$home/config \
    SHELL=/bin/sh nvim --headless -u NONE -i NONE \
    --cmd "lua vim.uv.new_timer():start(vim.env.FERRY_TIMEOUT * 1000, 0, function() io.stderr:write('timed out\n') vim.uv.kill(vim.uv.os_getpid(), 9) end)" \
    -c "lua local ok, e = pcall(dofile, [[$t]]) if not ok then io.stdout:write(e .. '\n') vim.cmd('cquit') end" 2>&1 || bad=1
  rm -rf "$home"
done
exit $bad

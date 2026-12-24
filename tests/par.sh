#!/bin/sh
# All tests at once; prints only what matters.
cd "$(dirname "$0")" || exit 1
out=$(mktemp -d)
for t in test_*.lua; do
  [ -e "$t" ] || continue
  { ./run.sh "$PWD/$t" > "$out/$t" 2>&1 || touch "$out/bad"; } &
done
wait
cat "$out"/test_* 2>/dev/null | grep -v '^$' | grep -v "^ok"
bad=0
[ -e "$out/bad" ] && bad=1
rm -rf "$out"
exit $bad

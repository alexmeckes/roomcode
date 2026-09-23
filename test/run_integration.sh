#!/bin/sh
# Runs every headless in-process integration test and reports pass/fail. A test fails when Godot
# exits non-zero or reports objects or resources leaked at exit. Logs in test/out/integration_*.log.
cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"
mkdir -p test/out
fail=0
for f in test/integration/*.gd; do
  printf '== %s\n' "$f"
  log="test/out/integration_$(basename "$f" .gd).log"
  perl -e 'alarm shift; exec @ARGV' 120 "$GODOT" --headless --path . -s "$f" >"$log" 2>&1
  code=$?
  grep -v '^$' "$log" | grep -v 'Godot Engine v'
  if [ $code -ne 0 ]; then fail=1; printf '   -> exit %s\n' "$code"; fi
  if grep -q 'leaked at exit\|resources still in use at exit' "$log"; then fail=1; printf '   -> leaked at exit\n'; fi
done
exit $fail

#!/bin/sh
# Runs every headless integration scenario and reports pass/fail.
cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"
fail=0
for f in test/integration/*.gd; do
  printf '== %s\n' "$f"
  perl -e 'alarm shift; exec @ARGV' 120 "$GODOT" --headless --path . -s "$f" 2>&1 | grep -v '^$' | grep -v 'Godot Engine v' | grep -v 'ObjectDB instances' | grep -v 'resources still in use' | grep -v 'at: cleanup' | grep -v 'at: clear'
  code=$?
  if [ $code -ne 0 ]; then fail=1; printf '   -> exit %s\n' "$code"; fi
done
exit $fail

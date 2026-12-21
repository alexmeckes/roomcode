#!/bin/sh
# Signaling connections drop mid-game (stubs/signal_drop.gd): the game goes on, the room keeps its code,
# and a host that is really gone is still noticed. Starts the signaling Worker locally (wrangler dev).
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; PORT="${SIGNAL_PORT:-8793}"
mkdir -p test/out; rm -f test/out/signaldrop_wrangler.log
# Own process group so the whole npx -> wrangler -> workerd tree can be killed at the end.
( cd infra/signaling && exec perl -e 'setpgrp(0,0); exec @ARGV' npx wrangler dev --port "$PORT" --ip 127.0.0.1 --inspector-port 0 --persist-to .wrangler/signaldrop-state ) >test/out/signaldrop_wrangler.log 2>&1 &
WP=$!
cleanup() { kill -TERM -- -$WP 2>/dev/null; kill -TERM $WP 2>/dev/null; }
trap cleanup EXIT INT TERM
i=0; while ! grep -q "Ready on" test/out/signaldrop_wrangler.log 2>/dev/null; do i=$((i+1)); [ $i -gt 80 ] && { echo "FAIL: wrangler did not start"; tail -20 test/out/signaldrop_wrangler.log; exit 1; }; perl -e 'select(undef,undef,undef,0.5)'; done
perl -e 'alarm shift; exec @ARGV' 70 "$GODOT" --headless --path . -s test/integration/stubs/signal_drop.gd -- "$PORT" >test/out/signaldrop.log 2>&1
grep -E "^ok|^FAIL|^PASS|SCRIPT ERROR|^ERROR" test/out/signaldrop.log
grep -q "^PASS" test/out/signaldrop.log && ! grep -q "SCRIPT ERROR" test/out/signaldrop.log

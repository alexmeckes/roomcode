#!/bin/sh
# Real WebRTC on localhost: starts the signaling Worker locally (wrangler dev), the host creates a
# room, the client joins by code through 100 ms simulated lag and 5% loss, grabs and throws prop 1.
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; PORT="${SIGNAL_PORT:-8787}"
# SIGNAL_URL=wss://your-worker.workers.dev uses a deployed Worker instead of starting wrangler dev.
LAG="${LAG:-100}"; LOSS="${LOSS:-0.05}"; JITTER="${JITTER:-15}"
# ICE=relay exchanges only TURN candidates, forcing every packet through the relay (needs the TURN secrets).
ICE="${ICE:-all}"
mkdir -p test/out; rm -f test/out/room.code test/out/rtc_host.jsonl test/out/rtc_client.jsonl test/out/wrangler.log
if [ -z "$SIGNAL_URL" ]; then
  # Own process group so the whole npx -> wrangler -> workerd tree can be killed at the end.
  ( cd infra/signaling && exec perl -e 'setpgrp(0,0); exec @ARGV' npx wrangler dev --port "$PORT" --ip 127.0.0.1 ) >test/out/wrangler.log 2>&1 &
  WP=$!
  cleanup() { kill -TERM -- -$WP 2>/dev/null; kill -TERM $WP 2>/dev/null; }
  trap cleanup EXIT INT TERM
  i=0; while ! grep -q "Ready on" test/out/wrangler.log 2>/dev/null; do i=$((i+1)); [ $i -gt 80 ] && { echo "wrangler did not start"; tail -20 test/out/wrangler.log; exit 1; }; perl -e 'select(undef,undef,undef,0.5)'; done
  SIGNAL_URL="ws://127.0.0.1:$PORT"
fi
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --host --transport=webrtc --signal=$SIGNAL_URL --ice=$ICE --code-file=test/out/room.code --bot=observer --log=test/out/rtc_host.jsonl --exit-after=19 >test/out/rtc_host.log 2>&1 &
HP=$!
i=0; while [ ! -s test/out/room.code ]; do i=$((i+1)); [ $i -gt 40 ] && { echo "no room code"; grep -v "^$" test/out/rtc_host.log | head -20; exit 1; }; perl -e 'select(undef,undef,undef,0.5)'; done
CODE=$(cat test/out/room.code); echo "room code $CODE (ice policy $ICE)"
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --transport=webrtc --signal=$SIGNAL_URL --code="$CODE" --ice=$ICE --lag="$LAG" --loss="$LOSS" --jitter="$JITTER" --bot=grab_throw --log=test/out/rtc_client.jsonl --exit-after=16 >test/out/rtc_client.log 2>&1 &
CP=$!; wait $CP; wait $HP
grep -hE "SCRIPT ERROR|ERROR: (?!1 resources)" test/out/rtc_host.log test/out/rtc_client.log 2>/dev/null | grep -v "resources still\|ObjectDB" | head -8
grep -h "roomcode webrtc: peer" test/out/rtc_host.log test/out/rtc_client.log
python3 test/integration/compare_logs.py grab_throw test/out/rtc_host.jsonl test/out/rtc_client.jsonl

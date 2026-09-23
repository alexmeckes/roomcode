#!/bin/sh
# Host reloads the level 5 s in while the client is walking to a prop. Both peers must rebuild the
# level, respawn players, and the client must still grab and throw prop 1 afterwards with agreement.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 900.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"; LAG="${LAG:-100}"; LOSS="${LOSS:-0.05}"
mkdir -p test/out; rm -f test/out/lc_host.jsonl test/out/lc_client.jsonl
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --host --port=$((PORT + 900)) --bot=observer --change-level-at=5 --log=test/out/lc_host.jsonl --exit-after=20 >test/out/lc_host.log 2>&1 &
HP=$!; perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --port=$((PORT + 900)) --lag="$LAG" --loss="$LOSS" --bot=grab_throw --log=test/out/lc_client.jsonl --exit-after=18 >test/out/lc_client.log 2>&1 &
CP=$!; wait $CP; wait $HP
grep -hE "SCRIPT ERROR" test/out/lc_host.log test/out/lc_client.log | head -5
grep -h "changing level" test/out/lc_host.log
python3 test/integration/compare_logs.py grab_throw test/out/lc_host.jsonl test/out/lc_client.jsonl

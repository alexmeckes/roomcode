#!/bin/sh
# Three headless processes. Client A grabs prop 1 and quits while holding it (holder disconnect).
# Client B joins late, is denied a grab while A holds, grabs successfully after A leaves, throws.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 500.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
LAG="${LAG:-80}"; LOSS="${LOSS:-0.03}"
mkdir -p test/out; rm -f test/out/c_host.jsonl test/out/c_a.jsonl test/out/c_b.jsonl
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --host --port=$((PORT + 500)) --bot=observer --log=test/out/c_host.jsonl --exit-after=20 >test/out/c_host.log 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --port=$((PORT + 500)) --lag="$LAG" --loss="$LOSS" --name=A --bot=grab_hold_quit --log=test/out/c_a.jsonl --exit-after=6 >test/out/c_a.log 2>&1 &
AP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --port=$((PORT + 500)) --lag="$LAG" --loss="$LOSS" --name=B --bot=contest --log=test/out/c_b.jsonl --exit-after=17 >test/out/c_b.log 2>&1 &
BP=$!
wait $AP; wait $BP; wait $HP
grep -hE "SCRIPT ERROR" test/out/c_host.log test/out/c_a.log test/out/c_b.log | head -10
echo "A events:"; grep event test/out/c_a.jsonl | head -5
python3 test/integration/compare_logs.py contest test/out/c_host.jsonl test/out/c_b.jsonl

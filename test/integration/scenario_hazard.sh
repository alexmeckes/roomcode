#!/bin/sh
# Kill plane, death and spectating. The client grabs prop 1, throws it into the pit (its own throw
# leaves the world: the prop returns to its home pose at rest everywhere), walks into the pit itself
# (respawns at its spawn point), then walks into the hazard zone (dies, spectates the host, respawns).
# The host observer must see the remote player's animations, the throw one-shot, and the alive flag.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 520.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
LAG="${LAG:-80}"; LOSS="${LOSS:-0.03}"; BOUND="${BOUND:-14.9}"
mkdir -p test/out; rm -f test/out/hz_host.jsonl test/out/hz_client.jsonl
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --host --port=$((PORT + 520)) --world-bound=$BOUND --bot=observer --log=test/out/hz_host.jsonl --exit-after=30 >test/out/hz_host.log 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --join --port=$((PORT + 520)) --world-bound=$BOUND --lag="$LAG" --loss="$LOSS" --bot=hazard --log=test/out/hz_client.jsonl --exit-after=27 >test/out/hz_client.log 2>&1 &
CP=$!; wait $CP; wait $HP
grep -hE "SCRIPT ERROR" test/out/hz_host.log test/out/hz_client.log | head -8
echo "client events:"; grep event test/out/hz_client.jsonl | grep -v '"exit"' | cut -c1-110
python3 test/integration/compare_logs.py hazard test/out/hz_host.jsonl test/out/hz_client.jsonl

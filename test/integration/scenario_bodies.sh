#!/bin/sh
# NetInput + NetBody (sample/bodies): a host and client A play from the start, client B joins 8 s in.
# Every peer's bot pushes left and right and taps jump; the host simulates every pusher and ball.
# test/integration/compare_bodies.py checks that the clients draw each body where the host had it at
# the drawn tick, that B's first frames are right (late join) and A's download per second.
# Env: LAG (40 ms one way) JITTER (10) LOSS (0.02, uploads) COMPACT (1; 0 sends the 3D state)
#      PORT (47000; this scenario listens on PORT + 700) OUT (test/out/bodies)
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
LAG="${LAG:-40}"; JITTER="${JITTER:-10}"; LOSS="${LOSS:-0.02}"; OUT="${OUT:-test/out/bodies}"
EXTRA=""
[ "${COMPACT:-1}" = "0" ] && EXTRA="--no-compact"
alarm() { perl -e 'alarm shift; exec @ARGV' "$@"; }
mkdir -p "$OUT"; rm -f "$OUT"/*.jsonl "$OUT"/*.log
P=$((PORT + 700))
SCENE=res://sample/bodies/bodies.tscn
alarm 60 "$GODOT" --headless --path . $SCENE -- --host --port=$P --bot $EXTRA --log="$OUT/host.jsonl" --exit-after=24 >"$OUT/host.log" 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
alarm 60 "$GODOT" --headless --path . $SCENE -- --join=127.0.0.1 --port=$P --bot $EXTRA --lag="$LAG" --jitter="$JITTER" --loss="$LOSS" \
	--log="$OUT/a.jsonl" --exit-after=21 >"$OUT/a.log" 2>&1 &
AP=$!
sleep 8
alarm 60 "$GODOT" --headless --path . $SCENE -- --join=127.0.0.1 --port=$P --bot $EXTRA --lag="$LAG" --jitter="$JITTER" --loss="$LOSS" \
	--log="$OUT/b.jsonl" --exit-after=12 >"$OUT/b.log" 2>&1 &
BP=$!
wait $AP; wait $BP; wait $HP
echo "scenario_bodies: LAG=$LAG JITTER=$JITTER LOSS=$LOSS COMPACT=${COMPACT:-1}"
ERRS=$(grep -hE "SCRIPT ERROR|ERROR|Parse Error" "$OUT/host.log" "$OUT/a.log" "$OUT/b.log" | grep -vE "ObjectDB|resources still in use|at: cleanup|at: clear" | head -10)
if [ -n "$ERRS" ]; then
	echo "errors in the logs ($OUT/*.log):"; echo "$ERRS"; echo "FAIL: script errors"; exit 1
fi
python3 test/integration/compare_bodies.py --check "$OUT/host.jsonl" "$OUT/a.jsonl" "$OUT/b.jsonl"

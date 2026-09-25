#!/bin/sh
# Latency probe: a host and two clients over localhost ENet (sample/harness/latency_probe.gd). The
# driver client flips a direction every 0.45-0.9 s; the host flies a prop that way, the driver's own
# player strafes that way. Measured (test/integration/analyze_latency.py): input to the driver's drawn
# prop turning (i2m, the round trip), to the observer's drawn prop (i2m remote) and to the observer's
# drawn copy of the driver's player (p2p: one client's movement seen by another), with the host's
# share split out (request arriving -> the physics frame applying it -> the first snapshot carrying
# it), plus underruns, agreement with the host and the drawn age of the prop.
# Each client's lag simulator adds LAG ms one way in both directions, +-JITTER on unreliable packets
# and LOSS on its uploads; the host loses LOSS of its own sends (no delay added there).
#
# Env: TICK (60) LAG (40) JITTER (15) LOSS (0.02) DUR (20 s of flips) DELAY (interpolation delay
#      ticks; project default) TICK_MODE (free | after_physics; project default)
#      INTERP (fixed | adaptive; project default) PORT (47000; this scenario listens on PORT + 600)
#      OUT (test/out/latency) HOST_ARGS / CLIENT_ARGS (extra harness options) CHECK (1: PASS/FAIL line)
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
TICK="${TICK:-60}"; LAG="${LAG:-40}"; JITTER="${JITTER:-15}"; LOSS="${LOSS:-0.02}"; DUR="${DUR:-20}"
OUT="${OUT:-test/out/latency}"
NET="--tick-rate=$TICK"
[ -n "$DELAY" ] && NET="$NET --delay-ticks=$DELAY"
[ -n "$TICK_MODE" ] && NET="$NET --tick-mode=$TICK_MODE"
[ -n "$INTERP" ] && NET="$NET --interpolation=$INTERP"
alarm() { perl -e 'alarm shift; exec @ARGV' "$@"; }
mkdir -p "$OUT"; rm -f "$OUT"/*.jsonl "$OUT"/*.log
P=$((PORT + 600))
HOST_EXIT=$((DUR + 8)); DRIVER_EXIT=$((DUR + 5)); OBSERVER_EXIT=$((DUR + 6)); LIMIT=$((DUR + 40))
alarm "$LIMIT" "$GODOT" --headless --path . -- --host --port=$P --loss="$LOSS" --bot=latency $NET $HOST_ARGS \
	--log="$OUT/host.jsonl" --exit-after="$HOST_EXIT" >"$OUT/host.log" 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
alarm "$LIMIT" "$GODOT" --headless --path . -- --join --port=$P --lag="$LAG" --jitter="$JITTER" --loss="$LOSS" --name=driver \
	--bot=latency --latency-role=driver $NET $CLIENT_ARGS --log="$OUT/driver.jsonl" --exit-after="$DRIVER_EXIT" >"$OUT/driver.log" 2>&1 &
DP=$!
alarm "$LIMIT" "$GODOT" --headless --path . -- --join --port=$P --lag="$LAG" --jitter="$JITTER" --loss="$LOSS" --name=observer \
	--bot=latency --latency-role=observer $NET $CLIENT_ARGS --log="$OUT/observer.jsonl" --exit-after="$OBSERVER_EXIT" >"$OUT/observer.log" 2>&1 &
OP=$!
wait $DP; wait $OP; wait $HP
echo "scenario_latency: TICK=$TICK LAG=$LAG JITTER=$JITTER LOSS=$LOSS DUR=$DUR DELAY=${DELAY:-default} TICK_MODE=${TICK_MODE:-default} INTERP=${INTERP:-default}"
ERRS=$(grep -hE "SCRIPT ERROR|ERROR|Parse Error" "$OUT/host.log" "$OUT/driver.log" "$OUT/observer.log" | grep -vE "ObjectDB|resources still in use|at: cleanup|at: clear" | head -10)
if [ -n "$ERRS" ]; then
	echo "errors in the logs ($OUT/*.log):"
	echo "$ERRS"
	echo "FAIL: script errors"
	exit 1
fi
CHECK_ARG=""
[ "${CHECK:-1}" = "1" ] && CHECK_ARG="--check"
python3 test/integration/analyze_latency.py $CHECK_ARG --tick="$TICK" --lag="$LAG" --json="$OUT/summary.json" "$OUT"

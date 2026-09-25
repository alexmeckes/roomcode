#!/bin/sh
# Client A feeds synthetic speech for 5 s. The host must receive it and relay it to client B, and
# B's Opus playback for A must have queued audio. Through 100 ms lag and 5% loss.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 960.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"; LAG="${LAG:-100}"; LOSS="${LOSS:-0.05}"
mkdir -p test/out; rm -f test/out/v_host.jsonl test/out/v_a.jsonl test/out/v_b.jsonl
perl -e 'alarm shift; exec @ARGV' 40 "$GODOT" --headless --path . -- --host --port=$((PORT + 960)) --bot=observer --log=test/out/v_host.jsonl --exit-after=14 >test/out/v_host.log 2>&1 &
HP=$!; perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 40 "$GODOT" --headless --path . -- --join --port=$((PORT + 960)) --lag="$LAG" --loss="$LOSS" --name=A --bot=observer --voice-sine --log=test/out/v_a.jsonl --exit-after=11 >test/out/v_a.log 2>&1 &
AP=$!
perl -e 'alarm shift; exec @ARGV' 40 "$GODOT" --headless --path . -- --join --port=$((PORT + 960)) --lag="$LAG" --loss="$LOSS" --name=B --bot=observer --log=test/out/v_b.jsonl --exit-after=11 >test/out/v_b.log 2>&1 &
BP=$!; wait $AP; wait $BP; wait $HP
grep -hE "SCRIPT ERROR" test/out/v_host.log test/out/v_a.log test/out/v_b.log | head -5
python3 - <<'PY'
import json, sys
def rows(p): return [json.loads(l) for l in open(p) if '"pos":' in l]
h = rows("test/out/v_host.jsonl"); a = rows("test/out/v_a.jsonl"); b = rows("test/out/v_b.jsonl")
tx = a[-1]["voice"][0]; hrx = h[-1]["voice"][1]; hrelay = h[-1]["voice"][2]; brx = b[-1]["voice"][1]
hq = max(r["voice"][4] for r in h if r.get("voice")); bq = max(r["voice"][4] for r in b if r.get("voice"))
htalk = max(r["voice"][3] for r in h if r.get("voice"))
print(f"A sent {tx} packets; host received {hrx}, relayed {hrelay}; B received {brx}; max queued frames host {hq} B {bq}; host saw {htalk} talker(s)")
fail = []
if tx < 150: fail.append(f"A sent too few packets ({tx})")
if hrx < tx * 0.8: fail.append("host lost too many voice packets")
if brx < tx * 0.7: fail.append("relay to B lost too many packets")
if hq < 960 or bq < 960: fail.append("playback never queued audio")
if htalk < 1: fail.append("host never marked A as talking")
print("FAIL: " + "; ".join(fail) if fail else "PASS"); sys.exit(1 if fail else 0)
PY

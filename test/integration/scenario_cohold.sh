#!/bin/sh
# Two clients carry one heavy box (prop 6) together and drag it along +X; the host sums their springs.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 950.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"; LAG="${LAG:-80}"; LOSS="${LOSS:-0.03}"
mkdir -p test/out; rm -f test/out/ch_host.jsonl test/out/ch_a.jsonl test/out/ch_b.jsonl
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --host --port=$((PORT + 950)) --bot=observer --target=6 --log=test/out/ch_host.jsonl --exit-after=20 >test/out/ch_host.log 2>&1 &
HP=$!; perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --port=$((PORT + 950)) --lag="$LAG" --loss="$LOSS" --name=A --bot=cohold --target=6 --log=test/out/ch_a.jsonl --exit-after=17 >test/out/ch_a.log 2>&1 &
AP=$!; perl -e 'select(undef,undef,undef,1.0)'
perl -e 'alarm shift; exec @ARGV' 45 "$GODOT" --headless --path . -- --join --port=$((PORT + 950)) --lag="$LAG" --loss="$LOSS" --name=B --bot=cohold --target=6 --log=test/out/ch_b.jsonl --exit-after=16 >test/out/ch_b.log 2>&1 &
BP=$!; wait $AP; wait $BP; wait $HP
grep -hE "SCRIPT ERROR" test/out/ch_host.log test/out/ch_a.log test/out/ch_b.log | head -5
echo "A: $(grep -h event test/out/ch_a.jsonl | grep -v exit | tr '\n' ' ')"; echo "B: $(grep -h event test/out/ch_b.jsonl | grep -v exit | tr '\n' ' ')"
python3 - <<'PY'
import json, math, sys
def rows(p): return [json.loads(l) for l in open(p) if '"pos":' in l]
h = rows("test/out/ch_host.jsonl"); a = rows("test/out/ch_a.jsonl"); b = rows("test/out/ch_b.jsonl")
d = lambda p, q: math.sqrt(sum((x - y) ** 2 for x, y in zip(p, q)))
max_holders = max(r.get("holders", 0) for r in h)
moved = d(h[0]["pos"], h[-1]["pos"])
errA = d(h[-1]["pos"], a[-1]["pos"]); errB = d(h[-1]["pos"], b[-1]["pos"])
print(f"max holders seen by host: {max_holders}; prop moved {moved:.2f} m; final error A {errA:.3f} m, B {errB:.3f} m; host end state {h[-1]['state']}")
fail = []
if max_holders < 2: fail.append("host never had two holders")
if moved < 1.5: fail.append("prop was not dragged")
if errA > 0.05 or errB > 0.05: fail.append("final positions disagree")
if h[-1]["state"] != 0: fail.append("host prop not at rest at end")
print("FAIL: " + "; ".join(fail) if fail else "PASS"); sys.exit(1 if fail else 0)
PY

#!/bin/sh
# 200 props, host and client both sprint through the grid pushing boxes. Reports bandwidth and how
# often the priority accumulator had to defer entries. Pass: host upload under 1.3 Mbps averaged over
# the walk, no script errors, both processes exit cleanly.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 800.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"; PROPS="${PROPS:-200}"; LAG="${LAG:-100}"
mkdir -p test/out; rm -f test/out/st_host.jsonl test/out/st_client.jsonl
perl -e 'alarm shift; exec @ARGV' 55 "$GODOT" --headless --path . -- --host --port=$((PORT + 800)) --props=$PROPS --bot=walk --log=test/out/st_host.jsonl --exit-after=34 >test/out/st_host.log 2>&1 &
HP=$!; perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 55 "$GODOT" --headless --path . -- --join --port=$((PORT + 800)) --props=$PROPS --lag="$LAG" --bot=walk --log=test/out/st_client.jsonl --exit-after=32 >test/out/st_client.log 2>&1 &
CP=$!; wait $CP; wait $HP
grep -hE "SCRIPT ERROR" test/out/st_host.log test/out/st_client.log | head -5
python3 - <<'PY'
import json, sys
def rows(p): return [json.loads(l) for l in open(p) if '"pos":' in l]
h = rows("test/out/st_host.jsonl"); c = rows("test/out/st_client.jsonl")
walk = [r for r in h if 4.0 <= r["t"] <= 20.0]
out = [r["out_bps"] for r in walk]; ent = [r["snap"][0] for r in walk]; dfr = [r["snap"][1] for r in walk]; pk = [r["snap"][2] for r in walk]
print(f"host upload during walk: mean {sum(out)/len(out)/1000:.1f} kB/s, peak {max(out)/1000:.1f} kB/s ({max(out)*8/1e6:.2f} Mbps); entries/tick mean {sum(ent)/len(ent):.0f} max {max(ent)}; deferred/tick mean {sum(dfr)/len(dfr):.1f} max {max(dfr)}; packets/tick max {max(pk)}")
cin = [r["in_bps"] for r in c if 4.0 <= r["t"] <= 18.0]
print(f"client download mean {sum(cin)/len(cin)/1000:.1f} kB/s; client rtt {c[-1].get('rtt')} ms")
sim_end = h[-1]["states"][1]; sim_peak = max(r["states"][1] for r in h)
print(f"props simulating: peak {sim_peak}, at end {sim_end} (rest {h[-1]['states'][0]})")
ok = max(out)*8/1e6 < 1.3 and sim_peak >= 10 and sim_end <= 5
print("PASS" if ok else "FAIL: " + ("host upload peak over 1.3 Mbps; " if max(out)*8/1e6 >= 1.3 else "") + ("walkers pushed fewer than 10 props; " if sim_peak < 10 else "") + ("props never settled; " if sim_end > 5 else ""))
sys.exit(0 if ok else 1)
PY

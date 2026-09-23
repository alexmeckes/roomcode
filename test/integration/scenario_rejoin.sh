#!/bin/sh
# Game state and reconnects. The client chats over Godot @rpc, scores three throws through named
# events (host-owned NetState scoreboard), leaves, rejoins with the same identity, and must get its
# score and spawn slot back. The host must log peer_rejoined and both chat messages.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 530.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
LAG="${LAG:-60}"; LOSS="${LOSS:-0.02}"
mkdir -p test/out; rm -f test/out/rj_host.jsonl test/out/rj_client.jsonl
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --host --port=$((PORT + 530)) --bot=observer --log=test/out/rj_host.jsonl --exit-after=22 >test/out/rj_host.log 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --join --port=$((PORT + 530)) --lag="$LAG" --loss="$LOSS" --bot=rejoin --log=test/out/rj_client.jsonl --exit-after=19 >test/out/rj_client.log 2>&1 &
CP=$!; wait $CP; wait $HP
grep -hE "SCRIPT ERROR" test/out/rj_host.log test/out/rj_client.log | head -8
echo "client events:"; grep event test/out/rj_client.jsonl | grep -v '"exit"' | cut -c1-120
echo "host events:"; grep event test/out/rj_host.jsonl | grep -v '"exit"\|level_loaded' | cut -c1-120
python3 - <<'PY'
import json
def load(p):
    rows, ev = [], []
    for l in open(p):
        l = l.strip()
        if l:
            d = json.loads(l); (ev if "event" in d else rows).append(d)
    return rows, ev
hr, he = load("test/out/rj_host.jsonl"); cr, ce = load("test/out/rj_client.jsonl")
fail = []
cev = {e["event"]: e for e in ce}
if "score_seen" not in cev: fail.append("client never saw its score reach 3")
rj = cev.get("rejoined")
if not rj: fail.append("client never rejoined")
else:
    if rj.get("score") != 3: fail.append(f"score not restored on rejoin: {rj.get('score')}")
    if not rj.get("same_slot"): fail.append("spawn slot not restored on rejoin")
if [e for e in ce if e["event"] == "session_ended" and e["reason"] == "left"] == []: fail.append("client never logged leaving")
hrj = [e for e in he if e["event"] == "peer_rejoined"]
if len(hrj) != 1: fail.append(f"host should log exactly one peer_rejoined, got {len(hrj)}")
elif hrj[0].get("score") != 3: fail.append(f"host persist score {hrj[0].get('score')} != 3")
if hr[-1].get("chat", 0) != 2: fail.append(f"host received {hr[-1].get('chat')} chat rpcs, expected 2")
print("host scores at end:", hr[-1].get("scores"))
if fail: print("FAIL:\n  " + "\n  ".join(fail)); raise SystemExit(1)
print("PASS")
PY

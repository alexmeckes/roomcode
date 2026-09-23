#!/bin/sh
# Leaving paths. Three processes: at 6 s the host kicks client A (A must end with reason "kicked");
# at 10 s the host leaves (B must end with "host_left" within 5 s). Nothing may crash.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); this scenario listens on PORT + 540.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
TRANSPORT="${TRANSPORT:-enet}"; EXTRA=""
if [ "$TRANSPORT" = "webrtc" ]; then EXTRA="--transport=webrtc --signal=${SIGNAL_URL:-wss://signal.roomcode.dev}"; fi
mkdir -p test/out; rm -f test/out/hq_host.jsonl test/out/hq_a.jsonl test/out/hq_b.jsonl test/out/hq.code
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --host --port=$((PORT + 540)) $EXTRA --code-file=test/out/hq.code --bot=observer --log=test/out/hq_host.jsonl --kick-at=6 --leave-at=10 --exit-after=13 >test/out/hq_host.log 2>&1 &
HP=$!
if [ "$TRANSPORT" = "webrtc" ]; then
  i=0; while [ ! -s test/out/hq.code ]; do i=$((i+1)); [ $i -gt 40 ] && { echo "no room code"; exit 1; }; perl -e 'select(undef,undef,undef,0.5)'; done
  EXTRA="$EXTRA --code=$(cat test/out/hq.code)"
else
  perl -e 'select(undef,undef,undef,1.5)'
fi
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --join --port=$((PORT + 540)) $EXTRA --name=A --bot=observer --log=test/out/hq_a.jsonl --exit-after=16 >test/out/hq_a.log 2>&1 &
AP=$!
perl -e 'select(undef,undef,undef,1.0)'
perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path . -- --join --port=$((PORT + 540)) $EXTRA --name=B --bot=observer --log=test/out/hq_b.jsonl --exit-after=16 >test/out/hq_b.log 2>&1 &
BP=$!
wait $AP; wait $BP; wait $HP
grep -hE "SCRIPT ERROR" test/out/hq_host.log test/out/hq_a.log test/out/hq_b.log | head -8
echo "A:"; grep -E "session_ended|kicked" test/out/hq_a.jsonl | cut -c1-100
echo "B:"; grep -E "session_ended" test/out/hq_b.jsonl | cut -c1-100
python3 - <<'PY'
import json
def ev(p):
    out = []
    for l in open(p):
        l = l.strip()
        if l:
            d = json.loads(l)
            if "event" in d: out.append(d)
    return out
a, b, h = ev("test/out/hq_a.jsonl"), ev("test/out/hq_b.jsonl"), ev("test/out/hq_host.jsonl")
fail = []
ak = [e for e in a if e["event"] == "session_ended"]
if not ak or ak[0]["reason"] != "kicked": fail.append(f"A should end with 'kicked', got {ak}")
if not any(e["event"] == "kicked" for e in a): fail.append("A never got the kicked signal")
bk = [e for e in b if e["event"] == "session_ended"]
if not bk or bk[0]["reason"] != "host_left": fail.append(f"B should end with 'host_left', got {bk}")
hl = [e for e in h if e["event"] == "session_ended"]
if not hl or hl[0]["reason"] != "left": fail.append(f"host should end with 'left', got {hl}")
# Timing: A ends ~6 s after the host started (A started ~1.5 s later), B within 5 s of the host leaving.
if bk and hl:
    b_start_offset = 2.5  # B launched ~2.5 s after the host
    delay = (bk[0]["t"] + b_start_offset) - hl[0]["t"]
    print(f"B noticed the host leaving about {delay:.1f} s after it happened")
    if delay > 5.5: fail.append(f"B took {delay:.1f} s to notice the host left")
if fail: print("FAIL:\n  " + "\n  ".join(fail)); raise SystemExit(1)
print("PASS")
PY

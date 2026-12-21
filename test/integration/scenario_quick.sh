#!/bin/sh
# Quick Play end to end, five players against a local Worker (wrangler dev with QUICK=on):
#   1. A hosts a listed table in pool t1 (--public).
#   2. B and C search pool t1 (--quick) and land in A's table; D searches pool t2, finds nothing and
#      hosts a table of its own.
#   3. A exits. B (--regroup=host) hosts a new listed table with `from` = A's code; C (--regroup=follow)
#      searches with `follow` = A's code and lands in B's table.
#   4. B freezes its whole game loop (--freeze-at). C's host_silent_s passes 3, and E, which searches t1
#      8 s into the freeze, is refused the frozen table (its host's beat is stale) and hosts its own.
# Every process shares 127.0.0.1, and a strict join (/quick) is refused `pending` while another guest
# socket from the same address is younger than 20 s. So C starts 21 s after B has been seated, and B
# freezes late (at its 50 s, about 19 s after C followed it) so that C's join at B's table is over 20 s
# old when E searches; the script checks that gap, and E is then refused only because B froze.
# In B's seconds: C starts at 22, A is killed at 25, C follows at 31 (no goodbye from A, so its guests
# wait out NetWebRTCTransport.DOUBT_S), B freezes 50 to 64, E starts at 58, C exits at 67, B at 71. SIGNAL_PORT is the Worker's port (8790).
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; PORT="${SIGNAL_PORT:-8790}"
OUT=test/out/quick
ROOT=$(pwd)
mkdir -p test/out; rm -rf "$OUT"; mkdir -p "$OUT"
nap() { perl -e 'select(undef,undef,undef,$ARGV[0])' "$1"; }
# wait_for FILE PATTERN SECONDS: until a line of FILE matches PATTERN
wait_for() { i=0; while ! grep -q "$2" "$1" 2>/dev/null; do i=$((i+1)); [ $i -gt $(($3 * 4)) ] && return 1; nap 0.25; done; }
fail() { echo "FAIL: $1"; for n in A B C D E; do [ -s "$OUT/$n.log" ] && { echo "--- $n.log"; grep -v '^$' "$OUT/$n.log" | tail -8; }; done; exit 1; }
# player NAME EXIT_AFTER HARNESS_ARGS...: a headless player, started in the background ($! is its pid)
player() {
  n="$1"; x="$2"; shift 2
  perl -e 'alarm shift; exec @ARGV' $((x + 25)) "$GODOT" --headless --path . -- --transport=webrtc --signal="ws://127.0.0.1:$PORT" \
    --name="$n" --bot=observer --log="$OUT/$n.jsonl" --exit-after="$x" "$@" >"$OUT/$n.log" 2>&1 &
}
# The Worker, in its own process group so the npx -> wrangler -> workerd tree can be killed at the end.
( cd infra/signaling && exec perl -e 'setpgrp(0,0); exec @ARGV' npx wrangler dev --port "$PORT" --ip 127.0.0.1 \
    --var QUICK:on --persist-to "$ROOT/$OUT/state" ) >"$OUT/wrangler.log" 2>&1 &
WP=$!
cleanup() { kill -TERM -- -$WP 2>/dev/null; kill -TERM $WP $APID $BPID $CPID $DPID $EPID 2>/dev/null; }
trap cleanup EXIT INT TERM
i=0; while ! grep -q "Ready on" "$OUT/wrangler.log" 2>/dev/null; do i=$((i+1)); [ $i -gt 80 ] && { echo "wrangler did not start"; tail -20 "$OUT/wrangler.log"; exit 1; }; nap 0.5; done

player A 60 --public=t1
APID=$!
wait_for "$OUT/A.jsonl" '"event":"table"' 30 || fail "A never got its table"
player B 71 --quick=t1 --regroup=host --freeze-at=50 --freeze-for=14
BPID=$!
player D 54 --quick=t2
DPID=$!
wait_for "$OUT/B.jsonl" '"event":"table"' 30 || fail "B never got a table"
nap 21
player C 45 --quick=t1 --regroup=follow
CPID=$!
wait_for "$OUT/C.jsonl" '"event":"table"' 30 || fail "C never got a table"
nap 3
kill -TERM $APID   # A exits
wait_for "$OUT/C.jsonl" '"via":"regroup_follow"' 40 || fail "C never followed B"
FOLLOWED=$(date +%s)
wait_for "$OUT/B.jsonl" '"event":"freeze"' 60 || fail "B never froze"
nap 8
[ $(($(date +%s) - FOLLOWED)) -ge 21 ] || fail "E would search within 20 s of C's join at B's table, where the Worker refuses it as pending whether or not B froze; raise B's --freeze-at"
player E 8 --quick=t1
EPID=$!
wait $BPID; wait $CPID; wait $DPID; wait $EPID
grep -hE "SCRIPT ERROR|Parse Error" "$OUT"/*.log | head -8
python3 test/integration/compare_logs.py quick "$OUT/A.jsonl" "$OUT/B.jsonl" "$OUT/C.jsonl" "$OUT/D.jsonl" "$OUT/E.jsonl"

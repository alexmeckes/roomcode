#!/bin/sh
# Two headless processes over localhost ENet: the client (100 ms one-way lag, 5% loss) grabs prop 1,
# carries it, throws it; both log the prop; the comparator checks they agree.
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"
LAG="${LAG:-100}"; LOSS="${LOSS:-0.05}"; JITTER="${JITTER:-15}"
mkdir -p test/out; rm -f test/out/host.jsonl test/out/client.jsonl
perl -e 'alarm shift; exec @ARGV' 40 "$GODOT" --headless --path . -- --host --bot=observer --log=test/out/host.jsonl --exit-after=16 >test/out/host.log 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 40 "$GODOT" --headless --path . -- --join --lag="$LAG" --jitter="$JITTER" --loss="$LOSS" --bot=grab_throw --log=test/out/client.jsonl --exit-after=14 >test/out/client.log 2>&1 &
CP=$!
wait $CP; wait $HP
grep -E "SCRIPT ERROR|ERROR" test/out/host.log test/out/client.log | grep -v "ObjectDB\|resources still\|at: cleanup\|at: clear" | head -20
python3 test/integration/compare_logs.py grab_throw test/out/host.jsonl test/out/client.jsonl

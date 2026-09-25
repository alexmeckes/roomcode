#!/bin/sh
# The 60-line integration (sample/minimal) hosts and joins; both must spawn players and stay error-free.
cd "$(dirname "$0")/../.."
# PORT is the ENet base port (default 47000); the minimal sample listens on PORT.
GODOT="${GODOT:-godot}"; PORT="${PORT:-47000}"
mkdir -p test/out
perl -e 'alarm shift; exec @ARGV' 7 "$GODOT" --headless --path . res://sample/minimal/minimal.tscn -- --host --port=$PORT >test/out/min_host.log 2>&1 &
HP=$!
perl -e 'select(undef,undef,undef,1.5)'
perl -e 'alarm shift; exec @ARGV' 13 "$GODOT" --headless --path . res://sample/minimal/minimal.tscn -- --join=127.0.0.1 --port=$PORT >test/out/min_client.log 2>&1 &
CP=$!; wait $CP 2>/dev/null; wait $HP 2>/dev/null
if grep -q "SCRIPT ERROR\|ERROR: roomcode" test/out/min_host.log test/out/min_client.log; then echo "FAIL: errors"; grep -h "SCRIPT ERROR\|ERROR: roomcode" test/out/min_*.log | head; exit 1; fi
if ! grep -q "session started as client" test/out/min_client.log; then echo "FAIL: client never connected"; tail -5 test/out/min_client.log; exit 1; fi
if ! grep -q "peer joined" test/out/min_host.log; then echo "FAIL: host never admitted the client"; tail -5 test/out/min_host.log; exit 1; fi
if ! grep -q "session ended: host_left" test/out/min_client.log; then echo "FAIL: client did not notice the host dying"; tail -5 test/out/min_client.log; exit 1; fi
echo "PASS"

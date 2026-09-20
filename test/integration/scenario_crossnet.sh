#!/bin/sh
# Cross-network test: this machine hosts through the deployed Worker; a GitHub Actions runner (a
# different network behind its own NAT) joins by room code, grabs and throws prop 1, and its log is
# compared with the host's. Needs `gh auth login`. ICE=relay forces both sides through TURN.
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"; ICE="${ICE:-all}"; HOST_SECONDS="${HOST_SECONDS:-420}"
mkdir -p test/out; rm -f test/out/room.code test/out/xnet_host.jsonl test/out/xnet_host.log; rm -rf test/out/remote
perl -e 'alarm shift; exec @ARGV' $((HOST_SECONDS+30)) "$GODOT" --headless --path . -- --host --transport=webrtc --ice=$ICE --code-file=test/out/room.code --bot=observer --log=test/out/xnet_host.jsonl --exit-after=$HOST_SECONDS >test/out/xnet_host.log 2>&1 &
HP=$!
trap 'kill $HP 2>/dev/null' EXIT INT TERM
i=0; while [ ! -s test/out/room.code ]; do i=$((i+1)); [ $i -gt 40 ] && { echo "no room code"; head -20 test/out/xnet_host.log; exit 1; }; perl -e 'select(undef,undef,undef,0.5)'; done
CODE=$(cat test/out/room.code); echo "room code $CODE (ice policy $ICE); dispatching the remote peer"
PREV=$(gh run list --workflow=remote-peer.yml --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null)
gh workflow run remote-peer.yml -f code="$CODE" -f ice="$ICE" || exit 1
RUN=""; i=0
while [ -z "$RUN" ] || [ "$RUN" = "$PREV" ]; do
  i=$((i+1)); [ $i -gt 30 ] && { echo "run did not appear"; exit 1; }; sleep 3
  RUN=$(gh run list --workflow=remote-peer.yml --limit 1 --json databaseId --jq '.[0].databaseId')
done
echo "remote run $RUN"
if ! gh run watch "$RUN" --exit-status >/dev/null 2>&1; then echo "remote run failed:"; gh run view "$RUN" --log 2>/dev/null | grep -i "error\|fail" | tail -20; exit 1; fi
gh run download "$RUN" -n remote-peer-logs -D test/out/remote || exit 1
kill $HP 2>/dev/null; wait $HP 2>/dev/null
echo "--- path"; grep -h "roomcode webrtc: peer" test/out/xnet_host.log test/out/remote/remote_client.log
python3 test/integration/compare_logs.py grab_throw test/out/xnet_host.jsonl test/out/remote/remote_client.jsonl

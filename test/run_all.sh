#!/bin/sh
# Everything, with a table at the end. GODOT=... to pick a binary. Exit 1 if anything failed.
cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"
export GODOT
alarm() { perl -e 'alarm shift; exec @ARGV' "$@"; }
results=""
record() { results="$results
$(printf '%-46s %s' "$1" "$2")"; }
step() {  # step NAME CMD...
  name="$1"; shift
  if "$@" >"test/out/$(echo "$name" | tr ' /' '__').log" 2>&1; then record "$name" "PASS"; else record "$name" "FAIL"; fail=1; fi
}
mkdir -p test/out; fail=0
alarm 180 "$GODOT" --headless --path . --editor --quit >/dev/null 2>&1
step "unit tests"            alarm 120 "$GODOT" --headless --path . -s test/run_tests.gd
step "worker protocol test"  sh -c 'cd infra/signaling && node test/signaling.test.mjs'
step "integration (in-process)" test/run_integration.sh
step "minimal sample smoke"  test/integration/minimal_smoke.sh
for s in grab_throw contest webrtc cohold levelchange voice stress hazard rejoin hostquit bodies; do
  step "scenario $s" sh -c "test/integration/scenario_$s.sh 2>&1 | grep -q '^PASS'"
done
# The latency probe with the opt-in modes (the other scenarios run the defaults).
step "scenario latency (after_physics, adaptive)" sh -c "TICK_MODE=after_physics INTERP=adaptive test/integration/scenario_latency.sh 2>&1 | grep -q '^PASS'"
echo "$results"
echo
[ $fail -eq 0 ] && echo "ALL PASS" || echo "SOME FAILED (logs in test/out/)"
exit $fail

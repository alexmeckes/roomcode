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
step "worker quick play test" sh -c 'cd infra/signaling && node test/quick.test.mjs'
step "integration (in-process)" test/run_integration.sh
step "minimal sample smoke"  test/integration/minimal_smoke.sh
step "plugin install"        test/integration/plugin_install.sh
for s in grab_throw contest webrtc cohold levelchange voice stress hazard rejoin hostquit bodies quick signaldrop; do
  step "scenario $s" sh -c "test/integration/scenario_$s.sh 2>&1 | grep -q '^PASS'"
done
# The latency probe with the opt-in tick mode (every scenario, this one too, draws with the default
# adaptive render clock), then once more on the "fixed" opt-out, end to end
# (test/integration/render_clock.gd also compares the two in process).
step "scenario latency (after_physics)" sh -c "TICK_MODE=after_physics test/integration/scenario_latency.sh 2>&1 | grep -q '^PASS'"
step "scenario latency (fixed opt-out)" sh -c "INTERP=fixed OUT=test/out/latency_fixed test/integration/scenario_latency.sh 2>&1 | grep -q '^PASS'"
echo "$results"
echo
[ $fail -eq 0 ] && echo "ALL PASS" || echo "SOME FAILED (logs in test/out/)"
exit $fail

# Performance and behaviour numbers

Machine: Apple M5 Pro, Godot 4.7 stable, headless. Rerun each milestone; regressions show up here.

## Hot path (test/bench/netcode_hotpath_bench.gd, 200 iterations)

| Operation, 200 props | Time | Bytes |
|---|---|---|
| var_to_bytes naive full state | 0.11 ms/tick | 16,808 |
| Quantized encode, all props (27 B each) | 0.47 ms/tick | 5,400 |
| Quantized encode, change-only, 20% moving | 0.38 ms/tick | 1,101 |
| Quantized encode, change-only, 5% moving | 0.34 ms/tick | 295 |
| Quantized decode, all props | 0.18 ms/tick | 5,400 |
| Interpolate lerp + slerp, all props | 0.03 ms/frame | |
| RigidBody3D read transform + velocities | 0.05 ms/tick | |
| PhysicsServer3D body_set_state × 3 | 0.16 ms/tick | |
| Frozen kinematic set global_transform | 0.06 ms/frame | |

1000 props: encode 2.2 ms, decode 0.9 ms, interpolate 0.15 ms/frame. Linear.

## Scenarios (2026-09-14, week-2 spike build)

Two or three headless processes over localhost ENet with the lag simulator. 24 props in the level,
one or two players. Numbers are from `test/integration/compare_logs.py`.

| Scenario | One-way lag / loss / jitter | Rest agreement | In-flight residual (time-aligned) | Result |
|---|---|---|---|---|
| grab, carry, throw | 100 ms / 5% / 15 ms | 4–5 mm | 3–8 cm | pass |
| grab, carry, throw | 200 ms / 10% / 30 ms | 3–4 mm | 3–8 cm | pass |
| grab, carry, throw | 300 ms / 10% / 40 ms | 0–5 mm | 12–13 cm | pass |
| contested grab, late join, holder crash, grab, throw | 80 ms / 3% | 2–6 mm | 2–6 cm | pass |

Bandwidth with 2 players and 24 props (23 at rest): host upload ~1.3–1.4 kB/s, client upload
~0.8 kB/s, client download ~1.6 kB/s. Props at rest cost zero.

| grab, carry, throw over WebRTC (local Worker, STUN, localhost ICE) | 100 ms / 5% / 15 ms | 1–4 mm | 5 cm | pass |
| two clients co-carry a 25 kg box 11 m, both release | 80 ms / 3% | 4–5 mm | n/a | pass |
| host reloads the level while a client is mid-grab; client re-grabs and throws | 100 ms / 5% | 1 mm | 6 cm | pass |
| synthetic speech from A relayed to B (726 packets sent, 695 received each hop at 5% loss) | 100 ms / 5% | n/a | n/a | pass |
| 200 boxes, two players sprinting through the grid, everything settles | 100 ms | n/a | n/a | pass: host upload 3.3 kB/s mean, 8.6 kB/s peak, up to 12 moving entries/tick, 0 deferred |

## ENet finding (2026-09-14)

Godot's `ENetMultiplayerPeer.create_server(port, max_clients, max_channels)` passes `max_channels`
into ENet's incoming-bandwidth parameter (verified in the 4.6.2 source, `enet_multiplayer_peer.cpp`
line 65; behaviour reproduced on 4.7). Asking for 4 channels made the host advertise a 6 byte/s inbound
limit, and ENet's bandwidth throttle then clamped each client's unreliable send throttle to 1/32 for
one to two seconds after connecting, in roughly a third of runs, dropping most snapshots and pings.
Workaround in `NetENetTransport.host()`: pass 0 channels (unlimited bandwidth; clients still negotiate
their channel count). Belt and braces: `throttle_configure(1000, 32, 0)` on every peer after the
handshake, and reliable ping/pong so the link always has acknowledgements. After the fix: throttle 32
in 6/6 runs, 166-167 of 167 snapshots delivered.

Session smoke (two sessions in one process, host moves a NetTransform at 1 m/s, 60 ms lag):
client lag 0.175 m mean (expected 0.16 m from 60 ms + 100 ms interpolation delay: the fixed delay,
the default then), spread 2.6 cm,
RTT estimate 130 ms, clocks within 5 ticks.

## Latency: ticks after the physics step, adaptive render clock (2026-09-25)

`test/integration/scenario_latency.sh` (`sample/harness/latency_probe.gd`, `analyze_latency.py`):
a host and two clients over localhost ENet, headless (about 145 fps). The driver client flips a
direction every 0.45-0.9 s; the host flies a weightless prop along X that way (velocity set in
`_physics_process`), the driver's player strafes that way. Each client's lag simulator adds the
one-way LAG in both directions, the jitter on unreliable packets and 2% loss on its uploads; the host
loses 2% of its sends. Columns (ms): **i2m** flip to the driver's drawn prop turning (three frames of
drawn velocity past half the speed the new way), **p2p** flip to the observer's drawn copy of the
driver's player turning (one client's movement seen by another), **host share** request received to
the first snapshot whose carried pose moves the new way, **step to send** the physics frame that
applied the request to that snapshot, **down + render** that snapshot to the drawn turn. Flip 1 is
left out. Pooled over the runs listed (about 30 samples each); the machine was running another
workflow's Godot jobs (load average 10-15), so configurations were interleaved run by run. "Before"
is the addon at `23fa4bf` (this branch before the changes), with the same probe.

Host tick modes, interpolation fixed at 3 ticks, 4 runs each:

LAG 40 ms one way (RTT 80), +-15 ms jitter, 2% loss, tick 60, physics 60.

| Host tick | i2m median / p95 (n) | per-run medians | p2p median / p95 (n) | remote median | upload | host share | step to send | down + render | underruns | agree |
|---|---|---|---|---|---|---|---|---|---|---|
| free, node read (before) | 165 / 194 (120) | 159, 159, 176, 165 | 166 / 213 (120) | 165 | 46.4 | 34.6 (p95 55.9) | 21.3 (p95 41.6) | 83.9 | 0.01% | 99.9% |
| tick_in_physics (before) | 160 / 179 (122) | 160, 159, 165, 159 | 186 / 215 (122) | 162 | 47.2 | 28.0 (p95 34.8) | 13.9 (p95 20.8) | 84.1 | 0.02% | 100.0% |
| free, server read (after) | 146 / 172 (121) | 145, 141, 152, 146 | 167 / 214 (121) | 146 | 43.2 | 19.4 (p95 27.3) | 6.3 (p95 14.0) | 84.2 | 0.02% | 100.0% |
| after_physics (after) | 144 / 171 (120) | 146, 144, 144, 138 | 159 / 192 (120) | 144 | 44.3 | 13.9 (p95 20.9) | 0.7 (p95 1.2) | 83.0 | 0.04% | 100.0% |

LAG 75 ms one way (RTT 150), same otherwise.

| Host tick | i2m median / p95 (n) | per-run medians | p2p median / p95 (n) | remote median | upload | host share | step to send | down + render | underruns | agree |
|---|---|---|---|---|---|---|---|---|---|---|
| free, node read (before) | 247 / 275 (126) | 245, 248, 254, 235 | 235 / 275 (126) | 243 | 82.6 | 41.0 (p95 62.2) | 27.7 (p95 48.7) | 120.0 | 0.03% | 99.9% |
| tick_in_physics (before) | 229 / 243 (120) | 228, 233, 233, 229 | 255 / 289 (120) | 233 | 82.5 | 27.7 (p95 34.2) | 13.8 (p95 20.7) | 118.3 | 0.04% | 100.0% |
| free, server read (after) | 220 / 241 (121) | 215, 221, 215, 220 | 235 / 289 (121) | 220 | 82.5 | 14.3 (p95 21.4) | 0.9 (p95 7.9) | 122.5 | 0.01% | 100.0% |
| after_physics (after) | 216 / 235 (122) | 214, 221, 220, 214 | 234 / 269 (122) | 219 | 82.6 | 14.2 (p95 21.0) | 0.7 (p95 1.2) | 118.0 | 0.02% | 100.0% |

"free, server read" is today's default after `NetEntity.rigid_state` (snapshots read live bodies from
the physics server, a step fresher than the node). Its step to send is still the free clock's phase
against physics, fixed per run and anywhere from 0 to a step (0.9 ms median at LAG 75 by luck, 6.3 at
LAG 40); `after_physics` holds it at 0.7 ms (p95 1.2) in every run. What is left of the host's share
is the wait for the next physics step after the request arrives (up to 16.7 ms, plus frame rounding).
`tick_in_physics` made p2p worse (a client's own upload also left a step late). Upload is identical
code in every row: its 2-4 ms spread is run-to-run noise.

Render clock, fixed (3 ticks) against adaptive, LAG 40, 2% loss, host tick free, 3 runs each.
**Age** is how far behind the host's newest tick the drawn prop is (one-way delay plus render
delay), **delay** the clients' reported render delay (adaptive: behind the fastest arrivals; fixed:
behind the arrival clock), **underruns** the share of drawn frames not interpolating, **agree** the
share within 5 cm of the host's carried pose at the drawn tick, **steps back** how often the drawn
render tick went backwards (the drawn world jumping back in time).

Tick 60:

| Jitter | Interpolation | drawn age median | delay (ticks) | i2m median / p95 (n) | p2p median / p95 | underruns | agree (5 cm) | err p99 | render tick steps back /min |
|---|---|---|---|---|---|---|---|---|---|
| +-0 ms | fixed | 93 ms | 3.00 | 154 / 186 (91) | 156 / 185 | 0.00% | 100.0% | 2.8 cm | 0.0 |
| +-0 ms | adaptive | 70 ms | 2.33 | 130 / 140 (88) | 131 / 166 | 0.32% | 100.0% | 0.4 cm | 0.0 |
| +-15 ms | fixed | 92 ms | 3.00 | 149 / 166 (92) | 166 / 214 | 0.05% | 99.9% | 2.0 cm | 251.2 |
| +-15 ms | adaptive | 79 ms | 3.52 | 138 / 157 (92) | 158 / 192 | 0.14% | 100.0% | 1.2 cm | 0.0 |
| +-30 ms | fixed | 81 ms | 3.00 | 145 / 174 (93) | 157 / 214 | 1.32% | 99.8% | 2.8 cm | 430.0 |
| +-30 ms | adaptive | 94 ms | 5.18 | 158 / 186 (91) | 172 / 206 | 0.06% | 99.5% | 4.8 cm | 0.0 |

Tick 30 (the default tick rate):

| Jitter | Interpolation | drawn age median | delay (ticks) | i2m median / p95 (n) | p2p median / p95 | underruns | agree (5 cm) | err p99 | render tick steps back /min |
|---|---|---|---|---|---|---|---|---|---|
| +-0 ms | fixed | 144 ms | 3.00 | 206 / 222 (96) | 234 / 257 | 0.00% | 99.9% | 1.3 cm | 0.0 |
| +-0 ms | adaptive | 101 ms | 2.05 | 165 / 193 (89) | 187 / 220 | 0.60% | 100.0% | 1.2 cm | 0.0 |
| +-15 ms | fixed | 143 ms | 3.00 | 206 / 235 (92) | 228 / 255 | 0.02% | 99.9% | 2.1 cm | 0.0 |
| +-15 ms | adaptive | 107 ms | 2.54 | 166 / 193 (91) | 187 / 215 | 0.36% | 99.9% | 0.8 cm | 0.0 |
| +-30 ms | fixed | 141 ms | 3.00 | 201 / 226 (91) | 226 / 268 | 0.02% | 99.8% | 2.7 cm | 87.6 |
| +-30 ms | adaptive | 118 ms | 3.28 | 186 / 214 (95) | 200 / 251 | 0.27% | 99.6% | 3.2 cm | 0.0 |

At tick 30 adaptive is ahead at every jitter (23-43 ms less age, 15-41 ms less i2m) with underruns
under 1% and no backward steps. At tick 60 it is ahead on quiet and +-15 ms links; at +-30 ms it draws
13 ms further back than fixed, whose arrival clock is moved only by in-order (early) packets and so
runs ahead of the average path: 1.3% underruns and 430 backward steps a minute. The adaptive clock
settles its delay from the measured lateness (5.2 ticks there) and keeps underruns at 0.06%.
Snapshot reads from the physics server cost 0.10 ms per tick for 200 moving bodies against 0.07 from
the nodes.

On these numbers adaptive became the default (`roomcode/interpolation`, was "fixed"). The one known
tradeoff is the tick 60, +-30 ms row: 13 ms more drawn age, in exchange for no backward steps (about
5 ms since the staleness cover below). A game that prefers those ms sets
`roomcode/interpolation = "fixed"`. With the default, the session smoke
test (60 ms one way, no jitter, tick 30, one run) measures a client lag of 0.130 m at 1 m/s, against
0.175 m with the fixed delay in the 2026-09-14 run above.

Both features on, the `run_all` latency step after the flip (tick 60, LAG 40, +-15 ms, 2% loss,
`TICK_MODE=after_physics`, default adaptive clock before the staleness cover; one run,
`test/out/latency/summary.json`): i2m 129 / 133 (29), p2p 147 / 180, host share 12.9 (p95 20.3),
step to send 1.0 (p95 1.5), down + render 72.2, age 81 ms, delay 3.50 ticks, underruns 0.16%, agree
100.0%, no backward steps.

Staleness cover (2026-09-25). The delay was 1 tick + the 98th percentile of lateness + 0.1 + bias:
enough for the next snapshot to be in almost always. A frame only underruns when nothing at or past
its tick has arrived, though, and with jitter over several ticks packets overtake each other, so on
the +-30 ms row that covered more than needed (0.06% underruns). `NetRenderClock` now also measures
how old the newest snapshot gets against the fastest path for all but 1% of the time (`staleness`,
from the stretches each newest tick held) and builds on the smaller of the two. Adaptive before
(`15cf4b0`) against after, interleaved run by run, 3 runs each, LAG 40, 2% loss, free tick mode,
measured on a loaded machine (other Godot projects running at the same time):

| Tick, jitter | Build | drawn age median | delay (ticks) | i2m median / p95 (n) | p2p median / p95 | host share | down + render | underruns | agree (5 cm) | err p99 | steps back /min |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 60, +-30 ms | before | 93 ms | 5.10 | 158 / 185 (90) | 166 / 199 | 21.8 | 88.3 | 0.02% | 99.4% | 4.9 cm | 0.0 |
| 60, +-30 ms | after | 86 ms | 4.74 | 152 / 179 (99) | 157 / 200 | 21.0 | 80.4 | 0.19% | 99.4% | 5.0 cm | 0.0 |
| 60, +-15 ms | before | 78 ms | 3.44 | 133 / 146 (90) | 153 / 193 | 14.8 | 72.2 | 0.13% | 100.0% | 0.0 cm | 0.0 |
| 60, +-15 ms | after | 78 ms | 3.39 | 138 / 158 (92) | 146 / 174 | 21.0 | 70.6 | 0.18% | 100.0% | 3.4 cm | 0.0 |
| 30, +-15 ms | before | 105 ms | 2.49 | 166 / 191 (93) | 192 / 224 | 39.4 | 81.2 | 0.27% | 99.9% | 0.1 cm | 0.0 |
| 30, +-15 ms | after | 104 ms | 2.40 | 165 / 192 (91) | 193 / 219 | 40.9 | 79.1 | 0.42% | 99.9% | 0.0 cm | 0.0 |

The tick 60 +-15 ms i2m rose by the host's share (15 to 21 ms: in free mode the host tick's phase
against physics is fixed per run and anything up to a step), while the render part fell. Run again
with `TICK_MODE=after_physics`, which holds that phase: before 136 / 150 (93), age 81 ms, delay 3.53,
0.19%; after 130 / 152 (91), age 77 ms, delay 3.44, 0.23%. Fixed against after in the same session
(tick 60, +-30 ms, 3 runs each, interleaved): fixed age 79 ms, i2m 138 / 173 (host share 14.3, down
79.9), 1.43% underruns, 424 steps back a minute; after age 84 ms, i2m 145 / 174 (host share 21.2,
down 76.7), 0.27%, none. So the tradeoff there is about 5 ms of drawn age, and none in the render
part of i2m. Error p99 flips between 0.0 and 3-5 cm per run (it lands on the 1% of frames nearest
the turns): at tick 60 +-15 ms free it was 0.0 in the three before runs and in one of the three
after runs, and 0.0 in all six after_physics runs; agreement within 5 cm was 99.96% before and
99.97% after.

Hitches (2026-09-25, review of the default flip). One 300 ms stall on the receiver raised the
adaptive delay toward its ceiling for 10 to 25 s, and a sender whose timeline moved earlier (a
client's clock snapping forward as the host sees it, a queue draining) was drawn up to 440 ms
further back for as long; fixed was untouched. Since then drained-after-stall arrivals do not count as
late, a burst after a gap counts once, a later timeline re-anchors 3 arrivals after a gap, an earlier
one is detected and caught up, and lateness is measured against the anchor. `NetRenderClock` alone
on simulated arrivals (40 ms, +-5 ms, 60 fps, one run each), worst second after the event and the
time back to within 10 ms of settled (adaptive settles at 100 ms at tick 30, fixed at 150 ms):

| Event, tick 30 | before | after | fixed worst |
|---|---|---|---|
| receiver stalls 300 ms | 283 ms, 25 s | 100 ms, 0 s | 157 ms |
| sender numbering +10 | 540 ms, 25 s | 377 ms (the jump), 2 s | 167 ms |
| latency 140 to 40 ms | 264 ms, 15 s | 161 ms, 1 s | 155 ms |
| client stalls 300 ms, pong snaps it back (host's view) | 289 ms, 25 s | 162 ms, 2 s | 150 ms |
| sender stalls 300 ms, loses 5 ticks | 149 ms, 6 s (52 underrun frames) | 100 ms, 1 s (28) | 151 ms (13) |

Steady links (+-15 and +-30 ms, 2% loss, ticks 30 and 60) gave the same delay and age, within 0.01 tick,
before and after. One run of the tick 60 +-30 ms scenario afterwards (free,
loaded machine, before the last change to how an earlier timeline is detected, which the steady
simulations do not exercise): age 89 ms, delay 4.95, i2m 144 / 159 (30), underruns 0.09%, agree
99.9%, no backward steps. The `run_all` latency steps with everything in (one run each, loaded
machine): tick 60 +-15 ms after_physics on the default clock, i2m 138 / 159 (30), host share 13.8,
step to send 0.7, age 80 ms, delay 3.59, underruns 0.21%, agree 99.9%, no backward steps; the same
link on "fixed" (free tick), i2m 154 / 171, age 89 ms, underruns 0.02%, 263 steps back a minute. A first attempt at that run failed its check (28.7% underruns) because the machine
stalled: every process fell to 27-40 fps for 4 s; the delay went to its ceiling during that and was
still 0.8 ticks high 10 s later, as it falls 0.01 ticks per tick.

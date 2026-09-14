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
client lag 0.175 m mean (expected 0.16 m from 60 ms + 100 ms interpolation delay), spread 2.6 cm,
RTT estimate 130 ms, clocks within 5 ticks.

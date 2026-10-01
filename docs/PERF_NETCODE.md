# Netcode performance: tick after physics, adaptive render clock, NetInput, NetBody

This is the `netcode-perf` branch in one page: what changed, what it measured, how a game adopts
each feature (or opts out of the adaptive render clock, now the default), and how Bonkaboo can move
its own netcode into the addon. `PERF.md` (the "Latency" section) has the full tables and the
method. `docs/concepts.md` ("Clock", "Host-simulated bodies and input") has the design, and
`docs/api.md` every member.

## What changed

Opt-in features (a game that does nothing does not get them):

| Feature | Turn it on with | What it does |
|---|---|---|
| Tick after physics | `roomcode/tick_mode = "after_physics"` | Each network tick goes out within about 1 ms of the physics step it carries, instead of 0 to 1 step later. Needs the physics rate to be a whole multiple of `tick_rate` (60/60, 60/30), otherwise it falls back to "free" with a warning. |
| NetInput | a `NetInput` node under the session | Clients' buttons and axes go to the host on the unreliable snapshot channel. Each packet carries the last 4 states, so a tap inside lost packets still arrives as a press. It sends at once on a change and every 100 ms otherwise. |
| NetBody | a `NetBody` under a RigidBody3D | A body only the host simulates, drawn by clients at the shared render tick. Status bytes (a tint, a flag) change on the drawn frame where the motion does. A quiet body sends only keyframes. Late joiners get a reliable `BODY_SYNC`. |
| Plane encoding | `NetBody.plane`, `NetTransform.plane` | A body locked to a plane sends 12 bytes of state instead of 25 (a NetTransform sends 10 instead of 19). |

Changes to the default path:

- **The adaptive render clock is the default** (`roomcode/interpolation = "adaptive"`, was
  `"fixed"`). One render tick per sending peer, shared by every entity drawn from it. The delay
  follows the measured jitter (floor 1.5 ticks) and backs off after underruns. It never runs
  backwards. At the default tick rate of 30 it drew 23 to 43 ms closer than the fixed 3 ticks on
  every link measured, and it removed the drawn world's backward steps (88 a minute at ±30 ms of
  jitter). The one known tradeoff: at tick 60 with ±30 ms of jitter it draws about 5 ms further back
  than fixed (13 ms before the staleness cover below), in exchange for no backward steps (fixed steps
  back about 7 times a second there, with 1.4% underruns). On quieter links adaptive runs closer to
  the newest snapshot, so a few more frames are drawn past it (underruns 0.1 to 0.6% against 0.0 to
  0.05%, still under 1%). The delay starts at 3 ticks and settles over the first seconds of a
  session. `roomcode/interpolation_delay_ticks` (default 3) is now where each peer's clock starts,
  and the delay for an entity whose peer's clock has no snapshot yet; under "fixed" it is still the
  delay itself, so a game that tuned it to hold a constant delay should also set "fixed". A
  `NetTransform` with `interpolation_delay_ticks >= 0` keeps its own fixed delay.
  To opt out, set `roomcode/interpolation = "fixed"` (see "Adopting each feature").
- **The adaptive delay covers staleness when that is smaller** (`NetRenderClock.staleness`). A frame
  only runs past the data when nothing at or after its tick has arrived. When jitter spans several
  ticks, packets overtake each other and a later snapshot is usually in before a late one, so
  "1 tick + the 98th percentile of lateness" covered more than needed. The clock also measures how
  old the newest snapshot gets for all but 1% of the time and builds the delay on the smaller of
  the two. At tick 60 with ±30 ms this took 7 ms off the drawn age (93 to 86 ms, i2m 158 to 152)
  with underruns at 0.2% and no backward steps; the tick 60 and tick 30 ±15 ms rows did not get
  worse (table below). Cost: a second sort of up to 4 s of arrivals every 15 frames.
- **Hitches no longer teach the adaptive delay** (review of the default flip). One 300 ms stall used
  to raise the delay toward its 8-tick ceiling for 10 to 25 s, and a sender whose clock snapped
  forward (every joiner, as the host sees it) was drawn up to 440 ms further back for as long.
  Packets drained after a local frame stall (NetSession passes `stalled`) no longer count as late;
  after a gap in arrivals a burst counts once; a timeline that moved later re-anchors after 3 arrivals
  past a gap instead of 0.5 s; one that moved earlier (a clock snap, a queue draining) is detected,
  its older arrivals are forgotten and the anchor catches up at 0.25 ticks per tick. Lateness is
  measured against the anchor. The bias hold doubles only when a decay brought underruns back and
  halves after a quiet hold, so a deep spike every minute no longer ratchets the bias. Recovery now
  takes 1 to 2 s in every case simulated (table below); the steady-state delay moved by 0.01 tick at most.
- **Snapshots read rigid bodies from the physics server** (`NetEntity.rigid_state`). A live body's
  node shows the step before until the next physics frame starts, so every host-simulated prop used
  to go out a step late. This change is measured and strictly better (i2m 165 to 146 ms in the default
  "free" mode, table below). A frozen body, and any body when physics runs on its own thread, is still
  read from its node. Cost: 0.10 ms per tick for 200 moving bodies, against 0.07 ms from nodes.
- **NetProp puts the state carried by an event into its buffer at the event's tick**, not at this
  peer's clock. The local clock runs a one-way trip ahead of the stream, so the old placement made
  the proxy's arrival clock jump forward and then back. This is a bug fix.
- **`roomcode/tick_in_physics = true`** now selects "after_physics", with a deprecation warning.
  The old mode ticked at the start of the next physics frame, which added about 10 ms.
- **The lag simulator** sends packets that have no delay to add at once. This affects the test
  harness only.

Everything else keeps its behaviour: the free clock, `NetTransform` without a plane, and
`NetSnapshotBuffer.push` (its new `replace` argument defaults to false). The sample game's project
settings did not change, so it now draws with the adaptive clock. `sample/bodies` sets the tick mode
from its own code.

**Wire:** `NetSchema.PROTOCOL_VERSION` is now 7. The additions are the `INPUT` packet (41),
`BODY_SYNC` (37), `Kind.BODY` and the 2D states. The latency features did not change the wire. Every
peer must run the same addon version, and a 6 and a 7 are refused at HELLO.

## Numbers

All runs use localhost ENet, the lag simulator, and a machine shared with another workflow's Godot
jobs (load average 10 to 15). Runs were interleaved.

- **i2m:** from an input change to the driver's own drawn prop turning.
- **p2p:** one client's movement as another client sees it.
- **Host share:** from the request arriving to the first snapshot that carries the new motion.
- **Step→send:** from the physics frame that applied the input to the snapshot leaving.

### Tick mode

Tick 60, fixed delay of 3 ticks, ±15 ms jitter, 2% loss both ways, pooled over 4 runs per row
(about 120 samples). All times in ms.

| LAG 40 ms one way | i2m median / p95 | p2p median | host share | step→send (p95) |
|---|---|---|---|---|
| free, before | 165 / 194 | 166 | 34.6 | 21.3 (41.6) |
| tick_in_physics, before | 160 / 179 | 186 | 28.0 | 13.9 (20.8) |
| free, after (server read) | 146 / 172 | 167 | 19.4 | 6.3 (14.0) |
| **after_physics** | **144 / 171** | **159** | **13.9** | **0.7 (1.2)** |

| LAG 75 ms one way | i2m median / p95 | p2p median | host share | step→send (p95) |
|---|---|---|---|---|
| free, before | 247 / 275 | 235 | 41.0 | 27.7 (48.7) |
| tick_in_physics, before | 229 / 243 | 255 | 27.7 | 13.8 (20.7) |
| free, after | 220 / 241 | 235 | 14.3 | 0.9 (7.9) |
| **after_physics** | **216 / 235** | **234** | **14.2** | **0.7 (1.2)** |

In "free" mode, step→send depends on a phase that changes from run to run (0.9 to 6.3 ms here).
"after_physics" held 0.7 ms in every run. The old `tick_in_physics` also made p2p worse, because
each client's upload left a step late.

### Render clock, fixed (3 ticks) vs adaptive

LAG 40, 2% loss, free tick mode, 3 runs each. **Age** is how far the drawn prop trails the host's
newest tick. **Steps back** counts how often the drawn world jumped backwards in time.

| Tick, jitter | Age (ms), fixed / adaptive | i2m (ms), fixed / adaptive | Underruns, fixed / adaptive | Steps back per min, fixed / adaptive |
|---|---|---|---|---|
| 60, ±0 ms | 93 / **70** | 154 / **130** | 0.00% / 0.32% | 0 / 0 |
| 60, ±15 ms | 92 / **79** | 149 / **138** | 0.05% / 0.14% | 251 / **0** |
| 60, ±30 ms | **81** / 94 | **145** / 158 | 1.32% / **0.06%** | 430 / **0** |
| 30, ±0 ms | 144 / **101** | 206 / **165** | 0.00% / 0.60% | 0 / 0 |
| 30, ±15 ms | 143 / **107** | 206 / **166** | 0.02% / 0.36% | 0 / 0 |
| 30, ±30 ms | 141 / **118** | 201 / **186** | 0.02% / 0.27% | 88 / **0** |

Agreement within 5 cm stayed at 99.5% or better in every row. Adaptive draws closer (23 to 43 ms less
age) in every case at the default tick rate of 30, at the cost of a few more underruns (under 1%;
fixed also agreed slightly better at ±30 ms, 99.8% against 99.6%). At tick 60 with ±30 ms jitter it
drew 13 ms further back than fixed. Fixed
gets there by running ahead on early packets, and pays with 1.3% underruns and about 7 backward
steps a second. Adaptive is the default anyway: no backward steps at every tick rate, and a closer
picture everywhere else. The staleness cover (next table) cut that 13 ms to about 5.

### Render clock, staleness cover

Adaptive before (`15cf4b0`) and after, interleaved run by run, 3 runs each, LAG 40, 2% loss, free
tick mode, measured on a loaded machine (other Godot projects running). The i2m column includes the host's share, which in free mode depends on the phase of the
host's tick against physics per run (up to a step); the tick 60 ±15 ms row was run again with
`after_physics`, which removes that.

| Tick, jitter | Age (ms), before / after | Delay (ticks) | i2m (ms), before / after | Underruns | Steps back per min |
|---|---|---|---|---|---|
| 60, ±30 ms | 93 / **86** | 5.10 / 4.74 | 158 / **152** | 0.02% / 0.19% | 0 / 0 |
| 60, ±15 ms | 78 / 78 | 3.44 / 3.39 | 133 / 138 (host share 15 / 21) | 0.13% / 0.18% | 0 / 0 |
| 60, ±15 ms, after_physics | 81 / **77** | 3.53 / 3.44 | 136 / **130** | 0.19% / 0.23% | 0 / 0 |
| 30, ±15 ms | 105 / 104 | 2.49 / 2.40 | 166 / 165 | 0.27% / 0.42% | 0 / 0 |

Against fixed in the same session (tick 60, ±30 ms, 3 runs each, interleaved): fixed 79 ms age,
1.43% underruns, 424 steps back a minute; adaptive 84 ms, 0.27%, none. A game at tick 60 on very
jittery links that prefers those 5 ms can set "fixed".

With both features on (tick 60, LAG 40, ±15 ms, 2% loss, after_physics and the default adaptive
clock before the staleness cover), the `run_all` latency scenario measured i2m 129 / 133 ms, host
share 12.9 ms, step→send 1.0 ms, 0.16% underruns and no backward steps (one run, `PERF.md`), against
165 ms before either feature.

After the hitch fixes (next section), one run of the target row (tick 60, ±30 ms, free, loaded
machine): age 89 ms, delay 4.95 ticks, i2m 144 / 159 ms, 0.09% underruns, 99.9% agreement, no
backward steps; the three pooled staleness-cover runs above had 86 ms, 4.74, 152 / 179, 0.19%. The
final `run_all` latency step (tick 60, ±15 ms, after_physics): i2m 138 / 159 ms, age 80 ms, delay
3.59 ticks, 0.21% underruns, no backward steps (one run; `PERF.md` has both).

### Render clock, hitches

`NetRenderClock` alone, fed simulated arrivals (40 ms one way, ±5 ms, a frame every 1/60 s; the
review's scratch simulation, one run per row, no machine noise). Settled drawn age, the worst second
after the event, and the seconds until the age is back within 10 ms of settled:

| Event (tick 30) | Before the fix: worst / back after | After: worst / back after | Fixed: worst |
|---|---|---|---|
| Receiver stalls 300 ms (a load, a shader compile) | 283 ms / 25 s | 100 ms (none) / 0 s | 157 ms |
| Sender's numbering jumps +10 (a client's clock snap, the host's view) | 540 ms / 25 s | 377 ms (the jump itself) / 2 s | 167 ms |
| Latency 140 → 40 ms (a queue drains) | 264 ms / 15 s | 161 ms / 1 s | 155 ms |
| Client stalls 300 ms, its pong snaps it back 100 ms later (the host's view) | 289 ms / 25 s | 162 ms / 2 s | 150 ms |
| Sender stalls 300 ms, catches up 4 ticks, loses the rest (clients during a host's level change) | 149 ms / 6 s, 52 underrun frames | 100 ms / 1 s, 28 frames | 151 ms, 13 frames |

Settled: adaptive 100 ms, fixed 150 ms. Tick 60 shows the same pattern (receiver stall 183 → 75 ms
worst, 15 s → none; numbering jump 300 → 180 ms, 15 → 1 s). The render tick never ran backwards in
any row. The rest after a moved timeline is inherent: the render already drew past the lost ticks and
holds until the stream catches up (fixed steps back instead). `test_render_clock.gd` has one case per
row.

### Bodies and the plane encoding

One run each: tick 30, after_physics, adaptive, 40 ms one way, ±10 ms jitter, 2% upload loss,
3 players.

| | compact (plane XY) | 3D state |
|---|---|---|
| State bytes | 12 | 25 |
| Bytes per body entry, including the 4-byte header and status | 16.7 | 29.8 |
| Guest download per body entry, everything included | 18.0 B | 30.2 B |
| Client frames within 2 cm of the host at the drawn tick | 99.96% (p99 0.54 cm) | 99.89% |
| Late joiner's first frame of each body, worst | 0.34 cm | 0.35 cm |

In the worst case, the 2D encoding rounds position by 0.71 cm and angle by 0.003°. Guest upload,
input included, is about 0.12 kB/s. In the in-process test with 25% upload loss, 30 of 30
one-frame taps arrived, 9 of them recovered from the packet history.

## Adopting each feature

**Tick after physics.** Set the project setting, or set it in code before `host()` / `join()`:

```gdscript
Roomcode.time.tick_mode = NetTime.AFTER_PHYSICS   # or roomcode/tick_mode = "after_physics"
```

Keep `physics/common/physics_ticks_per_second` a whole multiple of `roomcode/tick_rate`. Custom
entities that write a `RigidBody3D` in `write_snapshot` should read `NetEntity.rigid_state(rb)`
rather than the node.

**Adaptive render clock.** On by default: nothing to set. NetProp, NetPlayer, NetTransform and
NetBody follow it automatically. A custom entity samples with `sample_drawn()` and reads
`drawn_tick`. Effects that are not entities, such as a trail or a particle burst timed to a host
tick, use `Roomcode.render_tick(from_peer)`, which returns the same value for every caller in a
frame. `roomcode/interpolation_delay_ticks` sets the starting delay. A `NetTransform` with
`interpolation_delay_ticks >= 0` keeps its own fixed delay.

To opt out (the old fixed delay of `interpolation_delay_ticks` behind each buffer's arrival clock),
set the project setting, or set it in code before hosting or joining:

```gdscript
Roomcode.interpolation = NetRenderClock.FIXED  # or roomcode/interpolation = "fixed"
```

Consider it only at tick 60 on links with about ±30 ms of jitter or more, where fixed draws about
5 ms closer at the cost of the drawn world stepping back several times a second.

**NetInput.** Add exactly one per session and list the actions (bit i is `actions[i]`). Every peer
must use the same `bit_count` and `axis_actions`:

```gdscript
var input := NetInput.new()
input.actions = [&"left", &"right", &"jump"]
input.axis_actions = [&"move_left", &"move_right"]   # optional: one signed byte per pair
add_child(input)
# Host, in _physics_process (NetInput refreshed at priority -50):
if input.held(peer, 0): push_left(peer)
if input.consume_press(peer, 2): jump(peer)
var x := input.axis(peer, 0)
```

Bots call `set_bits`, `set_axes` or `set_input` under ids that no peer has. `extra_delay_ms` delays
every change on the host, for blind A/B tests.

**NetBody.** Add it as a child of a RigidBody3D that only the host moves, or point `rigid_path` at
the body. For a side view, set `plane = NetPlane.XY` to get 12-byte states. For status bytes, give
the body script these three methods:

```gdscript
func write_status(w: NetPacketWriter) -> void: w.put_u8(slot)        # host
func read_status(r: NetPacketReader) -> Variant: return r.get_u8()  # clients
func apply_status(s: Variant) -> void: slot = int(s)                # clients, at the drawn tick
```

Use NetBody with `tick_mode` "after_physics" and the default adaptive interpolation (see
`sample/bodies/`). Keep
NetProp for props that players grab and throw.

## Bonkaboo migration

Bonkaboo carries a copy of the addon in `addons/roomcode`. Replace that copy with this branch. It is
protocol 7, so every build in a room has to update together. Bonkaboo's own packet (`PKT_INPUT`
= 100) and entity kind (`Kind.PROP`) do not collide with the new ids.

| Bonkaboo file | Replaced by | Notes |
|---|---|---|
| `game/net/tick_lock.gd` (TickLock) | `roomcode/tick_mode = "after_physics"` | Delete the node. `NetTime.in_physics_mode()` still exists and now means after_physics. |
| `game/net/render_clock.gd` (RenderClock) | The default `roomcode/interpolation = "adaptive"`, `Roomcode.render_tick()`, `NetEntity.sample_drawn()` | The same algorithm and constants. Set `roomcode/interpolation_delay_ticks = 2` to keep RenderClock's starting delay of 2. The HUD shows delay and underruns from `Roomcode.render_clock(1)`. |
| `game/net/host_body.gd` (HostBody) | `NetBody` | Its physics-frame ring and `frame_for_tick` are no longer needed, because `rigid_state` reads the latest step. `write_status` / `read_status` / `apply_status` keep their names. Renamed members: `render_tick` is now `drawn_tick`, `render_mode` is `drawn_mode`, `render_velocity` is `drawn_velocity`, and `sent_pos` / `sent_lin` are `sent_state[0]` / `sent_state[2]`. `has_pose()` becomes `drawn_tick >= 0`. Set `plane = NetPlane.XY` to cut ball states to 12 bytes; the balls must turn only about Z from their scene rotation. `rest_when_still` has no equivalent, because NetBody always goes quiet after `REST_TICKS`. Late joiners get `BODY_SYNC`. |
| `game/net/input_link.gd` (InputLink) | `NetInput` | Set `actions` in `Proto.IN_*` bit order, `bit_count = 8`, and keep `history = 4`. Renamed signals: `local_bits_changed` is `local_changed` and `bits_changed` is `input_changed`. Renamed method: `sample_local()` is `sample_bits()`. `bits`, `held`, `consume_press`, `set_bits`, `override_bits`, `enabled` and `extra_delay_ms` keep their names. `harness/ab_delay.gd` can drive `NetInput.extra_delay_ms` directly. `Proto.PKT_INPUT` can be retired. |

Not replaced: `host_events.gd`, `host_away.gd`, the transports, `web_page.gd` and telemetry. Those
are game-level code.

## Review pass (this commit)

- **NetInput:** the host drops `INPUT` from ids the session does not list. It also forgets packet
  senders that leave before `peer_left` can fire, such as a peer that sent input while still joining
  and then dropped, so no ghost peer stays in `known_peers()`. Bots never send packets and are never
  pruned.
- **NetBody:** when a session ends, it clears its buffer, status ring and host rest tracking. A body
  that outlives a session would otherwise keep the old host's ticks and drop the new host's lower
  ones. A body whose scene is being despawned sends no `BODY_SYNC` to a joiner in the same frame.
- **Defaults:** checked against `main`. The default-path changes are the ones listed under "Changes
  to the default path" at the top (the adaptive render clock became the default after this pass).
  `PROTOCOL_VERSION` 6 to 7 is correct for the wire additions.

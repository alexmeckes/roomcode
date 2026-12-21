# roomcode — notes for agents and humans working in this repo

Godot 4.7 co-op networking addon (pure GDScript) + a Cloudflare signaling Worker + a sample game
that doubles as the test harness. Read this, then `docs/concepts.md` (design) and `docs/api.md`
(every public member, generated). `README.md` is the user-facing front page.

## Map

- `addons/roomcode/` the product. Entities are child nodes: `NetProp` under a RigidBody3D, `NetPlayer`
  + `NetGrabber` + `NetAnimation` under a CharacterBody3D, `NetState` under anything, `NetTransform`
  under a Node3D, `NetBody` under a host-simulated RigidBody3D. `NetInput` (one per session, not an
  entity) carries clients' buttons to the host. `net.gd` is the `Roomcode` autoload (a `NetSession`).
  - `core/` `NetSession` split into layers under `core/session/` (base: state, lifecycle, raw
    channel, peers, identity, kick, named events, ping → levels → entities and spawn → snapshots;
    `net_session.gd` is the top and registers handlers), `NetTime` (30 Hz tick; `tick_mode`
    "free" or "after_physics"), `NetRegistry`
    (16-bit ids, static signature), packet writer/reader, `NetSchema` (wire constants: bump
    `PROTOCOL_VERSION` when the wire changes), `NetState`, `NetOptions`.
  - `transport/` `NetTransport` adapter; ENet, WebRTC (+ `NetSignalingClient`), Steam, lag simulator.
  - `replication/` snapshot buffer, `NetTransform`, `NetRenderClock` (the adaptive render delay the
    session keeps per sending peer), `NetPlane` (2D state for plane-locked bodies). `physics/` prop
    state machine, grabber, `NetBody`. `input/` `NetInput`.
  - `player/` player, animation, spectator. `voice/` TwoVoIP voice. `ui/` HUD and lobby panel.
- `sample/` warehouse level, first-person player, HUD, `main.gd` (the game: menu, hosting,
  spawning, scoreboard, lobby). `sample/harness/harness.gd` is the first child of Main and fills
  `Main.opts` from the command line or the URL query (netcode settings too: `--tick-rate`,
  `--tick-mode`, `--interpolation`, `--delay-ticks`), adds `bot.gd` (scripted players for the
  scenarios; `--bot=latency` runs `latency_probe.gd`, the input-to-motion probe behind
  `scenario_latency.sh` / `analyze_latency.py`) and runs timed kicks/leaves, and a frozen loop
  (`--freeze-at`). `--public`, `--quick`, `--avoid`, `--follow`, `--from` and `--regroup` drive public
  tables from `main.gd`; `scenario_quick.sh` / `compare_logs.py quick` run five players through a table,
  a move and a frozen host. `sample/minimal/` is the 60-line integration to copy from.
  `sample/bodies/` is NetInput + NetBody (side view, pushers and balls); `--bot` adds `bodies_bot.gd`,
  the player and logger behind `scenario_bodies.sh` / `compare_bodies.py`.
- `infra/signaling/` the Worker (`src/index.ts`, `src/room.ts`, `src/limiter.ts`; `src/directory.ts`
  the listed tables of Quick Play, one Durable Object per app key, memory only; `src/addr.ts` the
  address key, an IPv6 address by its /64; `src/turn.ts` which app keys get relay), its Node tests (`test/signaling.test.mjs`,
  `test/quick.test.mjs`), `setup_turn.sh`, `test/ice_check.mjs`. `wrangler.jsonc` is the hosted
  Worker at `https://signal.roomcode.dev`; `wrangler.selfhost.jsonc` is what anybody else deploys.
- `test/` unit (`test/unit/test_*.gd`, runner `test/run_tests.gd`), in-process integration
  (`test/integration/*.gd`), multi-process scenarios (`test/integration/scenario_*.sh` + bots +
  `compare_logs.py`), `test/run_all.sh` for everything, `test/bench/` the sizing benchmark.
- `PRICING.md` the business model: MIT addon, open self-hostable Worker, hosted Cloud metered
  in session-hours (a room with two or more peers). The Worker meters per app key (`/create?app=`,
  `GET /usage?app=`); no allowance is enforced yet, but only the keys in `TURN_APPS` get relay.
- `tools/` `fetch_extensions.sh` (webrtc-native, TwoVoIP, GodotSteam into `addons/`, git-ignored),
  `gen_api_docs.py` (regenerate `docs/api.md` after editing doc comments).

## Run things

```sh
godot --headless --path . --editor --quit      # once after adding/renaming classes: builds the class cache
godot --headless --path . -s test/run_tests.gd # unit
test/run_all.sh                                # everything, with a table (about 6 minutes)
test/integration/scenario_grab_throw.sh        # one scenario; LAG/LOSS/JITTER env vars
PORT=47100 test/run_all.sh                     # every ENet socket (scenarios, in-process and unit tests) is PORT + a fixed offset (default 47000)
cd infra/signaling && node test/signaling.test.mjs && npx wrangler deploy
cd infra/signaling && node test/quick.test.mjs # Quick Play in the Worker (its own wrangler dev on 8797; signaling.test.mjs uses 8799, scenario_quick.sh 8790, scenario_signaldrop.sh 8793)
godot --headless --path . --export-release Web build/web/index.html && node tools/serve_web.mjs   # browser build (docs/web-demo.md)
```

macOS has no `timeout`; scripts use `perl -e 'alarm shift; exec @ARGV' SECS cmd`. CI
(`.github/workflows/ci.yml`) runs all of it on Linux on every push; `remote-peer.yml` is a
second machine for `scenario_crossnet.sh`.

## Invariants (things that break silently if you forget)

1. **Static entity ids are `_ready` order.** Every peer must add the same `NetEntity` nodes in the
   same order. Adding one to a level before the props shifts every id. The session hashes the
   static set and reports a mismatch in the handshake, and the harness addresses props by id.
2. **The session must be reachable**: an ancestor `NetSession`, or the autoload named `Roomcode`.
3. **Set `Roomcode.level_root`** (where spawns go) and, if you use `Roomcode.levels`, `Roomcode.level_container`.
4. **Spawnable scenes need a `NetEntity` as a direct child of the root**; `spawn()` sends the
   index into `Roomcode.spawnable_scenes`, so keep that list identical on every peer.
5. **Never reference optional-extension classes statically** (`SteamMultiplayerPeer`,
   `TwovoipOpusEncoder`, `WebRTCLibPeerConnection`): use `ClassDB.class_exists` /
   `ClassDB.instantiate` and dynamic calls, or the addon fails to parse without them.
6. **Wire changes bump `NetSchema.PROTOCOL_VERSION`**; mismatched peers are disconnected at HELLO.
7. **Channels**: 0 Godot RPC, 1 snapshots (unreliable), 2 events (reliable), 3 voice (unreliable).
   Never `UNRELIABLE_ORDERED`. Host events carry a tick and fence the unreliable stream.
8. **Unit tests end with `done()`**; a test that aborts never reaches it and is reported.
9. **Bot logs**: rows with `"pos"` are samples, rows with `"event"` are events; scenario parsers
   must select by `"pos"`, not `"t"`.
10. **ENet**: `create_server(port, max, 0)` (Godot passes channels into the bandwidth slot);
    tune peers only after the handshake (`on_peer_connected` / `on_connected`).
11. **A live RigidBody3D's node is a physics step old outside physics frames** (the engine copies step
    results in at the start of the next one). Snapshot writers read `NetEntity.rigid_state(rb)`, and
    proxies sample through `sample_drawn()` / `render_tick()` so every entity drawn from one peer shows
    the same tick (the default `roomcode/interpolation = "adaptive"` shares it; "fixed" opts out).
12. **A Worker frame followed by a close may be lost on desktop.** Anything a client needs at close time
    also goes in the close reason.

## Conventions

- GDScript with explicit types; `:=` only when the right side has a static type (untyped RHS
  gives "Cannot infer the type"). Helper funcs go at the end of the file, never mid-function.
- Doc comments are `##` above the member; `tools/gen_api_docs.py` turns them into `docs/api.md`.
- Errors the user can fix get a `push_error` with the fix in the message; misuse that is harmless
  gets `push_warning`.
- Every feature ships with a headless check: a unit test, an in-process integration test, or a
  scenario with a bot routine and a comparison, wired into CI.
- Commits are small and end with the Co-Authored-By trailer already in the history.

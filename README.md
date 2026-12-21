# roomcode

Steam-first and WebRTC co-op networking for Godot 4.7+, built for "friendslop" games: 2–8 friends,
a host-authoritative world, grabbable and throwable physics props that feel right, proximity voice.
Pure GDScript. No binaries of its own.

**Status (2026-09-14, day 2):** three transports behind one adapter (ENet with a lag simulator,
WebRTC with a deployed Cloudflare signaling Worker, room codes and TURN, Steam lobbies with invites
via GodotSteam), the tick and snapshot layers with a per-peer priority accumulator,
client-authoritative players that push props, the full prop state machine including two-player
co-carry of heavy props, replicated game state (`NetState`) and named events next to Godot's `@rpc`,
animation sync, a kill plane, death and spectating, a lobby panel with ready flags and kick, reconnect
with per-identity persistence, runtime level changes with a ready barrier, proximity voice with a
radio channel (TwoVoIP), and a playable sample. Every piece except Steam is verified by headless
multi-process scenarios that also run in CI, and the WebRTC path has been exercised across real
networks. The Steam transport is written but untested end to end: it needs two Steam accounts on two
machines, and the Steam client on the build machine kept exiting during development.

## License and pricing

The addon and the signaling Worker are MIT (see `LICENSE`). The hosted signaling and relay at
`signal.roomcode.dev` will have a free tier of 1,000 session-hours a month and usage pricing
above it; `PRICING.md` has the numbers, the comparison, and the promise that the free version
is the whole addon.

## Run the sample

Open the project in Godot 4.7 and press Play, or from a shell:

```bash
godot --path . -- --host --lag=100 --loss=0.05
godot --path . -- --join --lag=100 --loss=0.05
```

`--lag` is one-way simulated latency in ms, `--loss` a 0..1 drop probability on unreliable packets,
`--jitter` in ms, `--props=N` sets the box count (200 for a stress test). Controls: WASD, mouse, Space,
Shift sprint, E grab/drop, left click throw, V push-to-talk (with `--ptt`), R radio, Esc mouse.
Dark red boxes are heavy: two players can carry one together.

In the editor, Debug → Customize Run Instances → set 2–4 instances and give one the feature tag
`host` and the rest `client`.

### Steam

Needs GodotSteam (`tools/fetch_extensions.sh godotsteam`), a running Steam client, and
`steam_appid.txt` (480 is Valve's development sandbox). Host with `--transport=steam`; the HUD shows the
lobby id, Shift+Tab opens the overlay to invite, and a friend accepting the invite launches or joins
automatically (`+connect_lobby`, `join_requested`). Two accounts on two machines are needed to test it.

### WebRTC with room codes

Needs the webrtc-native extension (`tools/fetch_extensions.sh webrtc`) and a signaling Worker. This
project's Worker is deployed at `wss://signal.roomcode.dev` and is the default
(`roomcode/signal_url` in project settings), so Host → WebRTC in the menu just works and prints a code.
To run the Worker locally instead:

```bash
cd infra/signaling && npm install && npx wrangler dev --port 8787
```

```bash
godot --path . -- --host --transport=webrtc --signal=ws://127.0.0.1:8787
godot --path . -- --join --transport=webrtc --signal=ws://127.0.0.1:8787 --code=ABC123
SIGNAL_URL=wss://signal.roomcode.dev test/integration/scenario_webrtc.sh   # scenario via the live Worker
SIGNAL_BASE=wss://signal.roomcode.dev node infra/signaling/test/signaling.test.mjs
```

The host prints `room code: ABC123` and shows it in the HUD. The menu has the same options.
To deploy your own: `npx wrangler login`, `npx wrangler deploy -c wrangler.selfhost.jsonc`, then `./setup_turn.sh` in
`infra/signaling` to store a Cloudflare Realtime TURN key as Worker secrets so relayed connections
work behind hard NATs (the hosted Worker has one, for the app keys in its `TURN_APPS`). Without the key the Worker hands out STUN
only; `node test/ice_check.mjs` shows which it is currently serving. `--ice=relay` (or `ICE=relay`
for the scenarios) exchanges only TURN candidates, forcing every packet through the relay.
`test/integration/scenario_crossnet.sh` runs the grab/throw check against a GitHub Actions runner
on another network via the `remote-peer` workflow (needs `gh auth login`).

## Use it in your game

`docs/getting-started.md` takes a fresh project to playing with a friend, by room code and by
Steam. `sample/minimal/minimal.gd` is the whole integration in about 60 lines: a level, one player
scene, host or join. `docs/api.md` lists every public member; `AGENTS.md` is the map and the
invariants for anyone (or any agent) working in the repo. `docs/web-demo.md` exports the sample to
a browser, where it joins the same WebRTC rooms as desktop builds.

1. Copy `addons/roomcode` into your project and enable the plugin. That adds the `Roomcode` autoload
   and the `roomcode/*` project settings.
2. Put a `NetProp` child under any `RigidBody3D` you want grabbable.
3. Put `NetPlayer` and `NetGrabber` children under your `CharacterBody3D` player scene and list
   the scene in `Roomcode.spawnable_scenes`.
4. Host or join:

```gdscript
Roomcode.level_root = $Level
Roomcode.spawnable_scenes = [preload("res://player.tscn")]
Roomcode.peer_joined.connect(func(id): if Roomcode.is_host: Roomcode.spawn(0, id, spawn_point(id)))
Roomcode.host(NetENetTransport.new(), {"port": 47000})      # or Roomcode.join(NetENetTransport.new(), {"address": ip})
```

`NetTransform` under any `Node3D` replicates host-driven movement (doors, platforms). Godot's own
`@rpc` keeps working alongside. For physics only the host runs (balls players push, boulders),
put `NetBody` under the `RigidBody3D` and read clients' buttons on the host from `NetInput`;
`sample/bodies/` is a side-view example whose bodies travel in 12 bytes each.

Remote things are drawn slightly in the past so their motion stays smooth. By default
(`roomcode/interpolation = "adaptive"`) that delay follows each link's measured jitter, is shared by
everything drawn from one peer, and never runs backwards. `"fixed"` opts out: a constant
`roomcode/interpolation_delay_ticks` (3) behind each object's own arrival clock. At the default tick
rate of 30, adaptive drew 23 to 43 ms closer on every link measured. The one known tradeoff: at tick
60 with ±30 ms of jitter it draws about 5 ms further back than fixed, in exchange for no backward
steps (fixed steps back about 7 times a second there). `PERF.md` has the numbers.

5. Game state: a `NetState` child under any node holds replicated key/values. The host (or the
   owner, with `owner_authority`) calls `set_value`; everyone gets `changed(key, value, old)`; other
   peers' `set_value` becomes a request the host's `validate` callback can refuse. List parent
   properties in `sync_properties` to mirror them with no code. `Roomcode.send_event("name", [args])` and
   `Roomcode.on_event("name", callable)` are fire-and-forget named events with any arguments; the
   host's `Roomcode.relay_filter` can refuse to pass on client events (host-only effects).
6. Players: `NetAnimation` next to `NetPlayer` replicates an `AnimationPlayer` (current animation,
   playing, speed) and listed `AnimationTree` parameters inside the player snapshot;
   `trigger("throw")` fires one-shots everywhere. `NetPlayer.kill()` / `respawn()` stream an alive
   flag; a `NetSpectator` node follows living players while you are dead. Anything that leaves
   `roomcode/world_bound` comes back: players to their spawn point, props to their starting pose.
7. Lobby: `NetLobby` (a panel) and `NetHud` (an overlay) work with any scene. `Roomcode.set_ready`,
   `Roomcode.kick(id)`, `Roomcode.peers` and `peers_changed` are the data behind them.
8. Reconnect: each player carries a 16-byte identity (`Roomcode.load_identity()` persists it across
   crashes). When it comes back the host emits `peer_rejoined(id, previous_id)`, and whatever the
   game stored in `Roomcode.persist(id)` (score, slot, loadout) is still there.
9. Public tables: `Roomcode.host(NetWebRTCTransport.new(), {"public": "mygame"})` lists a table, and
   `Roomcode.join(NetWebRTCTransport.new(), {"quick": ["mygame"]})` seats a stranger at the best one with
   no room code. The Worker lists and ranks the tables, relays every guest through TURN and turns away
   searchers when a host's game froze; `docs/concepts.md` has the rest ("Public tables and Quick Play").

## Tests

```bash
godot --headless --path . --editor --quit          # once: builds the class cache
godot --headless --path . -s test/run_tests.gd     # unit tests (packets, buffers, real ENet sockets)
test/run_integration.sh                            # two sessions in one process
test/integration/scenario_grab_throw.sh            # two processes: grab, carry, throw under lag
test/integration/scenario_contest.sh               # three processes: denied grab, late join, holder crash
test/integration/scenario_webrtc.sh                # real WebRTC on localhost via local wrangler
test/integration/scenario_cohold.sh                # two clients carry one heavy box together
test/integration/scenario_levelchange.sh           # host swaps the level mid-session
test/integration/scenario_voice.sh                 # synthetic speech relayed host -> second client
test/integration/scenario_stress.sh                # 200 boxes, two players shoving through them
test/integration/scenario_hazard.sh                # throw into a pit, fall out, die, spectate, respawn
test/integration/scenario_rejoin.sh                # @rpc chat, scored events, leave, rejoin with score and slot
test/integration/scenario_hostquit.sh              # host kicks one client, then leaves (TRANSPORT=webrtc too)
test/integration/scenario_signaldrop.sh            # signaling connections cut mid-game: the game and the code survive (local Worker)
test/integration/plugin_install.sh                 # a blank project: enabling the plugin is the whole install
test/integration/scenario_latency.sh               # input to drawn motion (i2m), the host's share, underruns
test/integration/scenario_bodies.sh                # NetInput + NetBody: agreement, late join, bytes per guest
test/integration/scenario_quick.sh                 # public tables: five players, a move, a frozen host (local Worker)
test/integration/scenario_crossnet.sh              # a GitHub Actions runner joins from another network
test/run_all.sh                                    # all of the above with a pass/fail table
node infra/signaling/test/signaling.test.mjs       # the Worker alone (SIGNAL_BASE=wss://... for the live one)
node infra/signaling/test/quick.test.mjs           # the Worker's Quick Play (starts its own wrangler dev)
```

`LAG`, `LOSS` and `JITTER` environment variables parameterise the scenarios. The benchmark that
sized the design is `test/bench/netcode_hotpath_bench.gd`.

## Layout

- `addons/roomcode/core` session in four layers under `core/session/` (lifecycle and peers, levels, entities and spawn, snapshots), tick clock, registry, packet writer/reader, wire schema, `NetState`, `NetOptions`
- `addons/roomcode/transport` transport interface, ENet, WebRTC + signaling client, Steam, lag simulator (`MultiplayerPeerExtension`)
- `addons/roomcode/voice` `NetVoice`: TwoVoIP Opus capture, proximity playback per talker, radio bus
- `infra/signaling` Cloudflare Worker: one Durable Object per room, the `Directory` of listed tables for Quick Play, TURN credential minting, room cap, flood guard, per-IP rate limit
- `addons/roomcode/replication` snapshot buffer, `NetTransform`, `NetRenderClock` (adaptive render delay), `NetPlane` (2D states)
- `addons/roomcode/physics` `NetProp` state machine (rest, simulating, held, released, co-held), `NetGrabber`, `NetBody` (host-simulated bodies, status bytes)
- `addons/roomcode/input` `NetInput`: clients' buttons and axes to the host, with loss-proof press edges
- `addons/roomcode/player` `NetPlayer` (alive flag, kill plane), `NetAnimation`, `NetSpectator`
- `addons/roomcode/ui` `NetHud` overlay, `NetLobby` panel
- `sample/` warehouse level, first-person player, HUD, `minimal/` (the 60-line integration), `bodies/` (NetInput + NetBody), `harness/` (CLI and URL options, bots, timed actions for the tests)
- `test/` unit, integration, bench

See `docs/concepts.md` for how it works and `godot-multiplayer-research.md` for why.

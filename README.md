# netkit

Steam-first and WebRTC co-op networking for Godot 4.7+, built for "friendslop" games: 2–8 friends,
a host-authoritative world, grabbable and throwable physics props that feel right, proximity voice.
Pure GDScript. No binaries of its own.

**Status: week-2 prop-feel spike, built overnight on 2026-09-14.** ENet transport with a lag
simulator, the tick and snapshot layers, client-authoritative players, the prop state machine, and a
playable sample. Steam, WebRTC over Cloudflare, and voice are next per `BUILD_PLAN.md`.

## Run the sample

Open the project in Godot 4.7 and press Play, or from a shell:

```bash
godot --path . -- --host --lag=100 --loss=0.05
godot --path . -- --join --lag=100 --loss=0.05
```

`--lag` is one-way simulated latency in ms, `--loss` a 0..1 drop probability on unreliable packets,
`--jitter` in ms. Controls: WASD, mouse, Space, Shift sprint, E grab/drop, left click throw, Esc mouse.

In the editor, Debug → Customize Run Instances → set 2–4 instances and give one the feature tag
`host` and the rest `client`.

## Use it in your game

1. Copy `addons/netkit` into your project and enable the plugin. Add `Net` as an autoload
   pointing at `addons/netkit/net.gd` (the sample's `project.godot` shows the settings).
2. Put a `NetProp` child under any `RigidBody3D` you want grabbable.
3. Put `NetPlayer` and `NetGrabber` children under your `CharacterBody3D` player scene and list
   the scene in `Net.spawnable_scenes`.
4. Host or join:

```gdscript
Net.level_root = $Level
Net.spawnable_scenes = [preload("res://player.tscn")]
Net.peer_joined.connect(func(id): if Net.is_host: Net.spawn(0, id, spawn_point(id)))
Net.host(NetENetTransport.new(), {"port": 47000})      # or Net.join(NetENetTransport.new(), {"address": ip})
```

`NetTransform` under any `Node3D` replicates host-driven movement (doors, platforms). Godot's own
`@rpc` keeps working alongside.

## Tests

```bash
godot --headless --path . --editor --quit          # once: builds the class cache
godot --headless --path . -s test/run_tests.gd     # unit tests (packets, buffers, real ENet sockets)
test/run_integration.sh                            # two sessions in one process
test/integration/scenario_grab_throw.sh            # two processes: grab, carry, throw under lag
test/integration/scenario_contest.sh               # three processes: denied grab, late join, holder crash
```

`LAG`, `LOSS` and `JITTER` environment variables parameterise the scenarios. The benchmark that
sized the design is `test/bench/netcode_hotpath_bench.gd`.

## Layout

- `addons/netkit/core` session, tick clock, registry, packet writer/reader, wire schema
- `addons/netkit/transport` transport interface, ENet, lag simulator (`MultiplayerPeerExtension`)
- `addons/netkit/replication` snapshot buffer, `NetTransform`
- `addons/netkit/physics` `NetProp` state machine, `NetGrabber`
- `addons/netkit/player` `NetPlayer`
- `sample/` warehouse level, first-person player, HUD, harness and bots
- `test/` unit, integration, bench

See `docs/concepts.md` for how it works and `godot-multiplayer-research.md` for why.

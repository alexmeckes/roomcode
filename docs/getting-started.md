# Getting started: a fresh project to playing with a friend

Thirty minutes, two paths: room codes over WebRTC (no accounts, works in a browser) and Steam
lobbies with invites. The finished result of the first half is `sample/minimal/minimal.gd` in this
repo, so compare against it whenever something looks off.

## 1. Install the addon (2 minutes)

1. Copy `addons/roomcode` into your project's `addons/` folder.
2. Project > Project Settings > Plugins: enable **roomcode**. That adds the `Roomcode` autoload
   (entities find the session through that name) and lists the `roomcode/*` settings in Project
   Settings with Advanced Settings on.
3. Optional: the settings. The defaults are `tick_rate=30`, `interpolation_delay_ticks=3`,
   `world_bound=300.0`, `snapshot_byte_cap=1200`, `tick_mode="free"`, `interpolation="adaptive"`,
   and you can skip this. `tick_mode="after_physics"` with the physics tick
   rate a whole multiple of `tick_rate` (60 and 60, or 60 and 30) sends each tick right after the
   physics step it carries (see `NetTime`; the older `tick_in_physics=true` still selects it).
   `interpolation="adaptive"` draws remote things at a delay that follows the link's jitter,
   starting from `interpolation_delay_ticks`; `interpolation="fixed"` keeps a constant
   `interpolation_delay_ticks` instead (see `NetRenderClock`).
4. For WebRTC on desktop, fetch the official `webrtc-native` extension:
   `tools/fetch_extensions.sh webrtc` (or download it from the Godot Asset Library into
   `addons/webrtc_native`). Browsers need nothing. Steam needs GodotSteam (`fetch_extensions.sh
   godotsteam`) and a running Steam client.

## 2. A player scene (5 minutes)

A `CharacterBody3D` with, as children:

- your collision shape and mesh
- `Head` (Node3D) > `Camera` (Camera3D) > `Hand` (Node3D, where held props sit)
- **NetPlayer** (Node with `addons/roomcode/player/net_player.gd`)
- **NetGrabber** (Node with `addons/roomcode/physics/net_grabber.gd`)
- optionally **NetAnimation** if you have an AnimationPlayer or AnimationTree

Your movement script runs only on the owner. Check `$NetPlayer.is_local_authority()` in `_ready`
and skip input and `move_and_slide` when it is false: remote copies are moved by `NetPlayer`.
Call `NetPlayer.push_props(self, 0.6)` after `move_and_slide` so you can shove boxes. Grab with
`$NetGrabber.try_grab()`, drop with `drop()`, throw with `throw()`.

`sample/player/player.tscn` and `player_controller.gd` are a complete example, including
animations built in code and the death/respawn handling.

## 3. Props (2 minutes)

Any `RigidBody3D` becomes grabbable with a **NetProp** child (`addons/roomcode/physics/net_prop.gd`).
Tick `heavy` for boxes two players carry together. Place them in your level scene, or spawn them
at runtime through `Roomcode.spawn`.

The one rule: every peer must add the same NetEntity nodes in the same order, because ids are
assigned in `_ready` order. Build levels from a scene or from deterministic code, never from
random or player-dependent choices. If you get it wrong, both sides print an error naming the
peer and the entities.

## 4. Host and join over ENet first (5 minutes)

In your main scene:

```gdscript
func _ready() -> void:
    Roomcode.level_root = $Level                 # where spawned scenes go
    Roomcode.spawnable_scenes = [PLAYER_SCENE]   # index 0 goes on the wire
    Roomcode.peer_joined.connect(func(id):
        if Roomcode.is_host:
            Roomcode.spawn(0, id, spawn_point_for(id)))
    if "--host" in OS.get_cmdline_user_args():
        Roomcode.host(NetENetTransport.new(), {"port": 47000})
    else:
        Roomcode.join(NetENetTransport.new(), {"address": "127.0.0.1", "port": 47000})
```

Run two instances (Debug > Customize Run Instances lets you give one the `host` feature tag and
the other `client`). Walk into each other. That is the whole loop; everything after this is
choosing a transport friends can reach.

Add a **NetHud** (CanvasLayer) anywhere to see RTT, bandwidth and entity counts, and a
**NetLagSimPeer** is already wrapped around every transport: pass `latency_ms` and `loss` in the
options to feel 200 ms before your friends do.

## 5. Room codes over WebRTC (2 minutes)

Room codes go through the hosted signaling Worker at `signal.roomcode.dev`, the default, so there
is nothing to set up:

```gdscript
Roomcode.host(NetWebRTCTransport.new())                      # room_created(code) fires on the transport
Roomcode.join(NetWebRTCTransport.new(), {"code": "ABC123"})
```

Show the code from `Roomcode.transport.room_created` in your lobby; the friend types it in. The same
build exported for the web joins the same rooms (see `docs/web-demo.md`). A guest that cannot reach
the host within 30 seconds (`connect_timeout_s`) ends with `session_ended("timeout")`.

Without an app key, players connect directly, which most networks allow. The relay for the ones that
do not (some campus and mobile networks) needs a key: write to alex@hugebrain.ai for one and put it in
`roomcode/app_key`.

To run your own Worker instead, deploy `infra/signaling` to your Cloudflare account (the free tier is
plenty) and put the URL it prints in `roomcode/signal_url`, as `wss://`:

```sh
cd infra/signaling
npm ci
npx wrangler login
npx wrangler deploy -c wrangler.selfhost.jsonc    # prints https://my-roomcode-signaling.<you>.workers.dev
# optional: a TURN key, so hard networks relay instead of failing
WORKER=my-roomcode-signaling SIGNAL_BASE=wss://my-roomcode-signaling.<you>.workers.dev ./setup_turn.sh
```

## 6. Steam lobbies (5 minutes)

With GodotSteam installed and Steam running (App ID 480 for development, `steam_appid.txt` in the
project root):

```gdscript
Roomcode.host(NetSteamTransport.new(), {"lobby_type": "friends", "max_peers": 8, "app_id": 480})
Roomcode.transport.invite_overlay()                          # Shift+Tab invite dialog
Roomcode.join(NetSteamTransport.new(), {"code": str(lobby_id)})
```

Handle `Steam.join_requested` and `NetSteamTransport.launch_lobby_from_args()` so overlay invites
and "Join Game" work; `sample/main.gd` shows the six lines.

## 7. Next

- Game state: a **NetState** child holds replicated key/values with `changed` signals; list
  parent properties in `sync_properties` to mirror them for free.
- Named events: `Roomcode.send_event("round_start", [3])` and `Roomcode.on_event("round_start", cb)`.
- Death and spectating: `NetPlayer.kill()` / `respawn()`, a **NetSpectator** node.
- Lobby UI: a **NetLobby** panel with ready flags, kick and start.
- Reconnect: call `Roomcode.load_identity()` once at startup so a crashed player comes back as
  themselves; the host gets `peer_rejoined` and `Roomcode.persist(id)` still holds their score.

`docs/api.md` lists every member; `docs/concepts.md` explains the design; `AGENTS.md` lists the
invariants.

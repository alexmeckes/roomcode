# Concepts

## Where replication lives

Godot's `SceneMultiplayer` stays in charge of the peer list and `@rpc`. netkit adds its own
replication on the raw byte channel (`send_bytes` / `peer_packet`) so it controls its wire format
and never depends on node paths. Entities get 16-bit ids: scene-placed ones in `_ready` order,
which is identical on every peer loading the same scene; spawned ones from the host in `SPAWN`
events.

Channels: 0 Godot RPC, 1 snapshots (unreliable), 2 events (reliable), 3 voice (unreliable).
One transfer mode per channel so the same layout maps onto WebRTC data channels and Steam lanes.

## Clock

`NetTime` ticks at 30 Hz independent of physics. The host is the reference. Clients ping every
0.5 s; a pong carries the host's tick, and the client snaps or time-dilates onto it. Snapshot
buffers keep their own arrival clock: the sender's current tick is estimated as the newest
snapshot's tick advanced by wall time since it arrived, so render time does not depend on the RTT
estimate. Proxies render at `stream_tick - 3 ticks` (100 ms), which absorbs jitter and one lost
packet at 30 Hz.

## Snapshots

Each tick the host writes one packet with an entry per entity that has something to say:
`[id u16][kind u8][len u8][body]`. Unknown ids are skipped by length. Packets split at 1200
bytes. Clients send their own entries (their player, and any prop they are currently the
authority for) to the host, which relays the latest state to everyone.

Quantization: position 3×int16 at cm precision, smallest-three quaternion in 7 bytes, velocities
3×int16 at mm/s. A full rigid state is 25 bytes. A 200-prop tick encodes in 0.47 ms of GDScript.

## Prop states

- **AT_REST** host owns; body asleep after 16 still frames; one reliable `REST` on entry, then zero bandwidth.
- **SIMULATING** host simulates and streams; peers move a frozen-kinematic proxy from the buffer.
- **HELD** holder owns. The grab is optimistic on the client (instant reparent to the hand) with a
  reliable `GRAB` to the host; the host answers `GRAB_ACK` to everyone else or `GRAB_DENIED` if
  someone already holds it. Nothing is streamed for a held prop; it rides the holder's hand on every peer.
- **RELEASED** the releaser authors the release frame (pose and velocities) and keeps simulating
  locally, streaming its state to the host, which relays it. When the releaser's body comes to
  rest it sends `RELEASE_END` and the host takes over from that pose. The thrower's own simulation
  is the truth, so the thrower never sees a correction; everyone else sees a delayed replay. A
  6 s safety timeout lets the host take over a body that never rests (`HANDBACK`), with a short
  visual blend on the releaser.

Every host event carries the host tick and fences the snapshot stream, so a late unreliable
snapshot can never undo a reliable event.

Holder or releaser disconnect: the host takes the prop back from the last known state and
broadcasts a `RELEASE`. ENet peers on the host are given a 2–4 s timeout so a crash is noticed fast.

## Players

Client-authoritative. The owner sends position, yaw, pitch, velocity and flags each tick; remote
copies interpolate. No prediction, by design: every friendslop hit ships this way.

## Late join

On `HELLO` the host replays every dynamic spawn to the newcomer, then each prop sends what a
newcomer cannot infer: `GRAB_ACK` for held props, `REST` for resting ones, `RELEASE` with the
latest streamed state for in-flight ones.

## Transport notes

ENet (LAN and dev): the host is created with `max_channels = 0` because Godot 4.6/4.7's
`create_server` routes that argument into ENet's inbound bandwidth limit (see `PERF.md`). Connected
peers get a 2–4 s timeout and a throttle configuration that can only go up. Ping and pong are
reliable so acknowledgements keep flowing. The lag simulator wraps the peer as a
`MultiplayerPeerExtension`, so Godot RPCs and raw packets are delayed, jittered and dropped alike;
reliable packets are only delayed, matching ENet's guarantees.

WebRTC (room codes): the host opens a WebSocket to the Worker's `/create`, receives a code and an
ICE server list, and creates a `WebRTCMultiplayerPeer` server. A guest connects to `/join/<code>`,
receives its peer id, creates the client peer, and waits for the host's offer. The host makes one
`WebRTCPeerConnection` per guest and sends the offer; answers and trickle ICE go back through the
Worker, buffered until the remote description is applied. Once data channels are open the game
traffic is peer-to-peer and the WebSocket only matters for later joins, leaves and kicks. Extra
channels come from `channels_config`, one transfer mode each, matching the channel table above.

# Concepts

## Where replication lives

Godot's `SceneMultiplayer` stays in charge of the peer list and `@rpc`. roomcode adds its own
replication on the raw byte channel (`send_bytes` / `peer_packet`) so it controls its wire format
and never depends on node paths. Entities get 16-bit ids: scene-placed ones in `_ready` order,
which is identical on every peer loading the same scene; spawned ones from the host in `SPAWN`
events.

Channels: 0 Godot RPC, 1 snapshots (unreliable), 2 events (reliable), 3 voice (unreliable).
One transfer mode per channel so the same layout maps onto WebRTC data channels and Steam lanes.

## Clock

`NetTime` ticks at `roomcode/tick_rate` (30 Hz by default). The host is the reference. Clients ping
every 0.5 s; a pong carries the host's `tick_float()`, and the client snaps or time-dilates onto it.

**When a tick goes out** (`roomcode/tick_mode`). `"free"` (the default) runs the tick on its own clock
in `_process`, independent of physics: on the host a tick lands 0 to 1 physics step after the step
whose state it carries, a phase fixed for the run, and uneven frames carry two ticks per step or
none (judder). `"after_physics"` needs the physics rate to be a whole multiple of `tick_rate` (60/60,
60/30): every tick carries the physics step that completes it and goes out as soon as that step's
results can be read, first thing in the render frame's `_process` after the step, or at the start of
the next step (the `physics_frame` signal, before any `_physics_process`) when the frame runs another
one; no ring of past states is needed and no tick waits for a later step. A client cannot stretch a
physics step, so its time dilation builds up as a fraction of a tick and becomes an added tick (two
at once, when behind) or a skipped one (none, when ahead): at most one per 20 ticks at the 5% cap,
none once aligned. `tick_float()` counts the steps since the tick's step plus the elapsed fraction of
the current one and never steps back. The older `roomcode/tick_in_physics = true` selects this mode
(deprecated: it ticked at the start of the next physics frame, a whole step after the state it
carried). In either mode a rigid body's node only shows a step's result from the start of the next
physics frame, so snapshots read a live body from the physics server (`NetEntity.rigid_state`), a
step fresher than the node (0.03 ms more per tick for 200 moving bodies).

**Where proxies are drawn** (`roomcode/interpolation`). `"adaptive"` (the default) draws everything
from one peer's snapshots at one shared tick, that peer's `NetRenderClock` (`Roomcode.render_tick()`,
the same value for every caller in a frame): it follows the fastest recent arrivals and stays behind
them by the smaller of two covers, plus 0.1, plus an underrun-feedback bias, never less than 1.5
ticks. One cover is 1 tick plus the 98th percentile of how late snapshots come. The other is how old
the newest snapshot gets for all but 1% of the time: a frame only runs past the data when nothing at
or after its tick has arrived, and when jitter spans several ticks packets overtake each other, so
this one is the smaller there (about 0.4 ticks at tick 60 with +-30 ms). The bias rises when over 1%
of the frames in 2 s were drawn past the newest snapshot and decays after a hold, which doubles only
when a decay brought the underruns back. The delay starts at `interpolation_delay_ticks` (3), moves
at bounded rates and never runs backwards. Hitches do not teach it: packets drained after a local
frame stall do not count as late, a burst after a gap in arrivals counts once, a sender timeline that
moved later (a host hitch) re-anchors within a few arrivals, and one that moved earlier (a client's
clock snapping forward, a queue draining) is caught up within a second or two. Custom entities call `sample_drawn()` (or
sample their buffer at `render_tick()`) to line up with the built-in ones; `drawn_tick` and
`drawn_mode` say what was drawn. `"fixed"` is the opt-out. Snapshot buffers keep their own arrival
clock: the sender's current tick is estimated as the newest snapshot's tick advanced by wall time
since it arrived, so render time does not depend on the RTT estimate. Fixed draws each proxy at its
buffer's `stream_tick - interpolation_delay_ticks` (3 ticks, 100 ms at 30 Hz), which absorbs jitter
and one lost packet. That clock snaps whenever an in-order packet disagrees with it by more than a
tick, backwards too, and only in-order packets move it, so on a jittery link it runs ahead of the
average path and the drawn world steps back several times a second. In either mode a
`NetTransform` whose own `interpolation_delay_ticks` is 0 or more keeps that fixed delay, and an
entity whose peer's clock has no snapshot yet (a pose set by an event) draws the project's
`interpolation_delay_ticks` behind its own buffer.

Proxies are placed every rendered frame (`_process`, priority -20, remote players at -21 so props in
their hands follow) with physics interpolation off on the body: the sample is already the pose for
that frame, and the engine's interpolation on top drew a proxy placed in `_physics_process` up to a
physics step behind, a frozen rigid proxy up to a network tick. The host's own simulation, its
copies of remote players (walked with `move_and_slide` so they push props, at the render tick of
that client's uploads) and a client's own held or thrown prop stay in `_physics_process` with
interpolation on.

Measured with `test/integration/scenario_latency.sh` (input to drawn motion, pooled runs; `PERF.md`
has the tables): at tick 60, 40 ms one way, +-15 ms, 2% loss, the host's share fell from 35 ms (free,
node read) and 28 ms (`tick_in_physics`) to 14 ms with `after_physics`, and input to drawn motion from
165 and 160 ms to 144 ms. The adaptive render clock draws 13-43 ms closer than the fixed delay (at
tick 30 on any link up to +-30 ms of jitter, at tick 60 on quiet and +-15 ms links), with underruns
under 1% and no backward steps, which is why it is the default. The one known tradeoff: at tick 60
with +-30 ms of jitter it draws about 5 ms further back than the fixed clock (13 ms before the
staleness cover), whose shortcut costs 1.4% underruns and the world stepping back 7 times a second.
A game that prefers those 5 ms sets `roomcode/interpolation = "fixed"` (or
`Roomcode.interpolation = NetRenderClock.FIXED` before hosting or joining).

## Snapshots

Each tick the host writes one packet with an entry per entity that has something to say:
`[id u16][kind u8][len u8][body]`. Unknown ids are skipped by length. Packets split at 1200
bytes. Clients send their own entries (their player, and any prop they are currently the
authority for) to the host, which relays the latest state to everyone.

Quantization: position 3×int16 at cm precision, smallest-three quaternion in 7 bytes, velocities
3×int16 at mm/s. A full rigid state is 25 bytes. A 200-prop tick encodes in 0.47 ms of GDScript.
A body locked to a plane (`NetBody` or `NetTransform` with `plane`) sends 2D state instead: position
2×int16 cm (2×int24 when `roomcode/world_bound` is over 327 m), the angle about the plane's normal in
a u16 (0.0055°), velocity 2×int16 mm/s and angular velocity 1×int16: 12 bytes (`NetTransform`: 10,
no angular velocity). The depth along the normal and the rotation the node had in `_ready` are the
same on every peer and never travel, so such a node may only turn about the normal. The errors stay
inside the 3D state's: at most 0.71 cm, 0.003°, 0.7 mm/s and 0.005 rad/s. The depth is snapped to
the cm grid in `_ready`. A spawned node gets it from the `SPAWN` position (3×int24 cm when
`roomcode/world_bound` is over 327 m, 3×int16 otherwise), and the host places the node at that
decoded position too, so every peer holds the same depth, in a wide world as well. `WELCOME` carries
the host's `world_bound`: a joining peer on the other side of 327 m would read every position at the
wrong width, so it pushes an error and leaves with `world_bound_mismatch`.

## Prop states

- **AT_REST** host owns; body asleep after 16 still frames; one reliable `REST` on entry, then zero bandwidth.
- **SIMULATING** host simulates and streams; peers move a frozen-kinematic proxy from the buffer.
- **HELD** holder owns. The grab is optimistic on the client (instant reparent to the hand) with a
  reliable `GRAB` with a peer-scoped request id to the host; the host answers every accepted
  request with `GRAB_ACK` to everyone, including the requester, or sends a correlated
  `GRAB_DENIED` with the current authoritative state if someone else holds it. Nothing is streamed for a held prop; it rides the holder's hand on every peer.
- **CO_HELD** heavy props (`NetProp.heavy`): the host keeps simulating and applies one spring-damper
  per holder toward that holder's hand, so two or more players carry the box between them
  (R.E.P.O.'s loop). Holders stream their hand position in their snapshot; letting go sends a small
  velocity hint. Heavy props never ride a hand, so grabbing them is a request, not an optimistic reparent.
- **RELEASED** the releaser authors the release frame (pose and velocities) and keeps simulating
  locally, streaming its state to the host, which relays it. When the releaser's body comes to
  rest it sends `RELEASE_END` and the host takes over from that pose. The thrower's own simulation
  is the truth, so the thrower never sees a correction; everyone else sees a delayed replay. A
  6 s safety timeout lets the host take over a body that never rests (`HANDBACK`), with a short
  visual blend on the releaser.

Prop ownership uses a host-issued 32-bit epoch. An ordinary grab grant remains valid through its
throw; a new grant or host takeover advances the epoch. A BODY snapshot carries this epoch and is
accepted only for the current grant and sender, before any relay state or interpolation buffer is
changed. Host controls establish the epoch reliably; a snapshot with an unknown epoch cannot establish
ownership. Ticks still order samples within one grant and fence its reliable state changes.

Each peer numbers its grab requests independently. Reliable GRAB, RELEASE, and RELEASE_END commands
name that request, so a quick throw, stop, and regrab can reach the host before the first acknowledgment
returns. The host processes these commands in their channel order and resolves release/end only against
the currently granted request and peer. An optimistic client keeps its latest hand/release intent until
that request receives a correlated acceptance or rejection, and suppresses BODY uploads until its grant
is confirmed. An older reply cannot undo a newer attempt; accepting a request already released locally
does not reattach the prop. A rejection supplies authoritative state for reconciliation. While a request
is pending, the client discards unrelated host controls and snapshots; the complete response and
subsequent ordered host controls restore the authoritative timeline.

Each co-holder has its own host-issued token and request id. Adding or removing another holder advances
the canonical prop epoch but preserves surviving holders' tokens. Targets require the current sender's
membership token and an increasing tick. Release names that holder's request on the reliable channel, so
an old target cannot affect a new membership even when the same peer rejoins. Local release is not undone
by the delayed acknowledgment of that same request.

Epochs wrap modulo 2^32; request ids do too, skipping zero (the no-request sentinel). Newness uses modular
half-range comparison, and authority writes use exact token equality. The protocol assumes no unresolved
request or stale packet survives 2^31 grants/requests. Session termination resets local intent and grant
tracking. Request ids count up from `level_generation << 16`, so a request still in flight when the host
changes level never passes for one made in the new level, whose props reuse the same entity ids.

Holder or releaser disconnect: the host takes the prop back from the last known state and
broadcasts a `RELEASE`. ENet peers on the host are given a 2–4 s timeout so a crash is noticed fast.
When two peers drop in the same frame, ENet has closed both before the session hears of the first;
`send` skips any peer the transport reports closed, so the first one's cleanup broadcasts (despawns,
peer list, a game's `peer_left` handlers) never go to the second.

## Host-simulated bodies and input

For physics the players push rather than carry (balls, boulders, see-saw planks, a pusher each
player drives), the host simulates everything and clients only send input:

- **`NetInput`** (one per session, anywhere under it) sends each client's buttons (a bitfield of up
  to 32, `actions` in bit order) and optional analog axes (one signed byte each) to the host on the
  unreliable snapshot channel: `[INPUT][seq u16][n u8][n bit states, newest first][axes]`. The
  client samples every rendered frame and sends a change at once, repeats it on the next
  `repeat_ticks` ticks and sends a keepalive every `keepalive_ms`. `seq` advances only on a change,
  so the `history` (4) states in a packet are the last distinct ones: when packets are lost the
  host replays the history the next one carries, and a tap that began and ended inside a lost
  packet still becomes a press edge. The host keeps the newest state per peer (u16 wraparound),
  refreshes its own input and whatever is due at the start of every physics step, and game code
  reads `bits(peer)`, `held`, `pressed`, `consume_press` (once per edge, within `press_ttl_ms`) and
  `axis`. Bots write theirs with `set_bits(peer, bits)` under ids no peer has. A peer that leaves is
  forgotten; one silent for `timeout_ms` is released. `extra_delay_ms` makes every change take
  effect later on the host, for blind A/B tests of latency.
- **`NetBody`** under a `RigidBody3D`: the host streams pose and velocity every tick while it moves
  (the state after the latest physics step, `NetEntity.rigid_state`), plus the body script's status
  bytes (`write_status(w)`). Still for `REST_TICKS` ticks, it only sends a keyframe every
  `rest_keyframe_s`, or at once when the status changes. Clients draw a frozen kinematic proxy at
  the session's render tick and call `apply_status(status)` with the newest status at or before
  that tick, so a tint or flag changes in the frame the delayed motion reaches it. When a quiet
  body moves again the gap is filled with its rest pose (replaced if the real tick was only late).
  A peer that joins gets every body's state reliably (`BODY_SYNC`), so a body resting away from
  its level pose is right in the first frame.

Which one: `NetProp` for props players grab, carry and throw (authority moves to the holder and the
thrower, whose view is the truth); `NetBody` for bodies only the host moves (no grab state machine,
status bytes, the plane encoding); `NetTransform` for a node the host moves without physics (doors,
platforms). Host-simulated games want `roomcode/tick_mode = "after_physics"` (each tick leaves right
after the step it carries) and the default `roomcode/interpolation = "adaptive"`; `sample/bodies/`
sets the tick mode.

In `sample/bodies/` (five balls and a pusher per player, side view, tick 30,
`test/integration/scenario_bodies.sh`, 40 ms one way, ±10 ms jitter, 2% upload loss) the clients
draw every body within 2 cm of where the host had it at the drawn tick in 99.9% of frames (p99
0.54 cm). A body entry costs 16.7 bytes on the wire with the plane encoding (4 header, 12 state,
0.7 status on average) against 29.8 in 3D; per body entry received, a guest's whole download was
18.0 bytes against 30.2 (-40%), 2.8 kB/s per guest with three players. A client's whole upload,
input included, was about 120 B/s.

## Players

Client-authoritative. The owner sends position, yaw, pitch, velocity and flags each tick; remote
copies interpolate. No prediction, by design: every friendslop hit ships this way.

## Game state and events

`NetState` is an entity like any other (static ids in the level, or dynamic under a spawned scene)
holding a Dictionary. The authority (host, or the owner with `owner_authority`) applies a change
locally and sends `STATE_SET` reliably; the host rebroadcasts an owner's change to everyone else.
A non-authority's `set_value` goes out as `STATE_REQUEST`; the host runs `validate(from, key,
value)` and, if allowed, sets it for real. Values are Godot Variants (`var_to_bytes`, no objects).
Late joiners and peers finishing a level load get the full dictionary. `sync_properties` polls the
parent's listed properties every tick on the authority and mirrors them on receivers.

Named events (`Roomcode.send_event`) carry a name and an Array of arguments in one reliable packet:
`to = 0` reaches everyone including the sender, another id reaches that peer, and clients route
through the host. Before passing a client's event on, the host asks `Roomcode.relay_filter(name,
args, from)` if one is set; `false` drops the event (not relayed, and a broadcast is not delivered on
the host either), so guests cannot forge host-only effect events. Unset, everything is relayed.
Godot's `@rpc` works too, on channel 0 of the same SceneMultiplayer.

## Animation, death, kill plane

`NetAnimation` appends its bytes to the owner's player snapshot: 4 bytes for an AnimationPlayer
(animation index into the sorted list, playing, speed) plus 2 bytes per float parameter of an
AnimationTree. Remote copies ease floats toward the latest value. One-shots are reliable
`ANIM_TRIGGER` events relayed by the host.

Bit 7 of the player's flags byte is "dead". `kill()` and `respawn()` flip it on the owner; every
peer emits `died` / `respawned`, so late joiners see it from the first snapshot. `NetSpectator`
watches the local player for `died`, takes the camera, and follows living remote players.

Anything outside `roomcode/world_bound` (300 m by default; the sample's tests use 14.9) is brought
back by its authority: a player teleports to its spawn point (`fell_out_of_world` first, so the
grabber drops what it held), a host-simulated prop goes home at rest through the normal
take-over and `REST` path, a client's thrown prop is handed back from its home pose.

## Lobby, kick, reconnect

The host broadcasts `PEER_LIST` (id, name, ready, state) whenever membership or a ready flag
changes, to every peer that has been welcomed, so clients have the same `peers` dictionary as
the host. `kick(id, reason)` sends `KICKED` first, tells the transport (the signaling room drops
the socket), then disconnects half a second later; the client ends its session with that reason. A
peer whose build speaks another protocol version is sent off the same way, with `version_mismatch`.

`HELLO` carries a 16-byte identity. The host maps identities to peer ids and keeps a `persist`
dictionary per identity. A reconnect with a known identity whose old peer is gone emits
`peer_rejoined(new, old)` right before `peer_joined`, and `Roomcode.persist(new)` is the same
dictionary the game filled for the old id. A second instance with the same identity while the
first is still connected is treated as a new player.

## Late join

After the newcomer answers `LEVEL_READY`, the host replays dynamic spawns. Every prop sends
`PROP_SYNC`, including a simulating prop, to initialize its epoch and authoritative state before its
snapshots can be accepted. Spawned props also include this descriptor in their SPAWN state. The descriptor
contains the host tick/epoch, a subject peer/request for replies or handback, state, holder, authority peer,
ordinary grant request, rigid state, and co-holder peer/request/token list. Grab replies, rejection, release,
rest, handback, and cohold updates use the same descriptor. Each `NetBody` sends `BODY_SYNC`: its state and
status bytes at the current tick.

## Transport notes

ENet (LAN and dev): the host is created with `max_channels = 0` because Godot 4.6/4.7's
`create_server` routes that argument into ENet's inbound bandwidth limit (see `PERF.md`). Connected
peers get a 2–4 s timeout and a throttle configuration that can only go up. Ping and pong are
reliable so acknowledgements keep flowing. The lag simulator wraps the peer as a
`MultiplayerPeerExtension`, so Godot RPCs and raw packets are delayed, jittered and dropped alike;
reliable packets are only delayed, matching ENet's guarantees. An incoming packet's delay counts from
when it reached the socket (not from the poll that read it), so each direction sees one frame of
rounding as on a real link. With every setting at zero it passes packets straight through, and it
drops packets queued for a peer that has disconnected.

WebRTC (room codes): the host opens a WebSocket to the Worker's `/create`, receives a code and an
ICE server list, and creates a `WebRTCMultiplayerPeer` server. A guest connects to `/join/<code>`,
receives its peer id, creates the client peer, and waits for the host's offer. The host makes one
`WebRTCPeerConnection` per guest and sends the offer; answers and trickle ICE go back through the
Worker, buffered until the remote description is applied. Once data channels are open the game
traffic is peer-to-peer and the WebSocket only matters for later joins, leaves and kicks, and, at a
listed table, for the host's listing beat (see Public tables and Quick Play). A guest without a code
connects to `/quick` instead and is seated at a listed table; the Worker answers it with the same
`joined` frame. Extra channels come from `channels_config`, one transfer mode each, matching the
channel table above.

## Levels

`NetSession.levels` lists switchable scenes; `level_container` is where the instance goes. The host
calls `change_level(index)`: every peer is marked LOADING, gets `LEVEL_CHANGE`, frees the old level
(static ids restart at 1), instantiates the new one and answers `LEVEL_READY` with the generation.
When all peers are in (or 10 s pass) the host emits `level_ready` and the game spawns players. A
late joiner receives the current level index in `WELCOME`, loads it, and only then gets dynamic
spawns. Snapshots are only sent to peers in the IN_GAME state.

## Snapshot budget

The host encodes every entry once per tick and ranks entries per peer by accumulated priority
(props by speed, recent interaction and distance to that peer's player; players fixed high). Entries
that fit under the 1200-byte cap go out; the rest carry their priority into the next tick, and the
entity hears of it (`snapshot_deferred`): a quiet `NetBody` or a still `NetTransform` keeps sending
until every peer it was deferred for has its new status or last pose, instead of waiting for a
keyframe or the next move, and ranks 0 for the peers that already have it (it only fills spare room
there). An entry the cap could never hold is not sent at all, with an error naming the cap to set.
In a 200-box scene with two players shoving through it, about a dozen entries per tick move and
nothing is deferred; the cap only bites when far more than 40 things move at once.

## Worker limits

Rooms are capped (`/create?max=N`, default 8). Refusals arrive as a message on an accepted socket,
`{t:"error", reason}` with `no_such_room`, `host_left`, `host_away`, `room_full` or `rate_limited` (and the
public-table reasons below), then a close 4004 carrying the same reason, so the client can show why.
Kicks (close 4000, or 4005 for flooding) and a departed host (4002) also send a message first.
Desktop Godot discards a message that arrives in the same poll as the close, so `NetSignalingClient`
falls back to the close code and reason. Per-IP fixed windows (30 creates, 6 listed creates, 60 quick
searches and 120 joins a minute; an IPv6 address counts by its /64) live in a `Limiter` Durable Object;
a socket sending more than 60 messages a second or a message over 16 KB is kicked.

Only the app keys in `TURN_APPS` (`key:perDay,...`) get relay credentials, up to that many sets a day;
any other room gets STUN and connects directly. Unset, as in a self-hosted Worker, every room gets them.

## When a signaling connection drops

The Worker introduces players; the game runs between them. So its connections may come and go (a Wi-Fi
blip, say) without touching the game, and only the peer link says who has left:

- **The Worker says a peer is gone** while that peer's data channels are open: the transport only
  doubts it. Until the Worker has it back, `DOUBT_S` (4 s) without a packet drops it; every link carries
  a ping or a pong each half second. A peer that closes its connection is gone at once, as before.
- **A seat follows the game, not the socket.** A guest the Worker lost keeps its seat until the host
  says `{t:"gone", peer}`, which it does when that guest's peer link is gone too, so a room never takes
  more players than its cap.
- **A dropped connection comes back by itself.** The `created` and `joined` frames carry a `resume`
  token, and `NetSignalingClient` reopens `/resume/<CODE>?peer=N&token=T` after half a second, then with
  growing gaps (`RESUME_DELAYS`), for two minutes at the most. A WebSocket ping every 15 s notices a
  connection that died without a word.
- **The room waits for its host.** A host whose connection was lost, rather than closed, has
  `HOST_GRACE_S` (30 s) to resume. Meanwhile guests hear `host_away`, a new join is refused with
  `host_away`, and a public table leaves the Directory. Then the room closes as if the host had left.
  On `resumed` the host repeats its kicks, offers a connection to everyone in the room it has no open
  link to, and releases the seats of those who left; guests hear `host_back`.

Only a room created with `resume=1` gets this, so hosts from before it keep the old behaviour. A kicked
peer's token stops working.

## Public tables and Quick Play

A public table is a room the Worker lists, so a stranger can be seated at it without a code. Roomcode
provides the pieces (listing, picking, relay, bans, host checks); the game decides when a table is
open, what a player is called and what happens when a host goes. It is signaling, not the peer wire,
so `PROTOCOL_VERSION` does not change.

**Pools.** `Roomcode.host(NetWebRTCTransport.new(), {"public": "mygame"})` lists the table under a
pool, and `Roomcode.join(NetWebRTCTransport.new(), {"quick": ["mygame"]})` seats the guest at the best
listed table in those pools (up to three, first one preferred), with no code. The addon appends
`-r<PROTOCOL_VERSION>` to every pool, so builds with different wires never meet; a pool is lowercase
letters, digits and dashes, 40 characters with the suffix. `Roomcode.transport.room_info` says whether
the table was listed and whether it relays. A listed table takes at most 8 peers.

**The Directory.** One Durable Object per app key holds the listed tables in memory. Nothing is stored:
a host repeats its listing every 5 s (`Roomcode.set_listing(open, stage)` says whether strangers may
come in and the table's stage, `^[a-z_]{1,12}$`; the transport sends it on every change and as the
beat, from the game's own frame, so a frozen game loop stops it), and a row without a beat for 12 s is
gone. The Room refuses searchers once the host's last beat is more than 7 s old, so nobody is seated at
a table whose game stopped. No endpoint lists codes; a code is learned only by taking a seat.

**`/quick`.** The Worker picks among the tables that are in the pools, open, not full, fresh and not in
`avoid` (up to 8 codes): a table hosted with `from` equal to `follow` first, otherwise the highest score,
which is 100 per human at the table (at most 3), 150 for the searcher's continent, 50 for the first
pool, 15 for a desktop host and a bonus for the stage. Then it forwards the searcher's own upgrade to
that Room as a strict join. A refusal (full, banned, host away, another guest from the same address
joined in the last 20 s) moves on to the next table, up to three tries, and the client sees one ordinary
`joined` frame, or `no_public_room`. There are no seat holds; the Room's capacity check settles the last
seat. When nothing is listed and another search found nothing within 3 s, the Worker waits up to
2.5 s for the first searcher's table to appear, so two players pressing at once end at one table.

**Relay and fresh credentials.** A listed table relays (unless the deploy sets `PUBLIC_RELAY` to `0`):
`room_info.relay` is true, and the host and each guest use ICE policy `relay`, so strangers never learn
one another's address. When the Worker has no TURN credentials the table still works directly and says
`relay: false`. Each `peer_joined`
frame carries the ICE servers the Room fetched for that joiner, and the host uses them for the new
guest's connection, so a table older than the credentials' lifetime still relays; a join at a relay
table that gets no TURN is refused with `no_relay`. A TURN allocation can fail outright: webrtc-native
allocates over UDP only, from one socket per connection, and a TURN server may never answer a new
socket or answer it 437. A relayed connection that has not opened `RELAY_RETRY_S` (2.5 s) after the
guest's answer, with no relay candidate on one side, can never open, so the host builds it again on a
fresh socket and offers it anew, `RELAY_RETRIES` (2) times at the most; the guest answers from a fresh
connection of its own.

**Addresses and bans.** A listed Room keeps each socket's address only as a salted hash (an IPv6
address by its /64) that dies with the room. `Roomcode.kick(id, "kicked", true)` also bans that
address from the table. The host kicks and bans a peer whose connection has not opened 20 s after its
`peer_joined`; a guest whose connection does not open within `connect_timeout_s` of the `joined` frame
leaves with `why: "timeout"` and fails with `timeout`, and two such leaves from different addresses
within 5 minutes delist the table, which plays on as a private room.

**Checking a host.** `Roomcode.host_silent_s()` is a guest's seconds since the host last answered a
ping, not counting a stretch in which the guest's own frames stopped. `Roomcode.transport.check_host(code)`
asks `/status/<CODE>` on a fresh socket (the old one may be gone) and emits `host_checked` with `ok`,
`away`, `left` or an empty string when nothing answers in 3 s. `Roomcode.transport.peek_quick(pools,
own_code)` asks whether another table could take this host's players, takes no seat and emits
`quick_peeked`.

**What a move is, and is not.** When a host leaves, hides or freezes, a game can take its guests to a
new table together. Roomcode gives the pieces: one guest hosts a new listed table with `from` set to the
old code (the Worker keeps `from` only when the old room vouches for that address), and the others
search with `follow` set to the old code and the old table in `avoid`; the Directory puts the table
hosted `from` that code first and waits up to 2 s for it to appear. That is a new room. No state, score
or peer id is carried over, so it is not host migration.

**Switches and refusals.** The Worker's `wrangler.jsonc` holds the switches (`QUICK` is `off` until a
deploy turns it `on`, `QUICK_OFF_POOLS`, `PUBLIC_RELAY`, `LISTING_TTL_S`, `QUICK_LIMIT_PER_MIN`,
`PUBLIC_CREATE_LIMIT_PER_MIN`, `TURN_TTL_S`, `TURN_APPS`, `HOST_GRACE_S`); the repo is the source of truth. With Quick Play off,
a listed create comes out unlisted and `/quick` answers `quick_off`. The new refusal reasons are
`no_public_room`, `quick_off`, `banned`, `no_relay` and `host_away`, plus `seat_found` (the answer to a
peek) and `host_ok` (the answer to a status check). A desktop client may lose a frame that is followed
by a close, so each reason is also the close reason. The session cuts every peer's name to 32
characters and strips control and bidirectional marks when it receives it, and `NetVoice.enabled =
false` turns voice off for a table of strangers.

The sample drives all of it from the command line (`--public`, `--quick`, `--avoid`, `--follow`,
`--from`, `--regroup`, `--freeze-at`; see `sample/harness/harness.gd`), and
`test/integration/scenario_quick.sh` runs five players against a local Worker through a table, a move
and a frozen host.

## Voice

`NetVoice` captures the microphone through `AudioServer.get_input_frames`, encodes 20 ms Opus
frames at 12 kbps with RNNoise denoising and AGC (TwoVoIP), gates on RNNoise's speech probability
(or push-to-talk), and sends them on the voice channel to the host, which relays verbatim. Each
remote talker gets an `AudioStreamPlayer3D` kept at their head and a non-spatial player on a
band-passed "Radio" bus for the radio key. Playback holds until three frames are buffered, then
runs; a stream-end flag marks the pause. Out-of-order packets are dropped and Opus conceals the gap.
Peer ids are 32-bit on the wire (Godot's are random 31-bit values).

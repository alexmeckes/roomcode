class_name NetSessionBase
extends Node
## Layer 1 of NetSession (see net_session.gd for the whole picture): every piece of session state,
## the lifecycle (host / join / leave), transport binding, the raw packet channel, peers and their
## ready flags, identity and reconnect bookkeeping, kick, named events, ping. Layers above add
## levels, entities and spawning, and snapshots; they override the hooks at the end of this file.

signal session_started(is_host: bool)
signal session_ended(reason: String)
signal peer_joined(id: int)      ## welcomed and in game
signal peer_rejoined(id: int, previous_id: int)  ## host: the same identity came back (fires just before peer_joined)
signal peer_left(id: int)
signal peers_changed()           ## the peer list or a ready flag changed (every peer)
signal kicked(reason: String)    ## this peer was kicked; session_ended follows
signal event_received(name: String, args: Array, from: int)  ## named events (send_event)
signal entity_added(entity: NetEntity)
signal entity_removed(entity: NetEntity)
signal level_loaded(index: int)     ## this peer finished loading a level (local)
signal level_ready(index: int)      ## host: every peer is in the level (or the barrier timed out); spawn things now
signal peer_level_ready(id: int)    ## host: one peer reported ready for the current level
enum PeerState { CONNECTING, WELCOMED, LOADING, IN_GAME }
const LEVEL_BARRIER_TIMEOUT := 10.0
const NO_LEVEL := 255
const PING_INTERVAL := 0.5
## Longest name a peer keeps, in characters. Longer ones are cut when the host hears them (HELLO) and
## when a guest reads the peer list. A receive-side cap, not a wire change.
const MAX_NAME_LEN := 32
## A local frame longer than this (seconds) was a pause of our own (a hidden tab, a debugger), so the
## host's silence is counted from the end of it.
const FRAME_GAP_RESET_S := 2.0
@export var isolated_multiplayer := false   ## give this subtree its own SceneMultiplayer (tests, local multi-session)
@export var player_name := "player"
@export var spawnable_scenes: Array[PackedScene] = []
@export var levels: Array[PackedScene] = []   ## optional: levels the session can switch between by index
var level_root: Node        ## where dynamic entities are added (the current level instance)
var level_container: Node   ## where level instances are placed when `levels` is used
var current_level := NO_LEVEL
var level_generation := 0
var _level_barrier_open := false
var _level_barrier_t := 0.0
var transport: NetTransport
var time: NetTime
var registry := NetRegistry.new()
var is_host := false
var local_id := 0
var active := false
var peers := {}   # id -> {"state": PeerState, "name": String, "rtt_ms": float, "ready": bool}
## 16 random bytes that identify this player across reconnects. Persist it (identity_path) to
## survive a crash; leave it per-process for throwaway instances.
var identity := PackedByteArray()
var identity_path := ""   ## e.g. "user://roomcode_identity.bin"; loaded/saved in load_identity()
## Host: consulted before a client's named event goes on to anyone but the host, as
## `func(name: String, args: Array, from: int) -> bool`. Return false to drop the event: it is not
## relayed, and a broadcast (to = 0) is not delivered on the host either, so only its sender (which
## delivers its own copy locally) sees it. Events a client addresses to the host alone skip the
## filter. Unset (the default) relays everything. Host-only effect events, for example:
## `Roomcode.relay_filter = func(name, _args, _from): return not name.begins_with("fx_")`
var relay_filter := Callable()
var _identities := {}     # host: identity hex -> {"peer": int, "persist": Dictionary}
var _event_handlers := {} # name -> Array[Callable]
var stats := {"in_bps": 0.0, "out_bps": 0.0, "in_pps": 0.0, "out_pps": 0.0}
var _mp: SceneMultiplayer
var _handlers := {}
var _w := NetPacketWriter.new()
var _r := NetPacketReader.new()
var _dynamic := {}    # id -> {"scene": int, "owner": int, "args": PackedByteArray}
var _ping_timer := 0.0
var _last_pong_ms := 0    # guest: when the host last answered (or the baseline after a connect or a local pause)
var _last_frame_ms := 0   # the previous frame's time, to tell a pause of our own from a silent host
var debug_ping := false
var debug_dispatch := false
var _acc := {"in_b": 0, "out_b": 0, "in_p": 0, "out_p": 0, "t": 0.0}
var _tree_bound := false
var _peer_bound := false
var _priority := {}   # peer id -> {entity id -> accumulated priority}
var stats_snapshot := {"entries": 0, "deferred": 0, "packets": 0}

# ---------------------------------------------------------------- lifecycle

func _init() -> void:
	# Created here, not in _ready, because children (entities) are readied before their parents.
	time = NetTime.new()
	time.name = "NetTime"
	add_child(time)
	time.ticked.connect(_on_tick)
	identity = Crypto.new().generate_random_bytes(16)

func _enter_tree() -> void:
	if _tree_bound:
		return
	_tree_bound = true
	if isolated_multiplayer:
		_mp = SceneMultiplayer.new()
		get_tree().set_multiplayer(_mp, get_path())
	else:
		_mp = get_tree().get_multiplayer(get_path()) as SceneMultiplayer
	_mp.peer_connected.connect(_on_peer_connected)
	_mp.peer_disconnected.connect(_on_peer_disconnected)
	_mp.connected_to_server.connect(_on_connected_to_server)
	_mp.connection_failed.connect(_on_connection_failed)
	_mp.server_disconnected.connect(_on_server_disconnected)
	_mp.peer_packet.connect(_on_peer_packet)

func _process(delta: float) -> void:
	if transport:
		transport.poll()
	if not active:
		return
	var now_ms := Time.get_ticks_msec()
	if now_ms - _last_frame_ms > int(FRAME_GAP_RESET_S * 1000.0):
		_last_pong_ms = now_ms
	_last_frame_ms = now_ms
	_acc["t"] += delta
	if _acc["t"] >= 1.0:
		stats["in_bps"] = _acc["in_b"] / _acc["t"]
		stats["out_bps"] = _acc["out_b"] / _acc["t"]
		stats["in_pps"] = _acc["in_p"] / _acc["t"]
		stats["out_pps"] = _acc["out_p"] / _acc["t"]
		_acc = {"in_b": 0, "out_b": 0, "in_p": 0, "out_p": 0, "t": 0.0}
	_process_levels(delta)
	if not is_host and local_id > 0:
		_ping_timer += delta
		if _ping_timer >= PING_INTERVAL:
			_ping_timer = 0.0
			_w.clear(); _w.put_u8(NetSchema.Packet.PING); _w.put_u32(Time.get_ticks_msec())
			# Reliable: retransmits are rare, and the acknowledgements keep ENet's throttle healthy.
			send(_w.bytes(), 1, NetSchema.CH_EVENT, true)
			if debug_ping:
				print("roomcode ping sent t=%.2f fps=%d delta=%.3f" % [Time.get_ticks_msec() / 1000.0, Engine.get_frames_per_second(), delta])

## Start hosting on a transport. `opts` is a Dictionary or a NetOptions (see NetOptions for every key:
## port, max_peers, signal_url, ice_policy, latency_ms, jitter_ms, loss, lag_sim...). Returns the transport's
## error. Async transports (WebRTC, Steam) become ready later: listen to session_started / transport.room_created.
func host(t: NetTransport, opts = {}) -> Error:
	opts = NetOptions.to_dictionary(opts)
	if active:
		push_error("roomcode: host() while a session is active; call leave() first")
		return ERR_ALREADY_IN_USE
	if not levels.is_empty() and level_container == null:
		push_error("roomcode: `levels` is set but `level_container` is not; change_level would have nowhere to put the scene")
	var err := t.host(opts)
	if err != OK:
		return err
	transport = t
	_bind_transport()
	is_host = true
	local_id = 1
	active = true
	time.is_authority = true
	time.reset_alignment()
	peers[1] = {"state": PeerState.IN_GAME, "name": player_name, "rtt_ms": 0.0, "joined": true, "ready": false}
	_identities[identity.hex_encode()] = {"peer": 1, "persist": {}}
	session_started.emit(true)
	peer_joined.emit(1)
	return OK

## Join a host on a transport. `opts` as for host(), plus `address` (ENet), `code` (WebRTC room or Steam
## lobby id). Returns the transport's error; connection failures arrive as session_ended(reason).
func join(t: NetTransport, opts = {}) -> Error:
	opts = NetOptions.to_dictionary(opts)
	if active:
		push_error("roomcode: join() while a session is active; call leave() first")
		return ERR_ALREADY_IN_USE
	if not levels.is_empty() and level_container == null:
		push_error("roomcode: `levels` is set but `level_container` is not; the host's level cannot be loaded here")
	var err := t.join(opts)
	if err != OK:
		return err
	transport = t
	_bind_transport()
	is_host = false
	local_id = 0
	active = true
	time.is_authority = false
	time.reset_alignment()
	_last_pong_ms = Time.get_ticks_msec()
	_last_frame_ms = _last_pong_ms
	return OK

## Async transports (WebRTC) produce their peer after signaling; bind when it exists.
func _bind_transport() -> void:
	transport.failed.connect(func(reason: String): leave(reason))
	if transport.peer:
		_bind_peer()
	else:
		transport.peer_ready.connect(_bind_peer, CONNECT_ONE_SHOT)

func _bind_peer() -> void:
	if transport == null or transport.peer == null:
		return
	_mp.multiplayer_peer = transport.peer
	_peer_bound = true

## Leave the session (host: ends it for everyone). Emits session_ended(reason) and despawns dynamic entities.
func leave(reason: String = "left") -> void:
	if not active:
		return
	active = false
	_peer_bound = false
	if transport:
		transport.leave()
	_mp.multiplayer_peer = OfflineMultiplayerPeer.new()
	peers.clear()
	_identities.clear()
	_on_left()
	local_id = 0
	is_host = false
	session_ended.emit(reason)

## Load (or create and save) a persistent identity so a crashed player rejoins as themselves.
func load_identity(path: String = "user://roomcode_identity.bin") -> void:
	identity_path = path
	if FileAccess.file_exists(path):
		var f := FileAccess.open(path, FileAccess.READ)
		if f and f.get_length() == 16:
			identity = f.get_buffer(16)
			return
	var w := FileAccess.open(path, FileAccess.WRITE)
	if w:
		w.store_buffer(identity)

## Host: per-identity storage that survives a reconnect (score, slot, loadout...). Game code
## writes into the returned Dictionary; peer_rejoined tells it when to read it back.
func persist(peer: int) -> Dictionary:
	for h in _identities:
		if _identities[h]["peer"] == peer:
			return _identities[h]["persist"]
	var d := {}
	_identities["peer:%d" % peer] = {"peer": peer, "persist": d}
	return d

## Host: tell a peer why, then drop it. `ban` also keeps its address out of a listed (public) room
## until the room closes; other transports ignore it.
func kick(id: int, reason: String = "kicked", ban: bool = false) -> void:
	if not is_host:
		push_warning("roomcode: only the host can kick")
		return
	if id == local_id or not peers.has(id):
		return
	_dismiss(id, reason)
	if transport:
		transport.kick(id, ban)

## Host: KICKED with the reason, then the disconnect once it has had time to arrive.
func _dismiss(id: int, reason: String) -> void:
	_w.clear(); _w.put_u8(NetSchema.Packet.KICKED); _w.put_string(reason)
	send(_w.bytes(), id, NetSchema.CH_EVENT, true)
	get_tree().create_timer(0.5).timeout.connect(func():
		if active and _mp.multiplayer_peer and peers.has(id):
			_mp.multiplayer_peer.disconnect_peer(id))

## Host of a listed (public) room: may strangers come in now, and the table's stage
## (^[a-z_]{1,12}$). Call it on every change; the transport repeats it as the table's liveness beat.
## Does nothing in rooms that are not listed.
func set_listing(open: bool, stage: String) -> void:
	if not is_host:
		push_warning("roomcode: only the host can set the listing")
		return
	if transport:
		transport.set_listing(open, stage)

## Guest: seconds since the host last answered a ping (pings go out every PING_INTERVAL), 0 on the
## host and before the connection is up. A stretch in which this peer's own frames stopped for
## FRAME_GAP_RESET_S or more (a paused tab) does not count: the baseline restarts after it.
func host_silent_s() -> float:
	if is_host or not active or local_id == 0:
		return 0.0
	return (Time.get_ticks_msec() - _last_pong_ms) / 1000.0

## Lobby readiness. Every peer sees the flags through PEER_LIST; the host decides what "ready" gates.
func set_ready(ready: bool) -> void:
	if not active or local_id == 0 or not peers.has(local_id):
		return
	peers[local_id]["ready"] = ready
	if is_host:
		_broadcast_peer_list()
		peers_changed.emit()
	else:
		_w.clear(); _w.put_u8(NetSchema.Packet.READY); _w.put_u8(1 if ready else 0)
		send(_w.bytes(), 1, NetSchema.CH_EVENT, true)

## Lobby ready flag of a peer, as last broadcast by the host.
func is_ready(id: int) -> bool:
	return bool(peers.get(id, {}).get("ready", false))

## Every peer, host included, has set_ready(true).
func all_ready() -> bool:
	for id in peers:
		if not peers[id].get("ready", false):
			return false
	return not peers.is_empty()

## PeerState of a peer, or -1 if unknown. Clients know other peers' states from PEER_LIST.
func peer_state(id: int) -> int:
	return peers.get(id, {}).get("state", -1)

## Ids of every other peer that is IN_GAME (host: who gets snapshots and broadcasts).
func in_game_peers() -> Array:
	var out := []
	for id in peers:
		if peers[id]["state"] == PeerState.IN_GAME and id != local_id:
			out.append(id)
	return out

# ---------------------------------------------------------------- transport callbacks

func _on_peer_connected(id: int) -> void:
	if transport:
		transport.on_peer_connected(id)
	if is_host:
		peers[id] = {"state": PeerState.CONNECTING, "name": "", "rtt_ms": 0.0}

func _on_peer_disconnected(id: int) -> void:
	if transport:
		transport.on_peer_disconnected(id)
	if not is_host:
		return
	if peers.has(id):
		var was_in_game: bool = peers[id]["state"] == PeerState.IN_GAME
		peers.erase(id)
		_on_peer_gone(id, was_in_game)

func _on_connected_to_server() -> void:
	local_id = _mp.get_unique_id()
	_last_pong_ms = Time.get_ticks_msec()
	_last_frame_ms = _last_pong_ms
	if debug_ping:
		print("roomcode connected_to_server t=%.2f" % (Time.get_ticks_msec() / 1000.0))
	if transport:
		transport.on_connected()
	_w.clear()
	_w.put_u8(NetSchema.Packet.HELLO)
	_w.put_u16(NetSchema.PROTOCOL_VERSION)
	_w.put_string(player_name)
	_w.put_bytes(identity)
	send(_w.bytes(), 1, NetSchema.CH_EVENT, true)

func _on_connection_failed() -> void:
	leave("connection_failed")

func _on_server_disconnected() -> void:
	leave("host_left")

# ---------------------------------------------------------------- raw channel

## Raw packet to one peer on a channel (CH_SNAPSHOT, CH_EVENT, CH_VOICE). The first byte is the packet
## type; see NetSchema.Packet. Game code normally uses send_event or NetState instead. A peer whose
## connection the transport already reports closed is skipped: when two peers drop in the same
## frame, what the first one's peer_left handlers send must not go to the second.
func send(bytes: PackedByteArray, to: int, channel: int, reliable: bool) -> void:
	if not active or not _peer_bound:
		return
	if to > 0 and transport and not transport.is_peer_connected(to):
		return
	var mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE if reliable else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	_mp.send_bytes(bytes, to, mode, channel)
	_acc["out_b"] += bytes.size()
	_acc["out_p"] += 1

## send() to every IN_GAME peer except `except`.
func broadcast_in_game(bytes: PackedByteArray, channel: int, reliable: bool, except: int = -1) -> void:
	for id in in_game_peers():
		if id != except:
			send(bytes, id, channel, reliable)

## Handle a raw packet type: `cb(from: int, r: NetPacketReader)`. Types below 100 are roomcode's.
func register_handler(type: int, cb: Callable) -> void:
	_handlers[type] = cb

func _on_peer_packet(from: int, packet: PackedByteArray) -> void:
	_acc["in_b"] += packet.size()
	_acc["in_p"] += 1
	if transport:
		transport.heard_from(from)
	if packet.size() < 1:
		return
	var r := NetPacketReader.new(packet)
	var type := r.get_u8()
	if NetSchema.is_entity_event(type):
		var id := r.get_u16()
		var e = registry.get_entity(id)
		if e:
			e.handle_event(type, from, r)
		return
	var cb: Callable = _handlers.get(type, Callable())
	if debug_dispatch and type == NetSchema.Packet.VOICE:
		print("roomcode dispatch VOICE from=%d size=%d handler=%s" % [from, packet.size(), str(cb.is_valid())])
	if cb.is_valid():
		cb.call(from, r)

## Entity-scoped reliable event: [type][id][payload...]
func send_entity_event(entity: NetEntity, type: int, payload: PackedByteArray, to: int, reliable: bool = true) -> void:
	var w := NetPacketWriter.new()
	w.put_u8(type)
	w.put_u16(entity.net_id)
	w.put_bytes_raw(payload)
	send(w.bytes(), to, NetSchema.CH_EVENT if reliable else NetSchema.CH_SNAPSHOT, reliable)

## Entity-scoped reliable event to every IN_GAME peer except `except`; see send_entity_event.
func broadcast_entity_event(entity: NetEntity, type: int, payload: PackedByteArray, except: int = -1) -> void:
	var w := NetPacketWriter.new()
	w.put_u8(type)
	w.put_u16(entity.net_id)
	w.put_bytes_raw(payload)
	broadcast_in_game(w.bytes(), NetSchema.CH_EVENT, true, except)

# ---------------------------------------------------------------- handshake, ping, peer list

func _on_hello(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	var version := r.get_u16()
	var pname := clean_name(r.get_string())
	if version != NetSchema.PROTOCOL_VERSION:
		push_warning("roomcode: peer %d runs protocol %d and this build %d; both need the same version of the game. Disconnecting it (\"version_mismatch\")" % [from, version, NetSchema.PROTOCOL_VERSION])
		_dismiss(from, "version_mismatch")
		return
	var token := r.get_bytes() if r.remaining() >= 2 else PackedByteArray()
	peers[from]["name"] = pname
	peers[from]["state"] = PeerState.LOADING
	peers[from]["joined"] = false
	peers[from]["ready"] = false
	# Same identity as an earlier peer that is gone: this is a reconnect.
	var hex := token.hex_encode() if token.size() == 16 else "peer:%d" % from
	if _identities.has(hex):
		var prev: int = _identities[hex]["peer"]
		if prev != from and not peers.has(prev):
			peers[from]["rejoined_from"] = prev
			_identities[hex]["peer"] = from
		elif prev != from:
			_identities["peer:%d" % from] = {"peer": from, "persist": {}}   # a second instance with the same token
	else:
		_identities[hex] = {"peer": from, "persist": {}}
	_w.clear()
	_w.put_u8(NetSchema.Packet.WELCOME)
	_w.put_u32(from)
	_w.put_u32(time.tick)
	_w.put_u8(current_level if levels.size() > 0 else NO_LEVEL)
	_w.put_u16(level_generation)
	_w.put_u32(registry.static_signature())
	_w.put_f32(NetSchema.world_bound())   # the peer checks it decodes positions as wide as we encode them
	send(_w.bytes(), from, NetSchema.CH_EVENT, true)
	# The peer loads the level (or skips if none) and answers LEVEL_READY; then it gets spawns.

func _on_ping(from: int, r: NetPacketReader) -> void:
	if not is_host:
		return
	var client_ms := r.get_u32()
	if debug_ping:
		print("roomcode ping recv from=%d t=%.2f" % [from, Time.get_ticks_msec() / 1000.0])
	_w.clear()
	_w.put_u8(NetSchema.Packet.PONG)
	_w.put_u32(client_ms)
	_w.put_f32(time.tick_float())
	send(_w.bytes(), from, NetSchema.CH_EVENT, true)

func _on_pong(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var sent_ms := r.get_u32()
	var host_tick := r.get_f32()
	_last_pong_ms = Time.get_ticks_msec()
	var rtt := float(_last_pong_ms - sent_ms)
	if debug_ping:
		print("roomcode pong recv t=%.2f rtt=%.0f" % [Time.get_ticks_msec() / 1000.0, rtt])
	time.adopt(host_tick, rtt)
	if peers.has(1):
		peers[1]["rtt_ms"] = time.rtt_ms
	else:
		peers[1] = {"state": PeerState.IN_GAME, "name": "host", "rtt_ms": time.rtt_ms}

func _on_ready_flag(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	peers[from]["ready"] = r.get_u8() != 0
	_broadcast_peer_list()
	peers_changed.emit()

func _broadcast_peer_list() -> void:
	if not is_host:
		return
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.PEER_LIST)
	var ids := peers.keys()
	ids.sort()
	w.put_u16(ids.size())
	for id in ids:
		w.put_u32(id); w.put_string(String(peers[id].get("name", "")))
		w.put_u8(1 if peers[id].get("ready", false) else 0); w.put_u8(int(peers[id]["state"]))
	# Everyone welcomed or beyond gets the list, so lobbies fill in while others are still loading.
	for id in peers:
		if id != local_id and int(peers[id]["state"]) >= PeerState.LOADING:
			send(w.bytes(), id, NetSchema.CH_EVENT, true)

func _on_peer_list(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var n := r.get_u16()
	var seen := {}
	for i in n:
		var id := r.get_u32()
		var pname := clean_name(r.get_string())
		var ready := r.get_u8() != 0
		var st := r.get_u8()
		seen[id] = true
		if not peers.has(id):
			peers[id] = {"state": st, "name": pname, "rtt_ms": 0.0, "ready": ready}
		else:
			peers[id]["state"] = st; peers[id]["name"] = pname; peers[id]["ready"] = ready
	for id in peers.keys():
		if not seen.has(id):
			peers.erase(id)
	peers_changed.emit()

func _on_kicked(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var reason := r.get_string()
	kicked.emit(reason)
	leave(reason)

# ---------------------------------------------------------------- named events

## Named events with any args (Variant-encoded). to = 0 reaches everyone, including the sender
## (delivered locally at once). Clients route through the host, which drops what relay_filter rejects.
func send_event(name: String, args: Array = [], to: int = 0, reliable: bool = true) -> void:
	if not active or local_id == 0:
		return
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.EVENT); w.put_u32(local_id); w.put_u32(to)
	w.put_string(name); w.put_bytes(var_to_bytes(args))
	var channel := NetSchema.CH_EVENT if reliable else NetSchema.CH_SNAPSHOT
	if is_host:
		if to == 0:
			broadcast_in_game(w.bytes(), channel, reliable)
			_deliver_event(name, args, local_id)
		elif to == local_id:
			_deliver_event(name, args, local_id)
		else:
			send(w.bytes(), to, channel, reliable)
	else:
		send(w.bytes(), 1, channel, reliable)
		if to == 0:
			_deliver_event(name, args, local_id)

## Handle a named event: `cb` is called with the event's arguments (see send_event).
func on_event(name: String, cb: Callable) -> void:
	if not _event_handlers.has(name):
		_event_handlers[name] = []
	_event_handlers[name].append(cb)

## Remove an on_event handler.
func off_event(name: String, cb: Callable) -> void:
	if _event_handlers.has(name):
		_event_handlers[name].erase(cb)

func _deliver_event(name: String, args: Array, from: int) -> void:
	event_received.emit(name, args, from)
	for cb in _event_handlers.get(name, []):
		(cb as Callable).callv(args)

func _on_event(from: int, r: NetPacketReader) -> void:
	var origin := r.get_u32()
	var to := r.get_u32()
	var name := r.get_string()
	var args = bytes_to_var(r.get_bytes())
	if not (args is Array):
		return
	if is_host:
		if origin != from:
			return
		if (to == 0 or (to != local_id and peers.has(to))) and not _relay_allowed(name, args, from):
			return
		if to == 0:
			var w := NetPacketWriter.new()
			w.put_u8(NetSchema.Packet.EVENT); w.put_u32(origin); w.put_u32(0)
			w.put_string(name); w.put_bytes(var_to_bytes(args))
			broadcast_in_game(w.bytes(), NetSchema.CH_EVENT, true, from)
			_deliver_event(name, args, origin)
		elif to == local_id:
			_deliver_event(name, args, origin)
		elif peers.has(to):
			var w := NetPacketWriter.new()
			w.put_u8(NetSchema.Packet.EVENT); w.put_u32(origin); w.put_u32(to)
			w.put_string(name); w.put_bytes(var_to_bytes(args))
			send(w.bytes(), to, NetSchema.CH_EVENT, true)
	elif from == 1:
		_deliver_event(name, args, origin)

func _relay_allowed(name: String, args: Array, from: int) -> bool:
	return not relay_filter.is_valid() or bool(relay_filter.call(name, args, from))

# ---------------------------------------------------------------- hooks for the layers above

## Levels layer: the level barrier timer.
func _process_levels(_delta: float) -> void:
	pass

## Entities layer: a peer is gone; clean up what it owned, then emit peer_left and re-check barriers.
func _on_peer_gone(_id: int, _was_in_game: bool) -> void:
	pass

## Entities layer: the session ended locally; free dynamic entities.
func _on_left() -> void:
	pass

## Snapshots layer: the tick.
func _on_tick(_tick: int) -> void:
	pass

# ---------------------------------------------------------------- helpers

## A peer's name as the session keeps it: control characters (C0), zero-width and direction marks
## (U+200B to U+200F), and bidirectional overrides and isolates (U+202A to U+202E, U+2066 to U+2069)
## removed, then cut to MAX_NAME_LEN characters.
static func clean_name(raw: String) -> String:
	var out := ""
	for i in raw.length():
		var c := raw.unicode_at(i)
		if c < 0x20 or (c >= 0x200B and c <= 0x200F) or (c >= 0x202A and c <= 0x202E) or (c >= 0x2066 and c <= 0x2069):
			continue
		out += raw[i]
		if out.length() >= MAX_NAME_LEN:
			break
	return out

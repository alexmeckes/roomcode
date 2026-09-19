class_name NetSession
extends Node
## The session: owns the transport, the clock, the registry, the handshake, ping, spawn events and
## the per-tick snapshot exchange. Replication rides on SceneMultiplayer's raw byte channel so
## Godot's own @rpc keeps working alongside it.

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
var identity_path := ""   ## e.g. "user://netkit_identity.bin"; loaded/saved in load_identity()
var _identities := {}     # host: identity hex -> {"peer": int, "persist": Dictionary}
var _event_handlers := {} # name -> Array[Callable]
var stats := {"in_bps": 0.0, "out_bps": 0.0, "in_pps": 0.0, "out_pps": 0.0}

var _mp: SceneMultiplayer
var _handlers := {}
var _w := NetPacketWriter.new()
var _r := NetPacketReader.new()
var _dynamic := {}    # id -> {"scene": int, "owner": int, "args": PackedByteArray}
var _ping_timer := 0.0
var debug_ping := false
var debug_dispatch := false
var _acc := {"in_b": 0, "out_b": 0, "in_p": 0, "out_p": 0, "t": 0.0}

static func find_for(node: Node) -> NetSession:
	var n := node.get_parent()
	while n:
		if n is NetSession:
			return n
		n = n.get_parent()
	var root := (Engine.get_main_loop() as SceneTree).root
	var auto := root.get_node_or_null("Net")
	return auto as NetSession

var _tree_bound := false
var _peer_bound := false

func _init() -> void:
	# Created here, not in _ready, because children (entities) are readied before their parents.
	time = NetTime.new()
	time.name = "NetTime"
	add_child(time)
	time.ticked.connect(_on_tick)
	_register_core_handlers()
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
	_acc["t"] += delta
	if _acc["t"] >= 1.0:
		stats["in_bps"] = _acc["in_b"] / _acc["t"]
		stats["out_bps"] = _acc["out_b"] / _acc["t"]
		stats["in_pps"] = _acc["in_p"] / _acc["t"]
		stats["out_pps"] = _acc["out_p"] / _acc["t"]
		_acc = {"in_b": 0, "out_b": 0, "in_p": 0, "out_p": 0, "t": 0.0}
	if is_host and _level_barrier_open:
		_level_barrier_t += delta
		if _level_barrier_t >= LEVEL_BARRIER_TIMEOUT:
			_finish_level_barrier()
	if not is_host and local_id > 0:
		_ping_timer += delta
		if _ping_timer >= PING_INTERVAL:
			_ping_timer = 0.0
			_w.clear(); _w.put_u8(NetSchema.Packet.PING); _w.put_u32(Time.get_ticks_msec())
			# Reliable: retransmits are rare, and the acknowledgements keep ENet's throttle healthy.
			send(_w.bytes(), 1, NetSchema.CH_EVENT, true)
			if debug_ping:
				print("netkit ping sent t=%.2f fps=%d delta=%.3f" % [Time.get_ticks_msec() / 1000.0, Engine.get_frames_per_second(), delta])

# ---------------------------------------------------------------- lifecycle

## Start hosting on a transport. `opts` is a Dictionary or a NetOptions (see NetOptions for every key:
## port, max_peers, signal_url, ice_policy, latency_ms, jitter_ms, loss, lag_sim...). Returns the transport's
## error. Async transports (WebRTC, Steam) become ready later: listen to session_started / transport.room_created.
func host(t: NetTransport, opts = {}) -> Error:
	opts = NetOptions.to_dictionary(opts)
	if active:
		push_error("netkit: host() while a session is active; call leave() first")
		return ERR_ALREADY_IN_USE
	if not levels.is_empty() and level_container == null:
		push_error("netkit: `levels` is set but `level_container` is not; change_level would have nowhere to put the scene")
	var err := t.host(opts)
	if err != OK:
		return err
	transport = t
	_bind_transport()
	is_host = true
	local_id = 1
	active = true
	time.is_authority = true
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
		push_error("netkit: join() while a session is active; call leave() first")
		return ERR_ALREADY_IN_USE
	if not levels.is_empty() and level_container == null:
		push_error("netkit: `levels` is set but `level_container` is not; the host's level cannot be loaded here")
	var err := t.join(opts)
	if err != OK:
		return err
	transport = t
	_bind_transport()
	is_host = false
	local_id = 0
	active = true
	time.is_authority = false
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
	_despawn_all_dynamic()
	local_id = 0
	is_host = false
	session_ended.emit(reason)

## Load (or create and save) a persistent identity so a crashed player rejoins as themselves.
func load_identity(path: String = "user://netkit_identity.bin") -> void:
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

## Host: tell a peer why, then drop it.
func kick(id: int, reason: String = "kicked") -> void:
	if not is_host:
		push_warning("netkit: only the host can kick")
		return
	if id == local_id or not peers.has(id):
		return
	_w.clear(); _w.put_u8(NetSchema.Packet.KICKED); _w.put_string(reason)
	send(_w.bytes(), id, NetSchema.CH_EVENT, true)
	if transport:
		transport.kick(id)
	get_tree().create_timer(0.5).timeout.connect(func():
		if active and _mp.multiplayer_peer and peers.has(id):
			_mp.multiplayer_peer.disconnect_peer(id))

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

## Named events with any args (Variant-encoded). to = 0 reaches everyone, including the sender
## (delivered locally at once). Clients route through the host.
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

func _on_kicked(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var reason := r.get_string()
	kicked.emit(reason)
	leave(reason)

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
		var pname := r.get_string()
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
	if not is_host:
		return
	if peers.has(id):
		var was_in_game: bool = peers[id]["state"] == PeerState.IN_GAME
		peers.erase(id)
		_priority.erase(id)
		for e in registry.all():
			e.on_peer_left(id)
		# Despawn everything owned by that peer.
		for did in _dynamic.keys():
			if _dynamic[did]["owner"] == id:
				despawn(did)
		if was_in_game:
			peer_left.emit(id)
		_broadcast_peer_list()
		peers_changed.emit()
		_check_level_barrier()

func _on_connected_to_server() -> void:
	local_id = _mp.get_unique_id()
	if debug_ping:
		print("netkit connected_to_server t=%.2f" % (Time.get_ticks_msec() / 1000.0))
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
## type; see NetSchema.Packet. Game code normally uses send_event or NetState instead.
func send(bytes: PackedByteArray, to: int, channel: int, reliable: bool) -> void:
	if not active or not _peer_bound:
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

## Handle a raw packet type: `cb(from: int, r: NetPacketReader)`. Types below 100 are netkit's.
func register_handler(type: int, cb: Callable) -> void:
	_handlers[type] = cb

func _on_peer_packet(from: int, packet: PackedByteArray) -> void:
	_acc["in_b"] += packet.size()
	_acc["in_p"] += 1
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
		print("netkit dispatch VOICE from=%d size=%d handler=%s" % [from, packet.size(), str(cb.is_valid())])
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

# ---------------------------------------------------------------- core handlers

func _register_core_handlers() -> void:
	register_handler(NetSchema.Packet.HELLO, _on_hello)
	register_handler(NetSchema.Packet.WELCOME, _on_welcome)
	register_handler(NetSchema.Packet.PING, _on_ping)
	register_handler(NetSchema.Packet.PONG, _on_pong)
	register_handler(NetSchema.Packet.SPAWN, _on_spawn)
	register_handler(NetSchema.Packet.DESPAWN, _on_despawn)
	register_handler(NetSchema.Packet.SNAPSHOT, _on_snapshot)
	register_handler(NetSchema.Packet.LEVEL_CHANGE, _on_level_change)
	register_handler(NetSchema.Packet.LEVEL_READY, _on_level_ready)
	register_handler(NetSchema.Packet.READY, _on_ready_flag)
	register_handler(NetSchema.Packet.PEER_LIST, _on_peer_list)
	register_handler(NetSchema.Packet.KICKED, _on_kicked)
	register_handler(NetSchema.Packet.EVENT, _on_event)

func _on_hello(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	var version := r.get_u16()
	var pname := r.get_string()
	if version != NetSchema.PROTOCOL_VERSION:
		push_warning("netkit: peer %d protocol %d != %d, disconnecting" % [from, version, NetSchema.PROTOCOL_VERSION])
		_mp.multiplayer_peer.disconnect_peer(from)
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
	send(_w.bytes(), from, NetSchema.CH_EVENT, true)
	# The peer loads the level (or skips if none) and answers LEVEL_READY; then it gets spawns.

func _on_welcome(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	local_id = r.get_u32()
	time.tick = r.get_u32()
	var index := r.get_u8()
	var generation := r.get_u16()
	var host_sig := r.get_u32() if r.remaining() >= 4 else 0
	session_started.emit(false)
	if index != NO_LEVEL and levels.size() > index:
		_load_level_locally(index, generation)
	_check_static_signature(host_sig)
	_send_level_ready(generation)

## Static entity ids only line up if every peer readies the same NetEntity nodes in the same order.
## The host's signature comes with WELCOME and LEVEL_CHANGE; a mismatch here means a level differs
## between builds, or a NetEntity was added before or after the others on one side only.
func _check_static_signature(host_sig: int) -> void:
	var mine := registry.static_signature()
	if host_sig != 0 and mine != host_sig:
		push_error("netkit: static entity order differs from the host (mine %08x, host %08x). Entities here: %s" % [mine, host_sig, registry.static_listing()])

func _send_level_ready(generation: int) -> void:
	_w.clear()
	_w.put_u8(NetSchema.Packet.LEVEL_READY)
	_w.put_u16(generation)
	_w.put_u32(registry.static_signature())
	send(_w.bytes(), 1, NetSchema.CH_EVENT, true)

func _on_ping(from: int, r: NetPacketReader) -> void:
	if not is_host:
		return
	var client_ms := r.get_u32()
	if debug_ping:
		print("netkit ping recv from=%d t=%.2f" % [from, Time.get_ticks_msec() / 1000.0])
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
	var rtt := float(Time.get_ticks_msec() - sent_ms)
	if debug_ping:
		print("netkit pong recv t=%.2f rtt=%.0f" % [Time.get_ticks_msec() / 1000.0, rtt])
	time.adopt(host_tick, rtt)
	if peers.has(1):
		peers[1]["rtt_ms"] = time.rtt_ms
	else:
		peers[1] = {"state": PeerState.IN_GAME, "name": "host", "rtt_ms": time.rtt_ms}

# ---------------------------------------------------------------- levels

## Host: switch every peer to levels[index]. Peers load, report ready, then level_ready fires.
func change_level(index: int) -> void:
	if not is_host:
		push_warning("netkit: only the host changes levels")
		return
	if index < 0 or index >= levels.size():
		push_error("netkit: change_level(%d) but `levels` has %d entries" % [index, levels.size()])
		return
	level_generation += 1
	for id in peers:
		if id != local_id:
			peers[id]["state"] = PeerState.LOADING
	_load_level_locally(index, level_generation)
	var sig := registry.static_signature()
	for id in peers:
		if id != local_id:
			_w.clear()
			_w.put_u8(NetSchema.Packet.LEVEL_CHANGE)
			_w.put_u8(index)
			_w.put_u16(level_generation)
			_w.put_u32(sig)
			send(_w.bytes(), id, NetSchema.CH_EVENT, true)
	_level_barrier_open = true
	_level_barrier_t = 0.0
	_check_level_barrier()

## Load a level on this peer without networking (initial level before hosting or joining).
func load_level(index: int) -> void:
	_load_level_locally(index, level_generation)

func _load_level_locally(index: int, generation: int) -> void:
	if level_container == null:
		push_error("netkit: level_container not set")
		return
	if level_root and is_instance_valid(level_root) and level_root.get_parent() == level_container:
		level_root.free()   # immediate, so every entity unregisters before the new scene numbers itself
	level_root = null
	_dynamic.clear()
	_priority.clear()
	registry.reset_static()
	current_level = index
	level_generation = generation
	var lvl := levels[index].instantiate()
	lvl.name = "Level"
	level_container.add_child(lvl)
	level_root = lvl
	level_loaded.emit(index)

func _on_level_change(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var index := r.get_u8()
	var generation := r.get_u16()
	var host_sig := r.get_u32() if r.remaining() >= 4 else 0
	if index < levels.size():
		_load_level_locally(index, generation)
	_check_static_signature(host_sig)
	_send_level_ready(generation)

func _on_level_ready(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	var generation := r.get_u16()
	var peer_sig := r.get_u32() if r.remaining() >= 4 else 0
	if generation != level_generation:
		return  # stale: the peer answered an older change
	if peer_sig != 0 and peer_sig != registry.static_signature():
		push_error("netkit: peer %d (%s) readied a different set of static entities than the host (theirs %08x, ours %08x); ids will not line up. Host has: %s" % [from, peers[from].get("name", ""), peer_sig, registry.static_signature(), registry.static_listing()])
	# Replay dynamic entities for a peer entering the level, then admit it.
	for id in _dynamic:
		send(_spawn_packet(id), from, NetSchema.CH_EVENT, true)
	peers[from]["state"] = PeerState.IN_GAME
	if not peers[from].get("joined", false):
		peers[from]["joined"] = true
		if peers[from].has("rejoined_from"):
			peer_rejoined.emit(from, int(peers[from]["rejoined_from"]))
		peer_joined.emit(from)
	else:
		peer_level_ready.emit(from)
	_broadcast_peer_list()
	peers_changed.emit()
	_check_level_barrier()

func _check_level_barrier() -> void:
	if not _level_barrier_open:
		return
	for id in peers:
		if id != local_id and peers[id]["state"] != PeerState.IN_GAME:
			return
	_finish_level_barrier()

func _finish_level_barrier() -> void:
	_level_barrier_open = false
	level_ready.emit(current_level)

# ---------------------------------------------------------------- entities

## Called by NetEntity._ready. Static entities (net_id 0) get the next static id: the same on every peer
## only if every peer readies the same entities in the same order. Dynamic ids come from spawn().
func register_entity(e: NetEntity) -> void:
	if e.net_id == 0:
		e.net_id = registry.next_static_id()
	registry.add(e.net_id, e)
	entity_added.emit(e)

## Called by NetEntity._exit_tree.
func unregister_entity(e: NetEntity) -> void:
	if registry.get_entity(e.net_id) == e:
		registry.remove(e.net_id)
		entity_removed.emit(e)

## The player entity owned by a peer, if any.
func find_player(peer: int) -> NetPlayer:
	for e in registry.all():
		if e is NetPlayer and e.owner_peer == peer:
			return e
	return null

func _level() -> Node:
	return level_root if level_root else get_tree().current_scene

## Host only. Instantiates spawnable_scenes[scene_index] for everyone. Returns the entity.
func spawn(scene_index: int, owner: int, position: Vector3, args: PackedByteArray = PackedByteArray()) -> NetEntity:
	if not is_host:
		push_error("netkit: only the host spawns")
		return null
	if spawnable_scenes.is_empty():
		push_error("netkit: spawn() but `spawnable_scenes` is empty; list your player/prop scenes there (the index is what goes on the wire)")
		return null
	var id := registry.alloc_dynamic_id()
	var e := _instantiate(scene_index, id, owner, position, args)
	_dynamic[id] = {"scene": scene_index, "owner": owner, "pos": position, "args": args}
	broadcast_in_game(_spawn_packet(id), NetSchema.CH_EVENT, true)
	return e

## Host only. Frees a spawned entity's scene everywhere.
func despawn(id: int) -> void:
	if not is_host or not _dynamic.has(id):
		return
	_dynamic.erase(id)
	var e = registry.get_entity(id)
	if e and is_instance_valid(e.node):
		e.node.queue_free()
	_w.clear()
	_w.put_u8(NetSchema.Packet.DESPAWN)
	_w.put_u16(id)
	broadcast_in_game(_w.bytes(), NetSchema.CH_EVENT, true)

func _spawn_packet(id: int) -> PackedByteArray:
	var d: Dictionary = _dynamic[id]
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.SPAWN)
	w.put_u16(id)
	w.put_u8(d["scene"])
	w.put_u32(d["owner"])
	w.put_pos(d["pos"])
	w.put_bytes(d["args"])
	var e = registry.get_entity(id)
	if e:
		e.write_spawn_state(w)
	return w.bytes()

func _instantiate(scene_index: int, id: int, owner: int, position: Vector3, args: PackedByteArray) -> NetEntity:
	if scene_index < 0 or scene_index >= spawnable_scenes.size():
		push_error("netkit: bad spawnable scene index %d" % scene_index)
		return null
	var node := spawnable_scenes[scene_index].instantiate()
	var e := _find_entity_child(node)
	if e == null:
		push_error("netkit: spawnable scene %d (%s) needs a NetEntity (NetPlayer, NetProp, NetState...) as a direct child of its root" % [scene_index, spawnable_scenes[scene_index].resource_path])
		node.queue_free()
		return null
	e.net_id = id
	e.owner_peer = owner
	if node is Node3D:
		node.position = position
	if e.has_method("apply_spawn_args"):
		e.apply_spawn_args(args)
	_level().add_child(node)
	return e

func _find_entity_child(node: Node) -> NetEntity:
	for c in node.get_children():
		if c is NetEntity:
			return c
	return null

func _on_spawn(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var id := r.get_u16()
	var scene_index := r.get_u8()
	var owner := r.get_u32()
	var pos := r.get_pos()
	var args := r.get_bytes()
	if registry.has(id):
		return
	_dynamic[id] = {"scene": scene_index, "owner": owner, "pos": pos, "args": args}
	var e := _instantiate(scene_index, id, owner, pos, args)
	if e and r.remaining() > 0:
		e.read_spawn_state(r)

func _on_despawn(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	var id := r.get_u16()
	_dynamic.erase(id)
	var e = registry.get_entity(id)
	if e and is_instance_valid(e.node):
		e.node.queue_free()

func _despawn_all_dynamic() -> void:
	for id in _dynamic.keys():
		var e = registry.get_entity(id)
		if e and is_instance_valid(e.node):
			e.node.queue_free()
	_dynamic.clear()

# ---------------------------------------------------------------- snapshots

var _priority := {}   # peer id -> {entity id -> accumulated priority}
var stats_snapshot := {"entries": 0, "deferred": 0, "packets": 0}

func _on_tick(tick: int) -> void:
	if not active or local_id == 0:
		return
	var cap := NetSchema.snapshot_byte_cap()
	# Encode every candidate entry once; the same bytes go to every peer.
	var candidates: Array = []   # [entity, bytes]
	var entry := NetPacketWriter.new()
	for e in registry.all():
		var include: bool = e.should_send_from_host() if is_host else e.should_send_from_client()
		if not include:
			continue
		entry.clear()
		e.write_snapshot(entry, tick)
		if entry.size() == 0 or entry.size() > 255:
			continue
		candidates.append([e, entry.bytes()])
	if candidates.is_empty():
		return
	var targets: Array = in_game_peers() if is_host else [1]
	stats_snapshot["entries"] = candidates.size()
	stats_snapshot["deferred"] = 0
	stats_snapshot["packets"] = 0
	for t in targets:
		_send_snapshot_to(t, tick, candidates, cap)

## One peer's packet for this tick. If everything fits under the cap it is a single packet with every
## entry (the common case). Otherwise entries are ranked by accumulated priority and the lowest are
## deferred to a later tick, gaining priority while they wait.
func _send_snapshot_to(peer: int, tick: int, candidates: Array, cap: int) -> void:
	var total := 7
	for c in candidates:
		total += 4 + (c[1] as PackedByteArray).size()
	var chosen: Array = candidates
	if total > cap:
		var prio: Dictionary = _priority.get(peer, {})
		var ranked: Array = []
		for c in candidates:
			var e: NetEntity = c[0]
			var acc: float = prio.get(e.net_id, 0.0) + e.send_priority(peer)
			prio[e.net_id] = acc
			ranked.append([acc, c])
		ranked.sort_custom(func(a, b): return a[0] > b[0])
		chosen = []
		var used := 7
		for r in ranked:
			var size: int = 4 + (r[1][1] as PackedByteArray).size()
			if used + size <= cap:
				chosen.append(r[1])
				used += size
				prio[(r[1][0] as NetEntity).net_id] = 0.0
			else:
				stats_snapshot["deferred"] += 1
		_priority[peer] = prio
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.SNAPSHOT); w.put_u32(tick); w.put_u16(chosen.size())
	for c in chosen:
		var e: NetEntity = c[0]
		w.put_u16(e.net_id); w.put_u8(e.kind()); w.put_u8((c[1] as PackedByteArray).size()); w.put_bytes_raw(c[1])
	send(w.bytes(), peer, NetSchema.CH_SNAPSHOT, false)
	stats_snapshot["packets"] += 1

func _on_snapshot(from: int, r: NetPacketReader) -> void:
	var tick := r.get_u32()
	var count := r.get_u16()
	for i in count:
		if r.remaining() < 4:
			return
		var id := r.get_u16()
		var _kind := r.get_u8()
		var len := r.get_u8()
		var start := r.position()
		var e = registry.get_entity(id)
		if e and (is_host or from == 1):
			e.read_snapshot(from, tick, r)
		# Always land exactly at the end of the entry, whatever the entity consumed.
		r.seek(start + len)

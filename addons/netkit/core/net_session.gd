class_name NetSession
extends Node
## The session: owns the transport, the clock, the registry, the handshake, ping, spawn events and
## the per-tick snapshot exchange. Replication rides on SceneMultiplayer's raw byte channel so
## Godot's own @rpc keeps working alongside it.

signal session_started(is_host: bool)
signal session_ended(reason: String)
signal peer_joined(id: int)      ## welcomed and in game
signal peer_left(id: int)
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
var peers := {}   # id -> {"state": PeerState, "name": String, "rtt_ms": float}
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

func host(t: NetTransport, opts: Dictionary = {}) -> Error:
	var err := t.host(opts)
	if err != OK:
		return err
	transport = t
	_bind_transport()
	is_host = true
	local_id = 1
	active = true
	time.is_authority = true
	peers[1] = {"state": PeerState.IN_GAME, "name": player_name, "rtt_ms": 0.0, "joined": true}
	session_started.emit(true)
	peer_joined.emit(1)
	return OK

func join(t: NetTransport, opts: Dictionary = {}) -> Error:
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

func leave(reason: String = "left") -> void:
	if not active:
		return
	active = false
	_peer_bound = false
	if transport:
		transport.leave()
	_mp.multiplayer_peer = OfflineMultiplayerPeer.new()
	peers.clear()
	_despawn_all_dynamic()
	local_id = 0
	is_host = false
	session_ended.emit(reason)

func peer_state(id: int) -> int:
	return peers.get(id, {}).get("state", -1)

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
	send(_w.bytes(), 1, NetSchema.CH_EVENT, true)

func _on_connection_failed() -> void:
	leave("connection_failed")

func _on_server_disconnected() -> void:
	leave("host_left")

# ---------------------------------------------------------------- raw channel

func send(bytes: PackedByteArray, to: int, channel: int, reliable: bool) -> void:
	if not active or not _peer_bound:
		return
	var mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE if reliable else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	_mp.send_bytes(bytes, to, mode, channel)
	_acc["out_b"] += bytes.size()
	_acc["out_p"] += 1

func broadcast_in_game(bytes: PackedByteArray, channel: int, reliable: bool, except: int = -1) -> void:
	for id in in_game_peers():
		if id != except:
			send(bytes, id, channel, reliable)

func register_handler(type: int, cb: Callable) -> void:
	_handlers[type] = cb

func _on_peer_packet(from: int, packet: PackedByteArray) -> void:
	_acc["in_b"] += packet.size()
	_acc["in_p"] += 1
	if packet.size() < 1:
		return
	var r := NetPacketReader.new(packet)
	var type := r.get_u8()
	if type >= NetSchema.Packet.GRAB and type <= NetSchema.Packet.COHOLD_RELEASE:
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

func _on_hello(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	var version := r.get_u16()
	var pname := r.get_string()
	if version != NetSchema.PROTOCOL_VERSION:
		push_warning("netkit: peer %d protocol %d != %d, disconnecting" % [from, version, NetSchema.PROTOCOL_VERSION])
		_mp.multiplayer_peer.disconnect_peer(from)
		return
	peers[from]["name"] = pname
	peers[from]["state"] = PeerState.LOADING
	peers[from]["joined"] = false
	_w.clear()
	_w.put_u8(NetSchema.Packet.WELCOME)
	_w.put_u32(from)
	_w.put_u32(time.tick)
	_w.put_u8(current_level if levels.size() > 0 else NO_LEVEL)
	_w.put_u16(level_generation)
	send(_w.bytes(), from, NetSchema.CH_EVENT, true)
	# The peer loads the level (or skips if none) and answers LEVEL_READY; then it gets spawns.

func _on_welcome(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	local_id = r.get_u32()
	time.tick = r.get_u32()
	var index := r.get_u8()
	var generation := r.get_u16()
	session_started.emit(false)
	if index != NO_LEVEL and levels.size() > index:
		_load_level_locally(index, generation)
	_send_level_ready(generation)

func _send_level_ready(generation: int) -> void:
	_w.clear()
	_w.put_u8(NetSchema.Packet.LEVEL_READY)
	_w.put_u16(generation)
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
	if not is_host or index < 0 or index >= levels.size():
		return
	level_generation += 1
	for id in peers:
		if id != local_id:
			peers[id]["state"] = PeerState.LOADING
			_w.clear()
			_w.put_u8(NetSchema.Packet.LEVEL_CHANGE)
			_w.put_u8(index)
			_w.put_u16(level_generation)
			send(_w.bytes(), id, NetSchema.CH_EVENT, true)
	_load_level_locally(index, level_generation)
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
	if index < levels.size():
		_load_level_locally(index, generation)
	_send_level_ready(generation)

func _on_level_ready(from: int, r: NetPacketReader) -> void:
	if not is_host or not peers.has(from):
		return
	var generation := r.get_u16()
	if generation != level_generation:
		return  # stale: the peer answered an older change
	# Replay dynamic entities for a peer entering the level, then admit it.
	for id in _dynamic:
		send(_spawn_packet(id), from, NetSchema.CH_EVENT, true)
	peers[from]["state"] = PeerState.IN_GAME
	if not peers[from].get("joined", false):
		peers[from]["joined"] = true
		peer_joined.emit(from)
	else:
		peer_level_ready.emit(from)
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

func register_entity(e: NetEntity) -> void:
	if e.net_id == 0:
		e.net_id = registry.next_static_id()
	registry.add(e.net_id, e)
	entity_added.emit(e)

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
	var id := registry.alloc_dynamic_id()
	var e := _instantiate(scene_index, id, owner, position, args)
	_dynamic[id] = {"scene": scene_index, "owner": owner, "pos": position, "args": args}
	broadcast_in_game(_spawn_packet(id), NetSchema.CH_EVENT, true)
	return e

func despawn(id: int) -> void:
	if not is_host or not _dynamic.has(id):
		return
	_dynamic.erase(id)
	var e = registry.get_entity(id)
	if e and is_instance_valid(e.body):
		e.body.queue_free()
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
		push_error("netkit: spawnable scene %d has no NetEntity child" % scene_index)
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
	if e and is_instance_valid(e.body):
		e.body.queue_free()

func _despawn_all_dynamic() -> void:
	for id in _dynamic.keys():
		var e = registry.get_entity(id)
		if e and is_instance_valid(e.body):
			e.body.queue_free()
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

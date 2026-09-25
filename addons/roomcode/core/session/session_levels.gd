class_name NetSessionLevels
extends NetSessionBase
## Layer 2 of NetSession: switchable levels with a ready barrier, WELCOME handling (the level index
## arrives there), the static-entity signature check that catches id-order mismatches, and the
## world_bound check (a peer that would decode positions at another width leaves).

## Host: switch every peer to levels[index]. Peers load, report ready, then level_ready fires.
func change_level(index: int) -> void:
	if not is_host:
		push_warning("roomcode: only the host changes levels")
		return
	if index < 0 or index >= levels.size():
		push_error("roomcode: change_level(%d) but `levels` has %d entries" % [index, levels.size()])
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
		push_error("roomcode: level_container not set")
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
		push_error("roomcode: peer %d (%s) readied a different set of static entities than the host (theirs %08x, ours %08x); ids will not line up. Host has: %s" % [from, peers[from].get("name", ""), peer_sig, registry.static_signature(), registry.static_listing()])
	_replay_spawns_to(from)   # dynamic entities the peer missed while loading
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

func _on_welcome(from: int, r: NetPacketReader) -> void:
	if from != 1 or is_host:
		return
	local_id = r.get_u32()
	time.tick = r.get_u32()
	var index := r.get_u8()
	var generation := r.get_u16()
	var host_sig := r.get_u32() if r.remaining() >= 4 else 0
	var host_bound: float = r.get_f32() if r.remaining() >= 4 else NetSchema.world_bound()
	if NetSchema.wide_for(host_bound) != NetSchema.wide_positions():
		# Positions are int24 per axis on one side and int16 on the other: every SPAWN would misparse.
		push_error("roomcode: the host's roomcode/world_bound is %.2f m and ours is %.2f m, on opposite sides of 327.67 m (int16 cm positions), so positions would not decode; set the same roomcode/world_bound on every peer. Leaving." % [host_bound, NetSchema.world_bound()])
		leave("world_bound_mismatch")
		return
	session_started.emit(false)
	if index != NO_LEVEL and levels.size() > index:
		_load_level_locally(index, generation)
	_check_static_signature(host_sig)
	_send_level_ready(generation)

func _send_level_ready(generation: int) -> void:
	_w.clear()
	_w.put_u8(NetSchema.Packet.LEVEL_READY)
	_w.put_u16(generation)
	_w.put_u32(registry.static_signature())
	send(_w.bytes(), 1, NetSchema.CH_EVENT, true)

## Static entity ids only line up if every peer readies the same NetEntity nodes in the same order.
## The host's signature comes with WELCOME and LEVEL_CHANGE; a mismatch here means a level differs
## between builds, or a NetEntity was added before or after the others on one side only.
func _check_static_signature(host_sig: int) -> void:
	var mine := registry.static_signature()
	if host_sig != 0 and mine != host_sig:
		push_error("roomcode: static entity order differs from the host (mine %08x, host %08x). Entities here: %s" % [mine, host_sig, registry.static_listing()])

## Entities layer: replay every dynamic spawn to a peer that just entered the level.
func _replay_spawns_to(_peer: int) -> void:
	pass

func _process_levels(delta: float) -> void:
	if is_host and _level_barrier_open:
		_level_barrier_t += delta
		if _level_barrier_t >= LEVEL_BARRIER_TIMEOUT:
			_finish_level_barrier()

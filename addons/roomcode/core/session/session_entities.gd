class_name NetSessionEntities
extends NetSessionLevels
## Layer 3 of NetSession: the entity registry, host-driven spawn and despawn of dynamic entities,
## and the cleanup when a peer leaves.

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

## Host only. Instantiates spawnable_scenes[scene_index] for everyone. Returns the entity. Every peer,
## the host included, places it at `position` as SPAWN carries it: on the cm grid (put_pos rounding),
## and inside +-327.67 m unless roomcode/world_bound is wider (NetSchema.wide_positions).
func spawn(scene_index: int, owner: int, position: Vector3, args: PackedByteArray = PackedByteArray()) -> NetEntity:
	if not is_host:
		push_error("roomcode: only the host spawns")
		return null
	if spawnable_scenes.is_empty():
		push_error("roomcode: spawn() but `spawnable_scenes` is empty; list your player/prop scenes there (the index is what goes on the wire)")
		return null
	# Start from exactly what clients decode, so whatever _ready derives from it (a plane-locked
	# entity's snapped depth, say) comes out the same on every peer.
	var q := NetPacketWriter.new()
	q.put_pos(position, NetSchema.wide_positions())
	position = NetPacketReader.new(q.bytes()).get_pos(NetSchema.wide_positions())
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
	# int24 per axis in a wide world: a plane-locked entity's depth comes only from here.
	w.put_pos(d["pos"], NetSchema.wide_positions())
	w.put_bytes(d["args"])
	var e = registry.get_entity(id)
	if e:
		e.write_spawn_state(w)
	return w.bytes()

func _instantiate(scene_index: int, id: int, owner: int, position: Vector3, args: PackedByteArray) -> NetEntity:
	if scene_index < 0 or scene_index >= spawnable_scenes.size():
		push_error("roomcode: bad spawnable scene index %d" % scene_index)
		return null
	var node := spawnable_scenes[scene_index].instantiate()
	var e := _find_entity_child(node)
	if e == null:
		push_error("roomcode: spawnable scene %d (%s) needs a NetEntity (NetPlayer, NetProp, NetState...) as a direct child of its root" % [scene_index, spawnable_scenes[scene_index].resource_path])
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
	var pos := r.get_pos(NetSchema.wide_positions())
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

func _replay_spawns_to(peer: int) -> void:
	for id in _dynamic:
		send(_spawn_packet(id), peer, NetSchema.CH_EVENT, true)

func _on_peer_gone(id: int, was_in_game: bool) -> void:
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

func _on_left() -> void:
	_despawn_all_dynamic()

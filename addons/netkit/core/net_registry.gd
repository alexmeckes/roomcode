class_name NetRegistry
extends RefCounted
## Maps 16-bit network ids to entities. Static entities (placed in the level scene) get sequential
## ids in _ready order, which is identical on every peer that loads the same scene. Dynamic entities
## get ids allocated by the host and delivered in SPAWN events.

const DYNAMIC_BASE := 4096

var _by_id := {}
var _next_static := 1
var _next_dynamic := DYNAMIC_BASE

## Next id for a level-placed entity (1, 2, 3... in _ready order).
func next_static_id() -> int:
	var id := _next_static
	_next_static += 1
	return id

## Host: next id for a spawned entity (wraps inside the 16-bit space).
func alloc_dynamic_id() -> int:
	var id := _next_dynamic
	_next_dynamic += 1
	if _next_dynamic > 65535:
		_next_dynamic = DYNAMIC_BASE
	return id

## Register an entity under an id.
func add(id: int, entity) -> void:
	_by_id[id] = entity

## Forget an id.
func remove(id: int) -> void:
	_by_id.erase(id)

## Entity by id, or null.
func get_entity(id: int):
	return _by_id.get(id)

## Is an id registered?
func has(id: int) -> bool:
	return _by_id.has(id)

## Every registered entity (no order guarantee).
func all() -> Array:
	return _by_id.values()

## Number of registered entities.
func count() -> int:
	return _by_id.size()

## Forget everything and restart both id counters.
func reset() -> void:
	_by_id.clear()
	_next_static = 1
	_next_dynamic = DYNAMIC_BASE

## Level reload: static ids restart at 1 so the new scene numbers identically on every peer.
func reset_static() -> void:
	_next_static = 1

## Hash of (id, entity class) for every static entity. Peers that readied the same level the same
## way agree; the session compares it in the handshake and after level changes and reports mismatches.
func static_signature() -> int:
	var ids := []
	for id in _by_id:
		if id < DYNAMIC_BASE:
			ids.append(id)
	ids.sort()
	var parts := PackedStringArray()
	for id in ids:
		var e = _by_id[id]
		var script: Script = e.get_script()
		parts.append("%d:%s" % [id, script.get_global_name() if script else e.get_class()])
	return hash(",".join(parts))

## Human-readable static entity list for mismatch diagnostics.
func static_listing() -> String:
	var ids := []
	for id in _by_id:
		if id < DYNAMIC_BASE:
			ids.append(id)
	ids.sort()
	var parts := PackedStringArray()
	for id in ids:
		var e = _by_id[id]
		var script: Script = e.get_script()
		parts.append("%d=%s(%s)" % [id, script.get_global_name() if script else e.get_class(), e.node.name if e.node else "?"])
	return ", ".join(parts)

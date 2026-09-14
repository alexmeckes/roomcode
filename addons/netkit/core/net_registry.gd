class_name NetRegistry
extends RefCounted
## Maps 16-bit network ids to entities. Static entities (placed in the level scene) get sequential
## ids in _ready order, which is identical on every peer that loads the same scene. Dynamic entities
## get ids allocated by the host and delivered in SPAWN events.

const DYNAMIC_BASE := 4096

var _by_id := {}
var _next_static := 1
var _next_dynamic := DYNAMIC_BASE

func next_static_id() -> int:
	var id := _next_static
	_next_static += 1
	return id

func alloc_dynamic_id() -> int:
	var id := _next_dynamic
	_next_dynamic += 1
	if _next_dynamic > 65535:
		_next_dynamic = DYNAMIC_BASE
	return id

func add(id: int, entity) -> void:
	_by_id[id] = entity

func remove(id: int) -> void:
	_by_id.erase(id)

func get_entity(id: int):
	return _by_id.get(id)

func has(id: int) -> bool:
	return _by_id.has(id)

func all() -> Array:
	return _by_id.values()

func count() -> int:
	return _by_id.size()

func reset() -> void:
	_by_id.clear()
	_next_static = 1
	_next_dynamic = DYNAMIC_BASE

## Level reload: static ids restart at 1 so the new scene numbers identically on every peer.
func reset_static() -> void:
	_next_static = 1

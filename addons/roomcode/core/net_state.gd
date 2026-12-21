class_name NetState
extends NetEntity
## Replicated key/value state with change notification. Attach under any node (a plain Node is
## fine). The host has authority by default; `owner_authority` hands it to the owning peer for
## per-player state (loadout, colour). Non-authorities call set_value too: it becomes a request the
## host validates. Late joiners and peers finishing a level load get the full state.
##
##   $Score.set_value("blue", 3)                # authority: applied now, replicated reliably
##   $Score.changed.connect(func(k, v, old): ...)
##   $Door.sync_properties = ["open"]           # mirror the parent's `open` property automatically
##   $Door.validate = func(from, key, value): return key == "open"   # host: who may request what

signal changed(key: String, value: Variant, old: Variant)
signal request_received(from: int, key: String, value: Variant)   ## host, before validation

@export var owner_authority := false
@export var sync_properties: PackedStringArray = []   ## parent properties mirrored on every peer
## Host: func(from: int, key: String, value) -> bool. Unset accepts every request.
var validate: Callable = Callable()

var values := {}
var _sent := {}   # mirrored property -> a copy of the value last replicated
var _last := {}   # key -> a copy of its value, so an Array or Dictionary changed in place is seen as changed

## NetSchema.Kind.STATE.
func kind() -> int:
	return NetSchema.Kind.STATE

func _ready() -> void:
	super()
	for p in sync_properties:
		if node and p in node:
			values[p] = node.get(p)
			_last[p] = _copy(node.get(p))
			_sent[p] = _copy(node.get(p))
	if session:
		session.peer_joined.connect(_send_full)
		session.peer_level_ready.connect(_send_full)
		session.time.ticked.connect(_on_tick)

## May this peer write directly? Host by default; the owner when owner_authority is set.
func has_authority() -> bool:
	if session == null or not session.active:
		return false
	return session.local_id == owner_peer if owner_authority else session.is_host

## Current value of a key, or `default` when unset.
func get_value(key: String, default: Variant = null) -> Variant:
	return values.get(key, default)

## Authority: apply and replicate. Anyone else: ask the host. A value equal to the current one is not
## sent; an Array or Dictionary you changed in place counts as changed when you set it again.
func set_value(key: String, value: Variant) -> void:
	if session == null or not session.active:
		_apply(key, value)   # offline: local only, so single-player and editor previews still work
		return
	if not has_authority():
		request(key, value)
		return
	if not _apply(key, value):
		return
	var now := _encode({key: values.get(key)})
	if session.is_host:
		session.broadcast_entity_event(self, NetSchema.Packet.STATE_SET, now)
	else:
		session.send_entity_event(self, NetSchema.Packet.STATE_SET, now, 1)

## Remove a key everywhere (replicated as a null value; `changed` fires with null).
func erase(key: String) -> void:
	if values.has(key):
		set_value(key, null)

## Ask the host to set a value. The host answers by replicating the change (or staying silent).
func request(key: String, value: Variant) -> void:
	if session == null or not session.active:
		return
	if session.is_host:
		_host_request(session.local_id, key, value)
	else:
		session.send_entity_event(self, NetSchema.Packet.STATE_REQUEST, _encode({key: value}), 1)

func _apply(key: String, value: Variant) -> bool:
	var had := values.has(key)
	var old: Variant = _last.get(key)
	if had and _same(old, value):
		return false
	if value != null and key in sync_properties and node and key in node:
		# The property has the last word: its type converts the value, its setter may clamp it.
		node.set(key, value)
		value = node.get(key)
		_sent[key] = _copy(value)
		if had and _same(old, value):
			return false
	if value == null:
		if not had:
			return false
		values.erase(key)
		_last.erase(key)
		if key in sync_properties and node:
			node.set(key, null)
			_sent[key] = null
	else:
		values[key] = value
		_last[key] = _copy(value)
	changed.emit(key, value, old)
	return true

func _apply_many(d: Dictionary) -> void:
	for k in d:
		_apply(String(k), d[k])

## Mirrored properties: the authority polls them each tick and replicates what changed.
func _on_tick(_tick: int) -> void:
	if node == null or sync_properties.is_empty() or not has_authority():
		return
	for p in sync_properties:
		var v: Variant = node.get(p)
		if not _same(v, _sent.get(p)):
			_sent[p] = _copy(v)
			set_value(p, v)

func _host_request(from: int, key: String, value: Variant) -> void:
	request_received.emit(from, key, value)
	if validate.is_valid() and not bool(validate.call(from, key, value)):
		return
	if owner_authority and owner_peer != session.local_id:
		return   # only the owner writes this state
	set_value(key, value)

func _send_full(peer: int) -> void:
	if session == null or not session.is_host or peer == session.local_id or values.is_empty():
		return
	session.send_entity_event(self, NetSchema.Packet.STATE_SET, _encode(values), peer)

## STATE_SET from the authority (relayed by the host) or STATE_REQUEST from a peer.
func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	match type:
		NetSchema.Packet.STATE_SET:
			var d := _decode(r)
			if session.is_host:
				if not owner_authority or from != owner_peer:
					return
				_apply_many(d)
				session.broadcast_entity_event(self, NetSchema.Packet.STATE_SET, _encode(d), from)
			elif from == 1:
				_apply_many(d)
		NetSchema.Packet.STATE_REQUEST:
			if not session.is_host:
				return
			var d := _decode(r)
			for k in d:
				_host_request(from, String(k), d[k])

## Dynamic entities: the full dictionary rides along with the SPAWN packet.
func write_spawn_state(w: NetPacketWriter) -> void:
	w.put_bytes_raw(_encode(values))

## Counterpart of write_spawn_state.
func read_spawn_state(r: NetPacketReader) -> void:
	_apply_many(_decode(r))

## Equal values of the same type (== between, say, an int and a String is a script error).
static func _same(a: Variant, b: Variant) -> bool:
	return typeof(a) == typeof(b) and a == b

## Arrays, dictionaries and packed arrays are passed by reference; everything else sent here is not.
static func _copy(v: Variant) -> Variant:
	if v is Array or v is Dictionary:
		return v.duplicate(true)
	return v.duplicate() if typeof(v) >= TYPE_PACKED_BYTE_ARRAY else v

static func _encode(d: Dictionary) -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u16(d.size())
	for k in d:
		w.put_string(String(k))
		w.put_bytes(var_to_bytes(d[k]))
	return w.bytes()

static func _decode(r: NetPacketReader) -> Dictionary:
	var d := {}
	var n := r.get_u16()
	for i in n:
		var k := r.get_string()
		d[k] = bytes_to_var(r.get_bytes())
	return d

class_name NetLagSimPeer
extends MultiplayerPeerExtension
## Wraps any MultiplayerPeer and simulates one-way latency, jitter, loss and duplication.
## Reliable packets get latency only (ENet already guarantees their order and delivery);
## unreliable packets get jitter, loss and duplication as well. Because it sits below the
## MultiplayerAPI, Godot RPCs and raw send_bytes traffic are both affected.

var inner: MultiplayerPeer
var enabled := true
var latency_ms := 0.0     ## one-way base latency; RTT is twice this when both ends wrap
var jitter_ms := 0.0      ## uniform +-jitter applied to unreliable packets
var loss := 0.0           ## 0..1 probability an unreliable packet is dropped
var duplicate := 0.0      ## 0..1 probability an unreliable packet is delivered twice

var _in: Array = []        # sorted by due: [due_usec, peer, channel, mode, bytes]
var _out: Array = []       # FIFO of [due_usec, target, channel, mode, bytes]
var _target := 0
var _channel := 0
var _mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE
var _rng := RandomNumberGenerator.new()
var stats := {"in": 0, "out": 0, "dropped": 0, "duplicated": 0}
var debug_counts := false
var type_stats := {"queued": {}, "flushed": {}, "drained": {}, "delivered": {}}   # per-stage packet counts (debug)

func _count(stage: String, bytes: PackedByteArray) -> void:
	if not debug_counts:
		return
	# SceneMultiplayer raw packets: [cmd u8][... ] ; our type byte is at offset 1 for raw commands.
	var k := -1
	if bytes.size() >= 2:
		k = bytes[1] if (bytes[0] & 0x7) == 3 else bytes[0]  # SceneMultiplayer RAW command is 3; our type byte follows
	var d: Dictionary = type_stats[stage]
	d[k] = d.get(k, 0) + 1

func _init(p: MultiplayerPeer = null) -> void:
	_rng.randomize()
	if p:
		wrap_peer(p)

## Wrap another MultiplayerPeer; every packet through it is delayed, jittered, dropped or duplicated per the settings.
func wrap_peer(p: MultiplayerPeer) -> void:
	inner = p
	inner.peer_connected.connect(func(id: int): peer_connected.emit(id))
	inner.peer_disconnected.connect(func(id: int): peer_disconnected.emit(id))

func _now() -> int:
	return Time.get_ticks_usec()

func _delay_for(mode: int) -> int:
	if not enabled:
		return 0
	var d := latency_ms
	if mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE and jitter_ms > 0.0:
		d += _rng.randf_range(-jitter_ms, jitter_ms)
	return int(maxf(d, 0.0) * 1000.0)

func _insert_sorted(q: Array, entry: Array) -> void:
	# Entries arrive mostly in order; scan from the back.
	var i := q.size()
	while i > 0 and q[i - 1][0] > entry[0]:
		i -= 1
	q.insert(i, entry)

# ---- outgoing ----

func _set_target_peer(p_peer: int) -> void:
	_target = p_peer

func _set_transfer_channel(p_channel: int) -> void:
	_channel = p_channel

func _get_transfer_channel() -> int:
	return _channel

func _set_transfer_mode(p_mode: MultiplayerPeer.TransferMode) -> void:
	_mode = p_mode

func _get_transfer_mode() -> MultiplayerPeer.TransferMode:
	return _mode

func _put_packet_script(p_buffer: PackedByteArray) -> Error:
	if inner == null:
		return ERR_UNCONFIGURED
	stats["out"] += 1
	_count("queued", p_buffer)
	if enabled and _mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE:
		if loss > 0.0 and _rng.randf() < loss:
			stats["dropped"] += 1
			return OK
	var due := _now() + _delay_for(_mode)
	_insert_sorted(_out, [due, _target, _channel, _mode, p_buffer])
	if enabled and _mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE and duplicate > 0.0 and _rng.randf() < duplicate:
		stats["duplicated"] += 1
		_insert_sorted(_out, [due + _delay_for(_mode) / 4, _target, _channel, _mode, p_buffer.duplicate()])
	return OK

func _flush_out() -> void:
	var now := _now()
	while not _out.is_empty() and _out[0][0] <= now:
		var e: Array = _out.pop_front()
		inner.set_target_peer(e[1])
		inner.transfer_channel = e[2]
		inner.transfer_mode = e[3]
		_count("flushed", e[4])
		inner.put_packet(e[4])

# ---- incoming ----

func _drain_in() -> void:
	while inner.get_available_packet_count() > 0:
		var peer := inner.get_packet_peer()
		var ch := inner.get_packet_channel()
		var mode := inner.get_packet_mode()
		var bytes := inner.get_packet()
		stats["in"] += 1
		_count("drained", bytes)
		_insert_sorted(_in, [_now() + _delay_for(mode), peer, ch, mode, bytes])

func _due_count() -> int:
	var now := _now()
	var n := 0
	for e in _in:
		if e[0] <= now:
			n += 1
		else:
			break
	return n

func _get_available_packet_count() -> int:
	return _due_count()

func _get_packet_peer() -> int:
	return _in[0][1] if not _in.is_empty() else 0

func _get_packet_channel() -> int:
	return _in[0][2] if not _in.is_empty() else 0

func _get_packet_mode() -> MultiplayerPeer.TransferMode:
	return _in[0][3] if not _in.is_empty() else MultiplayerPeer.TRANSFER_MODE_RELIABLE

func _get_packet_script() -> PackedByteArray:
	if _in.is_empty():
		return PackedByteArray()
	var e: Array = _in.pop_front()
	_count("delivered", e[4])
	return e[4]

func _get_max_packet_size() -> int:
	return inner.get_max_packet_size() if inner else 1400

# ---- lifecycle ----

func _poll() -> void:
	if inner == null:
		return
	inner.poll()
	_drain_in()
	_flush_out()

func _close() -> void:
	if inner:
		inner.close()
	_in.clear(); _out.clear()

func _disconnect_peer(p_peer: int, p_force: bool) -> void:
	if inner:
		inner.disconnect_peer(p_peer, p_force)

func _get_unique_id() -> int:
	return inner.get_unique_id() if inner else 0

func _is_server() -> bool:
	return inner != null and inner.get_unique_id() == 1

func _is_server_relay_supported() -> bool:
	return inner != null and inner.is_server_relay_supported()

func _get_connection_status() -> MultiplayerPeer.ConnectionStatus:
	return inner.get_connection_status() if inner else MultiplayerPeer.CONNECTION_DISCONNECTED

func _set_refuse_new_connections(p_enable: bool) -> void:
	if inner:
		inner.refuse_new_connections = p_enable

func _is_refusing_new_connections() -> bool:
	return inner != null and inner.refuse_new_connections

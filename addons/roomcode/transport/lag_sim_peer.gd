class_name NetLagSimPeer
extends MultiplayerPeerExtension
## Wraps any MultiplayerPeer and simulates latency, jitter, loss and duplication. Both directions
## are delayed, so one wrapped end sees a round trip of about twice latency_ms.
## Reliable packets get latency only (ENet already guarantees their order and delivery);
## unreliable packets get jitter, loss and duplication as well. Because it sits below the
## MultiplayerAPI, Godot RPCs and raw send_bytes traffic are both affected.
## Timing: a packet sees one frame of rounding per direction, like a real link polled once per
## frame. An outgoing packet goes to the inner peer at the start of the first poll at or after its
## due time, before the inner peer's own poll. An incoming packet's delay counts from when it
## reached the socket (drawn from the interval since the previous poll read it), not from the poll
## that drained it, and it is delivered at the first poll at or after that time plus the delay.
## Counting from the drain added a second frame of rounding (about +8 ms at 60 fps).
## With every setting at zero (`enabled` false) packets pass straight through with no queueing. An
## outgoing packet with no delay to add (latency and jitter zero, only loss set) goes straight
## through too when nothing is queued ahead of it, so it leaves in the frame it was sent.
## Packets queued for, or sent to, a peer that has disconnected are dropped (counted in
## stats["dropped_gone"]).

var inner: MultiplayerPeer
## False: pass-through, nothing is queued. Turning it off releases what is still queued at the next
## poll, in order. NetTransport sets it from the settings (on when any of them is non-zero).
var enabled := true:
	set(v):
		if enabled and not v:
			_release_queues()
		enabled = v
var latency_ms := 0.0     ## one-way base latency, applied to each direction
var jitter_ms := 0.0      ## uniform +-jitter applied to unreliable packets
var loss := 0.0           ## 0..1 probability an unreliable packet is dropped
var duplicate := 0.0      ## 0..1 probability an unreliable packet is delivered twice

var _in: Array = []        # sorted by due: [due_usec, peer, channel, mode, bytes]
var _out: Array = []       # sorted by due: [due_usec, target, channel, mode, bytes]
var _target := 0
var _channel := 0
var _mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE
var _rng := RandomNumberGenerator.new()
var _gone := {}            # peer id -> true once the inner peer reported it disconnected
var _polling := false
var _pending: Array = []   # [connected: bool, id] signals from the inner peer during its poll
var _last_read_usec := 0   # when the inner peer was last polled (its socket read)
var _unique_id := 0        # the inner peer's id, remembered for after it closes
var stats := {"in": 0, "out": 0, "dropped": 0, "duplicated": 0, "dropped_gone": 0}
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
	# Bound methods, not lambdas: a lambda would hold this wrapper from the inner peer's signal and
	# the pair would keep each other alive after the session let go of them.
	inner.peer_connected.connect(_on_inner_peer_connected)
	inner.peer_disconnected.connect(_on_inner_peer_disconnected)

## Packets waiting in the simulator, both directions (0 whenever it passes packets straight through).
func queued() -> int:
	return _in.size() + _out.size()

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
	# Entries arrive mostly in order; scan from the back. Equal due times keep their arrival order.
	var i := q.size()
	while i > 0 and q[i - 1][0] > entry[0]:
		i -= 1
	q.insert(i, entry)

## The inner peer reported `peer` disconnected (possibly still unannounced during its poll).
func is_gone(peer: int) -> bool:
	return peer > 0 and _gone.has(peer)

## Everything queued becomes due now, keeping its order (the simulator was just turned off).
func _release_queues() -> void:
	for e in _in:
		e[0] = 0
	for e in _out:
		e[0] = 0

# ---- inner peer signals ----

func _on_inner_peer_connected(id: int) -> void:
	_gone.erase(id)
	if _polling:
		_pending.append([true, id])
	else:
		peer_connected.emit(id)

func _on_inner_peer_disconnected(id: int) -> void:
	# Marked at once, announced after the inner poll: when two peers drop in the same poll, the first
	# announcement's handlers (and SceneMultiplayer's own relay notices) already see the second as gone.
	_gone[id] = true
	if _polling:
		_pending.append([false, id])
	else:
		peer_disconnected.emit(id)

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
	if is_gone(_target):
		stats["dropped_gone"] += 1
		return OK
	if not enabled and _out.is_empty():
		inner.set_target_peer(_target)
		inner.transfer_channel = _channel
		inner.transfer_mode = _mode
		return inner.put_packet(p_buffer)
	_count("queued", p_buffer)
	if enabled and _mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE:
		if loss > 0.0 and _rng.randf() < loss:
			stats["dropped"] += 1
			return OK
	var delay := _delay_for(_mode)
	if delay == 0 and _out.is_empty() and not (enabled and _mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE and duplicate > 0.0):
		# Nothing to add and nothing queued ahead of it: send now, as the inner peer would (with
		# only `loss` set, a host keeps its send timing to the frame).
		inner.set_target_peer(_target)
		inner.transfer_channel = _channel
		inner.transfer_mode = _mode
		return inner.put_packet(p_buffer)
	var due := _now() + delay
	_insert_sorted(_out, [due, _target, _channel, _mode, p_buffer])
	if enabled and _mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE and duplicate > 0.0 and _rng.randf() < duplicate:
		stats["duplicated"] += 1
		_insert_sorted(_out, [due + _delay_for(_mode) / 4, _target, _channel, _mode, p_buffer.duplicate()])
	return OK

## Hand every due packet to the inner peer. Called before the inner poll, so a transport that sends
## on poll sends them in this one.
func _flush_out(now: int) -> void:
	var closed := inner.get_connection_status() == MultiplayerPeer.CONNECTION_DISCONNECTED
	while not _out.is_empty() and _out[0][0] <= now:
		var e: Array = _out.pop_front()
		if closed or is_gone(e[1]):
			stats["dropped_gone"] += 1
			continue
		inner.set_target_peer(e[1])
		inner.transfer_channel = e[2]
		inner.transfer_mode = e[3]
		_count("flushed", e[4])
		inner.put_packet(e[4])

# ---- incoming ----

func _drain_in(read_usec: int) -> void:
	if inner.get_available_packet_count() == 0:
		return
	# Whatever is waiting reached the socket at some point since the previous read. The delay counts
	# from a point drawn uniformly in that interval, the same for the whole batch so reliable packets
	# keep their order: a packet is then due as it would be on a real link.
	var arrived := read_usec
	if _last_read_usec > 0 and read_usec > _last_read_usec:
		arrived = _last_read_usec + 1 + int(_rng.randf() * float(read_usec - _last_read_usec - 1))
	while inner.get_available_packet_count() > 0:
		var peer := inner.get_packet_peer()
		var ch := inner.get_packet_channel()
		var mode := inner.get_packet_mode()
		var bytes := inner.get_packet()
		stats["in"] += 1
		_count("drained", bytes)
		_insert_sorted(_in, [arrived + _delay_for(mode), peer, ch, mode, bytes])

func _passthrough_in() -> bool:
	return not enabled and _in.is_empty()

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
	if inner == null:
		return 0
	if _passthrough_in():
		return inner.get_available_packet_count()
	return _due_count()

func _get_packet_peer() -> int:
	if inner != null and _passthrough_in():
		return inner.get_packet_peer()
	return _in[0][1] if not _in.is_empty() else 0

func _get_packet_channel() -> int:
	if inner != null and _passthrough_in():
		return inner.get_packet_channel()
	return _in[0][2] if not _in.is_empty() else 0

func _get_packet_mode() -> MultiplayerPeer.TransferMode:
	if inner != null and _passthrough_in():
		return inner.get_packet_mode()
	return _in[0][3] if not _in.is_empty() else MultiplayerPeer.TRANSFER_MODE_RELIABLE

func _get_packet_script() -> PackedByteArray:
	if inner != null and _passthrough_in():
		return inner.get_packet()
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
	_flush_out(_now())
	if inner.get_connection_status() == MultiplayerPeer.CONNECTION_DISCONNECTED:
		return   # closed (the queue was just dropped); polling it would only raise errors
	_polling = true
	inner.poll()
	_polling = false
	var read_usec := _now()
	var events := _pending
	_pending = []
	for ev in events:
		if ev[0]:
			peer_connected.emit(ev[1])
		else:
			peer_disconnected.emit(ev[1])
	if not _passthrough_in():
		_drain_in(read_usec)
	_last_read_usec = read_usec

func _close() -> void:
	if inner:
		inner.close()
	_in.clear(); _out.clear(); _pending.clear(); _gone.clear()

func _disconnect_peer(p_peer: int, p_force: bool) -> void:
	if inner:
		inner.disconnect_peer(p_peer, p_force)

func _get_unique_id() -> int:
	# Once the inner peer has closed (the host went away during its poll), keep answering with the
	# id it had: disconnects are announced after the poll, and their handlers still ask.
	if inner != null and inner.get_connection_status() != MultiplayerPeer.CONNECTION_DISCONNECTED:
		_unique_id = inner.get_unique_id()
	return _unique_id

func _is_server() -> bool:
	return _get_unique_id() == 1

func _is_server_relay_supported() -> bool:
	return inner != null and inner.is_server_relay_supported()

func _get_connection_status() -> MultiplayerPeer.ConnectionStatus:
	return inner.get_connection_status() if inner else MultiplayerPeer.CONNECTION_DISCONNECTED

func _set_refuse_new_connections(p_enable: bool) -> void:
	if inner:
		inner.refuse_new_connections = p_enable

func _is_refusing_new_connections() -> bool:
	return inner != null and inner.refuse_new_connections

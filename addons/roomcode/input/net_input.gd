class_name NetInput
extends Node
## Players' input for host-authoritative games (NetBody): each client sends its input state (up to
## `bit_count` buttons and `axis_actions.size() / 2` analog axes) to the host, which simulates with it.
## One per session: add it anywhere under the session (the Roomcode autoload, or an ancestor
## NetSession); NetInput.find_for(node) finds it.
##
## Client: samples the local state every rendered frame (_process, priority -50) and sends it the
## moment a button changes; an axis-only change goes out at once too, at most one packet per
## `axis_interval_ms`. The same packet is repeated on the next `repeat_ticks` ticks (a lost packet
## costs one tick) and every `keepalive_ms` while nothing changes. Packets ride the unreliable
## snapshot channel: [INPUT][seq u16][n u8][n x bits, newest first][axes s8]. `seq` only advances on a
## change, so the n = `history` bit states are the last n distinct ones.
## Host: keeps the newest state per peer and ignores older packets (seq with u16 wraparound). When
## packets were lost it replays the history they carried, so a tap that started and ended inside a
## lost packet still produces a press edge. Game code reads bits(peer), held(peer, bit),
## pressed(peer, bit), consume_press(peer, bit) and axis(peer, i); `bit` is an index (the position in
## `actions`). The host's own input is sampled at the start of every physics step (_physics_process,
## priority -50, before game bodies); bots write theirs with set_bits / set_axes under ids no peer has
## (negative ones, say). A peer that leaves is forgotten; a peer that sends nothing for `timeout_ms`
## is released (buttons up, axes centred). `extra_delay_ms` makes every change, the host's own and
## bots' included, take effect that much later (blind A/B tests of latency).

## Local state changed (clients and host): usec is Time.get_ticks_usec() at detection (latency probes).
signal local_changed(old_bits: int, new_bits: int, usec: int)
## Host: a peer's buttons changed as received (packets, set_bits), before extra_delay_ms.
signal input_changed(peer: int, old_bits: int, new_bits: int)

## Buttons, in bit order: bit i is Input.is_action_pressed(actions[i]).
@export var actions: Array[StringName] = []
## Buttons on the wire (1 to 32; every peer must agree). 0: actions.size() (at least 1).
@export_range(0, 32) var bit_count := 0
## Analog axes as [negative, positive] action pairs: axis i is Input.get_axis(axis_actions[2i],
## axis_actions[2i + 1]), sent as one signed byte (1/127 steps).
@export var axis_actions: Array[StringName] = []
## Bit states each packet carries (redundancy: a packet recovers the n - 1 before it). 1 to 16.
@export_range(1, 16) var history := 4
## Client: resend the current state this often while nothing changes (ms).
@export var keepalive_ms := 100
## Client: resend a change on this many following ticks.
@export var repeat_ticks := 2
## Client: an axis-only change waits until this long after the previous send (ms).
@export var axis_interval_ms := 20
## Host: a press edge nobody consumed expires after this long (ms): no stale jump much later.
@export var press_ttl_ms := 250
## Host: release a peer whose packets stopped for this long (ms); 0 never does.
@export var timeout_ms := 1000
## Host: every change takes effect this many ms after it arrives (0: at once). Lowering it applies
## whatever is waiting.
@export var extra_delay_ms := 0:
	set(v):
		v = maxi(v, 0)
		if v < extra_delay_ms:
			apply_due(0x7FFFFFFFFFFF)
		extra_delay_ms = v
## False: local sampling returns nothing pressed (menus). A focused LineEdit or TextEdit does too.
@export var enabled := true

## >= 0: this peer's buttons come from here instead of the input map (bots, tests).
var override_bits := -1
## Non-empty: this peer's axes come from here instead of the input map.
var override_axes := PackedFloat32Array()
## This peer's current buttons (as last sampled and sent).
var local_bits := 0
## This peer's current axes (as last sampled and sent).
var local_axes := PackedFloat32Array()
## Packet counts: {"sent", "received", "applied", "stale", "recovered"} (recovered: press edges found
## only in the history of a packet after a loss).
var stats := {"sent": 0, "received": 0, "applied": 0, "stale": 0, "recovered": 0}
## The session this NetInput serves (found in _ready).
var session: NetSession

static var _by_session := {}   # session instance id -> NetInput

var _seq := 0
var _hist := PackedInt64Array()
var _axes_q := PackedByteArray()
var _last_send_ms := -1000000
var _repeat := 0
var _bits := {}     # host: peer -> bits as received
var _axes := {}     # host: peer -> PackedFloat32Array as received
var _eff := {}      # host: peer -> bits in effect
var _eff_axes := {} # host: peer -> axes in effect
var _pending: Array = []   # host: [due msec, peer, bits, presses, axes], oldest first
var _seqs := {}     # host: peer -> newest seq
var _heard := {}    # host: peer -> msec of its newest packet
var _press := {}    # host: peer -> {bit index: msec}
var _warned := false

## The NetInput of the session `node` belongs to (NetSession.find_for), or null.
static func find_for(node: Node) -> NetInput:
	var s: NetSession = node as NetSession if node is NetSession else NetSession.find_for(node)
	return _by_session.get(s.get_instance_id()) if s else null

func _ready() -> void:
	process_priority = -50            # after NetTime (-100), before game nodes
	process_physics_priority = -50    # host: fresh bits before game bodies step
	session = NetSession.find_for(self)
	if session == null:
		push_error("roomcode: NetInput at %s found no session. Add NetSession as an autoload named \"Roomcode\" (addons/roomcode/net.gd) or as an ancestor." % get_path())
		return
	if _by_session.has(session.get_instance_id()):
		push_error("roomcode: a second NetInput under the same session (%s); use one" % get_path())
		return
	_by_session[session.get_instance_id()] = self
	session.register_handler(NetSchema.Packet.INPUT, _on_input_packet)
	session.time.ticked.connect(_on_tick)
	session.peer_left.connect(forget)
	session.peers_changed.connect(_prune_gone)
	session.session_ended.connect(_on_session_ended)
	_resize()

func _on_session_ended(_reason: String) -> void:
	reset()

func _exit_tree() -> void:
	if session and _by_session.get(session.get_instance_id()) == self:
		_by_session.erase(session.get_instance_id())
		session.register_handler(NetSchema.Packet.INPUT, Callable())

## Buttons on the wire (bit_count, or actions.size()).
func bits_used() -> int:
	return clampi(bit_count if bit_count > 0 else actions.size(), 1, 32)

## Bytes per bit state on the wire.
func bit_bytes() -> int:
	return (bits_used() + 7) / 8

## Analog axes on the wire.
func axis_count() -> int:
	return axis_actions.size() / 2

## The index of `action` in `actions` (its bit), or -1.
func bit_of(action: StringName) -> int:
	return actions.find(action)

# ---------------------------------------------------------------- host API

## Host: a peer's buttons in effect (bots included); on a client, its own for local_id.
func bits(peer: int) -> int:
	if session and not session.is_host and peer == session.local_id:
		return local_bits
	return int(_eff.get(peer, 0))

## Host: is button `bit` (an index) held by `peer`?
func held(peer: int, bit: int) -> bool:
	return (bits(peer) >> bit) & 1 == 1

## Host: has `peer` pressed `bit` (a rising edge nobody consumed, younger than press_ttl_ms)?
func pressed(peer: int, bit: int) -> bool:
	var p: Dictionary = _press.get(peer, {})
	return p.has(bit) and Time.get_ticks_msec() - int(p[bit]) <= press_ttl_ms

## Host: true once per press edge of `bit` by `peer` (then it is used up), if younger than press_ttl_ms.
func consume_press(peer: int, bit: int) -> bool:
	var p: Dictionary = _press.get(peer, {})
	if not p.has(bit):
		return false
	var at := int(p[bit])
	p.erase(bit)
	return Time.get_ticks_msec() - at <= press_ttl_ms

## Host: analog axis `i` of `peer` in effect, -1 to 1 (0 when unknown).
func axis(peer: int, i: int) -> float:
	var a: PackedFloat32Array = local_axes if session and not session.is_host and peer == session.local_id else _eff_axes.get(peer, PackedFloat32Array())
	return a[i] if i >= 0 and i < a.size() else 0.0

## Host: every peer with input (packets, the host's own, bots).
func known_peers() -> Array:
	return _eff.keys()

## Host: set a peer's buttons directly (bots; the host's own is sampled). Rising bits become press edges.
func set_bits(peer: int, new_bits: int) -> void:
	set_input(peer, new_bits, _axes.get(peer, PackedFloat32Array()))

## Host: set a peer's axes directly (bots).
func set_axes(peer: int, axes: PackedFloat32Array) -> void:
	set_input(peer, int(_bits.get(peer, 0)), axes)

## Host: set a peer's buttons and axes directly (bots).
func set_input(peer: int, new_bits: int, axes: PackedFloat32Array) -> void:
	var old := int(_bits.get(peer, 0))
	var old_axes: PackedFloat32Array = _axes.get(peer, PackedFloat32Array())
	_bits[peer] = new_bits
	_axes[peer] = axes
	if old != new_bits or old_axes != axes or not _eff.has(peer):
		_stage(peer, new_bits, new_bits & ~old, axes)
	if old != new_bits:
		input_changed.emit(peer, old, new_bits)

## Host: apply the delayed changes due at `now_msec` (Time.get_ticks_msec()), oldest first. Runs at
## the start of every physics step.
func apply_due(now_msec: int) -> void:
	while not _pending.is_empty() and int(_pending[0][0]) <= now_msec:
		var e: Array = _pending.pop_front()
		_eff[e[1]] = e[2]
		_eff_axes[e[1]] = e[4]
		_add_presses(e[1], e[3])

## Host: forget a peer (Roomcode.peer_left does this).
func forget(peer: int) -> void:
	_bits.erase(peer); _axes.erase(peer); _eff.erase(peer); _eff_axes.erase(peer)
	_seqs.erase(peer); _heard.erase(peer); _press.erase(peer)
	_pending = _pending.filter(func(e: Array) -> bool: return e[1] != peer)

## Forget every peer and restart the local sequence (the session ended).
func reset() -> void:
	_bits.clear(); _axes.clear(); _eff.clear(); _eff_axes.clear(); _pending.clear()
	_seqs.clear(); _heard.clear(); _press.clear()
	_seq = 0
	local_bits = 0
	_repeat = 0
	_last_send_ms = -1000000
	_resize()

## Host: apply one packet from `peer` (seq, bit history newest first, axes). Returns false when it is
## not newer than the newest applied. A peer's first packet counts from seq 0 with nothing pressed.
func host_apply(peer: int, seq: int, hist: PackedInt64Array, axes: PackedFloat32Array) -> bool:
	stats["received"] += 1
	_heard[peer] = Time.get_ticks_msec()
	var gap := seq_delta(seq, int(_seqs.get(peer, 0)))
	if gap <= 0:
		stats["stale"] += 1
		return false
	stats["applied"] += 1
	_seqs[peer] = seq
	var missed := mini(gap - 1, hist.size() - 1)
	var old := int(_bits.get(peer, 0))
	var res := replay(old, hist, missed)
	var now_bits: int = res[0]
	var presses: int = res[1]
	var direct := replay(old, hist, 0)
	stats["recovered"] += _popcount(presses & ~int(direct[1]))
	var old_axes: PackedFloat32Array = _axes.get(peer, PackedFloat32Array())
	_bits[peer] = now_bits
	_axes[peer] = axes
	if old != now_bits or presses != 0 or old_axes != axes or not _eff.has(peer):
		_stage(peer, now_bits, presses, axes)
	if old != now_bits:
		input_changed.emit(peer, old, now_bits)
	return true

# ---------------------------------------------------------------- wire (static, unit-tested)

## [INPUT][seq u16][n u8][n bit states of `bit_bytes` bytes, newest first][axes, one s8 each].
static func encode(seq: int, hist: PackedInt64Array, bit_bytes_n: int, axes_q: PackedByteArray) -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.INPUT)
	w.put_u16(seq & 0xFFFF)
	w.put_u8(hist.size())
	for b in hist:
		for k in bit_bytes_n:
			w.put_u8((b >> (8 * k)) & 0xFF)
	w.put_bytes_raw(axes_q)
	return w.bytes()

## Reads what follows the type byte: {seq, hist: PackedInt64Array, axes: PackedFloat32Array}, or {}
## when the length does not match `bit_bytes_n` and `axis_n` (a peer with another configuration).
static func decode(r: NetPacketReader, bit_bytes_n: int, axis_n: int) -> Dictionary:
	if r.remaining() < 3:
		return {}
	var seq := r.get_u16()
	var n := r.get_u8()
	if n < 1 or r.remaining() != n * bit_bytes_n + axis_n:
		return {}
	var hist := PackedInt64Array()
	for i in n:
		var b := 0
		for k in bit_bytes_n:
			b |= r.get_u8() << (8 * k)
		hist.append(b)
	var axes := PackedFloat32Array()
	for i in axis_n:
		var q := r.get_u8()
		axes.append(float(q - 256 if q >= 128 else q) / 127.0)
	return {"seq": seq, "hist": hist, "axes": axes}

## One axis value as the signed byte it travels as (0..255, two's complement).
static func quantize_axis(v: float) -> int:
	return int(roundf(clampf(v, -1.0, 1.0) * 127.0)) & 0xFF

## Signed distance from seq `b` to seq `a` on the u16 circle: > 0 when `a` is newer.
static func seq_delta(a: int, b: int) -> int:
	return ((a - b + 32768) & 0xFFFF) - 32768

## Replays a packet's history from `prev_bits`: the `missed` states before the newest (hist[missed]
## down to hist[1]), then the newest (hist[0]). Returns [bits, presses]: the final bits and every bit
## that went from 0 to 1 on the way.
static func replay(prev_bits: int, hist: PackedInt64Array, missed: int) -> Array:
	var presses := 0
	var cur := prev_bits
	for k in range(mini(missed, hist.size() - 1), -1, -1):
		var b := hist[k]
		presses |= b & ~cur
		cur = b
	return [cur, presses]

# ---------------------------------------------------------------- sampling

## The local buttons now: override_bits, or `actions` from the input map (nothing while disabled or
## while a text field has focus). Override in a subclass for other sources.
func sample_bits() -> int:
	if override_bits >= 0:
		return override_bits & _mask()
	if not _can_sample():
		return 0
	var b := 0
	for i in mini(actions.size(), bits_used()):
		if InputMap.has_action(actions[i]) and Input.is_action_pressed(actions[i]):
			b |= 1 << i
	return b

## The local axes now: override_axes, or `axis_actions` from the input map. Override in a subclass
## for other sources.
func sample_axes() -> PackedFloat32Array:
	var n := axis_count()
	var out := PackedFloat32Array()
	out.resize(n)
	if not override_axes.is_empty():
		for i in mini(n, override_axes.size()):
			out[i] = clampf(override_axes[i], -1.0, 1.0)
		return out
	if not _can_sample():
		return out
	for i in n:
		var neg := axis_actions[2 * i]
		var pos := axis_actions[2 * i + 1]
		if InputMap.has_action(neg) and InputMap.has_action(pos):
			out[i] = Input.get_axis(neg, pos)
	return out

func _can_sample() -> bool:
	if not enabled or not is_inside_tree():
		return false
	var focus := get_viewport().gui_get_focus_owner()
	return not (focus is LineEdit or focus is TextEdit)

func _mask() -> int:
	return (1 << bits_used()) - 1

func _resize() -> void:
	_hist = PackedInt64Array()
	_hist.resize(history)
	_axes_q = PackedByteArray()
	_axes_q.resize(axis_count())
	local_axes = PackedFloat32Array()
	local_axes.resize(axis_count())

# ---------------------------------------------------------------- per frame

## Client: sample every rendered frame; send a button change at once, an axis change at once unless
## the last send was under axis_interval_ms ago (then on a later frame).
func _process(_delta: float) -> void:
	if session == null or not session.active or session.is_host or session.local_id == 0:
		return
	if _hist.size() != history or _axes_q.size() != axis_count():
		_resize()
	var b := sample_bits()
	var a := sample_axes()
	var q := PackedByteArray()
	q.resize(a.size())
	for i in a.size():
		q[i] = quantize_axis(a[i])
	var now := Time.get_ticks_msec()
	if b == local_bits and (q == _axes_q or now - _last_send_ms < axis_interval_ms):
		return
	var old := local_bits
	local_bits = b
	local_axes = a
	_axes_q = q
	_seq = (_seq + 1) & 0xFFFF
	_hist.insert(0, b)
	_hist.resize(history)
	_send_current()
	_repeat = repeat_ticks
	if old != b:
		local_changed.emit(old, b, Time.get_ticks_usec())

## Host: at the start of every physics step, what is due and its own input, before game bodies read it.
func _physics_process(_delta: float) -> void:
	if session == null or not session.active or not session.is_host:
		return
	var now := Time.get_ticks_msec()
	if timeout_ms > 0:
		for peer in _heard.keys():
			if now - int(_heard[peer]) > timeout_ms and (int(_bits.get(peer, 0)) != 0 or _has_axes(peer)):
				_heard.erase(peer)
				# Its next packet applies even if nothing changed meanwhile (a keepalive of the same seq).
				_seqs[peer] = (int(_seqs.get(peer, 0)) - 1) & 0xFFFF
				var zero := PackedFloat32Array()
				zero.resize(axis_count())
				set_input(peer, 0, zero)
	apply_due(now)
	var b := sample_bits()
	var a := sample_axes()
	if b != local_bits:
		local_changed.emit(local_bits, b, Time.get_ticks_usec())
	local_bits = b
	local_axes = a
	set_input(session.local_id, b, a)
	apply_due(now)

# Host: a peer that sent input while joining and dropped before it was in game gets no peer_left;
# forget every packet sender the session no longer lists (bots never send packets, so they stay).
func _prune_gone() -> void:
	if session == null or not session.is_host:
		return
	for peer in _heard.keys() + _seqs.keys():
		if not session.peers.has(peer):
			forget(peer)

func _has_axes(peer: int) -> bool:
	for v in (_axes.get(peer, PackedFloat32Array()) as PackedFloat32Array):
		if v != 0.0:
			return true
	return false

func _on_tick(_tick: int) -> void:
	if session == null or not session.active or session.is_host or session.local_id == 0:
		return
	if _repeat > 0:
		_repeat -= 1
		_send_current()
	elif Time.get_ticks_msec() - _last_send_ms >= keepalive_ms:
		_send_current()

func _send_current() -> void:
	session.send(encode(_seq, _hist, bit_bytes(), _axes_q), 1, NetSchema.CH_SNAPSHOT, false)
	_last_send_ms = Time.get_ticks_msec()
	stats["sent"] += 1

func _on_input_packet(from: int, r: NetPacketReader) -> void:
	if session == null or not session.is_host or from == session.local_id or not session.peers.has(from):
		return
	var d := decode(r, bit_bytes(), axis_count())
	if d.is_empty():
		if not _warned:
			_warned = true
			push_warning("roomcode: NetInput packet from peer %d does not match this configuration (%d buttons, %d axes); every peer needs the same bit_count and axis_actions" % [from, bits_used(), axis_count()])
		return
	host_apply(from, int(d["seq"]), d["hist"], d["axes"])

## Host: a change takes effect now, or extra_delay_ms from now (in order behind anything waiting).
func _stage(peer: int, new_bits: int, presses: int, axes: PackedFloat32Array) -> void:
	if extra_delay_ms <= 0 and _pending.is_empty():
		_eff[peer] = new_bits
		_eff_axes[peer] = axes
		_add_presses(peer, presses)
	else:
		_pending.append([Time.get_ticks_msec() + extra_delay_ms, peer, new_bits, presses, axes])

func _add_presses(peer: int, mask: int) -> void:
	if mask == 0:
		return
	if not _press.has(peer):
		_press[peer] = {}
	var p: Dictionary = _press[peer]
	var now := Time.get_ticks_msec()
	for i in 32:
		if (mask >> i) & 1:
			p[i] = now

static func _popcount(v: int) -> int:
	var n := 0
	while v != 0:
		v &= v - 1
		n += 1
	return n

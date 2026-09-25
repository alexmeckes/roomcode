class_name NetSessionSnapshots
extends NetSessionEntities
## Layer 4 of NetSession: the per-tick snapshot exchange with the per-peer priority accumulator and
## the byte cap, and the render clocks (one NetRenderClock per peer whose snapshots arrive here).

const STALL_TICKS := 2.0   ## a frame gap over this many ticks (and four typical frames) is a local stall: what it drains is not lateness

var _render_clocks := {}   # sending peer -> NetRenderClock
var _render_cache := {}    # sending peer -> [frame key, render tick]
var _frame_us := -1        # Time.get_ticks_usec() at the end of this session's latest _process
var _frame_s := 0.0        # typical seconds between those

## How proxies pick the tick they are drawn at (roomcode/interpolation at creation; set it before
## host() or join()). "adaptive" (the default): everything drawn from one peer's snapshots draws that
## peer's NetRenderClock tick, whose delay follows the measured arrival jitter and never runs
## backwards. "fixed" (the opt-out): each proxy draws its buffer's arrival clock minus
## roomcode/interpolation_delay_ticks. Any other value is an error and means "adaptive".
var interpolation: String = NetSchema.interpolation():
	set(v):
		if v != NetRenderClock.ADAPTIVE and v != NetRenderClock.FIXED:
			push_error("roomcode: interpolation must be \"adaptive\" or \"fixed\", not \"%s\" (using adaptive)" % v)
			v = NetRenderClock.ADAPTIVE
		interpolation = v
var _cap_reported := false # the byte cap was too small for an entry (reported once)

## The tick to draw what `from_peer`'s snapshots describe at, this frame (clients: the host, 1; the
## host: the client whose uploads are drawn). Adaptive: that peer's NetRenderClock. Fixed: its
## arrival clock minus roomcode/interpolation_delay_ticks (the built-in proxies use their own
## buffers' arrival clocks then, within a fraction of a tick of this). The same value for every call
## in one frame (each physics frame is its own), so custom entities and effects sampled with it line
## up with NetProp, NetPlayer and NetTransform. -1 before the first snapshot from that peer.
func render_tick(from_peer: int = 1) -> float:
	var c: NetRenderClock = _render_clocks.get(from_peer)
	if c == null or not c.ready():
		return -1.0
	var key := -1 - Engine.get_physics_frames() if Engine.is_in_physics_frame() else Engine.get_process_frames()
	var cached: Array = _render_cache.get(from_peer, [])
	if not cached.is_empty() and int(cached[0]) == key:
		return float(cached[1])
	c.adaptive = interpolation == NetRenderClock.ADAPTIVE
	var rt := c.render_tick(_now_in_ticks())
	_render_cache[from_peer] = [key, rt]
	return rt

## The render delay for `from_peer`'s snapshots, in ticks: adaptive, behind the fastest arrivals
## (NetRenderClock.delay); fixed, roomcode/interpolation_delay_ticks.
func render_delay(from_peer: int = 1) -> float:
	var c: NetRenderClock = _render_clocks.get(from_peer)
	if c and interpolation == NetRenderClock.ADAPTIVE:
		return c.delay
	return float(NetSchema.interpolation_delay_ticks())

## The NetRenderClock of `from_peer`'s snapshots (delay, lateness, underruns), or null before the first.
func render_clock(from_peer: int = 1) -> NetRenderClock:
	return _render_clocks.get(from_peer)

func _now_in_ticks() -> float:
	return float(Time.get_ticks_usec()) / 1000000.0 * float(time.tick_rate)

func _process(delta: float) -> void:
	super(delta)
	var now_us := Time.get_ticks_usec()
	if _frame_us >= 0:
		var dt := float(now_us - _frame_us) / 1000000.0
		# A stall moves the typical frame a little (clamped); a lasting change of frame rate, fully.
		_frame_s = dt if _frame_s <= 0.0 else lerpf(_frame_s, minf(dt, 4.0 * _frame_s), 0.05)
	_frame_us = now_us

# Packets drained now follow a local stall (a load, a shader compile, a hidden tab): the gap since this
# session's latest _process is over STALL_TICKS and four typical frames, so when they arrived is unknown.
func _after_stall() -> bool:
	if _frame_us < 0 or _frame_s <= 0.0:
		return false
	var gap := float(Time.get_ticks_usec() - _frame_us) / 1000000.0
	return gap > maxf(STALL_TICKS / float(time.tick_rate), 4.0 * _frame_s)

func _render_clock_for(peer: int) -> NetRenderClock:
	var c: NetRenderClock = _render_clocks.get(peer)
	if c == null:
		c = NetRenderClock.new(time.tick_rate, float(NetSchema.interpolation_delay_ticks()), interpolation == NetRenderClock.ADAPTIVE)
		_render_clocks[peer] = c
	return c

func _on_left() -> void:
	_render_clocks.clear()
	_render_cache.clear()
	super()

func _on_peer_gone(id: int, was_in_game: bool) -> void:
	_render_clocks.erase(id)
	_render_cache.erase(id)
	super(id, was_in_game)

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
		if 11 + entry.size() > cap:
			# It would never fit, and would stay deferred (and written) every tick.
			if not _cap_reported:
				_cap_reported = true
				push_error("roomcode: roomcode/snapshot_byte_cap %d is too small for a %d-byte entry (%s), which is never sent; raise it to at least %d (266 fits any entry)" % [cap, entry.size(), e.node.name if e.node else e.name, 11 + entry.size()])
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
## deferred to a later tick, gaining priority while they wait (NetEntity.snapshot_deferred).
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
				(r[1][0] as NetEntity).snapshot_deferred(peer, tick)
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
	if is_host or from == 1:
		_render_clock_for(from).note(tick, _now_in_ticks(), _after_stall())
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

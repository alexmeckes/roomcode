class_name NetSessionSnapshots
extends NetSessionEntities
## Layer 4 of NetSession: the per-tick snapshot exchange with the per-peer priority accumulator and
## the byte cap.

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

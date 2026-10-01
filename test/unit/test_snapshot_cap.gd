extends NetTest
## NetBody and NetTransform on a host under the snapshot byte cap, through a session that records each
## peer's packets instead of sending them (no transport): an entry the cap defers for a peer keeps the
## entity sending until that peer gets one, also once it stops (a body's status change or rest pose
## with rest_keyframe_s 0, a transform's last pose), where nothing else would bring it later. The
## resend ranks 0 for peers that have it, a probe writing the tick again keeps the debt, a peer that
## leaves is not waited for, and an entry the cap can never hold is not sent (nor kept writing).

class CaptureSession extends NetSession:
	var got := {}   # peer -> Array of [tick, entity id, entry bytes]
	func send(bytes: PackedByteArray, to: int, _channel: int, _reliable: bool) -> void:
		var r := NetPacketReader.new(bytes)
		if r.get_u8() != NetSchema.Packet.SNAPSHOT:
			return
		var tick := r.get_u32()
		var count := r.get_u16()
		for i in count:
			var id := r.get_u16()
			r.get_u8()
			var n := r.get_u8()
			if not got.has(to):
				got[to] = []
			(got[to] as Array).append([tick, id, r.get_bytes_raw(n)])

class StatusBody extends RigidBody3D:
	var flag := 0
	func write_status(w: NetPacketWriter) -> void:
		w.put_u8(flag)

func test_deferred_entries_reach_every_peer() -> void:
	var old_cap: int = ProjectSettings.get_setting("roomcode/snapshot_byte_cap", 1200)
	# One body entry per packet: 7-byte header + 4-byte entry header + 25-byte state + 1 status byte.
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", 37)
	var s := _host()
	# The mover streams every tick and outranks the resting body (priority 2.5 against 1.0).
	var mover := _body(s, Vector3.ZERO, Vector3(5, 0, 0))
	var rest := _body(s, Vector3(3, 0, 0), Vector3.ZERO)
	var srb := rest.rb as StatusBody
	for i in 20:
		_tick(s)
	assert_true(rest.quiet, "the resting body is quiet")
	var before := rest.sent_count
	for i in 5:
		_tick(s)
	assert_eq(rest.sent_count, before, "a quiet body sends nothing (rest_keyframe_s 0)")

	# A status change the cap defers for every peer.
	s._priority.clear()
	srb.flag = 1
	var t0 := s.time.tick + 1
	_tick(s)
	assert_true(_last(s, 2, rest.net_id, t0).is_empty() and _last(s, 3, rest.net_id, t0).is_empty(), "the status change was deferred for both peers")
	rest.write_snapshot(NetPacketWriter.new(), s.time.tick)   # a probe re-writing the tick keeps the debt
	for i in 10:
		_tick(s)
	for p in [2, 3]:
		var e := _last(s, p, rest.net_id, t0)
		assert_eq(_status(e), 1, "peer %d got status 1 after the deferral" % p)
	before = rest.sent_count
	for i in 5:
		_tick(s)
	assert_eq(rest.sent_count, before, "quiet again once every peer has it")

	# Selected for peer 3, deferred for peer 2 (for 7 ticks: a resend to peer 3 would win before then).
	s._priority.clear()
	s._priority[2] = {rest.net_id: -5.0}
	s._priority[3] = {rest.net_id: 10.0}
	srb.flag = 2
	t0 = s.time.tick + 1
	_tick(s)
	assert_true(not _last(s, 3, rest.net_id, t0).is_empty() and _last(s, 2, rest.net_id, t0).is_empty(), "peer 3 has status 2, peer 2 was deferred")
	for i in 10:
		_tick(s)
	var e2 := _last(s, 2, rest.net_id, t0)
	assert_eq(_status(e2), 2, "peer 2 got status 2 after the deferral")
	assert_eq(_count(s, 3, rest.net_id, t0 + 1), 0, "peer 3, which has it, got no resend in that time")
	before = rest.sent_count
	for i in 5:
		_tick(s)
	assert_eq(rest.sent_count, before, "quiet again once peer 2 has it")

	# The body moves and stops; every tick of its rest window is deferred for peer 2.
	srb.position = Vector3(6, 0, 0)
	srb.linear_velocity = Vector3(1, 0, 0)
	s._priority.clear()
	s._priority[2] = {rest.net_id: 10.0}
	t0 = s.time.tick + 1
	_tick(s)
	assert_true(not _last(s, 2, rest.net_id, t0).is_empty(), "peer 2 saw it move")
	srb.position = Vector3(6.5, 0, 0)
	srb.linear_velocity = Vector3.ZERO
	t0 = s.time.tick + 1
	for i in 20:
		s._priority[2] = {rest.net_id: -5.0}
		_tick(s)
		if rest.quiet:
			break
	assert_true(_last(s, 2, rest.net_id, t0).is_empty(), "peer 2 got nothing while the body came to rest")
	s._priority.clear()
	for i in 10:
		_tick(s)
	var er := _last(s, 2, rest.net_id, t0)
	assert_true(not er.is_empty() and NetPacketReader.new(er[2]).get_body_state()[0].distance_to(Vector3(6.5, 0, 0)) < 0.01,
		"peer 2 got the rest pose after the deferral")
	before = rest.sent_count
	for i in 5:
		_tick(s)
	assert_eq(rest.sent_count, before, "quiet again once peer 2 has the rest pose")

	# Deferred for peer 3, which then joins a level (BODY_SYNC) or leaves: not waited for.
	for leave in [false, true]:
		s._priority.clear()
		s._priority[2] = {rest.net_id: 10.0}
		s._priority[3] = {rest.net_id: -5.0}
		srb.flag += 1
		t0 = s.time.tick + 1
		_tick(s)
		assert_true(_last(s, 3, rest.net_id, t0).is_empty(), "deferred for peer 3 (leave: %s)" % leave)
		if leave:
			s.peers.erase(3)
			s._priority.erase(3)
			rest.on_peer_left(3)
		else:
			s.peer_level_ready.emit(3)
		before = rest.sent_count
		for i in 5:
			_tick(s)
		assert_eq(rest.sent_count, before, "not waiting for peer 3 (leave: %s)" % leave)
	assert_true(mover.sent_count > 60, "the mover streamed every tick")
	s.active = false
	s.free()
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", old_cap)
	done()

func test_deferred_transform_pose_reaches_every_peer() -> void:
	var old_cap: int = ProjectSettings.get_setting("roomcode/snapshot_byte_cap", 1200)
	# One transform entry per packet: 7 + 4 + 19.
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", 30)
	var s := _host()
	var mover := _transform(s, Vector3.ZERO)
	var door := _transform(s, Vector3(3, 0, 0))
	for i in 10:
		mover.body.position.x += 0.1
		_tick(s)
	var before := _count(s, 2, door.net_id, 0) + _count(s, 3, door.net_id, 0)
	for i in 5:
		mover.body.position.x += 0.1
		_tick(s)
	assert_eq(_count(s, 2, door.net_id, 0) + _count(s, 3, door.net_id, 0), before, "a still door sends nothing")

	# The door moves once and stops: selected for peer 3, deferred for peer 2.
	door.body.position = Vector3(4, 0, 0)
	s._priority.clear()
	s._priority[2] = {door.net_id: -5.0}
	s._priority[3] = {door.net_id: 10.0}
	var t0 := s.time.tick + 1
	mover.body.position.x += 0.1
	_tick(s)
	assert_true(not _last(s, 3, door.net_id, t0).is_empty() and _last(s, 2, door.net_id, t0).is_empty(), "peer 3 has the new pose, peer 2 was deferred")
	s._priority.clear()
	for i in 10:
		mover.body.position.x += 0.1
		_tick(s)
	var e := _last(s, 2, door.net_id, t0)
	assert_true(not e.is_empty() and NetPacketReader.new(e[2]).get_pos().distance_to(Vector3(4, 0, 0)) < 0.01,
		"peer 2 got the pose the door stopped at after the deferral")
	assert_eq(_count(s, 3, door.net_id, t0 + 1), 0, "peer 3, which has it, got no resend in that time")
	before = _count(s, 2, door.net_id, 0) + _count(s, 3, door.net_id, 0)
	for i in 5:
		mover.body.position.x += 0.1
		_tick(s)
	assert_eq(_count(s, 2, door.net_id, 0) + _count(s, 3, door.net_id, 0), before, "still again once peer 2 has it")
	s.active = false
	s.free()
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", old_cap)
	done()

func test_entry_the_cap_cannot_hold() -> void:
	var old_cap: int = ProjectSettings.get_setting("roomcode/snapshot_byte_cap", 1200)
	# Under one body entry (7 + 4 + 26): never sent, and quiet like any resting body (expect one error).
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", 30)
	var s := _host()
	var rest := _body(s, Vector3.ZERO, Vector3.ZERO)
	for i in 20:
		_tick(s)
	assert_true(rest.quiet, "the body is quiet")
	var before := rest.sent_count
	for i in 5:
		_tick(s)
	assert_eq(rest.sent_count, before, "and writes nothing")
	assert_true(s.got.is_empty(), "no packets: the entry never fits")
	s.active = false
	s.free()
	ProjectSettings.set_setting("roomcode/snapshot_byte_cap", old_cap)
	done()

## A host with peers 2 and 3 in the game, in the tree.
func _host() -> CaptureSession:
	var s := CaptureSession.new()
	s.isolated_multiplayer = true
	s.is_host = true
	s.active = true
	s.local_id = 1
	for id in [1, 2, 3]:
		s.peers[id] = {"state": NetSessionBase.PeerState.IN_GAME, "name": "p%d" % id, "rtt_ms": 0.0, "ready": false}
	(Engine.get_main_loop() as SceneTree).root.add_child(s)
	return s

func _transform(s: NetSession, at: Vector3) -> NetTransform:
	var n := Node3D.new()
	n.position = at
	var nt := NetTransform.new()
	n.add_child(nt)
	s.add_child(n)
	return nt

func _body(s: NetSession, at: Vector3, vel: Vector3) -> NetBody:
	var rb := StatusBody.new()
	rb.freeze = true   # read from the node: no physics steps in a unit test
	rb.position = at
	rb.linear_velocity = vel
	var nb := NetBody.new()
	nb.rest_keyframe_s = 0.0
	rb.add_child(nb)
	s.add_child(rb)
	return nb

func _tick(s: NetSession) -> void:
	s.time.tick += 1
	s.time.ticked.emit(s.time.tick)

## The status byte an entry carried (the last byte), -1 for no entry.
func _status(e: Array) -> int:
	if e.is_empty():
		return -1
	var b: PackedByteArray = e[2]
	return b[b.size() - 1]

## Entries `peer` got for entity `id` at or after tick `from`.
func _count(s: CaptureSession, peer: int, id: int, from: int) -> int:
	var n := 0
	for e in s.got.get(peer, []):
		if int(e[0]) >= from and int(e[1]) == id:
			n += 1
	return n

## The newest entry `peer` got for entity `id` at or after tick `from`: [tick, id, bytes], or [].
func _last(s: CaptureSession, peer: int, id: int, from: int) -> Array:
	var out: Array = []
	for e in s.got.get(peer, []):
		if int(e[0]) >= from and int(e[1]) == id:
			out = e
	return out

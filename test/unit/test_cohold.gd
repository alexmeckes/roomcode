extends NetTest
## Co-carry hand lifetime through real event dispatch and snapshot selection. Only send() is
## replaced: all packets stay in memory, callbacks are disabled, and no transport opens sockets.

class CaptureSession extends NetSession:
	var sent: Array[Dictionary] = []
	func send(bytes: PackedByteArray, to: int, channel: int, reliable: bool) -> void:
		sent.append({"bytes": bytes.duplicate(), "to": to, "channel": channel, "reliable": reliable})

class TestPeer extends RefCounted:
	var world: SubViewport
	var session: CaptureSession
	var prop: NetProp
	var hand: Node3D

func test_first_client_confirmation_keeps_target_uploading() -> void:
	var host := _build(1)
	var client := _build(2)
	_join(host, client)
	assert_eq(client.prop.state, NetSchema.PropState.CO_HELD, "first confirmation enters co-carry")
	assert_true(client.prop.rb.freeze, "client remains a proxy")
	assert_true(client.prop.should_send_from_client(), "confirmation preserves target uploads")
	for tick in [11, 12]:
		client.hand.position = Vector3(tick, 3, 1)
		_upload(client, host, tick)
		assert_vec_almost(_target(host, 2), client.hand.global_position, 0.01, "confirmed hand follows each move")
	_dispose([host, client])
	done()

func test_first_host_grab_keeps_spring_target_following() -> void:
	var host := _build(1)
	assert_true(host.prop.request_grab(host.hand), "host starts the carry")
	assert_eq(host.prop.state, NetSchema.PropState.CO_HELD)
	assert_true(not host.prop.rb.freeze, "host keeps simulating")
	for position in [Vector3(8, 4, 2), Vector3(-3, 2, 5)]:
		host.hand.position = position
		host.prop._cohold_step()
		assert_vec_almost(_target(host, 1), position, 0.001, "host's spring follows its moving hand")
	host.prop.release(Vector3.ZERO)
	assert_true(host.prop.holders.is_empty() and host.prop._targets.is_empty(), "host release removes its target")
	assert_true(host.prop.request_grab(host.hand), "host can grab again after release")
	_dispose([host])
	done()

func test_two_targets_stay_independent_when_one_holder_releases() -> void:
	var host := _build(1)
	var a := _build(2)
	var b := _build(3)
	_join(host, a)
	_relay(host.session, b.session, NetSchema.Packet.COHOLD_UPDATE)
	_join(host, b)
	_relay(host.session, a.session, NetSchema.Packet.COHOLD_UPDATE)
	assert_eq(host.prop.holders.size(), 2, "both clients joined")
	a.hand.position = Vector3(4, 2, 1)
	b.hand.position = Vector3(-5, 3, 2)
	_upload(a, host, 11)
	_upload(b, host, 11)
	assert_vec_almost(_target(host, 2), a.hand.global_position, 0.01, "B's upload preserves A's target")
	assert_vec_almost(_target(host, 3), b.hand.global_position, 0.01, "B has its own target")
	a.hand.position = Vector3(6, 2, 3)
	_upload(a, host, 12)
	assert_vec_almost(_target(host, 2), a.hand.global_position, 0.01, "A's second move updates A")
	assert_vec_almost(_target(host, 3), b.hand.global_position, 0.01, "A's second move preserves B")

	# Hold an actual target packet, then deliver it after the reliable release.
	a.hand.position = Vector3(9, 4, 6)
	var queued := _snapshot(a, 13)
	a.prop.release(Vector3.ZERO)
	assert_eq(_relay(a.session, host.session, NetSchema.Packet.COHOLD_RELEASE), 1, "release reaches host")
	_relay(host.session, a.session, NetSchema.Packet.COHOLD_UPDATE)
	_relay(host.session, b.session, NetSchema.Packet.COHOLD_UPDATE)
	assert_eq(host.prop.holders.size(), 1)
	assert_true(host.prop.holders.has(3), "B remains a holder")
	assert_eq(host.prop.state, NetSchema.PropState.CO_HELD, "one release keeps the remaining carry active")
	host.session._on_peer_packet(2, queued)
	assert_true(not host.prop._targets.has(2), "departed holder's queued upload cannot restore its target")
	assert_vec_almost(_target(host, 3), b.hand.global_position, 0.01, "queued A upload cannot overwrite B")
	_assert_no_upload(a, 14)
	b.hand.position = Vector3(-7, 5, 4)
	_upload(b, host, 14)
	assert_vec_almost(_target(host, 3), b.hand.global_position, 0.01, "remaining holder continues moving")
	_dispose([host, a, b])
	done()

func test_session_start_resets_carry_membership_and_intent() -> void:
	for id in [1, 2]:
		var peer := _build(id)
		assert_true(peer.prop.request_grab(peer.hand))
		if id == 1:
			peer.prop._host_add_holder(3)
			peer.prop._cohold_step()
		else:
			_update_holders(peer, [2, 3])
		assert_eq(peer.prop.holders.size(), 2, "restart begins with an existing carry")
		peer.session.session_started.emit(id == 1)
		assert_eq(peer.prop.state, NetSchema.PropState.SIMULATING)
		assert_true(peer.prop.holders.is_empty() and peer.prop._targets.is_empty(), "restart forgets old holders and targets")
		assert_true(not peer.prop.is_held_by(id), "restart clears local carry intent")
		if id != 1:
			_assert_no_upload(peer, 11)
		assert_true(peer.prop.request_grab(peer.hand), "restart permits a new grab")
		_dispose([peer])
	done()

func test_host_send_home_clears_carry_and_allows_another_grab() -> void:
	var host := _build(1)
	assert_true(host.prop.request_grab(host.hand))
	host.prop._host_add_holder(2)
	host.prop._cohold_step()
	host.prop._host_send_home()
	assert_true(host.prop.holders.is_empty() and host.prop._targets.is_empty(), "send-home forgets all holders and targets")
	assert_true(not host.prop.is_held_by(1), "send-home ends the local carry")
	assert_true(host.prop.request_grab(host.hand), "a returned prop can be grabbed again")
	host.hand.position = Vector3(3, 4, 5)
	host.prop._cohold_step()
	assert_vec_almost(_target(host, 1), host.hand.global_position, 0.001, "new carry tracks the hand")
	_dispose([host])
	done()

func test_rejected_cohold_request_stops_local_uploads() -> void:
	for keep_remote in [true, false]:
		var client := _build(2)
		assert_true(client.prop.request_grab(client.hand))
		var remaining: Array[int] = []
		if keep_remote:
			remaining.append(3)
		_update_holders(client, remaining, true)
		assert_true(not client.prop.is_held_by(2), "correlated rejection removes local carry intent")
		_assert_no_upload(client, 11)
		assert_true(client.prop.request_grab(client.hand), "denied or removed holder can request again")
		_dispose([client])
	done()

func test_ordinary_grab_still_attaches_and_releases() -> void:
	var client := _build(2)
	client.prop.heavy = false
	assert_true(client.prop.request_grab(client.hand))
	client.hand.position = Vector3(3, 2, 1)
	client.prop._physics_process(1.0 / 60.0)
	assert_vec_almost(client.prop.rb.global_position, client.hand.global_position, 0.001, "ordinary hold follows its hand")
	client.prop.release(Vector3(2, 0, 0))
	var released_at := client.prop.rb.global_position
	client.hand.position = Vector3(9, 8, 7)
	client.prop._physics_process(1.0 / 60.0)
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED)
	assert_vec_almost(client.prop.rb.global_position, released_at, 0.001, "release stops following the hand")
	_dispose([client])
	done()

func _build(id: int) -> TestPeer:
	var peer := TestPeer.new()
	peer.world = SubViewport.new()
	peer.world.name = "CoholdPeer%d" % id
	peer.world.world_3d = World3D.new()
	var tree := Engine.get_main_loop() as SceneTree
	tree.root.add_child(peer.world)
	peer.session = CaptureSession.new()
	peer.session.name = "Session"
	peer.session.isolated_multiplayer = true
	peer.session.is_host = id == 1
	peer.session.local_id = id
	peer.session.active = true
	peer.session.time.tick_mode = NetTime.FREE
	peer.session.time.tick = 10
	for other in [1, 2, 3]:
		peer.session.peers[other] = {"state": NetSessionBase.PeerState.IN_GAME}
	peer.world.add_child(peer.session)
	peer.session.set_process(false)
	peer.session.time.set_process(false)
	# NetTime's physics-frame signal is separate from Node processing; ticks here are manual.
	tree.physics_frame.disconnect(peer.session.time._on_physics_frame)
	peer.hand = Node3D.new()
	peer.hand.position = Vector3(2, 1, 0)
	peer.session.add_child(peer.hand)
	var body := RigidBody3D.new()
	body.gravity_scale = 0.0
	var shape := CollisionShape3D.new()
	shape.shape = BoxShape3D.new()
	body.add_child(shape)
	peer.prop = NetProp.new()
	peer.prop.heavy = true
	peer.prop.respawn_at_home = false
	body.add_child(peer.prop)
	peer.session.add_child(body)
	peer.prop.set_process(false)
	peer.prop.set_physics_process(false)
	return peer

func _join(host: TestPeer, client: TestPeer) -> void:
	assert_true(client.prop.request_grab(client.hand), "client requests carry")
	assert_true(not client.prop.should_send_from_client(), "pending carry does not upload before its grant")
	assert_eq(_relay(client.session, host.session, NetSchema.Packet.GRAB), 1, "host receives grab")
	assert_eq(_relay(host.session, client.session, NetSchema.Packet.COHOLD_UPDATE), 1, "client receives confirmation")
	assert_true(client.prop._local_grant >= 0, "confirmation supplies the host's grant token")

## Deliver selected packets while retaining other destinations and packet types for later.
func _relay(source: CaptureSession, destination: CaptureSession, type: int) -> int:
	var remaining: Array[Dictionary] = []
	var delivered := 0
	for packet in source.sent:
		var bytes: PackedByteArray = packet["bytes"]
		if int(packet["to"]) == destination.local_id and int(bytes[0]) == type:
			destination._on_peer_packet(source.local_id, bytes)
			delivered += 1
		else:
			remaining.append(packet)
	source.sent = remaining
	return delivered

func _tick(peer: TestPeer, tick: int) -> void:
	peer.session.sent.clear()
	peer.session.time.tick = tick
	peer.session._on_tick(tick)

func _snapshot(peer: TestPeer, tick: int) -> PackedByteArray:
	_tick(peer, tick)
	assert_eq(peer.session.sent.size(), 1, "co-holder sends one target snapshot")
	if peer.session.sent.size() != 1:
		return PackedByteArray()
	var packet: Dictionary = peer.session.sent[0]
	assert_eq(packet["to"], 1)
	assert_eq(packet["channel"], NetSchema.CH_SNAPSHOT)
	assert_eq(packet["reliable"], false)
	var bytes: PackedByteArray = packet["bytes"]
	assert_eq(bytes.size(), 22, "snapshot header + entry header + cohold subtype, grant and position")
	if bytes.size() == 22:
		var r := NetPacketReader.new(bytes)
		assert_eq(r.get_u8(), NetSchema.Packet.SNAPSHOT)
		assert_eq(r.get_u32(), tick)
		assert_eq(r.get_u16(), 1)
		assert_eq(r.get_u16(), peer.prop.net_id)
		assert_eq(r.get_u8(), NetSchema.Kind.PROP)
		assert_eq(r.get_u8(), 11)
		assert_eq(r.get_u8(), NetSchema.PropEntry.COHOLD_TARGET)
		assert_eq(r.get_u32(), peer.prop._local_grant, "snapshot identifies the confirmed carry")
		assert_vec_almost(r.get_pos(), peer.hand.global_position, 0.01, "snapshot encodes the current hand")
	return bytes

func _upload(client: TestPeer, host: TestPeer, tick: int) -> void:
	host.session._on_peer_packet(client.session.local_id, _snapshot(client, tick))

func _target(host: TestPeer, holder: int) -> Vector3:
	return host.prop._targets.get(holder, Vector3(-999, -999, -999))

func _assert_no_upload(client: TestPeer, tick: int) -> void:
	_tick(client, tick)
	assert_true(client.session.sent.is_empty(), "no target uploads without local carry intent")

## A complete synthetic host descriptor: an accepted carry or an explicit correlated rejection.
func _update_holders(client: TestPeer, holders: Array[int], reject_request: bool = false) -> void:
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.GRAB_DENIED if reject_request else NetSchema.Packet.COHOLD_UPDATE)
	w.put_u16(client.prop.net_id)
	w.put_u32(10)
	var epoch := (client.prop.authority_seq + 1) & 0xffffffff
	w.put_u32(epoch)
	w.put_u32(client.session.local_id)
	w.put_u32(client.prop.ownership_seq)
	w.put_u8(NetSchema.PropState.SIMULATING if holders.is_empty() else NetSchema.PropState.CO_HELD)
	w.put_u32(0)   # ordinary holder
	w.put_u32(1)   # host simulates the carry
	w.put_u32(0)   # no ordinary ownership request
	var st := client.prop._current_state()
	w.put_body_state(st[0], st[1], st[2], st[3])
	w.put_u8(holders.size())
	for holder in holders:
		w.put_u32(holder)
		w.put_u32(client.prop.ownership_seq if holder == client.session.local_id else 1)
		w.put_u32(epoch)
	client.session._on_peer_packet(1, w.bytes())

func _dispose(peers: Array[TestPeer]) -> void:
	for peer in peers:
		peer.session.active = false
		peer.world.free()

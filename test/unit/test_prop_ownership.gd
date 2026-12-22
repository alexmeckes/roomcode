extends NetTest
## Deterministic ownership races through captured session packets. No transports or sockets;
## timers and callbacks are disabled, ticks and packet delivery order are explicit.

class CaptureSession extends NetSession:
	var sent: Array[Dictionary] = []
	func send(bytes: PackedByteArray, to: int, channel: int, reliable: bool) -> void:
		sent.append({"bytes": bytes.duplicate(), "to": to, "channel": channel, "reliable": reliable})

class TestPeer extends RefCounted:
	var world: SubViewport
	var session: CaptureSession
	var prop: NetProp
	var hand: Node3D
	var grabber: NetGrabber

func test_old_body_cannot_replace_new_throw_or_host_relay() -> void:
	var host := _build(1)
	var client := _build(2)
	_confirm_grab(host, client, 100)
	_release(host, client, 101, Vector3(1, 2, 3))
	var old := _snapshot(client, 102, 1)
	# A clock correction can make an old grant's tick exceed a newer command's tick.
	var old_future := _snapshot(client, 1000, 1)
	_confirm_grab(host, client, 103)
	_release(host, client, 104, Vector3(7, 8, 9))
	var epoch := host.prop.authority_seq
	for packet in [old, old_future]:
		host.session._on_peer_packet(2, packet)
		assert_eq(host.prop.authority_seq, epoch)
		assert_eq(host.prop.last_snapshot_tick, 104, "old grant does not advance the current fence")
		assert_vec_almost(host.prop._latest_state[0], Vector3(7, 8, 9), 0.01, "old upload cannot replace relay state")
		assert_vec_almost(host.prop.buffer.latest()["pos"], Vector3(7, 8, 9), 0.01)
	_assert_body(_snapshot(host, 105, 3), epoch, Vector3(7, 8, 9))
	_place(client, Vector3(10, 11, 12))
	host.session._on_peer_packet(2, _snapshot(client, 106, 1))
	assert_vec_almost(host.prop._latest_state[0], Vector3(10, 11, 12), 0.01, "current grant still updates")
	_assert_body(_snapshot(host, 107, 3), epoch, Vector3(10, 11, 12))
	_dispose([host, client])
	done()

func test_old_relayed_body_cannot_replace_initialized_observer_state() -> void:
	var host := _build(1)
	var client := _build(2)
	var observer := _build(3)
	host.session.peer_joined.emit(3)
	_deliver(host, observer, NetSchema.Packet.PROP_SYNC)
	assert_true(observer.prop._epoch_known, "observer starts from an authoritative epoch")
	_confirm_grab(host, client, 100)
	_deliver(host, observer, NetSchema.Packet.GRAB_ACK)
	_release(host, client, 101, Vector3(1, 2, 3))
	_deliver(host, observer, NetSchema.Packet.RELEASE)
	var old := _snapshot(host, 102, 3)
	var old_future := _snapshot(host, 1000, 3)
	_confirm_grab(host, client, 103)
	_deliver(host, observer, NetSchema.Packet.GRAB_ACK)
	_release(host, client, 104, Vector3(7, 8, 9))
	_deliver(host, observer, NetSchema.Packet.RELEASE)
	observer.session._on_peer_packet(1, _snapshot(host, 105, 3))
	var epoch := observer.prop.authority_seq
	var buffered := observer.prop.buffer.size()
	for packet in [old, old_future]:
		observer.session._on_peer_packet(1, packet)
		assert_eq(observer.prop.authority_seq, epoch)
		assert_eq(observer.prop.last_snapshot_tick, 105, "retired relay epoch cannot move observer's fence")
		assert_eq(observer.prop.buffer.size(), buffered, "retired relay cannot enter the observer's buffer")
		assert_vec_almost(observer.prop.buffer.latest()["pos"], Vector3(7, 8, 9), 0.01)
		assert_eq(observer.prop.state, NetSchema.PropState.SIMULATING)
	_place(client, Vector3(10, 11, 12))
	host.session._on_peer_packet(2, _snapshot(client, 106, 1))
	observer.session._on_peer_packet(1, _snapshot(host, 107, 3))
	assert_eq(observer.prop.last_snapshot_tick, 107, "current relay still reaches the initialized observer")
	assert_vec_almost(observer.prop.buffer.latest()["pos"], Vector3(10, 11, 12), 0.01)
	_dispose([host, client, observer])
	done()

func test_old_handback_cannot_revoke_pending_or_confirmed_new_throw() -> void:
	var host := _build(1)
	var client := _build(2)
	_confirm_grab(host, client, 10)
	_release(host, client, 11, Vector3(1, 2, 3))
	host.prop._host_take_over(host.prop._latest_state.duplicate(), 2)
	var old := _take(host, 2, NetSchema.Packet.HANDBACK)
	_set_tick(host, client, 20)
	assert_true(client.prop.request_grab(client.hand))
	client.prop.release(Vector3(2, 0, 0))
	var pending := client.prop._pending_grab
	client.session._on_peer_packet(1, old)
	assert_eq(client.prop._pending_grab, pending, "old handback cannot resolve a newer request")
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED)
	assert_eq(client.prop.authority_peer, 2)
	_deliver(client, host, NetSchema.Packet.GRAB)
	_deliver(host, client, NetSchema.Packet.GRAB_ACK)
	_deliver(client, host, NetSchema.Packet.RELEASE)
	var epoch := client.prop.authority_seq
	var fence := client.prop.last_snapshot_tick
	client.session._on_peer_packet(1, old)
	assert_eq(client.prop.authority_seq, epoch)
	assert_eq(client.prop.last_snapshot_tick, fence, "old handback does not change the new fence")
	assert_true(client.prop.should_send_from_client(), "new throw keeps its grant")
	host.prop._host_take_over(host.prop._latest_state.duplicate(), 2)
	_deliver(host, client, NetSchema.Packet.HANDBACK)
	assert_eq(client.prop.state, NetSchema.PropState.SIMULATING)
	assert_eq(client.prop.authority_peer, 1)
	assert_true(not client.prop.should_send_from_client(), "current handback revokes the throw")
	_dispose([host, client])
	done()

func test_correlated_ack_preserves_hand_and_grabber_through_host_contest() -> void:
	var host := _build(1)
	var client := _build(2)
	assert_true(client.grabber.grab_prop(client.prop))
	assert_true(host.prop.request_grab(host.hand))
	assert_eq(host.prop.ownership_seq, client.prop.ownership_seq, "different peers may use the same request number")
	_deliver(host, client, NetSchema.Packet.GRAB_ACK)
	host.prop.release(Vector3.ZERO)
	_deliver(host, client, NetSchema.Packet.RELEASE)
	assert_eq(client.prop._pending_grab, client.prop.ownership_seq, "another peer's reply cannot accept our request")
	assert_true(client.prop._hand == client.hand, "pending hand survives unrelated controls")
	assert_true(client.grabber.held == client.prop, "grabber keeps tracking pending intent")
	assert_true(client.prop.state_changed.is_connected(client.grabber._on_held_state_changed))
	_deliver(client, host, NetSchema.Packet.GRAB)
	_deliver(host, client, NetSchema.Packet.GRAB_ACK)
	assert_eq(client.prop._pending_grab, 0)
	assert_true(client.prop._hand == client.hand)
	assert_true(client.grabber.held == client.prop, "own correlated ACK preserves tracking")
	client.hand.position = Vector3(4, 5, 6)
	client.prop._physics_process(1.0 / 60.0)
	assert_vec_almost(client.prop.rb.global_position, client.hand.global_position, 0.001)
	client.grabber.drop()
	assert_true(client.grabber.held == null, "confirmed grab can still be dropped")
	_deliver(client, host, NetSchema.Packet.RELEASE)
	assert_eq(host.prop.state, NetSchema.PropState.RELEASED)
	_dispose([host, client])
	done()

func test_denial_clears_its_request_but_cannot_cancel_a_newer_one() -> void:
	var host := _build(1)
	var client := _build(2)
	assert_true(host.prop.request_grab(host.hand))
	_take(host, 2, NetSchema.Packet.GRAB_ACK)   # client has not learned of the host's hold
	assert_true(client.grabber.grab_prop(client.prop))
	_deliver(client, host, NetSchema.Packet.GRAB)
	var denial := _take(host, 2, NetSchema.Packet.GRAB_DENIED)
	client.session._on_peer_packet(1, denial)
	assert_eq(client.prop._pending_grab, 0)
	assert_true(client.prop._pending_hand == null)
	assert_true(client.grabber.held == null, "matching denial releases grabber tracking")
	assert_true(not client.prop.should_send_from_client())
	host.prop.release(Vector3.ZERO)
	_deliver(host, client, NetSchema.Packet.RELEASE)
	assert_true(client.grabber.grab_prop(client.prop))
	var request := client.prop.ownership_seq
	client.session._on_peer_packet(1, denial)
	assert_eq(client.prop._pending_grab, request, "old denial cannot clear pending request2")
	assert_true(client.grabber.held == client.prop)
	_deliver(client, host, NetSchema.Packet.GRAB)
	var ack := _take(host, 2, NetSchema.Packet.GRAB_ACK)
	client.session._on_peer_packet(1, ack)
	var epoch := client.prop.authority_seq
	client.session._on_peer_packet(1, denial)
	client.session._on_peer_packet(1, ack)   # duplicate reply must also be inert
	assert_eq(client.prop.authority_seq, epoch)
	assert_true(client.prop._hand == client.hand and client.grabber.held == client.prop)
	_dispose([host, client])
	done()

func test_release_end_and_regrab_before_ack_keep_request_order() -> void:
	var host := _build(1)
	var client := _build(2)
	assert_true(client.prop.request_grab(client.hand))
	client.prop.release(Vector3(2, 0, 0))
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED, "unconfirmed release is immediate locally")
	assert_true(not client.prop.should_send_from_client(), "unconfirmed throw cannot upload")
	client.prop._finish_release_locally()
	assert_true(client.prop.request_grab(client.hand))
	client.prop.release(Vector3(3, 0, 0))
	var request := client.prop.ownership_seq
	_deliver(client, host, NetSchema.Packet.GRAB)
	var old_ack := _take(host, 2, NetSchema.Packet.GRAB_ACK)
	_deliver(client, host, NetSchema.Packet.RELEASE)
	_deliver(client, host, NetSchema.Packet.RELEASE_END)
	var old_end := _take(host, 2, NetSchema.Packet.RELEASE)
	_deliver(client, host, NetSchema.Packet.GRAB)
	_deliver(client, host, NetSchema.Packet.RELEASE)
	assert_eq(host.prop._owner_request, request, "host accepts reliable commands for request2")
	assert_eq(host.prop.state, NetSchema.PropState.RELEASED)
	client.session._on_peer_packet(1, old_ack)
	client.session._on_peer_packet(1, old_end)
	assert_eq(client.prop._pending_grab, request)
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED)
	_deliver(host, client, NetSchema.Packet.GRAB_ACK)
	assert_eq(client.prop._pending_grab, 0)
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED, "ACK must not reattach an already released hand")
	assert_true(client.prop.should_send_from_client())
	host.session._on_peer_packet(2, _snapshot(client, 11, 1))
	assert_eq(host.prop.last_snapshot_tick, 11, "latest granted throw reaches host")
	_dispose([host, client])
	done()

func test_cohold_tokens_and_target_ticks_survive_membership_changes() -> void:
	var host := _build(1, true)
	var client := _build(2, true)
	_confirm_grab(host, client, 10)
	client.hand.position = Vector3(1, 2, 3)
	var retired := _snapshot(client, 1000, 1)
	client.prop.release(Vector3.ZERO)
	_deliver(client, host, NetSchema.Packet.COHOLD_RELEASE)
	_deliver(host, client, NetSchema.Packet.COHOLD_UPDATE)
	_confirm_grab(host, client, 20)
	var token := client.prop._local_grant
	client.hand.position = Vector3(4, 5, 6)
	var earlier := _snapshot(client, 21, 1)
	client.hand.position = Vector3(7, 8, 9)
	host.session._on_peer_packet(2, _snapshot(client, 22, 1))
	host.session._on_peer_packet(2, earlier)
	host.session._on_peer_packet(2, retired)
	assert_eq(host.prop._target_ticks[2], 22)
	assert_vec_almost(host.prop._targets[2], Vector3(7, 8, 9), 0.01, "old token and out-of-order target cannot overwrite latest")
	host.prop._host_add_holder(3, 1)
	_deliver(host, client, NetSchema.Packet.COHOLD_UPDATE)
	assert_eq(client.prop._local_grant, token, "another holder's grant does not retire our token")
	host.prop.on_peer_left(3)
	_deliver(host, client, NetSchema.Packet.COHOLD_UPDATE)
	client.hand.position = Vector3(10, 11, 12)
	host.session._on_peer_packet(2, _snapshot(client, 23, 1))
	assert_vec_almost(host.prop._targets[2], client.hand.global_position, 0.01, "surviving holder continues after disconnect")
	_dispose([host, client])
	done()

func test_heavy_release_and_regrab_before_ack_keep_latest_carry_intent() -> void:
	var host := _build(1, true)
	var client := _build(2, true)
	assert_true(client.grabber.grab_prop(client.prop))
	var retired_request := client.prop.ownership_seq
	client.grabber.drop()
	assert_true(not client.prop._local_cohold and not client.prop.should_send_from_client())
	assert_true(client.grabber.grab_prop(client.prop), "heavy prop can be regrabbed before the first reply")
	var request := client.prop.ownership_seq
	assert_true(request != retired_request)
	assert_true(not client.prop.should_send_from_client(), "latest carry waits for its own grant")
	_deliver(client, host, NetSchema.Packet.GRAB)
	var old_grant := _take(host, 2, NetSchema.Packet.COHOLD_UPDATE)
	_deliver(client, host, NetSchema.Packet.COHOLD_RELEASE)
	var old_release := _take(host, 2, NetSchema.Packet.COHOLD_UPDATE)
	_deliver(client, host, NetSchema.Packet.GRAB)
	assert_eq(host.prop._holder_requests[2], request, "host processes the second membership after the first release")
	var fence := client.prop.last_snapshot_tick
	for packet in [old_grant, old_release]:
		client.session._on_peer_packet(1, packet)
		assert_eq(client.prop._pending_grab, request, "earlier membership controls cannot resolve the latest request")
		assert_eq(client.prop.last_snapshot_tick, fence)
		assert_true(client.prop._local_cohold and client.prop._cohold_hand == client.hand)
		assert_true(client.grabber.held == client.prop, "grabber retains the latest pending carry")
		assert_true(not client.prop.should_send_from_client())
	_deliver(host, client, NetSchema.Packet.COHOLD_UPDATE)
	assert_eq(client.prop._pending_grab, 0)
	assert_eq(client.prop.state, NetSchema.PropState.CO_HELD)
	assert_eq(client.prop._local_grant, host.prop._holder_tokens[2])
	assert_true(client.prop._cohold_hand == client.hand and client.grabber.held == client.prop)
	assert_true(client.prop.should_send_from_client())
	client.hand.position = Vector3(4, 5, 6)
	host.session._on_peer_packet(2, _snapshot(client, 11, 1))
	assert_vec_almost(host.prop._targets[2], client.hand.global_position, 0.01, "only the latest confirmed carry supplies targets")
	client.grabber.drop()
	_deliver(client, host, NetSchema.Packet.COHOLD_RELEASE)
	_deliver(host, client, NetSchema.Packet.COHOLD_UPDATE)
	assert_true(host.prop.holders.is_empty() and host.prop._targets.is_empty())
	assert_true(not client.prop.should_send_from_client(), "latest carry still releases cleanly")
	_dispose([host, client])
	done()

func test_late_join_sync_bootstraps_simulating_epoch_before_snapshots() -> void:
	var host := _build(1)
	var client := _build(3)
	assert_true(host.prop.request_grab(host.hand))
	host.prop.release(Vector3.ZERO)
	_place(host, Vector3(4, 5, 6))
	var snapshot := _snapshot(host, 20, 3)
	client.session._on_peer_packet(1, snapshot)
	assert_true(not client.prop._epoch_known and client.prop.buffer.size() == 0, "uninitialized client cannot adopt an arbitrary snapshot epoch")
	host.session.peer_joined.emit(3)
	_deliver(host, client, NetSchema.Packet.PROP_SYNC)
	assert_true(client.prop._epoch_known)
	assert_eq(client.prop.authority_seq, host.prop.authority_seq)
	assert_eq(client.prop.state, NetSchema.PropState.SIMULATING)
	_place(host, Vector3(7, 8, 9))
	client.session._on_peer_packet(1, _snapshot(host, 21, 3))
	assert_eq(client.prop.last_snapshot_tick, 21, "initialized client accepts the next matching snapshot")
	assert_vec_almost(client.prop.buffer.latest()["pos"], Vector3(7, 8, 9), 0.01)
	_dispose([host, client])
	done()

func test_dynamic_spawn_replay_includes_current_prop_epoch() -> void:
	var host := _build(1)
	var client := _build(3)
	var scene := _prop_scene()
	host.session.spawnable_scenes.append(scene)
	client.session.spawnable_scenes.append(scene)
	var spawned := host.session.spawn(0, 1, Vector3(2, 3, 4)) as NetProp
	assert_true(spawned != null)
	if spawned != null:
		spawned._host_grab(1, 9, host.hand)
		# Late-join replay uses the entity's current state, not its original SPAWN bytes.
		client.session._on_peer_packet(1, host.session._spawn_packet(spawned.net_id))
		var copy := client.session.registry.get_entity(spawned.net_id) as NetProp
		assert_true(copy != null)
		if copy != null:
			assert_true(copy.is_dynamic() and copy._epoch_known)
			assert_eq(copy.authority_seq, spawned.authority_seq)
			assert_eq(copy.state, NetSchema.PropState.HELD)
			assert_eq(copy.holder, 1)
			assert_eq(copy._owner_request, 9)
	_dispose([host, client])
	done()

func test_disconnect_revokes_uploads_and_session_end_clears_intent() -> void:
	var host := _build(1)
	var client := _build(2)
	_confirm_grab(host, client, 10)
	_release(host, client, 11, Vector3(3, 4, 5))
	var old := _snapshot(client, 1000, 1)
	var epoch := host.prop.authority_seq
	host.prop.on_peer_left(2)
	assert_true(NetProp._serial_newer(host.prop.authority_seq, epoch))
	assert_eq(host.prop.authority_peer, 1)
	assert_eq(host.prop.state, NetSchema.PropState.SIMULATING)
	host.session._on_peer_packet(2, old)
	assert_true(host.prop._latest_state.is_empty(), "disconnected grant cannot resume relay")
	assert_eq(host.prop.last_snapshot_tick, -1)
	client.session.session_ended.emit("test")
	assert_eq(client.prop._local_grant, -1)
	assert_eq(client.prop._pending_grab, 0)
	assert_true(not client.prop._epoch_known and client.prop.buffer.size() == 0)
	client.session.session_started.emit(false)
	assert_true(client.prop.request_grab(client.hand), "fresh session can request again")
	assert_eq(client.prop.ownership_seq, 1)
	_dispose([host, client])
	done()

func test_request_and_host_epoch_wrap_keep_new_grant_distinct() -> void:
	var host := _build(1)
	var client := _build(2)
	host.prop.authority_seq = 0xfffffffe
	client.prop.ownership_seq = 0xfffffffe
	var old_ack := _confirm_grab(host, client, 10)
	assert_eq(client.prop.ownership_seq, 0xffffffff)
	assert_eq(client.prop._local_grant, 0xffffffff)
	_release(host, client, 11, Vector3(1, 2, 3))
	_confirm_grab(host, client, 12)
	assert_eq(client.prop.ownership_seq, 1, "request wrap skips reserved zero")
	assert_eq(host.prop._host_requests[2], 1, "host accepts request after wrap")
	assert_eq(client.prop.authority_seq, 0, "zero is a valid wrapped host epoch")
	assert_eq(client.prop._local_grant, 0)
	client.session._on_peer_packet(1, old_ack)
	assert_eq(client.prop._local_grant, 0, "pre-wrap ACK cannot replace wrapped grant")
	_release(host, client, 13, Vector3(4, 5, 6))
	host.session._on_peer_packet(2, _snapshot(client, 14, 1))
	assert_eq(host.prop.last_snapshot_tick, 14, "epoch zero authorizes current uploads")
	assert_true(not NetProp._serial_newer(0x80000000, 0), "ambiguous half-range does not count as newer")
	_dispose([host, client])
	done()

func test_grab_requires_readiness_and_premature_host_request_is_denied() -> void:
	var host := _build(1)
	var client := _build(2)
	client.session.peers[2]["state"] = NetSessionBase.PeerState.LOADING
	assert_true(not client.prop.request_grab(client.hand), "loading client cannot start an optimistic grab")
	assert_eq(client.prop._pending_grab, 0)
	assert_true(client.session.sent.is_empty())
	client.session.peers[2]["state"] = NetSessionBase.PeerState.IN_GAME
	assert_true(client.prop.request_grab(client.hand))
	host.session.peers[2]["state"] = NetSessionBase.PeerState.LOADING
	_deliver(client, host, NetSchema.Packet.GRAB)
	_deliver(host, client, NetSchema.Packet.GRAB_DENIED)
	assert_eq(client.prop._pending_grab, 0, "host readiness disagreement gets a correlated resolution")
	assert_eq(client.prop.state, NetSchema.PropState.SIMULATING)
	assert_true(not client.prop.should_send_from_client())
	_dispose([host, client])
	done()

## A grab in flight while the host changes level reaches the new level's prop, which has the same id.
func test_grab_from_before_a_level_change_does_not_block_the_next_one() -> void:
	var host := _build(1)
	var client := _build(2)
	assert_true(client.prop.request_grab(client.hand))
	var stale := _take(client, 1, NetSchema.Packet.GRAB)
	for peer: TestPeer in [host, client]:
		peer.session.level_generation = 1
		peer.prop._on_session_started(peer.session.is_host)   # what a new prop does in _ready
	host.session.peers[2]["state"] = NetSessionBase.PeerState.LOADING
	host.session._on_peer_packet(2, stale)
	host.session.peers[2]["state"] = NetSessionBase.PeerState.IN_GAME
	assert_true(client.prop.request_grab(client.hand), "the client grabs again in the new level")
	_deliver(host, client, NetSchema.Packet.GRAB_DENIED)
	assert_true(client.prop._pending_grab != 0, "the answer to the old grab does not end the new one")
	_deliver(client, host, NetSchema.Packet.GRAB)
	assert_eq(host.prop.state, NetSchema.PropState.HELD, "the host grants it")
	assert_eq(host.prop.holder, 2)
	_deliver(host, client, NetSchema.Packet.GRAB_ACK)
	assert_true(client.prop._pending_grab == 0 and client.prop._local_grant >= 0, "and the client knows")
	_dispose([host, client])
	done()

func test_repeated_sync_preserves_locally_authored_grant_phase() -> void:
	var host := _build(1)
	var client := _build(2)
	_confirm_grab(host, client, 10)
	var grant := client.prop._local_grant
	host.session.peer_level_ready.emit(2)
	_deliver(host, client, NetSchema.Packet.PROP_SYNC)
	assert_eq(client.prop.state, NetSchema.PropState.HELD)
	assert_true(client.prop._hand == client.hand)
	assert_eq(client.prop._local_grant, grant)
	# Host still describes HELD while the client's reliable release commands are in flight.
	client.prop.release(Vector3(2, 0, 0))
	host.session.peer_level_ready.emit(2)
	_deliver(host, client, NetSchema.Packet.PROP_SYNC)
	assert_eq(client.prop.state, NetSchema.PropState.RELEASED)
	assert_true(client.prop.should_send_from_client(), "repeated sync cannot revoke a confirmed local throw")
	client.prop._finish_release_locally()
	host.session.peer_level_ready.emit(2)
	_deliver(host, client, NetSchema.Packet.PROP_SYNC)
	assert_eq(client.prop.state, NetSchema.PropState.AT_REST, "repeated sync cannot resurrect a finished hold")
	assert_eq(client.prop._local_grant, -1)
	assert_true(not client.prop.should_send_from_client())
	_dispose([host, client])
	done()

func _build(id: int, heavy: bool = false) -> TestPeer:
	var peer := TestPeer.new()
	peer.world = SubViewport.new()
	peer.world.world_3d = World3D.new()
	var tree := Engine.get_main_loop() as SceneTree
	tree.root.add_child(peer.world)
	peer.session = CaptureSession.new()
	peer.session.isolated_multiplayer = true
	peer.session.is_host = id == 1
	peer.session.local_id = id
	peer.session.active = true
	peer.session.time.tick_mode = NetTime.FREE
	peer.session.time.tick = 10
	peer.session.level_root = peer.session
	for other in [1, 2, 3]:
		peer.session.peers[other] = {"state": NetSessionBase.PeerState.IN_GAME}
	peer.world.add_child(peer.session)
	peer.session.set_process(false)
	peer.session.time.set_process(false)
	tree.physics_frame.disconnect(peer.session.time._on_physics_frame)
	var actor := Node3D.new()
	var camera := Camera3D.new()
	camera.name = "Camera"
	actor.add_child(camera)
	peer.hand = Node3D.new()
	peer.hand.name = "Hand"
	peer.hand.position = Vector3(2, 1, 0)
	actor.add_child(peer.hand)
	peer.grabber = NetGrabber.new()
	peer.grabber.camera_path = ^"Camera"
	peer.grabber.hand_path = ^"Hand"
	actor.add_child(peer.grabber)
	peer.session.add_child(actor)
	var body := RigidBody3D.new()
	body.gravity_scale = 0.0
	var shape := CollisionShape3D.new()
	shape.shape = BoxShape3D.new()
	body.add_child(shape)
	peer.prop = NetProp.new()
	peer.prop.heavy = heavy
	peer.prop.respawn_at_home = false
	body.add_child(peer.prop)
	peer.session.add_child(body)
	peer.prop.set_process(false)
	peer.prop.set_physics_process(false)
	return peer

func _set_tick(host: TestPeer, client: TestPeer, tick: int) -> void:
	host.session.time.tick = tick
	client.session.time.tick = tick

func _confirm_grab(host: TestPeer, client: TestPeer, tick: int) -> PackedByteArray:
	_set_tick(host, client, tick)
	assert_true(client.prop.request_grab(client.hand))
	_deliver(client, host, NetSchema.Packet.GRAB)
	var type := NetSchema.Packet.COHOLD_UPDATE if client.prop.heavy else NetSchema.Packet.GRAB_ACK
	var packet := _take(host, client.session.local_id, type)
	client.session._on_peer_packet(1, packet)
	assert_eq(client.prop._pending_grab, 0)
	assert_true(client.prop._local_grant >= 0)
	return packet

func _release(host: TestPeer, client: TestPeer, tick: int, position: Vector3) -> void:
	_set_tick(host, client, tick)
	_place(client, position)
	client.prop.release(Vector3(1, 0, 0))
	_deliver(client, host, NetSchema.Packet.RELEASE)
	assert_eq(host.prop.state, NetSchema.PropState.RELEASED)

func _place(peer: TestPeer, position: Vector3) -> void:
	peer.prop._apply_state(position, Quaternion.IDENTITY, Vector3(1, 0, 0), Vector3.ZERO)

func _take(peer: TestPeer, to: int, type: int) -> PackedByteArray:
	for i in peer.session.sent.size():
		var packet: Dictionary = peer.session.sent[i]
		var bytes: PackedByteArray = packet["bytes"]
		if int(packet["to"]) == to and not bytes.is_empty() and int(bytes[0]) == type:
			peer.session.sent.remove_at(i)
			assert_eq(packet["channel"], NetSchema.CH_SNAPSHOT if type == NetSchema.Packet.SNAPSHOT else NetSchema.CH_EVENT)
			assert_eq(packet["reliable"], type != NetSchema.Packet.SNAPSHOT)
			return bytes
	assert_true(false, "missing packet type %d from peer %d to %d" % [type, peer.session.local_id, to])
	return PackedByteArray()

func _deliver(source: TestPeer, destination: TestPeer, type: int) -> void:
	destination.session._on_peer_packet(source.session.local_id, _take(source, destination.session.local_id, type))

func _snapshot(peer: TestPeer, tick: int, to: int) -> PackedByteArray:
	peer.session.time.tick = tick
	peer.session._on_tick(tick)
	return _take(peer, to, NetSchema.Packet.SNAPSHOT)

func _assert_body(packet: PackedByteArray, epoch: int, position: Vector3) -> void:
	assert_eq(packet.size(), 41, "one BODY entry includes a u32 epoch")
	if packet.size() != 41:
		return
	var r := NetPacketReader.new(packet)
	assert_eq(r.get_u8(), NetSchema.Packet.SNAPSHOT)
	r.get_u32()
	assert_eq(r.get_u16(), 1)
	r.get_u16()
	assert_eq(r.get_u8(), NetSchema.Kind.PROP)
	assert_eq(r.get_u8(), 30)
	assert_eq(r.get_u8(), NetSchema.PropEntry.BODY)
	assert_eq(r.get_u32(), epoch)
	assert_vec_almost(r.get_body_state()[0], position, 0.01, "relay encodes only the current throw")

func _prop_scene() -> PackedScene:
	var body := RigidBody3D.new()
	body.gravity_scale = 0.0
	var shape := CollisionShape3D.new()
	shape.shape = BoxShape3D.new()
	body.add_child(shape)
	shape.owner = body
	var prop := NetProp.new()
	prop.respawn_at_home = false
	body.add_child(prop)
	prop.owner = body
	var scene := PackedScene.new()
	assert_eq(scene.pack(body), OK)
	body.free()
	return scene

func _dispose(peers: Array[TestPeer]) -> void:
	for peer in peers:
		peer.session.active = false
		peer.world.free()

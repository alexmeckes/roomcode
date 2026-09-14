class_name NetProp
extends NetEntity
## A grabbable, throwable RigidBody3D under host authority with holder authority while held and for
## a short window after release. States follow section 8 of the research report:
##   AT_REST     host owns, body asleep, zero bandwidth
##   SIMULATING  host simulates, peers interpolate frozen-kinematic proxies
##   HELD        holder owns; prop rides the holder's hand on every peer; nothing streamed
##   RELEASED    releaser authored the release state and keeps local authority for ~RTT, then hands back
## CO_HELD is not in this build.

const REST_FRAMES := 16
const MAX_RELEASE_WINDOW_TICKS := 15
const SMOOTH_RATE := 12.0

var rb: RigidBody3D
var state: int = NetSchema.PropState.SIMULATING
var holder := 0
var ownership_seq := 0
var authority_seq := 0

var _hand: Node3D
var _still_frames := 0
var _release_until_tick := -1
var _visual_offset := Vector3.ZERO
var _saved_layer := 1
var _saved_mask := 1
var _wake_sent := false

signal state_changed(new_state: int, holder: int)

func kind() -> int:
	return NetSchema.Kind.PROP

func _ready() -> void:
	super()
	rb = body as RigidBody3D
	if rb == null:
		push_error("NetProp must be a child of a RigidBody3D")
		return
	_saved_layer = rb.collision_layer
	_saved_mask = rb.collision_mask
	if session:
		session.session_started.connect(_on_session_started)
		session.peer_joined.connect(_on_peer_joined)
		if session.active:
			_on_session_started(session.is_host)

func _on_session_started(is_host: bool) -> void:
	holder = 0
	if is_host:
		_go_live()
		state = NetSchema.PropState.SIMULATING
	else:
		_make_proxy()
		state = NetSchema.PropState.SIMULATING

## Host: a late joiner needs the current state of anything that is not being streamed.
func _on_peer_joined(peer: int) -> void:
	if session == null or not session.is_host or peer == session.local_id:
		return
	if state == NetSchema.PropState.HELD:
		session.send_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload(), peer)
	elif state == NetSchema.PropState.AT_REST:
		session.send_entity_event(self, NetSchema.Packet.REST, _pose_payload(), peer)

# ---------------------------------------------------------------- body modes

func _go_live() -> void:
	rb.freeze = false
	rb.collision_layer = _saved_layer
	rb.collision_mask = _saved_mask
	_hand = null

func _make_proxy() -> void:
	rb.freeze = true
	rb.freeze_mode = RigidBody3D.FREEZE_MODE_KINEMATIC
	rb.collision_layer = _saved_layer
	rb.collision_mask = _saved_mask
	_hand = null

func _attach(hand: Node3D) -> void:
	rb.freeze = true
	rb.freeze_mode = RigidBody3D.FREEZE_MODE_KINEMATIC
	rb.collision_layer = 0
	rb.collision_mask = 0
	_hand = hand
	if hand:
		rb.global_transform = hand.global_transform

func _apply_state(pos: Vector3, rot: Quaternion, lin: Vector3, ang: Vector3) -> void:
	var rid := rb.get_rid()
	PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM, Transform3D(Basis(rot), pos))
	PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY, lin)
	PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY, ang)
	PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_SLEEPING, false)
	rb.global_transform = Transform3D(Basis(rot), pos)

func is_held_locally() -> bool:
	return state == NetSchema.PropState.HELD and holder == session.local_id

func in_release_window() -> bool:
	return state == NetSchema.PropState.RELEASED and session.time.tick < _release_until_tick

# ---------------------------------------------------------------- payloads

func _pose_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_pos(rb.global_position)
	w.put_quat(rb.global_basis.get_rotation_quaternion())
	return w.bytes()

func _grab_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u16(holder)
	w.put_u16(ownership_seq)
	return w.bytes()

func _release_payload(lin: Vector3, ang: Vector3) -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u16(authority_seq)
	w.put_body_state(rb.global_position, rb.global_basis.get_rotation_quaternion(), lin, ang)
	return w.bytes()

# ---------------------------------------------------------------- grab / release API (call on any peer)

## Returns true if the grab was applied locally (optimistically on clients).
func request_grab(hand: Node3D) -> bool:
	if session == null or not session.active:
		return false
	if state == NetSchema.PropState.HELD:
		return false
	ownership_seq += 1
	holder = session.local_id
	state = NetSchema.PropState.HELD
	_attach(hand)
	state_changed.emit(state, holder)
	if session.is_host:
		session.broadcast_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload())
	else:
		session.send_entity_event(self, NetSchema.Packet.GRAB, _grab_payload(), 1)
	return true

## Release with the given world-space velocities. The releaser authors the release frame.
func release(lin: Vector3, ang: Vector3 = Vector3.ZERO) -> void:
	if not is_held_locally():
		return
	authority_seq += 1
	var pose := rb.global_transform
	holder = 0
	_go_live()
	_apply_state(pose.origin, pose.basis.get_rotation_quaternion(), lin, ang)
	if session.is_host:
		state = NetSchema.PropState.SIMULATING
		_still_frames = 0
		session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _release_payload(lin, ang))
	else:
		state = NetSchema.PropState.RELEASED
		var window := int(ceil(session.time.ms_to_ticks(session.time.rtt_ms))) + 2
		_release_until_tick = session.time.tick + mini(window, MAX_RELEASE_WINDOW_TICKS)
		session.send_entity_event(self, NetSchema.Packet.RELEASE, _release_payload(lin, ang), 1)
	state_changed.emit(state, holder)

# ---------------------------------------------------------------- events

func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	match type:
		NetSchema.Packet.GRAB:
			if not session.is_host:
				return
			var seq := r.get_u16()
			r.get_u16()  # holder as seen by the client (itself)
			if state == NetSchema.PropState.HELD and holder != from:
				session.send_entity_event(self, NetSchema.Packet.GRAB_DENIED, PackedByteArray(), from)
				return
			ownership_seq = maxi(seq, ownership_seq + 1)
			holder = from
			state = NetSchema.PropState.HELD
			var p := session.find_player(from)
			_attach(p.hand() if p else null)
			state_changed.emit(state, holder)
			session.broadcast_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload(), from)
		NetSchema.Packet.GRAB_ACK:
			if session.is_host:
				return
			var h := r.get_u16()
			var seq := r.get_u16()
			if h == session.local_id:
				ownership_seq = maxi(ownership_seq, seq)
				return  # we applied it optimistically
			ownership_seq = seq
			holder = h
			state = NetSchema.PropState.HELD
			var p := session.find_player(h)
			_attach(p.hand() if p else null)
			state_changed.emit(state, holder)
		NetSchema.Packet.GRAB_DENIED:
			if session.is_host or not is_held_locally():
				return
			holder = 0
			state = NetSchema.PropState.SIMULATING
			_make_proxy()
			state_changed.emit(state, holder)
		NetSchema.Packet.RELEASE:
			var seq := r.get_u16()
			var st := r.get_body_state()
			if session.is_host:
				if holder != from:
					return
				authority_seq = maxi(seq, authority_seq + 1)
				holder = 0
				state = NetSchema.PropState.SIMULATING
				_still_frames = 0
				_go_live()
				_apply_state(st[0], st[1], st[2], st[3])
				state_changed.emit(state, holder)
				# Everyone else detaches and starts proxying from the authored release frame.
				var w := NetPacketWriter.new()
				w.put_u16(authority_seq)
				w.put_body_state(st[0], st[1], st[2], st[3])
				session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, w.bytes(), from)
			else:
				if is_held_locally() or in_release_window():
					return
				authority_seq = seq
				holder = 0
				state = NetSchema.PropState.SIMULATING
				_make_proxy()
				buffer.clear()
				buffer.push(float(session.time.tick), st[0], st[1], st[2], st[3])
				rb.global_transform = Transform3D(Basis(st[1]), st[0])
				state_changed.emit(state, holder)
		NetSchema.Packet.REST:
			if session.is_host:
				return
			var pos := r.get_pos()
			var rot := r.get_quat()
			if is_held_locally() or in_release_window():
				return
			state = NetSchema.PropState.AT_REST
			holder = 0
			_make_proxy()
			buffer.clear()
			rb.global_transform = Transform3D(Basis(rot), pos)
			_visual_offset = Vector3.ZERO
			state_changed.emit(state, holder)

func on_peer_left(peer: int) -> void:
	# Host only: a holder dropped; the prop stays where the hand was, at rest, host-owned.
	if session == null or not session.is_host or holder != peer:
		return
	holder = 0
	var pose := rb.global_transform
	_go_live()
	_apply_state(pose.origin, pose.basis.get_rotation_quaternion(), Vector3.ZERO, Vector3.ZERO)
	state = NetSchema.PropState.SIMULATING
	_still_frames = 0
	session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _release_payload(Vector3.ZERO, Vector3.ZERO))
	state_changed.emit(state, holder)

# ---------------------------------------------------------------- snapshots

func should_send_from_host() -> bool:
	return state == NetSchema.PropState.SIMULATING

func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	w.put_body_state(rb.global_position, rb.global_basis.get_rotation_quaternion(), rb.linear_velocity, rb.angular_velocity)

func read_snapshot(from: int, tick: int, r: NetPacketReader) -> void:
	if session.is_host or from != 1:
		return
	if tick <= last_snapshot_tick:
		return
	last_snapshot_tick = tick
	var st := r.get_body_state()
	if is_held_locally():
		return
	buffer.push(float(tick), st[0], st[1], st[2], st[3])
	if state == NetSchema.PropState.AT_REST:
		state = NetSchema.PropState.SIMULATING
		state_changed.emit(state, holder)

# ---------------------------------------------------------------- per physics frame

func _physics_process(delta: float) -> void:
	if rb == null or session == null or not session.active:
		return
	if session.is_host:
		_host_step()
		return
	match state:
		NetSchema.PropState.HELD:
			if _hand:
				rb.global_transform = _hand.global_transform
		NetSchema.PropState.RELEASED:
			if session.time.tick >= _release_until_tick:
				_end_release_window()
		NetSchema.PropState.SIMULATING:
			_proxy_step(delta)
		NetSchema.PropState.AT_REST:
			pass

func _host_step() -> void:
	match state:
		NetSchema.PropState.HELD:
			if _hand:
				rb.global_transform = _hand.global_transform
		NetSchema.PropState.SIMULATING, NetSchema.PropState.AT_REST:
			var still := rb.sleeping or (rb.linear_velocity.length_squared() < 0.0001 and rb.angular_velocity.length_squared() < 0.0001)
			_still_frames = _still_frames + 1 if still else 0
			if state == NetSchema.PropState.SIMULATING and _still_frames >= REST_FRAMES:
				state = NetSchema.PropState.AT_REST
				session.broadcast_entity_event(self, NetSchema.Packet.REST, _pose_payload())
				state_changed.emit(state, holder)
			elif state == NetSchema.PropState.AT_REST and _still_frames == 0:
				state = NetSchema.PropState.SIMULATING
				state_changed.emit(state, holder)

func _end_release_window() -> void:
	# Hand back to the host stream. Keep the visual where the local sim left it and decay toward the stream.
	var s := buffer.sample(buffer.stream_tick() - NetSchema.interpolation_delay_ticks(), session.time.tick_dt)
	var here := rb.global_position
	_make_proxy()
	state = NetSchema.PropState.SIMULATING
	_visual_offset = (here - s["pos"]) if not s.is_empty() else Vector3.ZERO
	if _visual_offset.length() > 1.0:
		_visual_offset = Vector3.ZERO  # too far off: snap
	state_changed.emit(state, holder)

func _proxy_step(delta: float) -> void:
	var s := buffer.sample(buffer.stream_tick() - NetSchema.interpolation_delay_ticks(), session.time.tick_dt)
	if s.is_empty():
		return
	_visual_offset = _visual_offset.lerp(Vector3.ZERO, clampf(SMOOTH_RATE * delta, 0.0, 1.0))
	rb.global_transform = Transform3D(Basis(s["rot"]), s["pos"] + _visual_offset)

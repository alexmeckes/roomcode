class_name NetProp
extends NetEntity
## A grabbable, throwable RigidBody3D. Authority model (research report section 8, Gaffer's rule):
##   AT_REST     host owns; body asleep; zero bandwidth
##   SIMULATING  host simulates and streams; peers interpolate frozen-kinematic proxies
##   HELD        holder owns; the prop rides the holder's hand on every peer; nothing streamed
##   RELEASED    the releaser keeps authority and streams its own simulation until the prop comes to
##               rest (or a safety timeout), then hands it back. The thrower's view is the truth, so the
##               thrower never sees a correction; everyone else sees the releaser's sim relayed by the host.
##   CO_HELD     heavy props: host-simulated with a spring-damper per holder toward that holder's hand
##               (R.E.P.O.'s loop); holders stream hand targets; any number of players can carry it.
## On a client, whenever another peer has authority (everything but its own hold or throw) the prop
## is a proxy placed every rendered frame, with physics interpolation off (see
## NetEntity.is_drawn_as_proxy); that includes riding a remote holder's hand. The host's path, its
## own hold and its own throw stay in _physics_process.

const REST_FRAMES := 16
const COHOLD_SPRING := 40.0        ## per unit mass
const COHOLD_DAMPING := 6.0        ## per unit mass
const COHOLD_MAX_ACCEL := 60.0     ## m/s^2 cap on the spring pull
const COHOLD_ANGULAR_DAMP := 3.0
const MAX_RELEASE_MS := 6000.0
const SMOOTH_RATE := 12.0

@export var heavy := false   ## co-carry: host-simulated springs instead of riding one hand
@export var respawn_at_home := true   ## leaving roomcode/world_bound puts it back where it started, at rest

signal out_of_bounds()   ## the authority noticed it fell out; it is on its way home

var home := Transform3D.IDENTITY   ## pose at _ready

var rb: RigidBody3D
var holders: Array[int] = []           ## CO_HELD: everyone pulling on it
var _targets := {}                     ## host: holder id -> latest hand position
var _local_cohold := false             ## this peer requested / holds a co-hold
var state: int = NetSchema.PropState.SIMULATING
var holder := 0
var authority_peer := 1
var ownership_seq := 0
var authority_seq := 0

var _hand: Node3D
var _still_frames := 0
var _release_started_ms := 0
var _visual_offset := Vector3.ZERO
var _saved_layer := 1
var _saved_mask := 1
var _latest_state: Array = []   # host: last state streamed by the releaser
var _last_interaction_ms := -100000

signal state_changed(new_state: int, holder: int)

## NetSchema.Kind.PROP.
func kind() -> int:
	return NetSchema.Kind.PROP

func _ready() -> void:
	super()
	process_priority = -20   # after remote players (-21), whose hands held props ride
	rb = body as RigidBody3D
	if rb == null:
		push_error("NetProp must be a child of a RigidBody3D")
		return
	_saved_layer = rb.collision_layer
	_saved_mask = rb.collision_mask
	home = rb.global_transform
	if session:
		session.session_started.connect(_on_session_started)
		session.peer_joined.connect(_on_peer_joined)
		session.peer_level_ready.connect(_on_peer_joined)
		if session.active:
			_on_session_started(session.is_host)

func _on_session_started(is_host: bool) -> void:
	holder = 0
	authority_peer = 1
	state = NetSchema.PropState.SIMULATING
	if is_host:
		_go_live()
	else:
		_make_proxy()

## Host: a late joiner needs the current state of anything not currently streamed to it.
func _on_peer_joined(peer: int) -> void:
	if session == null or not session.is_host or peer == session.local_id:
		return
	match state:
		NetSchema.PropState.HELD:
			session.send_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload(), peer)
		NetSchema.PropState.AT_REST:
			session.send_entity_event(self, NetSchema.Packet.REST, _pose_payload(), peer)
		NetSchema.PropState.RELEASED:
			if not _latest_state.is_empty():
				session.send_entity_event(self, NetSchema.Packet.RELEASE, _state_payload_from(_latest_state), peer)
		NetSchema.PropState.CO_HELD:
			session.send_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _cohold_payload(), peer)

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

## This peer holds it alone (HELD with us as holder).
func is_held_locally() -> bool:
	return state == NetSchema.PropState.HELD and holder == session.local_id

## True when this peer is carrying the prop, alone or together.
func is_held_by(peer: int) -> bool:
	if state == NetSchema.PropState.HELD:
		return holder == peer
	if state == NetSchema.PropState.CO_HELD:
		return holders.has(peer)
	return _local_cohold and peer == session.local_id

## This peer simulates it right now (host, a holder, or the releaser during RELEASED).
func is_authority_local() -> bool:
	return authority_peer == session.local_id

func _current_state() -> Array:
	return [rb.global_position, rb.global_basis.get_rotation_quaternion(), rb.linear_velocity, rb.angular_velocity]

# ---------------------------------------------------------------- payloads

func _pose_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_pos(rb.global_position)
	w.put_quat(rb.global_basis.get_rotation_quaternion())
	return w.bytes()

func _grab_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u32(holder)
	w.put_u16(ownership_seq)
	return w.bytes()

func _cohold_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u8(holders.size())
	for h in holders:
		w.put_u32(h)
	return w.bytes()

func _state_payload_from(st: Array) -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u16(authority_seq)
	w.put_body_state(st[0], st[1], st[2], st[3])
	return w.bytes()

# ---------------------------------------------------------------- grab / release API (any peer)

## Returns true if the grab was applied locally (optimistically on clients).
func request_grab(hand: Node3D) -> bool:
	if session == null or not session.active:
		return false
	if state == NetSchema.PropState.HELD:
		return false
	if heavy:
		return _request_cohold(hand)
	ownership_seq += 1
	_last_interaction_ms = Time.get_ticks_msec()
	holder = session.local_id
	authority_peer = session.local_id
	state = NetSchema.PropState.HELD
	_attach(hand)
	state_changed.emit(state, holder)
	if session.is_host:
		session.broadcast_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload())
	else:
		session.send_entity_event(self, NetSchema.Packet.GRAB, _grab_payload(), 1)
	return true

## Heavy props: ask to be added as a holder. The prop stays host-simulated; we stream our hand.
func _request_cohold(hand: Node3D) -> bool:
	if _local_cohold:
		return false
	_hand = hand
	_local_cohold = true
	_last_interaction_ms = Time.get_ticks_msec()
	if session.is_host:
		_host_add_holder(session.local_id)
	else:
		session.send_entity_event(self, NetSchema.Packet.GRAB, _grab_payload(), 1)
	return true

## Host: a peer joins the carry.
func _host_add_holder(peer: int) -> void:
	if holders.has(peer):
		return
	holders.append(peer)
	if state != NetSchema.PropState.CO_HELD:
		_go_live()
		state = NetSchema.PropState.CO_HELD
		holder = 0
		authority_peer = 1
	_targets[peer] = rb.global_position
	state_changed.emit(state, holder)
	session.broadcast_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _cohold_payload())

## Host: a peer lets go. Optional velocity hint gives a small shove.
func _host_remove_holder(peer: int, hint: Vector3 = Vector3.ZERO) -> void:
	holders.erase(peer)
	_targets.erase(peer)
	if peer == session.local_id:
		_local_cohold = false
		_hand = null
	if holders.is_empty() and state == NetSchema.PropState.CO_HELD:
		state = NetSchema.PropState.SIMULATING
		_still_frames = 0
		if hint.length() > 0.01:
			rb.apply_central_impulse(hint.limit_length(8.0) * rb.mass * 0.5)
	state_changed.emit(state, holder)
	session.broadcast_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _cohold_payload())

## Release with world-space velocities. The releaser authors the release frame and keeps simulating.
func release(lin: Vector3, ang: Vector3 = Vector3.ZERO) -> void:
	if _local_cohold:
		_local_cohold = false
		_hand = null
		if session.is_host:
			_host_remove_holder(session.local_id, lin)
		else:
			var w := NetPacketWriter.new()
			w.put_u32(session.time.tick)
			w.put_vel(lin)
			session.send_entity_event(self, NetSchema.Packet.COHOLD_RELEASE, w.bytes(), 1)
		return
	if not is_held_locally():
		return
	authority_seq += 1
	var pose := rb.global_transform
	holder = 0
	_go_live()
	_apply_state(pose.origin, pose.basis.get_rotation_quaternion(), lin, ang)
	_still_frames = 0
	var st := [pose.origin, pose.basis.get_rotation_quaternion(), lin, ang]
	if session.is_host:
		state = NetSchema.PropState.SIMULATING
		authority_peer = 1
		session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _state_payload_from(st))
	else:
		state = NetSchema.PropState.RELEASED
		authority_peer = session.local_id
		_release_started_ms = Time.get_ticks_msec()
		session.send_entity_event(self, NetSchema.Packet.RELEASE, _state_payload_from(st), 1)
	state_changed.emit(state, holder)

## Client: our thrown prop stopped. Hand it back exactly where it is; no correction for us.
func _finish_release_locally() -> void:
	var pose := rb.global_transform
	session.send_entity_event(self, NetSchema.Packet.RELEASE_END, _pose_payload(), 1)
	authority_peer = 1
	state = NetSchema.PropState.AT_REST
	_make_proxy()
	buffer.clear()
	buffer.push(float(session.time.tick), pose.origin, pose.basis.get_rotation_quaternion())
	_visual_offset = Vector3.ZERO
	state_changed.emit(state, holder)

## Client: the host took the prop back (timeout or its own decision). Become a proxy, smoothly. The
## state goes into the buffer at the event's tick, on the host's timeline like the snapshots after it.
func _end_release_window(st: Array, at_tick: float) -> void:
	var here := rb.global_position
	_make_proxy()
	authority_peer = 1
	state = NetSchema.PropState.SIMULATING
	buffer.clear()
	buffer.push(at_tick, st[0], st[1], st[2], st[3])
	_visual_offset = here - st[0]
	if _visual_offset.length() > 1.5:
		_visual_offset = Vector3.ZERO
	state_changed.emit(state, holder)

## Host: take authority back from a peer, from the given state, and tell everyone.
func _host_take_over(st: Array, tell_releaser: int = 0) -> void:
	_last_interaction_ms = Time.get_ticks_msec()
	var releaser := authority_peer
	holder = 0
	authority_peer = 1
	_go_live()
	_apply_state(st[0], st[1], st[2], st[3])
	state = NetSchema.PropState.SIMULATING
	_still_frames = 0
	_latest_state = []
	state_changed.emit(state, holder)
	if tell_releaser > 0 and session.peers.has(tell_releaser):
		session.send_entity_event(self, NetSchema.Packet.HANDBACK, _state_payload_from(st), tell_releaser)
	session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _state_payload_from(st), releaser)

# ---------------------------------------------------------------- events

## GRAB / GRAB_ACK / GRAB_DENIED / RELEASE / REST / RELEASE_END / HANDBACK / COHOLD_*; see the class doc.
## A state an event carries enters the buffer at the event's tick (the sender's timeline, which its
## snapshots share), not this peer's clock, which runs a one-way trip ahead of the arriving stream:
## the proxy would be drawn gliding toward a pose placed in the stream's future.
func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	var event_tick := r.get_u32()
	# Any event from the host resets the stream: snapshots older than it are stale and must not
	# undo the event (unreliable and reliable channels reorder against each other).
	if from == 1 and not session.is_host:
		last_snapshot_tick = maxi(last_snapshot_tick, int(event_tick))
	match type:
		NetSchema.Packet.GRAB:
			if not session.is_host:
				return
			r.get_u32()  # holder as seen by the client (itself)
			var seq := r.get_u16()
			if heavy:
				if state == NetSchema.PropState.RELEASED and not _latest_state.is_empty():
					_host_take_over(_latest_state, authority_peer)
				_host_add_holder(from)
				return
			if state == NetSchema.PropState.HELD and holder != from:
				session.send_entity_event(self, NetSchema.Packet.GRAB_DENIED, PackedByteArray(), from)
				return
			var previous_authority := authority_peer
			ownership_seq = maxi(seq, ownership_seq + 1)
			_last_interaction_ms = Time.get_ticks_msec()
			holder = from
			authority_peer = from
			state = NetSchema.PropState.HELD
			_latest_state = []
			var p := session.find_player(from)
			_attach(p.hand() if p else null)
			state_changed.emit(state, holder)
			# Everyone but the grabber attaches it to the grabber's hand (including a previous releaser).
			session.broadcast_entity_event(self, NetSchema.Packet.GRAB_ACK, _grab_payload(), from)
			if previous_authority != 1 and previous_authority != from:
				pass  # the GRAB_ACK above already strips their authority
		NetSchema.Packet.GRAB_ACK:
			if session.is_host:
				return
			var h := r.get_u32()
			var seq := r.get_u16()
			if h == session.local_id:
				ownership_seq = maxi(ownership_seq, seq)
				return
			ownership_seq = seq
			holder = h
			authority_peer = h
			state = NetSchema.PropState.HELD
			var p := session.find_player(h)
			_attach(p.hand() if p else null)
			state_changed.emit(state, holder)
		NetSchema.Packet.GRAB_DENIED:
			if session.is_host or not is_held_locally():
				return
			holder = 0
			authority_peer = 1
			state = NetSchema.PropState.SIMULATING
			_make_proxy()
			state_changed.emit(state, holder)
		NetSchema.Packet.RELEASE:
			var seq := r.get_u16()
			var st := r.get_body_state()
			if session.is_host:
				if state != NetSchema.PropState.HELD or holder != from:
					return
				authority_seq = maxi(seq, authority_seq + 1)
				holder = 0
				authority_peer = from
				state = NetSchema.PropState.RELEASED
				_release_started_ms = Time.get_ticks_msec()
				_make_proxy()
				rb.global_transform = Transform3D(Basis(st[1]), st[0])
				buffer.clear()
				buffer.push(float(event_tick), st[0], st[1], st[2], st[3])
				_latest_state = st
				state_changed.emit(state, holder)
				session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _state_payload_from(st), from)
			else:
				if is_held_locally() or is_authority_local():
					return
				authority_seq = seq
				holder = 0
				authority_peer = 1
				state = NetSchema.PropState.SIMULATING
				_make_proxy()
				buffer.clear()
				buffer.push(float(event_tick), st[0], st[1], st[2], st[3])
				rb.global_transform = Transform3D(Basis(st[1]), st[0])
				_visual_offset = Vector3.ZERO
				state_changed.emit(state, holder)
		NetSchema.Packet.RELEASE_END:
			if not session.is_host or state != NetSchema.PropState.RELEASED or from != authority_peer:
				return
			var pos := r.get_pos()
			var rot := r.get_quat()
			_host_take_over([pos, rot, Vector3.ZERO, Vector3.ZERO])
		NetSchema.Packet.HANDBACK:
			if session.is_host or from != 1:
				return
			r.get_u16()
			var st := r.get_body_state()
			if state == NetSchema.PropState.RELEASED and is_authority_local():
				_end_release_window(st, float(event_tick))
		NetSchema.Packet.COHOLD_UPDATE:
			if session.is_host:
				return
			var n := r.get_u8()
			holders.clear()
			for i in n:
				holders.append(r.get_u32())
			if holders.is_empty():
				if state == NetSchema.PropState.CO_HELD:
					state = NetSchema.PropState.SIMULATING
				_local_cohold = false
				_hand = null
			else:
				if state != NetSchema.PropState.CO_HELD:
					_make_proxy()
					holder = 0
					authority_peer = 1
					state = NetSchema.PropState.CO_HELD
				if _local_cohold and not holders.has(session.local_id):
					_local_cohold = false   # denied or dropped by the host
					_hand = null
			state_changed.emit(state, holder)
		NetSchema.Packet.COHOLD_RELEASE:
			if not session.is_host:
				return
			var hint := r.get_vel()
			_host_remove_holder(from, hint)
		NetSchema.Packet.REST:
			if session.is_host:
				return
			var pos := r.get_pos()
			var rot := r.get_quat()
			if is_held_locally() or is_authority_local():
				return
			var here := rb.global_position
			state = NetSchema.PropState.AT_REST
			holder = 0
			_make_proxy()
			buffer.clear()
			buffer.push(float(event_tick), pos, rot)
			rb.global_transform = Transform3D(Basis(rot), pos)
			_visual_offset = (here - pos) if (here - pos).length() < 1.0 else Vector3.ZERO
			state_changed.emit(state, holder)

## Host: a holder or releaser dropped; take the prop back from the last known state.
func on_peer_left(peer: int) -> void:
	if session == null or not session.is_host:
		return
	if holders.has(peer):
		_host_remove_holder(peer)
		return
	if authority_peer != peer:
		return
	# A holder or releaser dropped: take the prop back from the last thing we knew.
	var st: Array
	if state == NetSchema.PropState.RELEASED and not _latest_state.is_empty():
		st = _latest_state
	else:
		var pose := rb.global_transform
		st = [pose.origin, pose.basis.get_rotation_quaternion(), Vector3.ZERO, Vector3.ZERO]
	_host_take_over(st)

# ---------------------------------------------------------------- snapshots

## The host replays a released prop from its releaser's uploads; a client draws the host's stream.
func stream_source() -> int:
	if session == null or not session.is_host:
		return 1
	return authority_peer

## Fast, recently touched and near the receiving peer's player ranks higher under the byte cap.
func send_priority(to_peer: int) -> float:
	var prio := 1.0 + minf(rb.linear_velocity.length(), 10.0) * 0.3
	if Time.get_ticks_msec() - _last_interaction_ms < 3000:
		prio += 3.0
	var p := session.find_player(to_peer)
	if p and p.body:
		prio /= 1.0 + rb.global_position.distance_to(p.body.global_position) / 10.0
	return prio

## Streams while host-simulated, co-held, or relaying a releaser.
func should_send_from_host() -> bool:
	return state == NetSchema.PropState.SIMULATING or state == NetSchema.PropState.CO_HELD or (state == NetSchema.PropState.RELEASED and not _latest_state.is_empty())

## Streams while this peer is the releaser or a co-holder (hand target).
func should_send_from_client() -> bool:
	if _local_cohold and _hand:
		return true
	return state == NetSchema.PropState.RELEASED and is_authority_local()

## [subtype u8][body state 25 B] or [COHOLD_TARGET][hand pos 6 B]. A live body is read from the
## physics server (NetEntity.rigid_state): its latest step, which the node only shows a frame later.
func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	if not session.is_host and _local_cohold and _hand:
		w.put_u8(NetSchema.PropEntry.COHOLD_TARGET)
		w.put_pos(_hand.global_position)
		return
	w.put_u8(NetSchema.PropEntry.BODY)
	if session.is_host and state == NetSchema.PropState.RELEASED:
		w.put_body_state(_latest_state[0], _latest_state[1], _latest_state[2], _latest_state[3])
	else:
		var st := NetEntity.rigid_state(rb)
		w.put_body_state(st[0], st[1], st[2], st[3])

## Host: releaser state or a holder's hand target. Client: the host's stream into the buffer.
func read_snapshot(from: int, tick: int, r: NetPacketReader) -> void:
	var subtype := r.get_u8()
	if session.is_host:
		if subtype == NetSchema.PropEntry.COHOLD_TARGET:
			if holders.has(from):
				_targets[from] = r.get_pos()
			return
		if tick <= last_snapshot_tick:
			return
		if state != NetSchema.PropState.RELEASED or from != authority_peer:
			return
		last_snapshot_tick = tick
		var st := r.get_body_state()
		_latest_state = st
		buffer.push(float(tick), st[0], st[1], st[2], st[3])
		return
	if from != 1 or subtype != NetSchema.PropEntry.BODY or tick <= last_snapshot_tick:
		return
	last_snapshot_tick = tick
	var st := r.get_body_state()
	if is_held_locally() or is_authority_local():
		return  # the host is echoing our own stream, or we hold it
	buffer.push(float(tick), st[0], st[1], st[2], st[3])
	if state == NetSchema.PropState.AT_REST:
		state = NetSchema.PropState.SIMULATING
		state_changed.emit(state, holder)

# ---------------------------------------------------------------- per frame

## Client: another peer has authority, so this copy is a proxy placed in _process.
func _is_proxy() -> bool:
	return rb != null and session != null and session.active and not session.is_host and authority_peer != session.local_id

func _physics_process(delta: float) -> void:
	if rb == null or session == null or not session.active:
		return
	if session.is_host:
		_host_step(delta)
		return
	_set_proxy_draw(_is_proxy())
	if _proxy_draw:
		return   # _process places it
	match state:
		NetSchema.PropState.HELD:
			if _hand:
				rb.global_transform = _hand.global_transform
		NetSchema.PropState.RELEASED:
			if respawn_at_home and _oob(rb.global_position):
				# Our throw left the world: hand it back from its home pose, at rest.
				out_of_bounds.emit()
				_apply_state(home.origin, home.basis.get_rotation_quaternion(), Vector3.ZERO, Vector3.ZERO)
				_finish_release_locally()
				return
			if _is_still():
				_still_frames += 1
			else:
				_still_frames = 0
			if _still_frames >= REST_FRAMES:
				_finish_release_locally()

## Client proxies: every rendered frame, the pose at this frame's render tick (or the remote
## holder's hand, or the settle toward the rest pose).
func _process(delta: float) -> void:
	var proxy := _is_proxy()
	_set_proxy_draw(proxy)
	if not proxy:
		return
	match state:
		NetSchema.PropState.HELD:
			if _hand:
				rb.global_transform = _hand.global_transform
		NetSchema.PropState.AT_REST:
			_settle_step(delta)
		_:
			_proxy_step(delta)

func _is_still() -> bool:
	return rb.sleeping or (rb.linear_velocity.length_squared() < 0.0001 and rb.angular_velocity.length_squared() < 0.0001)

static func _oob(p: Vector3) -> bool:
	var b := NetSchema.world_bound()
	return p.y < -b or absf(p.x) > b or absf(p.z) > b

func _home_state() -> Array:
	return [home.origin, home.basis.get_rotation_quaternion(), Vector3.ZERO, Vector3.ZERO]

## Host: whatever it was doing, put it back at rest where it started and tell everyone.
func _host_send_home() -> void:
	out_of_bounds.emit()
	if not holders.is_empty():
		holders.clear()
		_targets.clear()
		_local_cohold = false
		session.broadcast_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _cohold_payload())
	_host_take_over(_home_state(), authority_peer if authority_peer != 1 else 0)

func _host_step(delta: float) -> void:
	if respawn_at_home and state != NetSchema.PropState.HELD:
		var p: Vector3 = _latest_state[0] if (state == NetSchema.PropState.RELEASED and not _latest_state.is_empty()) else rb.global_position
		if _oob(p):
			_host_send_home()
			return
	match state:
		NetSchema.PropState.CO_HELD:
			_cohold_step()
		NetSchema.PropState.HELD:
			if _hand:
				rb.global_transform = _hand.global_transform
		NetSchema.PropState.RELEASED:
			_proxy_step(delta)
			if Time.get_ticks_msec() - _release_started_ms > MAX_RELEASE_MS and not _latest_state.is_empty():
				_host_take_over(_latest_state, authority_peer)
		NetSchema.PropState.SIMULATING, NetSchema.PropState.AT_REST:
			_still_frames = _still_frames + 1 if _is_still() else 0
			if state == NetSchema.PropState.SIMULATING and _still_frames >= REST_FRAMES:
				state = NetSchema.PropState.AT_REST
				session.broadcast_entity_event(self, NetSchema.Packet.REST, _pose_payload())
				state_changed.emit(state, holder)
			elif state == NetSchema.PropState.AT_REST and _still_frames == 0:
				state = NetSchema.PropState.SIMULATING
				state_changed.emit(state, holder)

## Host: one spring-damper per holder toward that holder's hand. Forces sum, so two players carry a
## heavy prop between them. Gravity is not cancelled: the springs have to lift it.
func _cohold_step() -> void:
	if session.local_id in holders and _hand:
		_targets[session.local_id] = _hand.global_position
	var m := rb.mass
	var total := Vector3.ZERO
	for h in holders:
		var t: Vector3 = _targets.get(h, rb.global_position)
		var to := t - rb.global_position
		total += (to * COHOLD_SPRING - rb.linear_velocity * COHOLD_DAMPING) * m
	total = total.limit_length(COHOLD_MAX_ACCEL * m * maxf(holders.size(), 1))
	rb.apply_central_force(total)
	rb.apply_torque(-rb.angular_velocity * COHOLD_ANGULAR_DAMP * m)

func _proxy_step(delta: float) -> void:
	var s := sample_drawn()
	if s.is_empty():
		return
	_visual_offset = _visual_offset.lerp(Vector3.ZERO, clampf(SMOOTH_RATE * delta, 0.0, 1.0))
	rb.global_transform = Transform3D(Basis(s["rot"]), s["pos"] + _visual_offset)

func _settle_step(delta: float) -> void:
	if _visual_offset.length_squared() < 0.000001:
		return
	_visual_offset = _visual_offset.lerp(Vector3.ZERO, clampf(SMOOTH_RATE * delta, 0.0, 1.0))
	var l := buffer.latest()
	if not l.is_empty():
		rb.global_transform = Transform3D(Basis(l["rot"]), (l["pos"] as Vector3) + _visual_offset)

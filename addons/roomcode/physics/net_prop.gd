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
var _cohold_hand: Node3D               # local spring target; independent of the body's attachment mode
var state: int = NetSchema.PropState.SIMULATING
var holder := 0
var authority_peer := 1
var ownership_seq := 0   # this peer's u32 request counter, never assigned from a remote peer
var authority_seq := 0   # host-issued u32 epoch for the current authoritative state
var _epoch_known := false
var _owner_request := 0
var _pending_grab := 0
var _pending_hand: Node3D
var _local_grant := -1
var _local_intent := -1
var _host_requests := {}   # peer -> last processed request (accepted or denied)
var _holder_requests := {} # co-holder -> accepted request
var _holder_tokens := {}   # co-holder -> host epoch at its grant; other holders keep their tokens
var _target_ticks := {}    # co-holder -> newest target tick within its grant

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
		session.session_ended.connect(_on_session_ended)
		session.peer_joined.connect(_on_peer_joined)
		session.peer_level_ready.connect(_on_peer_joined)
		if session.active:
			_on_session_started(session.is_host)

func _on_session_started(is_host: bool) -> void:
	_reset_ownership()
	holder = 0
	authority_peer = 1
	_epoch_known = is_host
	state = NetSchema.PropState.SIMULATING
	if is_host:
		_go_live()
	else:
		_make_proxy()

## Host: every late joiner needs the current epoch, including while the body is simulating.
func _on_peer_joined(peer: int) -> void:
	if session == null or not session.is_host or peer == session.local_id:
		return
	session.send_entity_event(self, NetSchema.Packet.PROP_SYNC, _control_payload(), peer)

## Spawned props carry their epoch and authoritative state in SPAWN too.
func write_spawn_state(w: NetPacketWriter) -> void:
	w.put_bytes_raw(_control_payload())

## Apply the host's initial prop descriptor.
func read_spawn_state(r: NetPacketReader) -> void:
	_receive_control(NetSchema.Packet.PROP_SYNC, r)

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
	if session and peer == session.local_id and (heavy or state == NetSchema.PropState.CO_HELD):
		return _local_cohold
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

# ---------------------------------------------------------------- grab / release API (any peer)

## Returns true if the grab was applied locally (optimistically on clients). Each request gets an
## independent id; a quick release/regrab may precede its ACK, but uploads wait for the latest grant.
func request_grab(hand: Node3D) -> bool:
	if session == null or not session.active or state == NetSchema.PropState.HELD:
		return false
	if session.local_id == 0 or session.peer_state(session.local_id) != NetSessionBase.PeerState.IN_GAME:
		return false
	if heavy:
		return _request_cohold(hand)
	_begin_request(hand, NetSchema.PropState.HELD)
	holder = session.local_id
	authority_peer = session.local_id
	state = NetSchema.PropState.HELD
	_attach(hand)
	if session.is_host:
		_host_grab(session.local_id, ownership_seq, hand)
	else:
		state_changed.emit(state, holder)
		session.send_entity_event(self, NetSchema.Packet.GRAB, _request_payload(), 1)
	return true

## Heavy props stay host-simulated. A confirmed holder uploads with its own host-issued token.
func _request_cohold(hand: Node3D) -> bool:
	if _local_cohold:
		return false
	_begin_request(hand, NetSchema.PropState.CO_HELD)
	_cohold_hand = hand
	_local_cohold = true
	if session.is_host:
		_host_add_holder(session.local_id, ownership_seq)
	else:
		session.send_entity_event(self, NetSchema.Packet.GRAB, _request_payload(), 1)
	return true

## Host: a peer joins the carry. Survivors keep their existing grant tokens.
func _host_add_holder(peer: int, request: int = 0) -> void:
	if holders.has(peer):
		return
	_advance_epoch()
	holders.append(peer)
	_holder_requests[peer] = request
	_holder_tokens[peer] = authority_seq
	_target_ticks[peer] = -1
	if state != NetSchema.PropState.CO_HELD:
		_go_live()
		state = NetSchema.PropState.CO_HELD
		holder = 0
		authority_peer = 1
		_owner_request = 0
	_targets[peer] = rb.global_position
	if peer == session.local_id:
		_pending_grab = 0
		_local_grant = authority_seq
	state_changed.emit(state, holder)
	session.broadcast_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _control_payload(peer, request))

## Host: a peer lets go. Optional velocity hint gives a small shove.
func _host_remove_holder(peer: int, hint: Vector3 = Vector3.ZERO) -> void:
	if not holders.has(peer):
		return
	_advance_epoch()
	holders.erase(peer)
	_targets.erase(peer)
	_holder_requests.erase(peer)
	_holder_tokens.erase(peer)
	_target_ticks.erase(peer)
	if peer == session.local_id:
		_clear_local_intent()
	if holders.is_empty() and state == NetSchema.PropState.CO_HELD:
		state = NetSchema.PropState.SIMULATING
		_still_frames = 0
		if hint.length() > 0.01:
			rb.apply_central_impulse(hint.limit_length(8.0) * rb.mass * 0.5)
	state_changed.emit(state, holder)
	session.broadcast_entity_event(self, NetSchema.Packet.COHOLD_UPDATE, _control_payload())

## Release immediately, even before GRAB_ACK. Reliable commands name the request; the host resolves
## them in GRAB/RELEASE/RELEASE_END order. Unreliable BODY uploads require the acknowledged epoch.
func release(lin: Vector3, ang: Vector3 = Vector3.ZERO) -> void:
	if _local_cohold:
		_local_cohold = false
		_cohold_hand = null
		_local_intent = -1
		_local_grant = -1
		if session.is_host:
			_host_remove_holder(session.local_id, lin)
		else:
			var w := NetPacketWriter.new()
			w.put_u32(session.time.tick)
			w.put_u32(ownership_seq)
			w.put_vel(lin)
			session.send_entity_event(self, NetSchema.Packet.COHOLD_RELEASE, w.bytes(), 1)
		return
	if not is_held_locally():
		return
	var pose := rb.global_transform
	holder = 0
	_go_live()
	_apply_state(pose.origin, pose.basis.get_rotation_quaternion(), lin, ang)
	_still_frames = 0
	_local_intent = NetSchema.PropState.RELEASED
	var st := [pose.origin, pose.basis.get_rotation_quaternion(), lin, ang]
	if session.is_host:
		_host_take_over(st)
	else:
		state = NetSchema.PropState.RELEASED
		authority_peer = session.local_id
		_release_started_ms = Time.get_ticks_msec()
		var w := NetPacketWriter.new()
		w.put_u32(session.time.tick)
		w.put_u32(ownership_seq)
		w.put_body_state(st[0], st[1], st[2], st[3])
		session.send_entity_event(self, NetSchema.Packet.RELEASE, w.bytes(), 1)
		state_changed.emit(state, holder)

## Client: our throw stopped. Reliable ordering permits this before the grant ACK too.
func _finish_release_locally() -> void:
	var pose := rb.global_transform
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u32(ownership_seq)
	w.put_pos(pose.origin)
	w.put_quat(pose.basis.get_rotation_quaternion())
	session.send_entity_event(self, NetSchema.Packet.RELEASE_END, w.bytes(), 1)
	_local_intent = NetSchema.PropState.AT_REST
	_local_grant = -1
	authority_peer = 1
	state = NetSchema.PropState.AT_REST
	_make_proxy()
	buffer.clear()
	buffer.push(float(session.time.tick), pose.origin, pose.basis.get_rotation_quaternion())
	_visual_offset = Vector3.ZERO
	state_changed.emit(state, holder)

## Host: revoke the previous grant and resume simulation from the supplied state.
func _host_take_over(st: Array, tell_releaser: int = 0) -> void:
	var releaser := authority_peer
	var retired_request := _owner_request
	_advance_epoch()
	_clear_local_intent()
	holders.clear()
	_targets.clear()
	_holder_requests.clear()
	_holder_tokens.clear()
	_target_ticks.clear()
	_last_interaction_ms = Time.get_ticks_msec()
	holder = 0
	authority_peer = 1
	_owner_request = 0
	_go_live()
	_apply_state(st[0], st[1], st[2], st[3])
	state = NetSchema.PropState.SIMULATING
	_still_frames = 0
	_latest_state = []
	state_changed.emit(state, holder)
	if tell_releaser > 0 and session.peers.has(tell_releaser):
		session.send_entity_event(self, NetSchema.Packet.HANDBACK, _control_payload(releaser, retired_request), tell_releaser)
		session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _control_payload(), tell_releaser)
	else:
		# The former releaser also needs the new epoch after its own RELEASE_END.
		session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _control_payload())

# ---------------------------------------------------------------- events

## Client commands use request ids on the ordered reliable channel. Host controls carry a complete
## authoritative descriptor and host epoch; correlation and epoch checks precede all state changes.
func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	if not session.is_host:
		if from == 1 and type in [NetSchema.Packet.GRAB_ACK, NetSchema.Packet.GRAB_DENIED,
			NetSchema.Packet.RELEASE, NetSchema.Packet.REST, NetSchema.Packet.HANDBACK,
			NetSchema.Packet.COHOLD_UPDATE, NetSchema.Packet.PROP_SYNC]:
			_receive_control(type, r)
		return
	if r.remaining() < 8:
		return
	var event_tick := r.get_u32()
	var request := r.get_u32()
	match type:
		NetSchema.Packet.GRAB:
			if request == 0 or (_host_requests.has(from) and not _serial_newer(request, int(_host_requests[from]))):
				return
			_host_requests[from] = request
			if session.peer_state(from) != NetSessionBase.PeerState.IN_GAME or (state == NetSchema.PropState.HELD and holder != from) or (heavy and holders.has(from)):
				session.send_entity_event(self, NetSchema.Packet.GRAB_DENIED, _control_payload(from, request), from)
				return
			if heavy:
				if state == NetSchema.PropState.RELEASED and not _latest_state.is_empty():
					_host_take_over(_latest_state, authority_peer)
				_host_add_holder(from, request)
			else:
				var player := session.find_player(from)
				_host_grab(from, request, player.hand() if player else null)
		NetSchema.Packet.RELEASE:
			if state != NetSchema.PropState.HELD or holder != from or request != _owner_request or r.remaining() < 25:
				return
			var st := r.get_body_state()
			holder = 0
			authority_peer = from
			state = NetSchema.PropState.RELEASED
			_release_started_ms = Time.get_ticks_msec()
			_make_proxy()
			rb.global_transform = Transform3D(Basis(st[1]), st[0])
			buffer.clear()
			buffer.push(float(event_tick), st[0], st[1], st[2], st[3])
			last_snapshot_tick = event_tick
			_latest_state = st
			state_changed.emit(state, holder)
			session.broadcast_entity_event(self, NetSchema.Packet.RELEASE, _control_payload(), from)
		NetSchema.Packet.RELEASE_END:
			if state != NetSchema.PropState.RELEASED or authority_peer != from or request != _owner_request or r.remaining() < 13:
				return
			_host_take_over([r.get_pos(), r.get_quat(), Vector3.ZERO, Vector3.ZERO])
		NetSchema.Packet.COHOLD_RELEASE:
			if holders.has(from) and request == int(_holder_requests.get(from, -1)) and r.remaining() >= 6:
				_host_remove_holder(from, r.get_vel())

## Host: remove disconnected holders or revoke a departed releaser's grant.
func on_peer_left(peer: int) -> void:
	if session == null or not session.is_host:
		return
	_host_requests.erase(peer)
	if holders.has(peer):
		_host_remove_holder(peer)
		return
	if authority_peer == peer:
		var st: Array = _latest_state if state == NetSchema.PropState.RELEASED and not _latest_state.is_empty() else NetEntity.rigid_state(rb)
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

## Only a confirmed grant can author uploads. A newer optimistic request immediately invalidates it.
func should_send_from_client() -> bool:
	if _pending_grab != 0 or _local_grant < 0:
		return false
	if _local_cohold and _cohold_hand:
		return true
	return state == NetSchema.PropState.RELEASED and is_authority_local() and _local_intent == NetSchema.PropState.RELEASED

## [BODY u8][grant epoch u32][body state 25 B], or [COHOLD_TARGET u8][holder token u32][hand pos 6 B].
func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	if not session.is_host and not should_send_from_client():
		return
	if not session.is_host and _local_cohold and _cohold_hand:
		w.put_u8(NetSchema.PropEntry.COHOLD_TARGET)
		w.put_u32(_local_grant)
		w.put_pos(_cohold_hand.global_position)
		return
	w.put_u8(NetSchema.PropEntry.BODY)
	w.put_u32(authority_seq if session.is_host else _local_grant)
	var st: Array = _latest_state if session.is_host and state == NetSchema.PropState.RELEASED else NetEntity.rigid_state(rb)
	w.put_body_state(st[0], st[1], st[2], st[3])

## Reject a stale grant before changing ticks, relay state, targets, or interpolation buffers.
func read_snapshot(from: int, tick: int, r: NetPacketReader) -> void:
	if r.remaining() < 5:
		return
	var subtype := r.get_u8()
	var epoch := r.get_u32()
	if session.is_host:
		if subtype == NetSchema.PropEntry.COHOLD_TARGET:
			if not holders.has(from) or epoch != int(_holder_tokens.get(from, -1)) or tick <= int(_target_ticks.get(from, -1)) or r.remaining() < 6:
				return
			_target_ticks[from] = tick
			_targets[from] = r.get_pos()
			return
		if subtype != NetSchema.PropEntry.BODY or epoch != authority_seq or tick <= last_snapshot_tick or r.remaining() < 25:
			return
		if state != NetSchema.PropState.RELEASED or from != authority_peer:
			return
		last_snapshot_tick = tick
		var st := r.get_body_state()
		_latest_state = st
		buffer.push(float(tick), st[0], st[1], st[2], st[3])
		return
	if from != 1 or subtype != NetSchema.PropEntry.BODY or _pending_grab != 0 or not _epoch_known or epoch != authority_seq:
		return
	if tick <= last_snapshot_tick or is_held_locally() or is_authority_local() or r.remaining() < 25:
		return
	last_snapshot_tick = tick
	var st := r.get_body_state()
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
				session.broadcast_entity_event(self, NetSchema.Packet.REST, _control_payload())
				state_changed.emit(state, holder)
			elif state == NetSchema.PropState.AT_REST and _still_frames == 0:
				state = NetSchema.PropState.SIMULATING
				state_changed.emit(state, holder)

## Host: one spring-damper per holder toward that holder's hand. Forces sum, so two players carry a
## heavy prop between them. Gravity is not cancelled: the springs have to lift it.
func _cohold_step() -> void:
	if session.local_id in holders and _cohold_hand:
		_targets[session.local_id] = _cohold_hand.global_position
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

# ---------------------------------------------------------------- ownership helpers

# u32 serial arithmetic. Ordering is defined within half the space; no request is kept that long.
static func _serial_newer(a: int, b: int) -> bool:
	var distance := (a - b) & 0xFFFFFFFF
	return distance != 0 and distance < 0x80000000

func _begin_request(hand: Node3D, intent: int) -> void:
	ownership_seq = (ownership_seq + 1) & 0xFFFFFFFF
	if ownership_seq == 0:
		ownership_seq = 1   # zero means no pending request
	_pending_grab = ownership_seq if not session.is_host else 0
	_pending_hand = hand
	_local_grant = -1
	_local_intent = intent
	_last_interaction_ms = Time.get_ticks_msec()

func _request_payload() -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u32(ownership_seq)
	return w.bytes()

func _advance_epoch() -> void:
	authority_seq = (authority_seq + 1) & 0xFFFFFFFF
	_epoch_known = true
	last_snapshot_tick = -1
	buffer.clear()

func _host_grab(peer: int, request: int, hand: Node3D) -> void:
	_advance_epoch()
	if peer != session.local_id:
		_clear_local_intent()
	_owner_request = request
	holder = peer
	authority_peer = peer
	state = NetSchema.PropState.HELD
	_latest_state = []
	_last_interaction_ms = Time.get_ticks_msec()
	_attach(hand)
	if peer == session.local_id:
		_pending_grab = 0
		_local_grant = authority_seq
	state_changed.emit(state, holder)
	# The optimistic requester must receive its own correlated grant too.
	session.broadcast_entity_event(self, NetSchema.Packet.GRAB_ACK, _control_payload(peer, request))

func _clear_local_intent() -> void:
	_pending_grab = 0
	_pending_hand = null
	_local_grant = -1
	_local_intent = -1
	_local_cohold = false
	_cohold_hand = null

func _reset_ownership() -> void:
	_clear_local_intent()
	# Each level counts from its own range: a grab still in flight when the host changes level reaches
	# the new level's prop with this id, and must not pass for (or outrank) one made there.
	ownership_seq = (session.level_generation & 0xFFFF) << 16
	authority_seq = 0
	_epoch_known = false
	_owner_request = 0
	_host_requests.clear()
	holders.clear()
	_targets.clear()
	_holder_requests.clear()
	_holder_tokens.clear()
	_target_ticks.clear()
	_latest_state = []
	_hand = null
	_still_frames = 0
	_visual_offset = Vector3.ZERO
	last_snapshot_tick = -1
	buffer.clear()

func _on_session_ended(_reason: String) -> void:
	_reset_ownership()
	holder = 0
	authority_peer = 1
	state = NetSchema.PropState.SIMULATING
	state_changed.emit(state, holder)

# All host controls use one descriptor. A nonzero subject identifies a grab reply (peer, request),
# or the retired request for HANDBACK. This also initializes late joins and dynamic spawns.
func _control_payload(subject_peer: int = 0, subject_request: int = 0) -> PackedByteArray:
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	w.put_u32(authority_seq)
	w.put_u32(subject_peer)
	w.put_u32(subject_request)
	w.put_u8(state)
	w.put_u32(holder)
	w.put_u32(authority_peer)
	w.put_u32(_owner_request)
	var st: Array = _latest_state if state == NetSchema.PropState.RELEASED and not _latest_state.is_empty() else NetEntity.rigid_state(rb)
	w.put_body_state(st[0], st[1], st[2], st[3])
	w.put_u8(holders.size())
	for peer in holders:
		w.put_u32(peer)
		w.put_u32(int(_holder_requests.get(peer, 0)))
		w.put_u32(int(_holder_tokens.get(peer, 0)))
	return w.bytes()

func _read_control(r: NetPacketReader) -> Dictionary:
	if r.remaining() < 55:
		return {}
	var d := {"tick": r.get_u32(), "epoch": r.get_u32(), "subject": r.get_u32(), "request": r.get_u32(),
		"state": r.get_u8(), "holder": r.get_u32(), "authority": r.get_u32(), "owner_request": r.get_u32()}
	d["body"] = r.get_body_state()
	var n := r.get_u8()
	if r.remaining() < n * 12 or int(d["state"]) > NetSchema.PropState.CO_HELD:
		return {}
	var ids: Array[int] = []
	var requests := {}
	var tokens := {}
	for i in n:
		var peer := r.get_u32()
		ids.append(peer)
		requests[peer] = r.get_u32()
		tokens[peer] = r.get_u32()
	d["holders"] = ids
	d["requests"] = requests
	d["tokens"] = tokens
	return d

func _receive_control(type: int, r: NetPacketReader) -> void:
	var d := _read_control(r)
	if d.is_empty():
		return
	var subject: int = d["subject"]
	var request: int = d["request"]
	var reply := type in [NetSchema.Packet.GRAB_ACK, NetSchema.Packet.GRAB_DENIED, NetSchema.Packet.COHOLD_UPDATE] and subject != 0
	var own_reply := reply and subject == session.local_id
	# Old responses must not mutate even the snapshot fence. Numeric ids from other peers do not match.
	if own_reply and (request != ownership_seq or _pending_grab != request):
		return
	if _pending_grab != 0 and not own_reply:
		return
	if type == NetSchema.Packet.HANDBACK and (subject != session.local_id or request != ownership_seq):
		return
	var epoch: int = d["epoch"]
	var same_epoch := _epoch_known and epoch == authority_seq
	if _epoch_known and epoch != authority_seq and not _serial_newer(epoch, authority_seq):
		return
	if own_reply and type != NetSchema.Packet.GRAB_DENIED:
		var granted := (int(d["state"]) == NetSchema.PropState.HELD and int(d["holder"]) == session.local_id and int(d["owner_request"]) == request)
		if heavy:
			granted = (d["holders"] as Array).has(session.local_id) and int((d["requests"] as Dictionary).get(session.local_id, -1)) == request
		if not granted:
			return
	if not _epoch_known or epoch != authority_seq:
		buffer.clear()
		last_snapshot_tick = -1
	_epoch_known = true
	authority_seq = epoch
	last_snapshot_tick = maxi(last_snapshot_tick, int(d["tick"]))
	# A repeated readiness/sync can describe our grant after we have already released or stopped.
	# It initializes newcomers, but must not revoke a matching locally authored phase.
	if type == NetSchema.Packet.PROP_SYNC and same_epoch and int(d["authority"]) == session.local_id and int(d["owner_request"]) == ownership_seq and _owner_request == ownership_seq and _local_intent in [NetSchema.PropState.HELD, NetSchema.PropState.RELEASED, NetSchema.PropState.AT_REST]:
		return
	if own_reply:
		_pending_grab = 0
		if type != NetSchema.Packet.GRAB_DENIED and not heavy:
			_owner_request = request
			# The ACK describes the grant, not a later locally authored release/end of that request.
			_local_grant = epoch if _local_intent != NetSchema.PropState.AT_REST else -1
			if _local_intent == NetSchema.PropState.HELD:
				holder = session.local_id
				authority_peer = session.local_id
				state = NetSchema.PropState.HELD
				_attach(_pending_hand)
			_pending_hand = null
			return
		if type == NetSchema.Packet.GRAB_DENIED:
			_clear_local_intent()
	_apply_control(d, type)

func _apply_control(d: Dictionary, type: int) -> void:
	var incoming_state: int = d["state"]
	var incoming_holders: Array[int] = d["holders"]
	var requests: Dictionary = d["requests"]
	var tokens: Dictionary = d["tokens"]
	var keep_carry := incoming_state == NetSchema.PropState.CO_HELD and _local_cohold and incoming_holders.has(session.local_id) and int(requests.get(session.local_id, -1)) == ownership_seq
	if keep_carry:
		_local_grant = int(tokens[session.local_id])
		_pending_hand = null
	else:
		_clear_local_intent()
	holders = incoming_holders
	_holder_requests = requests
	_holder_tokens = tokens
	_owner_request = int(d["owner_request"])
	holder = int(d["holder"])
	var st: Array = d["body"]
	var here := rb.global_position
	_make_proxy()
	authority_peer = 1   # all nonlocal copies draw the host's stream
	state = incoming_state
	if state == NetSchema.PropState.RELEASED:
		state = NetSchema.PropState.SIMULATING
	buffer.clear()
	buffer.push(float(d["tick"]), st[0], st[1], st[2], st[3])
	rb.global_transform = Transform3D(Basis(st[1]), st[0])
	_visual_offset = Vector3.ZERO
	if state == NetSchema.PropState.HELD:
		authority_peer = holder
		var player := session.find_player(holder)
		_attach(player.hand() if player else null)
	elif type == NetSchema.Packet.HANDBACK or state == NetSchema.PropState.AT_REST:
		if here.distance_to(st[0]) < 1.0:
			_visual_offset = here - (st[0] as Vector3)
	state_changed.emit(state, holder)

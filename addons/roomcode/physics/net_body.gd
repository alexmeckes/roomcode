class_name NetBody
extends NetEntity
## Replication for a RigidBody3D the host always simulates: balls, boulders, see-saw planks, anything
## players push with their input (NetInput) rather than pick up. The parent is the RigidBody3D, or
## `rigid_path` names one (a scene whose root must hold the entity while the body is its sibling).
## Use NetProp for props players grab, carry and throw (it hands authority to the holder and the
## thrower); NetBody has no grab state machine: the host is the only authority, a quiet body costs
## almost nothing, the body script can stream a few status bytes drawn in step with the motion, and a
## body locked to a plane can travel in 12 bytes.
## `owner_peer` is only a label here (whose input drives it, and a spawned body goes when that peer
## leaves); the host simulates every NetBody.
##
## Host: the body is live. Every tick while it moves, the snapshot carries its state after the latest
## physics step (NetEntity.rigid_state) and the body script's status bytes:
##   [state: 25 bytes, or 12 with `plane` and `compact`][write_status(w) bytes, if it has the method]
## Once it has held still for REST_TICKS ticks (asleep, or within REST_EPS of where it stopped) it
## only sends a keyframe every `rest_keyframe_s` (lost packets), or at once when its status bytes
## change. An entry the snapshot byte cap deferred for a peer keeps coming until that peer has one
## (NetEntity.snapshot_deferred): under the cap a status change or the rest pose is late, never lost.
## A peer that joins gets the state reliably (BODY_SYNC), so a body resting away from its level
## position is right from the first frame.
## Clients: the body is a frozen kinematic proxy placed every rendered frame (_process, priority -20,
## before game code reads it) at the pose sampled at the session's render tick (sample_drawn), with
## physics interpolation off; the body script's apply_status(status) gets the newest status whose tick
## is at or before that render tick, so a status change (a tint, a flag) shows exactly when the delayed
## motion does. read_status(r) -> Variant parses what write_status wrote (null: no status). When a
## quiet body moves again, the gap is filled with its rest pose, so the proxy does not glide across
## the quiet stretch.
## Plane lock (`plane`, NetPlane.XY for a side view): the host locks the body to the plane (no motion
## along the normal, no rotation about the in-plane axes). With `compact` (the default) the snapshot
## carries 2D state: position 2 x int16 cm (int24 when roomcode/world_bound is over 327 m), the angle
## about the normal (u16), linear velocity 2 x int16 mm/s and angular velocity about the normal (int16):
## 12 bytes instead of 25. The depth along the normal (snapped to the cm grid in _ready; a spawned
## body's comes from the SPAWN position, int24 cm per axis in a wide world) and the rotation the body
## had in _ready are the same on every peer and never travel, so a plane-locked body must only turn
## about the normal from its scene rotation.
## Tick mode: with roomcode/tick_mode "after_physics" every snapshot carries exactly the physics steps
## since the last one; on the free clock a tick can repeat or skip a step (judder on a fast body). The
## render clock: NetSession.interpolation "adaptive" (the default) draws every body at one shared
## render tick.

## A body the entity replicates when it is not the parent, relative to this node.
@export var rigid_path: NodePath
## NetPlane.XY, XZ or YZ: lock the body to that plane (on the host) and send 2D state.
@export_enum("None", "XY (side view)", "XZ (top down)", "YZ") var plane: int = NetPlane.NONE
## With a plane: send the 12-byte 2D state (false keeps the 25-byte 3D state, for comparisons).
@export var compact := true
## With a plane: set the rigid body's axis locks (NetPlane.lock_body) so the host keeps it there.
@export var lock_axes := true
## Seconds between keyframes while the body holds still (lost packets). 0: none after the first
## REST_TICKS ticks.
@export var rest_keyframe_s := 0.5
## Host: stream while true (false: nothing, not even keyframes; late joiners still get BODY_SYNC).
@export var streaming := true

const REST_TICKS := 6           ## ticks of full stream after the body stops, so its rest pose lands
const REST_EPS := 0.003         ## m and rad it may move from where it stopped and still be at rest
const STATUS_RING := 64         ## client: statuses kept by tick
const GAP_SPEED := 0.05         ## m/s and rad/s: a state this slow before a gap was a rest

## Clients: apply_status was just called with this status (also without an apply_status method).
signal status_applied(status: Variant)

## The replicated RigidBody3D (the parent, or rigid_path).
var rb: RigidBody3D
## The bytes Roomcode.spawn was given, set before the scene enters the tree.
var spawn_args := PackedByteArray()
## Host: snapshots written so far (tests: a resting body stays quiet).
var sent_count := 0
## Host: bytes of state and status those snapshots carried (the session adds a 4-byte entry header).
var sent_bytes := 0
## Host: the tick of the last snapshot written.
var sent_tick := -1
## Host: the state that snapshot carried ([pos, rot, lin, ang], before quantization): what the
## clients draw at sent_tick.
var sent_state: Array = []
## Host: is the body quiet (held still for REST_TICKS ticks)?
var quiet := false
## Clients: the linear velocity sampled with the drawn pose (host: the body's own).
var drawn_velocity := Vector3.ZERO
## Clients: the status last passed to apply_status (null before the first).
var status: Variant = null
## Clients: the tick that status was sent at (-1 before the first).
var status_tick := -1.0

var _compact := false
var _wide := false
var _depth := 0.0
var _base := Quaternion.IDENTITY
var _base_inv := Quaternion.IDENTITY
var _normal := Vector3.ZERO
var _saved_freeze := false
var _saved_freeze_mode := RigidBody3D.FREEZE_MODE_STATIC
var _configured := ""            # "", "host" or "client"
var _decided_tick := -1          # host: the tick should_send_from_host last decided
var _decision := false
var _tick_state: Array = []      # host: the state read for that tick
var _tick_status := PackedByteArray()
var _sent_status := PackedByteArray()
var _synced_status := false      # host: _sent_status is what clients have
var _owed := {}                  # host: peers the byte cap kept the body's latest news from
var _was_owed := {}              # host: _owed before this tick's entry
var _news := false               # host: this tick's entry is news (moving, settling, a new status)
var _owed_only := false          # host: this tick's entry goes out only because peers are owed it
var _written_tick := -1          # host: the tick write_snapshot last ran for
var _rest := 0
var _rest_pos := Vector3.INF
var _rest_rot := Quaternion.IDENTITY
var _last_st: Array = []         # client: the newest state received, and its tick
var _last_st_tick := -1
var _filled_tick := -1           # client: the tick the last gap fill guessed
var _status_ticks := PackedFloat64Array()
var _status_vals: Array = []

## NetSchema.Kind.BODY.
func kind() -> int:
	return NetSchema.Kind.BODY

## Roomcode.spawn passes its args here before the scene enters the tree.
func apply_spawn_args(args: PackedByteArray) -> void:
	spawn_args = args

func _ready() -> void:
	super()
	process_priority = -20   # clients: place the proxy before anything reads it this frame
	rb = (get_node_or_null(rigid_path) if not rigid_path.is_empty() else node) as RigidBody3D
	if rb == null:
		push_error("roomcode: NetBody must be a child of a RigidBody3D (%s is not), or set rigid_path to one" % node.name)
		return
	body = rb
	_saved_freeze = rb.freeze
	_saved_freeze_mode = rb.freeze_mode
	if plane != NetPlane.NONE:
		_normal = NetPlane.normal(plane)
		_compact = compact
		_wide = NetSchema.wide_positions()
		# The depth never travels. Every peer starts from the same position (the scene's, or the SPAWN
		# position, which the host uses too) and snaps it to the wire's cm grid, so they hold one depth.
		var p := rb.global_position
		_depth = NetSchema.snap_cm(NetPlane.depth(plane, p))
		rb.global_position = p + _normal * (_depth - NetPlane.depth(plane, p))
		# The node would tell the physics server at the next transform flush, by when a client's body
		# is a frozen kinematic proxy that Jolt never moves along its locked normal: teleport it now.
		PhysicsServer3D.body_set_state(rb.get_rid(), PhysicsServer3D.BODY_STATE_TRANSFORM, rb.global_transform)
		_base = rb.global_basis.get_rotation_quaternion()
		_base_inv = _base.inverse()
		if lock_axes:
			NetPlane.lock_body(rb, plane)
	if session:
		session.session_started.connect(_on_session_started)
		session.session_ended.connect(_on_session_ended)
		session.peer_joined.connect(_on_peer_joined)
		session.peer_level_ready.connect(_on_peer_joined)
		if session.active:
			_configure(session.is_host)

func _on_session_started(is_host: bool) -> void:
	_configure(is_host)

func _on_session_ended(_reason: String) -> void:
	if rb == null:
		return
	_configured = ""
	_set_proxy_draw(false)
	rb.freeze_mode = _saved_freeze_mode
	rb.freeze = _saved_freeze
	# The next session has its own timeline: an old host's ticks would block the new host's stream.
	buffer.clear()
	last_snapshot_tick = -1
	drawn_tick = -1.0
	_last_st = []
	_last_st_tick = -1
	_filled_tick = -1
	_status_ticks.clear()
	_status_vals.clear()
	status = null
	status_tick = -1.0
	_decided_tick = -1
	_tick_state = []
	_rest = 0
	_rest_pos = Vector3.INF
	_synced_status = false
	_owed.clear()
	_owed_only = false
	_written_tick = -1
	quiet = false

func _configure(is_host: bool) -> void:
	if rb == null:
		return
	_configured = "host" if is_host else "client"
	if is_host:
		rb.freeze_mode = _saved_freeze_mode
		rb.freeze = _saved_freeze
		_set_proxy_draw(false)
	else:
		rb.freeze_mode = RigidBody3D.FREEZE_MODE_KINEMATIC
		rb.freeze = true
		_set_proxy_draw(true)

## Bytes of this body's state on the wire, before status bytes: 25, or 12 (14 wide) in a plane.
func state_size() -> int:
	if _compact:
		return 14 if _wide else 12
	return 25

# ---------------------------------------------------------------- host

## Host: every tick while it moves, then a keyframe now and then (see the class doc). Decided once
## per tick: calling it again in the same tick returns the same answer.
func should_send_from_host() -> bool:
	if rb == null or session == null or not session.is_host or not streaming:
		return false
	var tick := session.time.tick
	if tick == _decided_tick:
		return _decision
	_decided_tick = tick
	_tick_state = NetEntity.rigid_state(rb)
	_tick_status = _status_bytes()
	var still: bool = rb.sleeping or at_rest(_rest_pos, _rest_rot, _tick_state[0], _tick_state[1], _tick_state[2], _tick_state[3])
	if still:
		_rest += 1
	else:
		_rest = 0
		_rest_pos = _tick_state[0]
		_rest_rot = _tick_state[1]
	quiet = _rest > REST_TICKS
	var every := roundi(rest_keyframe_s * float(session.time.tick_rate))
	var due := not quiet or not _synced_status or _tick_status != _sent_status \
		or (every > 0 and (_rest - REST_TICKS) % every == 0)
	_owed_only = not due and not _owed.is_empty()
	_decision = due or _owed_only
	return _decision

## Pure: is a body at `pos`/`rot` moving at `lin`/`ang` still at rest where it stopped
## (`rest_pos`/`rest_rot`), within REST_EPS?
static func at_rest(rest_pos: Vector3, rest_rot: Quaternion, pos: Vector3, rot: Quaternion, lin: Vector3, ang: Vector3) -> bool:
	return rest_pos != Vector3.INF and pos.distance_to(rest_pos) < REST_EPS and rot.angle_to(rest_rot) < REST_EPS \
		and lin.length() < REST_EPS * 4.0 and ang.length() < REST_EPS * 4.0

## [state][status bytes]: the state after the latest physics step (read once per tick) and what the
## body script's write_status(w) writes. Writing the same tick again (a probe after the session) keeps
## what the session's write owes to peers.
func write_snapshot(w: NetPacketWriter, tick: int) -> void:
	var st := _tick_state if tick == _decided_tick and not _tick_state.is_empty() else NetEntity.rigid_state(rb)
	var sb := _tick_status if tick == _decided_tick else _status_bytes()
	var start := w.size()
	write_state(w, st)
	w.put_bytes_raw(sb)
	sent_bytes += w.size() - start
	if tick != _written_tick:
		# Every peer gets this entry but those the cap defers it for (snapshot_deferred).
		_written_tick = tick
		_news = not quiet or not _synced_status or sb != _sent_status
		_was_owed = _owed
		_owed = {}
	_sent_status = sb
	_synced_status = true
	sent_count += 1
	sent_tick = tick
	sent_state = st

## The byte cap deferred this tick's entry for `peer`: keep sending, quiet or not, until it has one.
## A resend (a keyframe, or the entry repeated for another peer) is owed only to a peer owed already.
func snapshot_deferred(peer: int, _tick: int) -> void:
	if _news or _was_owed.has(peer):
		_owed[peer] = true

## A peer that left is not waited for.
func on_peer_left(peer: int) -> void:
	_owed.erase(peer)

## Writes [pos, rot, lin, ang] in this body's encoding (3D, or 2D in its plane).
func write_state(w: NetPacketWriter, st: Array) -> void:
	if _compact:
		w.put_body_state_2d(NetPlane.to_2d(plane, st[0]), NetPlane.twist(plane, (st[1] as Quaternion) * _base_inv),
			NetPlane.to_2d(plane, st[2]), (st[3] as Vector3).dot(_normal), _wide)
	else:
		w.put_body_state(st[0], st[1], st[2], st[3])

## Reads what write_state wrote, as [pos, rot, lin, ang] in 3D.
func read_state(r: NetPacketReader) -> Array:
	if _compact:
		var s := r.get_body_state_2d(_wide)
		return [NetPlane.from_2d(plane, s[0], _depth), NetPlane.rotation(plane, s[1]) * _base,
			NetPlane.from_2d(plane, s[2], 0.0), _normal * float(s[3])]
	return r.get_body_state()

## Fast bodies near the receiving peer's player rank higher under the byte cap. An entry that goes out
## only because the cap kept it from other peers ranks 0 for a peer that has it: spare room only.
func send_priority(to_peer: int) -> float:
	if _owed_only and not _was_owed.has(to_peer):
		return 0.0
	var prio := 1.0 + minf(rb.linear_velocity.length(), 10.0) * 0.3
	var p := session.find_player(to_peer)
	if p and p.body:
		prio /= 1.0 + rb.global_position.distance_to(p.body.global_position) / 10.0
	return prio

## Host: a peer finished joining (or loading a new level): send it this body's state reliably, so a
## body resting away from where the level put it is right before its first keyframe.
func _on_peer_joined(peer: int) -> void:
	if session == null or not session.is_host or peer == session.local_id or rb == null or (node and node.is_queued_for_deletion()):
		return   # a body despawned this frame: the peer never gets its spawn, so no BODY_SYNC either
	# The state this tick's snapshots carry (read when the tick went out); a physics step may have
	# run since, which would be labelled with the wrong tick.
	var fresh := _decided_tick == session.time.tick and not _tick_state.is_empty()
	var w := NetPacketWriter.new()
	w.put_u32(session.time.tick)
	write_state(w, _tick_state if fresh else NetEntity.rigid_state(rb))
	w.put_bytes_raw(_tick_status if fresh else _status_bytes())
	session.send_entity_event(self, NetSchema.Packet.BODY_SYNC, w.bytes(), peer)
	_owed.erase(peer)   # it has the state and status now

func _status_bytes() -> PackedByteArray:
	if not rb.has_method(&"write_status"):
		return PackedByteArray()
	var w := NetPacketWriter.new()
	rb.write_status(w)
	return w.bytes()

# ---------------------------------------------------------------- client

## Client: the host's stream into the buffer (out-of-order packets are inserted in place), the status
## into its ring.
func read_snapshot(from: int, tick: int, r: NetPacketReader) -> void:
	if rb == null or session.is_host or from != 1:
		return
	_receive(tick, r)

## BODY_SYNC: a joining peer's first state.
func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	if type != NetSchema.Packet.BODY_SYNC or from != 1 or session.is_host or rb == null:
		return
	_receive(r.get_u32(), r)

func _receive(tick: int, r: NetPacketReader) -> void:
	var st := read_state(r)
	var s: Variant = rb.read_status(r) if rb.has_method(&"read_status") else null
	if not _last_st.is_empty() and tick - 1 > _last_st_tick and tick > last_snapshot_tick \
			and (_last_st[2] as Vector3).length() < GAP_SPEED and (_last_st[3] as Vector3).length() < GAP_SPEED:
		# It moves again after a quiet stretch: it was where it rested until the tick before. A guess:
		# when that tick was sent after all (the stream only arrived out of order), it replaces this.
		buffer.push(float(tick - 1), _last_st[0], _last_st[1], Vector3.ZERO, Vector3.ZERO)
		_filled_tick = tick - 1
	if tick > _last_st_tick:
		_last_st = st
		_last_st_tick = tick
	buffer.push(float(tick), st[0], st[1], st[2], st[3], tick == _filled_tick)
	last_snapshot_tick = maxi(last_snapshot_tick, tick)
	if s != null:
		_push_status(float(tick), s)

## Clients: every rendered frame, the pose and status at this frame's render tick.
func _process(_delta: float) -> void:
	if rb == null or session == null or not session.active:
		return
	if session.is_host:
		drawn_velocity = rb.linear_velocity
		return
	if _configured != "client":
		_configure(false)
	if buffer.size() == 0:
		return
	var s := sample_drawn()
	if s.is_empty():
		return
	rb.global_transform = Transform3D(Basis(s["rot"] as Quaternion), s["pos"])
	drawn_velocity = s["lin"]
	_apply_status_at(drawn_tick)

func _push_status(tick: float, s: Variant) -> void:
	var i := _status_ticks.size()
	while i > 0 and _status_ticks[i - 1] > tick:
		i -= 1
	if i > 0 and _status_ticks[i - 1] == tick:
		return
	_status_ticks.insert(i, tick)
	_status_vals.insert(i, s)
	while _status_ticks.size() > STATUS_RING:
		_status_ticks.remove_at(0)
		_status_vals.remove_at(0)

func _apply_status_at(rt: float) -> void:
	var i := _status_ticks.size() - 1
	while i >= 0 and _status_ticks[i] > rt:
		i -= 1
	if i < 0 or _status_ticks[i] == status_tick:
		return
	status_tick = _status_ticks[i]
	status = _status_vals[i]
	if rb.has_method(&"apply_status"):
		rb.apply_status(status)
	status_applied.emit(status)

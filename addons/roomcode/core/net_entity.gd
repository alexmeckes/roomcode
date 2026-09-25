class_name NetEntity
extends Node
## Base for networked things. Attach as a child of the node it replicates (its "body").
## Subclasses decide what they write into snapshots and how they consume them.

var net_id := 0            ## 0 until registered; static entities get ids in _ready order
var owner_peer := 1        ## peer with authority: host for props, the controlling client for players
var session: NetSession
var body: Node3D           ## the parent, when it is a Node3D (props, players, transforms)
var node: Node             ## the parent, whatever it is (state on a plain Node works too)
var buffer := NetSnapshotBuffer.new()
var last_snapshot_tick := -1
## Proxies: the render tick this entity was last placed at (sample_drawn), -1 before the first.
var drawn_tick := -1.0
## Proxies: how the buffer sampled at drawn_tick: "interp", "extrap" or "hold" ("" before the first).
var drawn_mode := ""
var _proxy_draw := false
static var _physics_threaded := -1
var _saved_interpolation := Node.PHYSICS_INTERPOLATION_MODE_INHERIT

func _ready() -> void:
	node = get_parent()
	body = node as Node3D
	session = NetSession.find_for(self)
	if session == null:
		push_error("roomcode: %s under %s found no session. Add NetSession as an autoload named \"Roomcode\" (addons/roomcode/net.gd) or as an ancestor." % [get_class(), get_path()])
	if session:
		buffer.tick_dt = session.time.tick_dt
		session.register_entity(self)

func _exit_tree() -> void:
	if session:
		session.unregister_entity(self)
		session = null

## NetSchema.Kind of this entity (what the snapshot entry header carries).
func kind() -> int:
	return -1

## Spawned by the host at runtime (id >= NetRegistry.DYNAMIC_BASE) rather than placed in the level.
func is_dynamic() -> bool:
	return net_id >= NetRegistry.DYNAMIC_BASE

## This peer owns the entity: it writes snapshots and may call owner-only methods.
func is_local_authority() -> bool:
	return session != null and session.local_id == owner_peer

## Host: include this entity in the tick's broadcast?
func should_send_from_host() -> bool:
	return false

## Client: include this entity in the tick's upload to the host?
func should_send_from_client() -> bool:
	return false

## Relative importance of this entity's snapshot for a given peer this tick. Accumulates across ticks
## while the entity is left out of a capped packet, so nothing starves. Default: everything equal.
func send_priority(_to_peer: int) -> float:
	return 1.0

## Write this entity's snapshot body. The session writes the [id, kind, len] prefix.
func write_snapshot(_w: NetPacketWriter, _tick: int) -> void:
	pass

## The byte cap left the entry write_snapshot wrote at `tick` out of `peer`'s packet. It goes out on a
## later tick, with more priority, while the entity stays a candidate: one that stops sending once it
## has sent (NetBody at rest, a still NetTransform) must stay one until that peer has it, and should
## rank 0 in send_priority for the peers that have it already.
func snapshot_deferred(_peer: int, _tick: int) -> void:
	pass

## Consume exactly the bytes written by write_snapshot on the sending peer.
func read_snapshot(_from: int, _tick: int, _r: NetPacketReader) -> void:
	pass

## Reliable entity-scoped events (grab, release, rest...). The [type, id] prefix is already consumed.
func handle_event(_type: int, _from: int, _r: NetPacketReader) -> void:
	pass

## Called on the host when a peer leaves, for ownership cleanup.
func on_peer_left(_peer: int) -> void:
	pass

## Called on a peer that just joined so the host can describe extra state (beyond spawn args).
func write_spawn_state(_w: NetPacketWriter) -> void:
	pass

## Counterpart of write_spawn_state on the receiving peer.
func read_spawn_state(_r: NetPacketReader) -> void:
	pass

## [position, rotation, linear velocity, angular velocity] of a rigid body after its latest physics
## step. Outside a physics frame a live body's node still shows the step before (the engine copies
## step results into the nodes at the start of the next physics frame), so a snapshot written in
## _process from the node carries state a step old; the physics server already has the step's result.
## A frozen body is moved through its node, so it is read from there, and so is every body when
## physics runs on its own thread (physics/3d/run_on_separate_thread: a server read would wait for it).
static func rigid_state(rb: RigidBody3D) -> Array:
	if _physics_threaded < 0:
		_physics_threaded = 1 if bool(ProjectSettings.get_setting("physics/3d/run_on_separate_thread", false)) else 0
	if rb.freeze or not rb.is_inside_tree() or _physics_threaded == 1:
		return [rb.global_position, rb.global_basis.get_rotation_quaternion(), rb.linear_velocity, rb.angular_velocity]
	var rid := rb.get_rid()
	var xf: Transform3D = PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM)
	return [xf.origin, xf.basis.get_rotation_quaternion(),
		PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY) as Vector3,
		PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY) as Vector3]

## The peer whose snapshots fill this entity's buffer: the host (1) on a client; on the host, the
## owner (NetProp: the releaser whose throw it replays).
func stream_source() -> int:
	if session == null or not session.is_host:
		return 1
	return owner_peer

## The tick to draw this entity at now. With NetSession.interpolation "adaptive" (the default), the
## session's render tick for stream_source() (the same for every entity drawn from that peer this
## frame); with "fixed", or before that clock has a snapshot, the buffer's own arrival clock minus
## roomcode/interpolation_delay_ticks.
func render_tick() -> float:
	if session and session.interpolation == NetRenderClock.ADAPTIVE:
		var rt := session.render_tick(stream_source())
		if rt >= 0.0:
			return rt
	return buffer.stream_tick() - float(NetSchema.interpolation_delay_ticks())

## Sample the buffer at render_tick() and remember drawn_tick and drawn_mode: what NetProp,
## NetPlayer and NetTransform place their proxies with, and what a custom entity should use. Returns
## {pos, rot, lin, ang, mode}, or {} while the buffer is empty.
func sample_drawn() -> Dictionary:
	var rt := render_tick()
	var s := buffer.sample(rt, session.time.tick_dt)
	if not s.is_empty():
		drawn_tick = rt
		drawn_mode = String(s["mode"])
	return s

## True while the body is a remote proxy that this entity places itself. NetProp, NetPlayer and
## NetTransform place proxies every rendered frame, in _process (priority -20, before game code),
## at the pose their buffer gives for that frame's render tick, with the body's physics
## interpolation off: the snapshot interpolation is already smooth at the frame's own time, and the
## engine's interpolation on top drew the body up to a physics step (a rigid proxy: a network tick)
## behind it. Leaving proxy mode restores the body's own interpolation mode and resets it.
func is_drawn_as_proxy() -> bool:
	return _proxy_draw

## Enter or leave proxy drawing (see is_drawn_as_proxy); a no-op when nothing changes.
func _set_proxy_draw(on: bool) -> void:
	if on == _proxy_draw or body == null:
		return
	_proxy_draw = on
	if on:
		_saved_interpolation = body.physics_interpolation_mode
		body.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	else:
		body.physics_interpolation_mode = _saved_interpolation
		body.reset_physics_interpolation()

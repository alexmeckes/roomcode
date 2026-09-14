class_name NetPlayer
extends NetEntity
## Client-authoritative player replication. The owning client sends pose, look and velocity each
## tick; the host relays the latest to everyone; remote peers interpolate. The body is expected to
## be a CharacterBody3D with a Head child (pitch) and a hand somewhere below it.

@export var head_path: NodePath = ^"Head"
@export var hand_path: NodePath = ^"Head/Camera/Hand"

var head: Node3D
var _latest := {}   # last state received from the owner (host relays this)
var _flags := 0

func kind() -> int:
	return NetSchema.Kind.PLAYER

func _ready() -> void:
	super()
	head = body.get_node_or_null(head_path) as Node3D

func hand() -> Node3D:
	return body.get_node_or_null(hand_path) as Node3D

func send_priority(_to_peer: int) -> float:
	return 4.0

func should_send_from_client() -> bool:
	return is_local_authority()

func should_send_from_host() -> bool:
	# The host relays remote players from their latest upload, and its own player from its body.
	return is_local_authority() or not _latest.is_empty()

func set_flag(bit: int, on: bool) -> void:
	_flags = (_flags | (1 << bit)) if on else (_flags & ~(1 << bit))

func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	if is_local_authority():
		var vel: Vector3 = body.velocity if body is CharacterBody3D else Vector3.ZERO
		var pitch: float = head.rotation.x if head else 0.0
		w.put_pos(body.global_position)
		w.put_s16(int(wrapf(body.rotation.y, -PI, PI) * 10000.0))
		w.put_s16(int(clampf(pitch, -PI / 2, PI / 2) * 10000.0))
		w.put_vel(vel)
		w.put_u8(_flags)
	else:
		w.put_pos(_latest["pos"])
		w.put_s16(int(_latest["yaw"] * 10000.0))
		w.put_s16(int(_latest["pitch"] * 10000.0))
		w.put_vel(_latest["vel"])
		w.put_u8(_latest["flags"])

func read_snapshot(from: int, tick: int, r: NetPacketReader) -> void:
	if is_local_authority():
		return
	if session.is_host and from != owner_peer:
		return
	var pos := r.get_pos()
	var yaw := r.get_s16() / 10000.0
	var pitch := r.get_s16() / 10000.0
	var vel := r.get_vel()
	var flags := r.get_u8()
	if tick <= last_snapshot_tick:
		return
	last_snapshot_tick = tick
	_latest = {"pos": pos, "yaw": yaw, "pitch": pitch, "vel": vel, "flags": flags}
	# Rotation packs yaw in the quaternion and pitch in the (unused) angular field's x.
	buffer.push(float(tick), pos, Quaternion(Vector3.UP, yaw), vel, Vector3(pitch, 0, 0))

@export var push_impulse := 0.6   ## impulse per physics frame applied to live rigid bodies we walk into

## Apply a push to any unfrozen RigidBody3D the character slid against this frame. Live bodies are
## the host's simulation, or a prop this peer currently has authority over.
static func push_props(cb: CharacterBody3D, impulse: float) -> void:
	for i in cb.get_slide_collision_count():
		var c := cb.get_slide_collision(i)
		var rb := c.get_collider() as RigidBody3D
		if rb and not rb.freeze:
			var n := c.get_normal()
			n.y = minf(n.y, 0.0)  # push sideways/down, never lift
			rb.apply_impulse(-n * impulse, c.get_position() - rb.global_position)

func _physics_process(delta: float) -> void:
	if is_local_authority() or session == null or not session.active:
		return
	var s := buffer.sample(buffer.stream_tick() - NetSchema.interpolation_delay_ticks(), session.time.tick_dt)
	if s.is_empty():
		return
	var target: Vector3 = s["pos"]
	if session.is_host and body is CharacterBody3D:
		# On the host, walk the remote copy toward its reported position so it collides with and
		# pushes simulating props. If something blocks it, snap: the client's position is authoritative.
		var cb := body as CharacterBody3D
		cb.velocity = (target - cb.global_position) / maxf(delta, 0.0001)
		cb.move_and_slide()
		push_props(cb, push_impulse)
		if cb.global_position.distance_to(target) > 0.5:
			cb.global_position = target
	else:
		body.global_position = target
	body.rotation.y = (s["rot"] as Quaternion).get_euler().y
	if head:
		head.rotation.x = (s["ang"] as Vector3).x

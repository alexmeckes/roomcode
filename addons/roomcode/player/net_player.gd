class_name NetPlayer
extends NetEntity
## Client-authoritative player replication. The owning client sends pose, look and velocity each
## tick; the host relays the latest to everyone; remote peers interpolate. The body is expected to
## be a CharacterBody3D with a Head child (pitch) and a hand somewhere below it.
## Other clients place a remote player every rendered frame with its physics interpolation off (see
## NetEntity.is_drawn_as_proxy). The host walks its copy of a remote player with move_and_slide in
## _physics_process instead, so it collides with and pushes simulating props.

@export var head_path: NodePath = ^"Head"
@export var hand_path: NodePath = ^"Head/Camera/Hand"
@export var respawn_on_fall := true   ## owner: leaving roomcode/world_bound teleports back to the spawn point

signal alive_changed(alive: bool)   ## every peer
signal died()                       ## every peer (owner: after kill())
signal respawned()                  ## every peer
signal fell_out_of_world()          ## owner only, before the teleport

const FLAG_DEAD := 7   ## bit in the flags byte; bits 0..6 are the game's

var head: Node3D
var anim: NetAnimation
var alive := true
var spawn_position := Vector3.ZERO   ## where the body was when it entered the tree
var _latest := {}   # last state received from the owner (host relays this)
var _flags := 0
var _fall_cooldown := 0.0

## NetSchema.Kind.PLAYER.
func kind() -> int:
	return NetSchema.Kind.PLAYER

func _ready() -> void:
	super()
	process_priority = -21   # place remote players before anything that reads them (props in their hands)
	head = body.get_node_or_null(head_path) as Node3D
	if head == null:
		push_warning("roomcode: NetPlayer on %s has no head at %s; pitch will not replicate (set head_path)" % [body.name, head_path])
	if body.get_node_or_null(hand_path) == null:
		push_warning("roomcode: NetPlayer on %s has no hand at %s; held props cannot attach (set hand_path)" % [body.name, hand_path])
	if not (body is CharacterBody3D):
		push_warning("roomcode: NetPlayer expects a CharacterBody3D parent; %s is a %s" % [body.name, body.get_class()])
	spawn_position = body.global_position
	for c in body.get_children():
		if c is NetAnimation:
			anim = c
			anim.remote = not is_local_authority()

## The node props attach to while held (hand_path).
func hand() -> Node3D:
	return body.get_node_or_null(hand_path) as Node3D

## Players always rank high under the byte cap.
func send_priority(_to_peer: int) -> float:
	return 4.0

## The owner uploads every tick.
func should_send_from_client() -> bool:
	return is_local_authority()

## The host relays every remote player and streams its own.
func should_send_from_host() -> bool:
	# The host relays remote players from their latest upload, and its own player from its body.
	return is_local_authority() or not _latest.is_empty()

## Game flags streamed every tick (bits 0..6; bit 7 is the dead flag).
func set_flag(bit: int, on: bool) -> void:
	_flags = (_flags | (1 << bit)) if on else (_flags & ~(1 << bit))

## Read a streamed flag (remote copies: as last received).
func get_flag(bit: int) -> bool:
	return (_flags & (1 << bit)) != 0

## Owner: mark dead. Streams in the flags byte, so late joiners see it too.
func kill() -> void:
	if not is_local_authority() or not alive:
		return
	_set_alive(false)

## Owner: back to life at a position (default: the spawn point).
func respawn(at: Vector3 = spawn_position) -> void:
	if not is_local_authority():
		return
	body.global_position = at
	if body is CharacterBody3D:
		(body as CharacterBody3D).velocity = Vector3.ZERO
	if not alive:
		_set_alive(true)

func _set_alive(a: bool) -> void:
	alive = a
	set_flag(FLAG_DEAD, not a)
	alive_changed.emit(a)
	if a:
		respawned.emit()
	else:
		died.emit()

## Owner: one-shot animation for everyone (see NetAnimation.trigger).
func send_anim_trigger(name: String) -> void:
	if session == null or not session.active:
		return
	var w := NetPacketWriter.new()
	w.put_string(name)
	if session.is_host:
		session.broadcast_entity_event(self, NetSchema.Packet.ANIM_TRIGGER, w.bytes())
	else:
		session.send_entity_event(self, NetSchema.Packet.ANIM_TRIGGER, w.bytes(), 1)

## ANIM_TRIGGER relay and apply.
func handle_event(type: int, from: int, r: NetPacketReader) -> void:
	if type != NetSchema.Packet.ANIM_TRIGGER:
		return
	if session.is_host and from != owner_peer:
		return
	if not session.is_host and from != 1:
		return
	var name := r.get_string()
	if session.is_host:
		var w := NetPacketWriter.new()
		w.put_string(name)
		session.broadcast_entity_event(self, NetSchema.Packet.ANIM_TRIGGER, w.bytes(), from)
	if anim and not is_local_authority():
		anim._apply_trigger(name)

static func _out_of_bounds(p: Vector3) -> bool:
	var b := NetSchema.world_bound()
	return p.y < -b or absf(p.x) > b or absf(p.z) > b

## [pos 6][yaw s16][pitch s16][vel 6][flags u8][animation bytes...].
func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	if is_local_authority():
		var vel: Vector3 = body.velocity if body is CharacterBody3D else Vector3.ZERO
		var pitch: float = head.rotation.x if head else 0.0
		w.put_pos(body.global_position)
		w.put_s16(int(wrapf(body.rotation.y, -PI, PI) * 10000.0))
		w.put_s16(int(clampf(pitch, -PI / 2, PI / 2) * 10000.0))
		w.put_vel(vel)
		w.put_u8(_flags)
		if anim:
			anim.write(w)
	else:
		w.put_pos(_latest["pos"])
		w.put_s16(int(_latest["yaw"] * 10000.0))
		w.put_s16(int(_latest["pitch"] * 10000.0))
		w.put_vel(_latest["vel"])
		w.put_u8(_latest["flags"])
		if anim:
			w.put_bytes_raw(_latest.get("anim", PackedByteArray()))

## Remote copies buffer the pose; the host also keeps the raw bytes to relay.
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
	if anim:
		var start := r.position()
		anim.read(r)
		var end := r.position()
		r.seek(start)
		_latest["anim"] = r.get_bytes_raw(end - start)
	_flags = flags
	var a := (flags & (1 << FLAG_DEAD)) == 0
	if a != alive:
		_set_alive(a)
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

## Owner: fall-out check. Host: walk remote players (see the class doc).
func _physics_process(delta: float) -> void:
	if session == null or not session.active:
		return
	if is_local_authority():
		_fall_cooldown = maxf(_fall_cooldown - delta, 0.0)
		if _fall_cooldown <= 0.0 and _out_of_bounds(body.global_position):
			_fall_cooldown = 1.0
			fell_out_of_world.emit()
			if respawn_on_fall:
				respawn(spawn_position)
		return
	if not session.is_host:
		return   # other clients place remote players in _process
	var s := buffer.sample(buffer.stream_tick() - NetSchema.interpolation_delay_ticks(), session.time.tick_dt)
	if s.is_empty():
		return
	var target: Vector3 = s["pos"]
	if body is CharacterBody3D:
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

## Other clients: every rendered frame, the remote player's pose at this frame's render tick.
func _process(_delta: float) -> void:
	var proxy := session != null and session.active and not session.is_host and not is_local_authority()
	_set_proxy_draw(proxy)
	if not proxy:
		return
	var s := buffer.sample(buffer.stream_tick() - NetSchema.interpolation_delay_ticks(), session.time.tick_dt)
	if s.is_empty():
		return
	body.global_position = s["pos"]
	body.rotation.y = (s["rot"] as Quaternion).get_euler().y
	if head:
		head.rotation.x = (s["ang"] as Vector3).x

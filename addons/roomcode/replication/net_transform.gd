class_name NetTransform
extends NetEntity
## Host-authoritative transform replication for any Node3D (doors, platforms, vehicles).
## The host sends position and rotation each tick when moved; peers interpolate, placing the node
## every rendered frame with its physics interpolation off (see NetEntity.is_drawn_as_proxy).

@export var send_when_still := false
@export var interpolation_delay_ticks := -1   ## -1 = the session's render tick (roomcode/interpolation); >= 0 pins this fixed delay

var _last_sent_pos := Vector3.INF
var _last_sent_rot := Quaternion.IDENTITY
var _last_pos := Vector3.ZERO
var _vel := Vector3.ZERO

## NetSchema.Kind.TRANSFORM.
func kind() -> int:
	return NetSchema.Kind.TRANSFORM

## Streams whenever the transform moved since the last tick.
func should_send_from_host() -> bool:
	if body == null:
		return false
	if send_when_still:
		return true
	var moved := body.global_position.distance_squared_to(_last_sent_pos) > 0.000025
	var turned := body.global_basis.get_rotation_quaternion().angle_to(_last_sent_rot) > 0.001
	return moved or turned

## [pos 6][quat 7].
func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	_last_sent_pos = body.global_position
	_last_sent_rot = body.global_basis.get_rotation_quaternion()
	w.put_pos(_last_sent_pos)
	w.put_quat(_last_sent_rot)
	w.put_vel(_vel)

func _ready() -> void:
	super()
	process_priority = -20   # place the proxy before game code reads it this frame

## A pinned interpolation_delay_ticks behind the buffer's arrival clock, else NetEntity's.
func render_tick() -> float:
	if interpolation_delay_ticks >= 0:
		return buffer.stream_tick() - float(interpolation_delay_ticks)
	return super()

## Buffer the pose; _process places it.
func read_snapshot(_from: int, tick: int, r: NetPacketReader) -> void:
	var pos := r.get_pos()
	var rot := r.get_quat()
	var vel := r.get_vel()
	buffer.push(float(tick), pos, rot, vel)
	last_snapshot_tick = tick

## Host: the velocity sent with the pose.
func _physics_process(delta: float) -> void:
	if body == null or session == null or not session.active or not session.is_host:
		return
	_vel = (body.global_position - _last_pos) / maxf(delta, 0.0001)
	_last_pos = body.global_position

## Peers: every rendered frame, the pose at this frame's render tick.
func _process(_delta: float) -> void:
	var proxy := body != null and session != null and session.active and not session.is_host
	_set_proxy_draw(proxy)
	if not proxy:
		return
	var s := sample_drawn()
	if s.is_empty():
		return
	body.global_position = s["pos"]
	body.global_basis = Basis(s["rot"])

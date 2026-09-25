class_name NetTransform
extends NetEntity
## Host-authoritative transform replication for any Node3D (doors, platforms, vehicles).
## The host sends position and rotation each tick when moved; peers interpolate, placing the node
## every rendered frame with its physics interpolation off (see NetEntity.is_drawn_as_proxy).
## Entry: [pos 6][quat 7][vel 6], 19 bytes; with `plane` [pos 4][angle 2][vel 4], 10 bytes: the node
## stays at the depth along the plane's normal and turns only about the normal from the rotation it
## had in _ready (see NetPlane), on every peer.

@export var send_when_still := false
@export var interpolation_delay_ticks := -1   ## -1 = the session's render tick (roomcode/interpolation); >= 0 pins this fixed delay
## NetPlane.XY, XZ or YZ: the node moves only in that plane; send 2D state (10 bytes instead of 19).
@export_enum("None", "XY (side view)", "XZ (top down)", "YZ") var plane: int = NetPlane.NONE

var _last_sent_pos := Vector3.INF
var _last_sent_rot := Quaternion.IDENTITY
var _last_pos := Vector3.ZERO
var _vel := Vector3.ZERO
var _depth := 0.0
var _base := Quaternion.IDENTITY
var _base_inv := Quaternion.IDENTITY
var _wide := false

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

## [pos 6][quat 7][vel 6], or in a plane [pos 4][angle 2][vel 4].
func write_snapshot(w: NetPacketWriter, _tick: int) -> void:
	_last_sent_pos = body.global_position
	_last_sent_rot = body.global_basis.get_rotation_quaternion()
	if plane != NetPlane.NONE:
		w.put_pos2(NetPlane.to_2d(plane, _last_sent_pos), _wide)
		w.put_angle(NetPlane.twist(plane, _last_sent_rot * _base_inv))
		w.put_vel2(NetPlane.to_2d(plane, _vel))
		return
	w.put_pos(_last_sent_pos)
	w.put_quat(_last_sent_rot)
	w.put_vel(_vel)

func _ready() -> void:
	super()
	process_priority = -20   # place the proxy before game code reads it this frame
	if body and plane != NetPlane.NONE:
		_depth = NetPlane.depth(plane, body.global_position)
		_base = body.global_basis.get_rotation_quaternion()
		_base_inv = _base.inverse()
		_wide = NetSchema.wide_positions()

## A pinned interpolation_delay_ticks behind the buffer's arrival clock, else NetEntity's.
func render_tick() -> float:
	if interpolation_delay_ticks >= 0:
		return buffer.stream_tick() - float(interpolation_delay_ticks)
	return super()

## Buffer the pose; _process places it.
func read_snapshot(_from: int, tick: int, r: NetPacketReader) -> void:
	var pos: Vector3
	var rot: Quaternion
	var vel: Vector3
	if plane != NetPlane.NONE:
		pos = NetPlane.from_2d(plane, r.get_pos2(_wide), _depth)
		rot = NetPlane.rotation(plane, r.get_angle()) * _base
		vel = NetPlane.from_2d(plane, r.get_vel2(), 0.0)
	else:
		pos = r.get_pos()
		rot = r.get_quat()
		vel = r.get_vel()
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

class_name NetTransform
extends NetEntity
## Host-authoritative transform replication for any Node3D (doors, platforms, vehicles).
## The host sends position and rotation each tick when moved; peers interpolate, placing the node
## every rendered frame with its physics interpolation off (see NetEntity.is_drawn_as_proxy). A pose
## the snapshot byte cap deferred for a peer keeps coming until that peer has one
## (NetEntity.snapshot_deferred), so a node that stops right after is not left short of where it stopped.
## Entry: [pos 6][quat 7][vel 6], 19 bytes; with `plane` [pos 4][angle 2][vel 4], 10 bytes: the node
## stays at the depth along the plane's normal (snapped to the cm grid in _ready; a spawned node's
## comes from the SPAWN position, int24 cm per axis in a wide world) and turns only about the normal
## from the rotation it had in _ready (see NetPlane), on every peer.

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
var _owed := {}              # peers the byte cap kept the latest pose from
var _was_owed := {}          # _owed before this tick's entry
var _news := false           # this tick's entry is a new pose
var _owed_only := false      # this tick's entry goes out only because peers are owed it
var _written_tick := -1      # the tick write_snapshot last ran for

## NetSchema.Kind.TRANSFORM.
func kind() -> int:
	return NetSchema.Kind.TRANSFORM

## Streams whenever the transform moved since the last tick, and until every peer the byte cap
## deferred its last pose for has it.
func should_send_from_host() -> bool:
	_owed_only = false
	if body == null:
		return false
	if send_when_still or _moved():
		return true
	_owed_only = not _owed.is_empty()
	return _owed_only

## An entry that goes out only because the cap kept it from other peers ranks 0 for a peer that has
## it: spare room only.
func send_priority(to_peer: int) -> float:
	if _owed_only and not _was_owed.has(to_peer):
		return 0.0
	return super(to_peer)

## [pos 6][quat 7][vel 6], or in a plane [pos 4][angle 2][vel 4].
func write_snapshot(w: NetPacketWriter, tick: int) -> void:
	if tick != _written_tick:
		# Every peer gets this entry but those the cap defers it for (snapshot_deferred).
		_written_tick = tick
		_news = _moved()
		_was_owed = _owed
		_owed = {}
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
		# The depth never travels. Every peer starts from the same position (the scene's, or the SPAWN
		# position, which the host uses too) and snaps it to the wire's cm grid, so they hold one depth.
		var p := body.global_position
		_depth = NetSchema.snap_cm(NetPlane.depth(plane, p))
		body.global_position = p + NetPlane.normal(plane) * (_depth - NetPlane.depth(plane, p))
		_base = body.global_basis.get_rotation_quaternion()
		_base_inv = _base.inverse()
		_wide = NetSchema.wide_positions()

## The byte cap deferred this tick's entry for `peer`: keep sending, still or not, until it has one.
## A resend (the entry repeated for another peer) is owed only to a peer owed already.
func snapshot_deferred(peer: int, _tick: int) -> void:
	if _news or _was_owed.has(peer):
		_owed[peer] = true

## A peer that left is not waited for.
func on_peer_left(peer: int) -> void:
	_owed.erase(peer)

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

func _moved() -> bool:
	return body.global_position.distance_squared_to(_last_sent_pos) > 0.000025 \
		or body.global_basis.get_rotation_quaternion().angle_to(_last_sent_rot) > 0.001

class_name NetPacketWriter
extends RefCounted
## Little-endian binary writer with the roomcode quantized types.

var _buf := StreamPeerBuffer.new()

func _init() -> void:
	_buf.big_endian = false

## Start a new packet.
func clear() -> void:
	_buf.clear()

## Bytes written so far.
func size() -> int:
	return _buf.get_size()

## The packet.
func bytes() -> PackedByteArray:
	return _buf.data_array

## Unsigned 8-bit.
func put_u8(v: int) -> void:
	_buf.put_u8(v)

## Unsigned 16-bit little-endian.
func put_u16(v: int) -> void:
	_buf.put_u16(v)

## Signed 16-bit (clamped).
func put_s16(v: int) -> void:
	_buf.put_16(v)

## Unsigned 32-bit.
func put_u32(v: int) -> void:
	_buf.put_u32(v)

## 32-bit float.
func put_f32(v: float) -> void:
	_buf.put_float(v)

func put_string(s: String) -> void:
	var b := s.to_utf8_buffer()
	_buf.put_u16(b.size())
	_buf.put_data(b)

func put_bytes(b: PackedByteArray) -> void:
	_buf.put_u16(b.size())
	_buf.put_data(b)

## Appends raw bytes with no length prefix.
func put_bytes_raw(b: PackedByteArray) -> void:
	if b.size() > 0:
		_buf.put_data(b)

static func _q(v: float, scale: float) -> int:
	return int(clampf(roundf(v * scale), NetSchema.S16_MIN, NetSchema.S16_MAX))

## 6 bytes. Centimetre precision inside +-327 m, or 9 bytes with `wide` (int24, +-83 km; the SPAWN
## position when NetSchema.wide_positions()).
func put_pos(p: Vector3, wide: bool = false) -> void:
	if wide:
		put_s24(int(roundf(p.x * NetSchema.POS_SCALE)))
		put_s24(int(roundf(p.y * NetSchema.POS_SCALE)))
		put_s24(int(roundf(p.z * NetSchema.POS_SCALE)))
		return
	_buf.put_16(_q(p.x, NetSchema.POS_SCALE))
	_buf.put_16(_q(p.y, NetSchema.POS_SCALE))
	_buf.put_16(_q(p.z, NetSchema.POS_SCALE))

## 7 bytes. Smallest-three: index of the largest component, then the other three scaled so the largest is positive.
func put_quat(q: Quaternion) -> void:
	q = q.normalized()
	var comps := [q.x, q.y, q.z, q.w]
	var idx := 0
	var m := absf(q.x)
	if absf(q.y) > m:
		idx = 1; m = absf(q.y)
	if absf(q.z) > m:
		idx = 2; m = absf(q.z)
	if absf(q.w) > m:
		idx = 3
	var s := 1.0 if comps[idx] >= 0.0 else -1.0
	_buf.put_u8(idx)
	for c in 4:
		if c != idx:
			_buf.put_16(_q(comps[c] * s, NetSchema.QUAT_SCALE))

## 6 bytes. mm/s precision, clamped to +-32.7 m/s.
func put_vel(v: Vector3) -> void:
	_buf.put_16(_q(v.x, NetSchema.VEL_SCALE))
	_buf.put_16(_q(v.y, NetSchema.VEL_SCALE))
	_buf.put_16(_q(v.z, NetSchema.VEL_SCALE))

## 6 bytes. 0.01 rad/s precision.
func put_angvel(v: Vector3) -> void:
	_buf.put_16(_q(v.x, NetSchema.ANGVEL_SCALE))
	_buf.put_16(_q(v.y, NetSchema.ANGVEL_SCALE))
	_buf.put_16(_q(v.z, NetSchema.ANGVEL_SCALE))

## Full rigid state: 25 bytes.
func put_body_state(pos: Vector3, rot: Quaternion, lin: Vector3, ang: Vector3) -> void:
	put_pos(pos)
	put_quat(rot)
	put_vel(lin)
	put_angvel(ang)

## Signed 24-bit little-endian (clamped).
func put_s24(v: int) -> void:
	var c := clampi(v, int(NetSchema.S24_MIN), int(NetSchema.S24_MAX)) & 0xFFFFFF
	_buf.put_u8(c & 0xFF)
	_buf.put_u16(c >> 8)

## A position in a plane (NetPlane.to_2d): 4 bytes, int16 centimetres per axis (+-327 m), or 6 with
## `wide` (int24, +-83 km; NetSchema.wide_positions()).
func put_pos2(p: Vector2, wide: bool = false) -> void:
	if wide:
		put_s24(int(roundf(p.x * NetSchema.POS_SCALE)))
		put_s24(int(roundf(p.y * NetSchema.POS_SCALE)))
	else:
		_buf.put_16(_q(p.x, NetSchema.POS_SCALE))
		_buf.put_16(_q(p.y, NetSchema.POS_SCALE))

## One angle (radians, any value; wrapped to a turn): 2 bytes, 0.0055 degree steps.
func put_angle(a: float) -> void:
	_buf.put_u16(int(roundf(wrapf(a, -PI, PI) * NetSchema.ANGLE_SCALE)) & 0xFFFF)

## A velocity in a plane: 4 bytes, mm/s, clamped to +-32.7 m/s like put_vel.
func put_vel2(v: Vector2) -> void:
	_buf.put_16(_q(v.x, NetSchema.VEL_SCALE))
	_buf.put_16(_q(v.y, NetSchema.VEL_SCALE))

## An angular velocity about one axis: 2 bytes, 0.01 rad/s like put_angvel.
func put_angvel1(w: float) -> void:
	_buf.put_16(_q(w, NetSchema.ANGVEL_SCALE))

## Rigid state of a body locked to a plane (NetBody with `plane` and `compact`): position, the angle
## about the plane's normal, linear velocity in the plane and angular velocity about the normal.
## 12 bytes (14 with `wide`), against put_body_state's 25.
func put_body_state_2d(pos: Vector2, angle: float, lin: Vector2, ang: float, wide: bool = false) -> void:
	put_pos2(pos, wide)
	put_angle(angle)
	put_vel2(lin)
	put_angvel1(ang)

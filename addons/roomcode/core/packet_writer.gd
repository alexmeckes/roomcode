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

## 6 bytes. Centimetre precision inside +-327 m.
func put_pos(p: Vector3) -> void:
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

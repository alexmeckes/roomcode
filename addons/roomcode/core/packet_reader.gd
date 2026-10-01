class_name NetPacketReader
extends RefCounted
## Little-endian binary reader matching NetPacketWriter.

var _buf := StreamPeerBuffer.new()

func _init(data: PackedByteArray = PackedByteArray()) -> void:
	_buf.big_endian = false
	_buf.data_array = data

## Start reading a new buffer.
func reset(data: PackedByteArray) -> void:
	_buf.data_array = data
	_buf.seek(0)

## Bytes left to read.
func remaining() -> int:
	return _buf.get_size() - _buf.get_position()

## Read cursor.
func position() -> int:
	return _buf.get_position()

## Move the read cursor.
func seek(pos: int) -> void:
	_buf.seek(mini(pos, _buf.get_size()))

## Unsigned 8-bit.
func get_u8() -> int:
	return _buf.get_u8()

## Unsigned 16-bit little-endian.
func get_u16() -> int:
	return _buf.get_u16()

## Signed 16-bit.
func get_s16() -> int:
	return _buf.get_16()

## Unsigned 32-bit.
func get_u32() -> int:
	return _buf.get_u32()

## 32-bit float.
func get_f32() -> float:
	return _buf.get_float()

## UTF-8 string with a u16 length prefix.
func get_string() -> String:
	var n := _buf.get_u16()
	var r := _buf.get_data(n)
	return (r[1] as PackedByteArray).get_string_from_utf8()

## Byte array with a u16 length prefix.
func get_bytes() -> PackedByteArray:
	var n := _buf.get_u16()
	var r := _buf.get_data(n)
	return r[1]

## Raw bytes with no length prefix.
func get_bytes_raw(n: int) -> PackedByteArray:
	var r := _buf.get_data(n)
	return r[1]

## Position quantized to cm (put_pos): 6 bytes, or 9 with `wide`.
func get_pos(wide: bool = false) -> Vector3:
	if wide:
		var x := get_s24()
		var y := get_s24()
		return Vector3(x, y, get_s24()) / NetSchema.POS_SCALE
	return Vector3(_buf.get_16(), _buf.get_16(), _buf.get_16()) / NetSchema.POS_SCALE

## Smallest-three quaternion (7 bytes).
func get_quat() -> Quaternion:
	var idx := _buf.get_u8()
	var a := _buf.get_16() / NetSchema.QUAT_SCALE
	var b := _buf.get_16() / NetSchema.QUAT_SCALE
	var c := _buf.get_16() / NetSchema.QUAT_SCALE
	var d := sqrt(maxf(0.0, 1.0 - a * a - b * b - c * c))
	match idx:
		0: return Quaternion(d, a, b, c).normalized()
		1: return Quaternion(a, d, b, c).normalized()
		2: return Quaternion(a, b, d, c).normalized()
		_: return Quaternion(a, b, c, d).normalized()

## Velocity in mm/s (6 bytes).
func get_vel() -> Vector3:
	return Vector3(_buf.get_16(), _buf.get_16(), _buf.get_16()) / NetSchema.VEL_SCALE

## Angular velocity (6 bytes).
func get_angvel() -> Vector3:
	return Vector3(_buf.get_16(), _buf.get_16(), _buf.get_16()) / NetSchema.ANGVEL_SCALE

## Returns [pos, rot, lin, ang].
func get_body_state() -> Array:
	return [get_pos(), get_quat(), get_vel(), get_angvel()]

## Signed 24-bit little-endian.
func get_s24() -> int:
	var lo := _buf.get_u8()
	var v := lo | (_buf.get_u16() << 8)
	return v - 0x1000000 if v >= 0x800000 else v

## Position in a plane (put_pos2): 4 bytes, or 6 with `wide`.
func get_pos2(wide: bool = false) -> Vector2:
	if wide:
		var x := get_s24()
		return Vector2(x, get_s24()) / NetSchema.POS_SCALE
	var a := _buf.get_16()
	return Vector2(a, _buf.get_16()) / NetSchema.POS_SCALE

## One angle in [-PI, PI) (put_angle).
func get_angle() -> float:
	var v := _buf.get_u16()
	return float(v - 65536 if v >= 32768 else v) / NetSchema.ANGLE_SCALE

## Velocity in a plane (put_vel2).
func get_vel2() -> Vector2:
	var a := _buf.get_16()
	return Vector2(a, _buf.get_16()) / NetSchema.VEL_SCALE

## Angular velocity about one axis (put_angvel1).
func get_angvel1() -> float:
	return _buf.get_16() / NetSchema.ANGVEL_SCALE

## [Vector2 pos, float angle, Vector2 lin, float ang] (put_body_state_2d).
func get_body_state_2d(wide: bool = false) -> Array:
	var p := get_pos2(wide)
	var a := get_angle()
	var l := get_vel2()
	return [p, a, l, get_angvel1()]

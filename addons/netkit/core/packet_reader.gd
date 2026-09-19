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

## Position quantized to cm (6 bytes).
func get_pos() -> Vector3:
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

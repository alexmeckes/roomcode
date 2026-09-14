extends SceneTree
# Headless benchmark of a GDScript netcode hot path for N physics props.
# Run: godot --headless -s bench.gd

const N := 200
const ITERS := 200
const POS_SCALE := 100.0    # cm precision, +-327 m range in int16
const VEL_SCALE := 1000.0   # mm/s precision, +-32 m/s
const AVEL_SCALE := 100.0   # 0.01 rad/s precision
const QUAT_SCALE := 32767.0

var props: Array = []          # [{pos, rot, lv, av}]
var last_q: Array = []         # last quantized PackedInt32Array per prop
var encoded: PackedByteArray
var rng := RandomNumberGenerator.new()

func _initialize() -> void:
	rng.seed = 12345
	_setup()
	print("Godot %s | N=%d props | iters=%d" % [Engine.get_version_info().string, N, ITERS])
	print("--------------------------------------------------------------")
	_bench_var_to_bytes()
	_bench_quantized_encode()
	_bench_quantized_encode_changed_only(0.2)
	_bench_quantized_encode_changed_only(0.05)
	_bench_decode()
	_bench_interpolate()

var _did_nodes := false
func _process(_delta: float) -> bool:
	if _did_nodes:
		return true
	_did_nodes = true
	_bench_rigidbody_read_apply()
	return true

func _rand_quat() -> Quaternion:
	return Quaternion.from_euler(Vector3(rng.randf_range(-PI, PI), rng.randf_range(-PI, PI), rng.randf_range(-PI, PI)))

func _setup() -> void:
	for i in N:
		props.append({
			"pos": Vector3(rng.randf_range(-100, 100), rng.randf_range(0, 50), rng.randf_range(-100, 100)),
			"rot": _rand_quat(),
			"lv": Vector3(rng.randf_range(-10, 10), rng.randf_range(-10, 10), rng.randf_range(-10, 10)),
			"av": Vector3(rng.randf_range(-5, 5), rng.randf_range(-5, 5), rng.randf_range(-5, 5)),
		})
		last_q.append(PackedInt32Array())

func _report(name: String, total_usec: int, bytes: int, per: String = "tick") -> void:
	var avg_ms := (total_usec / float(ITERS)) / 1000.0
	print("%-44s %8.3f ms/%s   %7d bytes/%s" % [name, avg_ms, per, bytes, per])

# ---------- 1. naive var_to_bytes ----------
func _bench_var_to_bytes() -> void:
	var t0 := Time.get_ticks_usec()
	var size := 0
	for it in ITERS:
		var arr := []
		for i in N:
			var p: Dictionary = props[i]
			arr.append([i, p.pos, p.rot, p.lv, p.av])
		var b := var_to_bytes(arr)
		size = b.size()
	_report("var_to_bytes (naive, full state)", Time.get_ticks_usec() - t0, size)

# ---------- 2. quantized encode via StreamPeerBuffer ----------
func _quantize(p: Dictionary, out: PackedInt32Array) -> void:
	# 16 ints: pos3, quat idx, quat3, lv3, av3  (+ padding unused)
	out.resize(13)
	var pos: Vector3 = p.pos
	out[0] = int(clampf(pos.x * POS_SCALE, -32768.0, 32767.0))
	out[1] = int(clampf(pos.y * POS_SCALE, -32768.0, 32767.0))
	out[2] = int(clampf(pos.z * POS_SCALE, -32768.0, 32767.0))
	var q: Quaternion = p.rot
	var comps := [q.x, q.y, q.z, q.w]
	var idx := 0
	var m := absf(q.x)
	if absf(q.y) > m: idx = 1; m = absf(q.y)
	if absf(q.z) > m: idx = 2; m = absf(q.z)
	if absf(q.w) > m: idx = 3
	var s := 1.0 if comps[idx] >= 0.0 else -1.0
	out[3] = idx
	var k := 4
	for c in 4:
		if c != idx:
			out[k] = int(clampf(comps[c] * s * QUAT_SCALE, -32768.0, 32767.0))
			k += 1
	var lv: Vector3 = p.lv
	out[7] = int(clampf(lv.x * VEL_SCALE, -32768.0, 32767.0))
	out[8] = int(clampf(lv.y * VEL_SCALE, -32768.0, 32767.0))
	out[9] = int(clampf(lv.z * VEL_SCALE, -32768.0, 32767.0))
	var av: Vector3 = p.av
	out[10] = int(clampf(av.x * AVEL_SCALE, -32768.0, 32767.0))
	out[11] = int(clampf(av.y * AVEL_SCALE, -32768.0, 32767.0))
	out[12] = int(clampf(av.z * AVEL_SCALE, -32768.0, 32767.0))

func _write_prop(spb: StreamPeerBuffer, id: int, q: PackedInt32Array) -> void:
	spb.put_u16(id)
	spb.put_16(q[0]); spb.put_16(q[1]); spb.put_16(q[2])
	spb.put_u8(q[3])
	spb.put_16(q[4]); spb.put_16(q[5]); spb.put_16(q[6])
	spb.put_16(q[7]); spb.put_16(q[8]); spb.put_16(q[9])
	spb.put_16(q[10]); spb.put_16(q[11]); spb.put_16(q[12])

func _bench_quantized_encode() -> void:
	var spb := StreamPeerBuffer.new()
	var q := PackedInt32Array()
	var t0 := Time.get_ticks_usec()
	var size := 0
	for it in ITERS:
		spb.clear()
		for i in N:
			_quantize(props[i], q)
			_write_prop(spb, i, q)
		size = spb.get_size()
		encoded = spb.data_array
	_report("quantized encode (all props, 27 B each)", Time.get_ticks_usec() - t0, size)

func _bench_quantized_encode_changed_only(moving_fraction: float) -> void:
	# reset last_q
	for i in N:
		last_q[i] = PackedInt32Array()
	var spb := StreamPeerBuffer.new()
	var q := PackedInt32Array()
	var moving := int(N * moving_fraction)
	var t0 := Time.get_ticks_usec()
	var size := 0
	var total_size := 0
	for it in ITERS:
		# simulate: first `moving` props drift a little each tick
		for i in moving:
			props[i].pos += Vector3(0.02, 0.0, 0.01)
		spb.clear()
		for i in N:
			_quantize(props[i], q)
			if q != last_q[i]:
				_write_prop(spb, i, q)
				last_q[i] = q.duplicate()
		size = spb.get_size()
		total_size += size
	_report("quantized encode, change-only (%d%% moving)" % int(moving_fraction * 100), Time.get_ticks_usec() - t0, int(total_size / float(ITERS)))

# ---------- 3. decode ----------
func _bench_decode() -> void:
	var spb := StreamPeerBuffer.new()
	spb.data_array = encoded
	var target: Array = []
	target.resize(N)
	var t0 := Time.get_ticks_usec()
	for it in ITERS:
		spb.seek(0)
		for i in N:
			var id := spb.get_u16()
			var pos := Vector3(spb.get_16(), spb.get_16(), spb.get_16()) / POS_SCALE
			var idx := spb.get_u8()
			var a := spb.get_16() / QUAT_SCALE
			var b := spb.get_16() / QUAT_SCALE
			var c := spb.get_16() / QUAT_SCALE
			var d := sqrt(maxf(0.0, 1.0 - a * a - b * b - c * c))
			var qv: Quaternion
			match idx:
				0: qv = Quaternion(d, a, b, c)
				1: qv = Quaternion(a, d, b, c)
				2: qv = Quaternion(a, b, d, c)
				_: qv = Quaternion(a, b, c, d)
			var lv := Vector3(spb.get_16(), spb.get_16(), spb.get_16()) / VEL_SCALE
			var av := Vector3(spb.get_16(), spb.get_16(), spb.get_16()) / AVEL_SCALE
			target[id] = [pos, qv, lv, av]
	_report("quantized decode (all props)", Time.get_ticks_usec() - t0, encoded.size())

# ---------- 4. per-frame interpolation ----------
func _bench_interpolate() -> void:
	var a_pos: PackedVector3Array = []
	var b_pos: PackedVector3Array = []
	var a_rot: Array = []
	var b_rot: Array = []
	for i in N:
		a_pos.append(props[i].pos)
		b_pos.append(props[i].pos + Vector3(1, 0, 0))
		a_rot.append(props[i].rot)
		b_rot.append(_rand_quat())
	var out_pos := PackedVector3Array()
	out_pos.resize(N)
	var out_rot: Array = []
	out_rot.resize(N)
	var t0 := Time.get_ticks_usec()
	for it in ITERS:
		var t := float(it % 20) / 20.0
		for i in N:
			out_pos[i] = a_pos[i].lerp(b_pos[i], t)
			out_rot[i] = (a_rot[i] as Quaternion).slerp(b_rot[i], t)
	_report("interpolate lerp+slerp (all props)", Time.get_ticks_usec() - t0, 0, "frame")

# ---------- 5. real RigidBody3D read + apply ----------
func _bench_rigidbody_read_apply() -> void:
	var holder := Node3D.new()
	get_root().add_child(holder)
	var bodies: Array[RigidBody3D] = []
	for i in N:
		var rb := RigidBody3D.new()
		var cs := CollisionShape3D.new()
		cs.shape = BoxShape3D.new()
		rb.add_child(cs)
		rb.position = props[i].pos
		holder.add_child(rb)
		bodies.append(rb)
	# read pass
	var t0 := Time.get_ticks_usec()
	var acc := 0.0
	for it in ITERS:
		for i in N:
			var rb := bodies[i]
			var xf := rb.global_transform
			var lv := rb.linear_velocity
			var av := rb.angular_velocity
			acc += xf.origin.x + lv.x + av.x
	_report("RigidBody3D read xf+lv+av (host side)", Time.get_ticks_usec() - t0, 0)
	# apply pass via PhysicsServer (the correct way per #108910)
	var ps := PhysicsServer3D
	t0 = Time.get_ticks_usec()
	for it in ITERS:
		for i in N:
			var rb := bodies[i]
			var rid := rb.get_rid()
			var xf := Transform3D(Basis(props[i].rot), props[i].pos)
			ps.body_set_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM, xf)
			ps.body_set_state(rid, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY, props[i].lv)
			ps.body_set_state(rid, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY, props[i].av)
	_report("PhysicsServer3D body_set_state x3 (client)", Time.get_ticks_usec() - t0, 0)
	# apply pass via frozen kinematic global_transform (interpolated visual path)
	for rb in bodies:
		rb.freeze = true
		rb.freeze_mode = RigidBody3D.FREEZE_MODE_KINEMATIC
	t0 = Time.get_ticks_usec()
	for it in ITERS:
		for i in N:
			bodies[i].global_transform = Transform3D(Basis(props[i].rot), props[i].pos)
	_report("frozen kinematic set global_transform", Time.get_ticks_usec() - t0, 0, "frame")
	if acc == 12345.678: print(acc)

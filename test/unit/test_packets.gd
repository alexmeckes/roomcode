extends NetTest

func test_primitives_roundtrip() -> void:
	var w := NetPacketWriter.new()
	w.put_u8(200); w.put_u16(60000); w.put_s16(-1234); w.put_u32(4000000000); w.put_f32(3.25)
	w.put_string("héllo ☃"); w.put_bytes(PackedByteArray([1, 2, 3]))
	var r := NetPacketReader.new(w.bytes())
	assert_eq(r.get_u8(), 200); assert_eq(r.get_u16(), 60000); assert_eq(r.get_s16(), -1234)
	assert_eq(r.get_u32(), 4000000000); assert_almost(r.get_f32(), 3.25, 0.0)
	assert_eq(r.get_string(), "héllo ☃"); assert_eq(r.get_bytes(), PackedByteArray([1, 2, 3]))
	assert_eq(r.remaining(), 0)
	done()

func test_pos_quantization() -> void:
	var w := NetPacketWriter.new()
	var p := Vector3(12.3456, -0.0049, 250.999)
	w.put_pos(p)
	assert_eq(w.size(), 6, "pos is 6 bytes")
	var r := NetPacketReader.new(w.bytes())
	assert_vec_almost(r.get_pos(), p, 0.0087, "cm precision (0.005 per axis)")
	# Clamp beyond bound.
	w.clear(); w.put_pos(Vector3(1000, 0, -1000)); r.reset(w.bytes())
	var c := r.get_pos()
	assert_almost(c.x, 327.67, 0.001); assert_almost(c.z, -327.68, 0.001)
	done()

func test_quat_smallest_three() -> void:
	var rng := RandomNumberGenerator.new(); rng.seed = 7
	var w := NetPacketWriter.new()
	var worst := 0.0
	for i in 500:
		var q := Quaternion.from_euler(Vector3(rng.randf_range(-PI, PI), rng.randf_range(-PI, PI), rng.randf_range(-PI, PI)))
		if i % 2 == 1:
			q = -q  # sign-flipped quaternions must decode to the same rotation
		w.clear(); w.put_quat(q)
		assert_eq(w.size(), 7)
		var d := NetPacketReader.new(w.bytes()).get_quat()
		var ang := q.angle_to(d)
		worst = maxf(worst, ang)
	assert_true(worst < 0.001, "worst rotation error %f rad" % worst)
	done()

func test_vel_quantization() -> void:
	var w := NetPacketWriter.new()
	w.put_vel(Vector3(1.2345, -9.8765, 32.0)); w.put_angvel(Vector3(0.123, -45.67, 300.0))
	assert_eq(w.size(), 12)
	var r := NetPacketReader.new(w.bytes())
	assert_vec_almost(r.get_vel(), Vector3(1.2345, -9.8765, 32.0), 0.001)
	assert_vec_almost(r.get_angvel(), Vector3(0.123, -45.67, 300.0), 0.01)
	w.clear(); w.put_vel(Vector3(100, 0, 0)); r.reset(w.bytes())
	assert_almost(r.get_vel().x, 32.767, 0.0001, "velocity clamps")
	done()

func test_body_state_size() -> void:
	var w := NetPacketWriter.new()
	w.put_body_state(Vector3(1, 2, 3), Quaternion.IDENTITY, Vector3.ZERO, Vector3.ZERO)
	assert_eq(w.size(), 25)
	var s := NetPacketReader.new(w.bytes()).get_body_state()
	assert_vec_almost(s[0], Vector3(1, 2, 3), 0.001)
	assert_true((s[1] as Quaternion).angle_to(Quaternion.IDENTITY) < 0.001)
	done()

func test_s24_roundtrip() -> void:
	var w := NetPacketWriter.new()
	for v in [0, 1, -1, 255, -256, 65536, -65537, 8388607, -8388608]:
		w.clear(); w.put_s24(v)
		assert_eq(w.size(), 3)
		assert_eq(NetPacketReader.new(w.bytes()).get_s24(), v, "s24 %d" % v)
	w.clear(); w.put_s24(9000000); w.put_s24(-9000000)
	var r := NetPacketReader.new(w.bytes())
	assert_eq(r.get_s24(), 8388607, "clamps high"); assert_eq(r.get_s24(), -8388608, "clamps low")
	done()

func test_angle_quantization() -> void:
	var w := NetPacketWriter.new()
	var worst := 0.0
	for i in 721:
		var a := -2.0 * PI + float(i) * PI / 180.0   # -2 pi .. 2 pi in half-degree steps... and wraps
		w.clear(); w.put_angle(a)
		assert_eq(w.size(), 2)
		var d := NetPacketReader.new(w.bytes()).get_angle()
		assert_true(d >= -PI and d < PI, "decoded angle in [-pi, pi)")
		worst = maxf(worst, absf(angle_difference(a, d)))
	assert_true(worst <= 0.5 / NetSchema.ANGLE_SCALE + 1e-6, "worst angle error %f rad" % worst)
	done()

func test_body_state_2d() -> void:
	var rng := RandomNumberGenerator.new(); rng.seed = 11
	var w := NetPacketWriter.new()
	var worst := [0.0, 0.0, 0.0, 0.0]
	for i in 500:
		var p := Vector2(rng.randf_range(-300, 300), rng.randf_range(-300, 300))
		var a := rng.randf_range(-PI, PI)
		var l := Vector2(rng.randf_range(-30, 30), rng.randf_range(-30, 30))
		var g := rng.randf_range(-300, 300)
		w.clear(); w.put_body_state_2d(p, a, l, g)
		assert_eq(w.size(), 12, "2D state is 12 bytes")
		var s := NetPacketReader.new(w.bytes()).get_body_state_2d()
		worst[0] = maxf(worst[0], (s[0] as Vector2).distance_to(p))
		worst[1] = maxf(worst[1], absf(angle_difference(a, s[1])))
		worst[2] = maxf(worst[2], (s[2] as Vector2).distance_to(l))
		worst[3] = maxf(worst[3], absf(float(s[3]) - g))
	# The 3D state's tolerances (test_pos_quantization, test_quat_smallest_three, test_vel_quantization).
	assert_true(worst[0] <= 0.0087, "position error %f m" % worst[0])
	assert_true(worst[1] < 0.001, "angle error %f rad" % worst[1])
	assert_true(worst[2] <= 0.001, "velocity error %f m/s" % worst[2])
	assert_true(worst[3] <= 0.01, "angular velocity error %f rad/s" % worst[3])
	done()

func test_body_state_2d_wide() -> void:
	var w := NetPacketWriter.new()
	var p := Vector2(12345.678, -80000.004)
	w.put_body_state_2d(p, 1.0, Vector2(1, -2), 3.0, true)
	assert_eq(w.size(), 14, "wide 2D state is 14 bytes")
	var s := NetPacketReader.new(w.bytes()).get_body_state_2d(true)
	assert_true((s[0] as Vector2).distance_to(p) <= 0.0071, "wide position %s" % str(s[0]))
	assert_almost(s[1], 1.0, 0.0001); assert_almost(float(s[3]), 3.0, 0.01)
	w.clear(); w.put_pos2(Vector2(400, -400))
	var c := NetPacketReader.new(w.bytes()).get_pos2()
	assert_almost(c.x, 327.67, 0.001, "narrow clamps"); assert_almost(c.y, -327.68, 0.001)
	done()

func test_pos_wide() -> void:
	# The SPAWN position in a wide world: a plane-locked entity's depth comes only from it.
	var w := NetPacketWriter.new()
	var p := Vector3(12345.678, -603.217, 80000.004)
	w.put_pos(p, true)
	w.put_u8(7)
	assert_eq(w.size(), 10, "wide position is 9 bytes")
	var r := NetPacketReader.new(w.bytes())
	var q := r.get_pos(true)
	assert_true(q.distance_to(p) <= 0.0087, "wide position %s" % str(q))
	assert_almost(q.y, -603.22, 0.0001, "cm grid")
	assert_eq(r.get_u8(), 7, "reads exactly 9 bytes")
	w.clear(); w.put_pos(Vector3(0, 0, 512.35))
	assert_almost(NetPacketReader.new(w.bytes()).get_pos().z, 327.67, 0.001, "narrow clamps")
	done()

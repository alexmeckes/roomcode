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

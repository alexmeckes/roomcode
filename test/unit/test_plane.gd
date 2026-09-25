extends NetTest
## NetPlane helpers and NetBody's state encoding (3D and 2D) without a session.

func test_plane_coordinates() -> void:
	var v := Vector3(1.5, -2.25, 3.125)
	for plane in [NetPlane.XY, NetPlane.XZ, NetPlane.YZ]:
		var back := NetPlane.from_2d(plane, NetPlane.to_2d(plane, v), NetPlane.depth(plane, v))
		assert_vec_almost(back, v, 1e-6, "plane %d" % plane)
		assert_almost(NetPlane.normal(plane).length(), 1.0, 1e-6)
	assert_eq(NetPlane.to_2d(NetPlane.XY, v), Vector2(1.5, -2.25))
	assert_eq(NetPlane.to_2d(NetPlane.XZ, v), Vector2(1.5, 3.125))
	assert_eq(NetPlane.to_2d(NetPlane.YZ, v), Vector2(-2.25, 3.125))
	done()

func test_twist_with_a_base_rotation() -> void:
	var base := Quaternion.from_euler(Vector3(PI / 2, 0.3, 0.0))
	for plane in [NetPlane.XY, NetPlane.XZ, NetPlane.YZ]:
		for a in [-3.1, -1.0, 0.0, 0.5, 2.0, 3.1]:
			var q := NetPlane.rotation(plane, a) * base
			assert_almost(angle_difference(NetPlane.twist(plane, q * base.inverse()), a), 0.0, 1e-5, "plane %d angle %f" % [plane, a])
			assert_almost(angle_difference(NetPlane.twist(plane, -q * base.inverse()), a), 0.0, 1e-5, "sign-flipped quaternion")
	done()

func test_body_at_rest() -> void:
	var q := Quaternion.IDENTITY
	assert_true(not NetBody.at_rest(Vector3.INF, q, Vector3.ZERO, q, Vector3.ZERO, Vector3.ZERO), "no rest pose yet")
	assert_true(NetBody.at_rest(Vector3.ZERO, q, Vector3(0.001, 0, 0), q, Vector3(0.01, 0, 0), Vector3.ZERO), "within eps")
	assert_true(not NetBody.at_rest(Vector3.ZERO, q, Vector3(0.01, 0, 0), q, Vector3.ZERO, Vector3.ZERO), "moved away")
	assert_true(not NetBody.at_rest(Vector3.ZERO, q, Vector3.ZERO, q, Vector3(0.05, 0, 0), Vector3.ZERO), "still moving")
	done()

func test_body_encodings() -> void:
	var root := (Engine.get_main_loop() as SceneTree).root
	var base := Quaternion.from_euler(Vector3(PI / 2, 0, 0))   # a cylinder lying along Z, rolling in XY
	var sizes := {}
	for mode in ["3d", "plane_3d", "plane_2d"]:
		var rb := RigidBody3D.new()
		rb.freeze = true
		rb.transform = Transform3D(Basis(base), Vector3(1, 2, 0.3004))
		var nb := NetBody.new()
		if mode != "3d":
			nb.plane = NetPlane.XY
			nb.compact = mode == "plane_2d"
		rb.add_child(nb)
		root.add_child(rb)
		if mode != "3d":
			assert_almost(rb.global_position.z, 0.30, 1e-6, "%s: depth snapped to the cm grid" % mode)
			assert_true(rb.axis_lock_linear_z and rb.axis_lock_angular_x and rb.axis_lock_angular_y, "%s: axes locked" % mode)
		var rng := RandomNumberGenerator.new(); rng.seed = 5
		var worst_p := 0.0
		var worst_r := 0.0
		var w := NetPacketWriter.new()
		for i in 200:
			var a := rng.randf_range(-PI, PI)
			var st := [Vector3(rng.randf_range(-50, 50), rng.randf_range(-50, 50), 0.30),
				NetPlane.rotation(NetPlane.XY, a) * base,
				Vector3(rng.randf_range(-20, 20), rng.randf_range(-20, 20), 0.0),
				Vector3(0, 0, rng.randf_range(-40, 40))]
			w.clear()
			nb.write_state(w, st)
			sizes[mode] = w.size()
			var back := nb.read_state(NetPacketReader.new(w.bytes()))
			worst_p = maxf(worst_p, (back[0] as Vector3).distance_to(st[0]))
			worst_r = maxf(worst_r, rot_err(back[1], st[1]))
			assert_true((back[2] as Vector3).distance_to(st[2]) <= 0.001, "%s: velocity" % mode)
			assert_true((back[3] as Vector3).distance_to(st[3]) <= 0.01, "%s: angular velocity" % mode)
		assert_eq(nb.state_size(), sizes[mode], "%s: state_size" % mode)
		assert_true(worst_p <= 0.0087, "%s: position error %f m" % [mode, worst_p])
		assert_true(worst_r < 0.001, "%s: rotation error %f rad" % [mode, worst_r])
		rb.free()
	assert_eq(sizes["3d"], 25); assert_eq(sizes["plane_3d"], 25); assert_eq(sizes["plane_2d"], 12)
	done()

## Largest distance between where two rotations send the unit axes (about the angle between them,
## without Quaternion.angle_to's single-precision acos near 1).
static func rot_err(a: Quaternion, b: Quaternion) -> float:
	var e := 0.0
	for v in [Vector3.RIGHT, Vector3.UP, Vector3.BACK]:
		e = maxf(e, (Basis(a) * v).distance_to(Basis(b) * v))
	return e

func test_transform_in_a_plane() -> void:
	var root := (Engine.get_main_loop() as SceneTree).root
	var base := Basis.from_euler(Vector3(0.0, 0.0, 0.4))   # the scene rotation (any); it then turns about Y
	var nodes: Array[Node3D] = []
	var ents: Array[NetTransform] = []
	for i in 2:
		var n := Node3D.new()
		n.transform = Transform3D(base, Vector3(0, 1.25, 0))
		var t := NetTransform.new()
		t.plane = NetPlane.XZ
		n.add_child(t)
		root.add_child(n)
		nodes.append(n); ents.append(t)
	nodes[0].global_transform = Transform3D(Basis(Vector3.UP, 2.0) * base, Vector3(3.456, 1.25, -7.891))
	var w := NetPacketWriter.new()
	ents[0].write_snapshot(w, 10)
	assert_eq(w.size(), 10, "pos 4 + angle 2 + vel 4")
	ents[1].read_snapshot(1, 10, NetPacketReader.new(w.bytes()))
	var got := ents[1].buffer.latest()
	assert_true((got["pos"] as Vector3).distance_to(nodes[0].global_position) <= 0.0071, "position %s" % str(got["pos"]))
	assert_true(rot_err(got["rot"], nodes[0].global_basis.get_rotation_quaternion()) < 0.001, "rotation")
	for n in nodes:
		n.free()
	done()

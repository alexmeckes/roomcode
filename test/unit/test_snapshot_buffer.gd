extends NetTest

func test_interpolates_between_ticks() -> void:
	var b := NetSnapshotBuffer.new()
	b.push(10, Vector3.ZERO, Quaternion.IDENTITY, Vector3(300, 0, 0))
	b.push(20, Vector3(10, 0, 0), Quaternion.IDENTITY, Vector3(300, 0, 0))
	var s := b.sample(15.0, 1.0 / 30.0)
	assert_eq(s["mode"], "interp")
	assert_vec_almost(s["pos"], Vector3(5, 0, 0), 0.0001)
	s = b.sample(12.5, 1.0 / 30.0)
	assert_vec_almost(s["pos"], Vector3(2.5, 0, 0), 0.0001)
	done()

func test_extrapolates_with_velocity_capped() -> void:
	var b := NetSnapshotBuffer.new()
	b.push(10, Vector3.ZERO, Quaternion.IDENTITY, Vector3(30, 0, 0))  # 30 m/s = 1 m per tick at 30 Hz
	var s := b.sample(11.0, 1.0 / 30.0)
	assert_eq(s["mode"], "extrap")
	assert_vec_almost(s["pos"], Vector3(1, 0, 0), 0.0001)
	s = b.sample(20.0, 1.0 / 30.0)
	assert_vec_almost(s["pos"], Vector3(2, 0, 0), 0.0001, "capped at 2 ticks")
	done()

func test_holds_before_first() -> void:
	var b := NetSnapshotBuffer.new()
	b.push(10, Vector3(1, 1, 1), Quaternion.IDENTITY)
	var s := b.sample(5.0, 1.0 / 30.0)
	assert_eq(s["mode"], "hold")
	assert_vec_almost(s["pos"], Vector3(1, 1, 1), 0.0)
	done()

func test_out_of_order_and_duplicates() -> void:
	var b := NetSnapshotBuffer.new()
	b.push(10, Vector3.ZERO, Quaternion.IDENTITY)
	b.push(30, Vector3(3, 0, 0), Quaternion.IDENTITY)
	b.push(20, Vector3(2, 0, 0), Quaternion.IDENTITY)   # late arrival
	b.push(20, Vector3(99, 0, 0), Quaternion.IDENTITY)  # duplicate ignored
	b.push(5, Vector3(-1, 0, 0), Quaternion.IDENTITY)   # too old ignored
	assert_eq(b.size(), 3)
	assert_vec_almost(b.sample(25.0, 1.0 / 30.0)["pos"], Vector3(2.5, 0, 0), 0.0001)
	done()

func test_ring_limit() -> void:
	var b := NetSnapshotBuffer.new()
	for i in 100:
		b.push(i, Vector3(i, 0, 0), Quaternion.IDENTITY)
	assert_eq(b.size(), NetSnapshotBuffer.MAX_ENTRIES)
	assert_eq(b.latest_tick(), 99.0)
	done()

func test_rotation_slerp() -> void:
	var b := NetSnapshotBuffer.new()
	b.push(0, Vector3.ZERO, Quaternion(Vector3.UP, 0.0))
	b.push(10, Vector3.ZERO, Quaternion(Vector3.UP, PI / 2))
	var q: Quaternion = b.sample(5.0, 1.0 / 30.0)["rot"]
	assert_almost(q.get_euler().y, PI / 4, 0.0001)
	done()

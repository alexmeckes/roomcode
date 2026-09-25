extends NetTest
## NetInput's wire format and the host's bookkeeping (no session: host_apply, set_bits, apply_due).

func test_encode_decode() -> void:
	var hist := PackedInt64Array([5, 4, 0, 1])
	var axes := PackedByteArray([NetInput.quantize_axis(1.0), NetInput.quantize_axis(-0.5)])
	var bytes := NetInput.encode(65535, hist, 1, axes)
	assert_eq(bytes.size(), 1 + 2 + 1 + 4 + 2, "one byte per state, one per axis")
	var r := NetPacketReader.new(bytes)
	assert_eq(r.get_u8(), NetSchema.Packet.INPUT)
	var d := NetInput.decode(r, 1, 2)
	assert_eq(int(d["seq"]), 65535)
	assert_eq(d["hist"], hist)
	assert_almost((d["axes"] as PackedFloat32Array)[0], 1.0, 0.0)
	assert_almost((d["axes"] as PackedFloat32Array)[1], -0.5, 0.5 / 127.0)
	# 20 buttons: three bytes per state.
	var wide := PackedInt64Array([0xABCDE, 0x80001])
	r = NetPacketReader.new(NetInput.encode(7, wide, 3, PackedByteArray()))
	r.get_u8()
	assert_eq(NetInput.decode(r, 3, 0)["hist"], wide)
	# Another configuration is refused, not misread.
	r = NetPacketReader.new(bytes); r.get_u8()
	assert_true(NetInput.decode(r, 1, 0).is_empty(), "axis count mismatch")
	r = NetPacketReader.new(bytes); r.get_u8()
	assert_true(NetInput.decode(r, 2, 2).is_empty(), "bit width mismatch")
	done()

func test_seq_wraps() -> void:
	assert_eq(NetInput.seq_delta(0, 65535), 1)
	assert_eq(NetInput.seq_delta(65535, 0), -1)
	assert_eq(NetInput.seq_delta(3, 65534), 5)
	assert_eq(NetInput.seq_delta(9, 9), 0)
	assert_eq(NetInput.seq_delta(100, 40000), 25636, "100 is 25636 after 40000 on the circle")
	done()

func test_replay_finds_a_tap_inside_lost_packets() -> void:
	# Newest first: released (0), pressed (1), released (0). Two packets lost: the tap is still an edge.
	var res := NetInput.replay(0, PackedInt64Array([0, 1, 0, 0]), 2)
	assert_eq(res[0], 0, "ends released")
	assert_eq(res[1], 1, "bit 0 pressed on the way")
	res = NetInput.replay(0, PackedInt64Array([0, 1, 0, 0]), 0)
	assert_eq(res[1], 0, "without the history the tap is lost")
	done()

func test_host_apply_with_loss_and_reorder() -> void:
	var inp := NetInput.new()
	var peer := 42
	var changes: Array = []
	inp.input_changed.connect(func(p: int, o: int, n: int): changes.append([p, o, n]))
	# The client went 1 (seq 1: jump down), 0 (seq 2: up), 2 (seq 3: right down); only seq 3 arrives.
	assert_true(inp.host_apply(peer, 3, PackedInt64Array([2, 0, 1, 0]), PackedFloat32Array()), "newest applies")
	assert_eq(inp.bits(peer), 2)
	assert_true(inp.held(peer, 1) and not inp.held(peer, 0))
	assert_true(inp.pressed(peer, 0), "the lost tap is pending")
	assert_true(inp.consume_press(peer, 0), "the lost tap is a press")
	assert_true(not inp.consume_press(peer, 0), "once")
	assert_true(inp.consume_press(peer, 1), "right is a press too")
	assert_eq(int(inp.stats["recovered"]), 1, "one press only the history had")
	assert_true(not inp.host_apply(peer, 2, PackedInt64Array([0, 1, 0, 0]), PackedFloat32Array()), "a late older packet is ignored")
	assert_true(not inp.host_apply(peer, 3, PackedInt64Array([2, 0, 1, 0]), PackedFloat32Array()), "a repeat is ignored")
	assert_eq(inp.bits(peer), 2)
	assert_eq(changes, [[peer, 0, 2]])
	# Across the u16 wrap.
	inp.host_apply(7, 65535, PackedInt64Array([1, 0, 0, 0]), PackedFloat32Array())
	assert_true(inp.host_apply(7, 1, PackedInt64Array([3, 0, 1, 0]), PackedFloat32Array()), "seq 1 after 65535 is newer")
	assert_eq(inp.bits(7), 3)
	assert_true(not inp.host_apply(7, 65534, PackedInt64Array([1, 0, 0, 0]), PackedFloat32Array()), "65534 after 1 is older")
	# Axes follow the newest packet.
	inp.host_apply(7, 2, PackedInt64Array([3, 3, 0, 1]), PackedFloat32Array([0.5, -1.0]))
	assert_almost(inp.axis(7, 0), 0.5, 0.0)
	assert_almost(inp.axis(7, 1), -1.0, 0.0)
	assert_almost(inp.axis(7, 5), 0.0, 0.0, "unknown axis")
	inp.free()
	done()

func test_bots_delay_ttl_and_forget() -> void:
	var inp := NetInput.new()
	inp.set_bits(-1, 5)
	assert_eq(inp.bits(-1), 5, "a bot's bits apply at once")
	assert_true(inp.pressed(-1, 0) and inp.pressed(-1, 2) and not inp.pressed(-1, 1))
	inp.set_bits(-1, 5)
	assert_true(inp.consume_press(-1, 2), "unchanged bits add no edge")
	assert_true(not inp.consume_press(-1, 2))
	inp.set_axes(-1, PackedFloat32Array([0.25]))
	assert_almost(inp.axis(-1, 0), 0.25, 0.0)
	assert_eq(inp.bits(-1), 5, "set_axes keeps the bits")
	# Host-side delay: nothing changes until it is due.
	inp.extra_delay_ms = 50
	inp.set_bits(-2, 1)
	assert_eq(inp.bits(-2), 0, "delayed")
	assert_true(not inp.pressed(-2, 0), "the edge waits too")
	inp.apply_due(Time.get_ticks_msec() + 60)
	assert_eq(inp.bits(-2), 1, "due")
	assert_true(inp.pressed(-2, 0))
	inp.set_bits(-2, 0)
	inp.extra_delay_ms = 0
	assert_eq(inp.bits(-2), 0, "lowering the delay applies what waits")
	# Expired edges.
	inp.press_ttl_ms = -1
	inp.set_bits(-3, 1)
	assert_true(not inp.consume_press(-3, 0), "an edge older than press_ttl_ms is dropped")
	inp.forget(-1)
	assert_eq(inp.bits(-1), 0)
	assert_true(not inp.known_peers().has(-1), "forgotten")
	assert_true(inp.known_peers().has(-2))
	inp.free()
	done()

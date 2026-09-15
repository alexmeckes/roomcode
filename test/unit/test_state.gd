extends NetTest

func test_state_encoding_roundtrip() -> void:
	var src := {"i": 42, "f": 1.5, "s": "héllo", "b": true, "v": Vector3(1, 2, 3), "c": Color(0.1, 0.2, 0.3, 1.0), "a": [1, "two", 3.0], "d": {"x": 1}}
	var bytes := NetState._encode(src)
	var out := NetState._decode(NetPacketReader.new(bytes))
	assert_eq(out.size(), src.size())
	for k in src:
		assert_eq(out[k], src[k], "key " + k)
	done()

func test_offline_apply_and_signal() -> void:
	var holder := Node.new()
	holder.set_meta("unused", 0)
	var st := NetState.new()
	var got := []
	st.changed.connect(func(k, v, old): got.append([k, v, old]))
	assert_true(st._apply("hp", 10))
	assert_true(not st._apply("hp", 10), "same value is a no-op")
	assert_true(st._apply("hp", 7))
	assert_eq(got.size(), 2)
	assert_eq(got[1], ["hp", 7, 10])
	assert_eq(st.get_value("hp"), 7)
	assert_eq(st.get_value("missing", -1), -1)
	holder.free(); st.free()
	done()

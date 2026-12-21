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

## An Array or Dictionary changed in place and set again is a change, with the old contents as `old`;
## setting it untouched is not. Two values of different types are different (== between them is an error).
func test_changed_in_place_and_across_types() -> void:
	var st := NetState.new()
	var got := []
	st.changed.connect(func(k, v, old): got.append([k, str(v), str(old)]))
	st._apply("inv", ["sword"])
	var inv: Array = st.get_value("inv")
	inv.append("shield")
	assert_true(st._apply("inv", inv), "an array changed in place")
	assert_true(not st._apply("inv", inv), "the same array again")
	assert_true(not st._apply("inv", ["sword", "shield"]), "an equal array")
	st._apply("hp", {"a": {"n": 1}})
	st.get_value("hp")["a"]["n"] = 2
	assert_true(st._apply("hp", st.get_value("hp")), "a nested dictionary changed in place")
	st._apply("raw", PackedByteArray([1]))
	var raw: PackedByteArray = st.get_value("raw")
	raw.append(2)
	assert_true(st._apply("raw", raw), "a packed array changed in place")
	assert_eq(got[1], ["inv", str(["sword", "shield"]), str(["sword"])], "old is what it was")
	st._apply("winner", 0)
	assert_true(st._apply("winner", "blue"), "int to String")
	assert_eq(st.get_value("winner"), "blue")
	st.free()
	done()

## Mirrored properties are watched the same way.
func test_mirrored_array_changed_in_place() -> void:
	assert_true(not NetState._same(NetState._copy([1]), [1, 2]) and NetState._same(NetState._copy([1, [2]]), [1, [2]]), "copies compare by content")
	var a := [1, [2]]
	var c: Array = NetState._copy(a)
	(a[1] as Array).append(3)
	assert_true(not NetState._same(a, c), "the copy is deep")
	done()

## A mirrored property converts what it is given (int to float, a clamping setter): that is the value
## kept and sent, once, and giving it again is no change.
func test_mirrored_property_has_the_last_word() -> void:
	var script := GDScript.new()
	script.source_code = "extends Node\nvar hp := 5.0:\n\tset(v): hp = minf(v, 100.0)\n"
	script.reload()
	var owner := Node.new()
	owner.set_script(script)
	var st := NetState.new()
	st.node = owner
	st.sync_properties = ["hp"]
	var got := []
	st.changed.connect(func(_k, v, _old): got.append(v))
	assert_true(st._apply("hp", 50), "an int into a float property")
	assert_true(not st._apply("hp", 50) and not st._apply("hp", 50.0), "again, as either type")
	assert_true(st._apply("hp", 150))
	assert_eq(got, [50.0, 100.0], "converted and clamped, each once")
	assert_true(NetState._same(st._sent["hp"], owner.get("hp")), "the tick has nothing left to send")
	st.free(); owner.free()
	done()

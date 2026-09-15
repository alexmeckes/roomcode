extends NetTest

func _player_with(names: Array) -> AnimationPlayer:
	var ap := AnimationPlayer.new()
	var lib := AnimationLibrary.new()
	for n in names:
		var a := Animation.new(); a.length = 1.0; a.loop_mode = Animation.LOOP_LINEAR
		lib.add_animation(n, a)
	ap.add_animation_library("", lib)
	return ap

func test_animation_player_state_roundtrip() -> void:
	var root: Node = (Engine.get_main_loop() as SceneTree).root
	var a := Node3D.new(); var b := Node3D.new()
	root.add_child(a); root.add_child(b)
	var ap_a := _player_with(["walk", "idle", "throw"]); ap_a.name = "Anim"; a.add_child(ap_a)
	var ap_b := _player_with(["walk", "idle", "throw"]); ap_b.name = "Anim"; b.add_child(ap_b)
	var na := NetAnimation.new(); a.add_child(na)
	var nb := NetAnimation.new(); nb.remote = true; b.add_child(nb)
	ap_a.play("walk"); ap_a.speed_scale = 1.5
	var w := NetPacketWriter.new()
	na.write(w)
	assert_eq(w.size(), 4, "player state is 4 bytes")
	nb.read(NetPacketReader.new(w.bytes()))
	assert_eq(ap_b.current_animation, "walk")
	assert_true(ap_b.is_playing())
	assert_almost(ap_b.speed_scale, 1.5, 0.001)
	ap_a.stop()
	w.clear(); na.write(w); nb.read(NetPacketReader.new(w.bytes()))
	assert_true(not ap_b.is_playing(), "stop replicates")
	var got := []
	nb.triggered.connect(func(n): got.append(n))
	nb._apply_trigger("throw")
	assert_eq(got, ["throw"])
	assert_eq(ap_b.current_animation, "throw")
	a.free(); b.free()
	done()

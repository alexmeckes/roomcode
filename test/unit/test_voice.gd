extends NetTest
## TwoVoIP encode/decode round trip without a microphone. Skips (passes) when the extension is absent.

func _sine(n: int, rate: float) -> PackedVector2Array:
	var c := PackedVector2Array(); c.resize(n)
	for i in n:
		var s := sin(TAU * 440.0 * i / rate) * 0.4
		c[i] = Vector2(s, s)
	return c

func test_encode_decode_roundtrip() -> void:
	if not ClassDB.class_exists("TwovoipOpusEncoder"):
		print("       (TwoVoIP not installed; skipping)")
		done(); return
	var enc: RefCounted = ClassDB.instantiate("TwovoipOpusEncoder")
	var denoise: int = ClassDB.class_get_integer_constant("TwovoipOpusEncoder", "DENOISER_RNNOISE")
	var agc: int = ClassDB.class_get_integer_constant("TwovoipOpusEncoder", "AGC_APPLIED")
	assert_eq(enc.initialize(48000, 48000, 1, denoise, agc, 960), OK, "encoder init")
	assert_true(enc.create_opus_encoder(12000, 5, true), "opus encoder created")
	var n: int = enc.get_required_input_chunk_size()
	assert_eq(n, 960, "20 ms at 48 kHz")
	var sizes := []
	for i in 10:
		assert_true(enc.process_chunk(_sine(n, 48000.0)) >= 0, "process chunk")
		var pkt: PackedByteArray = enc.encode_chunk(PackedByteArray())
		sizes.append(pkt.size())
	assert_true(sizes[-1] > 8 and sizes[-1] < 200, "12 kbps packet is a few dozen bytes: %d" % sizes[-1])
	var prob: float = enc.get_speech_probability()
	assert_true(prob >= 0.0 and prob <= 1.0, "speech probability in range: %f" % prob)
	# Decode side: an AudioStreamOpus playback must accept the packets and queue frames.
	var stream: AudioStream = ClassDB.instantiate("AudioStreamOpus")
	stream.opus_sample_rate = 48000
	stream.opus_channels = 1
	stream.buffer_length = 0.5
	var player := AudioStreamPlayer.new()
	player.stream = stream
	(Engine.get_main_loop() as SceneTree).root.add_child(player)
	player.play()
	var pb: AudioStreamPlayback = player.get_stream_playback()
	assert_true(pb != null and pb.has_method("push_opus_packet"), "opus playback created")
	if pb:
		pb.mark_end_opus_stream(false)
		var before: int = pb.queue_length_frames()
		for i in 5:
			enc.process_chunk(_sine(n, 48000.0))
			pb.push_opus_packet(enc.encode_chunk(PackedByteArray()), 0, 0)
		assert_true(pb.queue_length_frames() >= before + 4 * 960, "queued ~5 frames: %d -> %d" % [before, pb.queue_length_frames()])
	player.queue_free()
	done()

func test_voice_packet_layout() -> void:
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.VOICE); w.put_u32(1252866822); w.put_u16(65535); w.put_u8(1); w.put_bytes_raw(PackedByteArray([9, 9, 9]))
	var r := NetPacketReader.new(w.bytes())
	assert_eq(r.get_u8(), NetSchema.Packet.VOICE)
	assert_eq(r.get_u32(), 1252866822); assert_eq(r.get_u16(), 65535); assert_eq(r.get_u8(), 1)
	assert_eq(r.get_bytes_raw(r.remaining()), PackedByteArray([9, 9, 9]))
	# wraparound order test as used by the receiver
	var last := 65535; var seq := 0
	assert_true(((seq - last) & 0xFFFF) <= 0x8000, "0 after 65535 is newer")
	assert_true(((10 - 12) & 0xFFFF) > 0x8000, "10 after 12 is older")
	done()

func test_anchor_and_bus_hooks() -> void:
	# Games can move a talker's voice to any node and bus (a ghost avatar on a reverb bus).
	var root := (Engine.get_main_loop() as SceneTree).root
	var v := NetVoice.new()
	var p3 := AudioStreamPlayer3D.new()
	var anchor := Node3D.new()
	root.add_child(p3); root.add_child(anchor)
	anchor.global_position = Vector3(3, 4, 5)
	var idx := AudioServer.bus_count
	AudioServer.add_bus(idx); AudioServer.set_bus_name(idx, "TestGhost")
	v._outputs[7] = {"player": p3}
	v.anchor_for = func(peer: int) -> Node3D: return anchor if peer == 7 else null
	v.bus_for = func(peer: int) -> StringName: return &"TestGhost" if peer == 7 else &""
	v._update_output_positions()
	assert_vec_almost(p3.global_position, Vector3(3, 4, 5), 0.001, "voice follows the anchor")
	assert_eq(p3.bus, &"TestGhost", "voice moved to the game's bus")
	v.bus_for = func(_peer: int) -> StringName: return &"NoSuchBus"
	v._update_output_positions()
	assert_eq(p3.bus, &"Master", "an unknown bus falls back to Master")
	AudioServer.remove_bus(AudioServer.get_bus_index("TestGhost"))
	p3.queue_free(); anchor.queue_free(); v.free()
	done()

## Voice off: the microphone closes, incoming voice is dropped, the host relays none, nobody is heard.
func test_enabled_false_drops_voice() -> void:
	var session := NetSession.new()
	session.is_host = true
	session.local_id = 1
	var v := NetVoice.new()
	v.session = session
	v.set_muted(2, true)   # a packet that gets through stops at the mute, before any audio player is needed
	v._on_voice_packet(2, _voice_packet(2))
	assert_eq([v.stats["rx"], v.stats["relayed"]], [1, 1], "enabled: heard and relayed")
	var p3 := AudioStreamPlayer3D.new()
	var radio := AudioStreamPlayer.new()
	v._outputs[7] = {"player": p3, "radio_player": radio, "talking": true}
	assert_eq(v.talkers(), [7], "a talker is heard")
	v.capturing = true
	v.enabled = false
	assert_true(not v.capturing, "the microphone closes")
	assert_eq(v.talkers(), [], "nobody is heard")
	assert_true(v._outputs.is_empty(), "their players are released")
	v._on_voice_packet(2, _voice_packet(2))
	assert_eq([v.stats["rx"], v.stats["relayed"]], [1, 1], "disabled: dropped, nothing relayed")
	assert_true(v.feed_frames(PackedVector2Array()) == false, "no frames go out")
	v.enabled = true
	assert_true(v.enabled and v._resume_capture == false, "enabled again, the microphone reopens if it was open")
	p3.free(); radio.free(); v.free(); session.free()
	done()

## Mutes are keyed by peer ids, which the next room hands to someone else: they end with the session.
func test_mutes_end_with_the_session() -> void:
	var v := NetVoice.new()
	v.set_muted(2, true)
	assert_true(v.is_muted(2), "muted")
	v._on_session_ended("left")
	assert_true(not v.is_muted(2), "a stranger with the same id is not muted")
	v.free()
	done()

## The body of a voice packet as the session hands it to the handler (after the type byte).
func _voice_packet(talker: int) -> NetPacketReader:
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.VOICE); w.put_u32(talker); w.put_u16(1); w.put_u8(0); w.put_bytes_raw(PackedByteArray([1, 2, 3]))
	var r := NetPacketReader.new(w.bytes())
	r.get_u8()
	return r

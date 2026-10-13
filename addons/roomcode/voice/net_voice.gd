class_name NetVoice
extends Node
## Proximity voice over the session's voice channel using TwoVoIP (Opus 48 kHz mono, RNNoise, AGC).
## Each talker gets an AudioStreamPlayer3D at their head for proximity, plus a shared non-spatial
## "Radio" bus when the radio key is held. Packets go to the host, which relays to everyone else.
## Add one NetVoice node anywhere; it finds the session (Roomcode autoload or a NetSession ancestor).
## Without the TwoVoIP extension installed it disables itself and says so.

enum Mode { OPEN_MIC, PUSH_TO_TALK, MUTED }

const FRAME_MS := 20
const OPUS_RATE := 48000
const FLAG_RADIO := 1
const FLAG_END := 2
const JITTER_FRAMES := 3   ## hold playback until this many frames are buffered (60 ms)

@export var mode: Mode = Mode.OPEN_MIC
@export var bitrate := 12000
@export var vox_threshold := 0.5      ## RNNoise speech probability needed to open the mic
@export var hang_time := 0.4          ## keep sending this long after speech stops
@export var max_distance := 24.0
@export var unit_size := 4.0          ## AudioStreamPlayer3D unit size (distance at which volume halves)
@export var talk_action := "nk_talk"
@export var radio_action := "nk_radio"
@export var radio_bus := "Radio"
@export var capture_on_ready := true

signal talking_changed(peer: int, talking: bool, radio: bool)
signal packet_received(peer: int, bytes: int)

## Optional: where a talker's proximity voice plays. `func(peer: int) -> Node3D`; return null to
## fall back to the default (the peer's NetPlayer head, else its body). Games whose avatar is not a
## NetPlayer, or whose dead players speak from somewhere else, set this.
var anchor_for: Callable
## Optional: the audio bus for a talker's proximity voice. `func(peer: int) -> StringName`; return
## &"" for "Master". Re-evaluated every frame, so a player can move to a reverb bus when they die.
var bus_for: Callable

## False turns voice off for this peer: the microphone is closed, incoming voice is dropped, a host
## relays none, and nobody is heard (talkers() is empty). Games that seat strangers set it for the
## whole table. Setting it back to true reopens the microphone if it was open.
var enabled := true:
	set = _set_enabled

var session: NetSession
var available := false
var capturing := false
var talking := false
var synthetic_talk := false   ## tests: pretend speech is present regardless of RNNoise

var _enc: RefCounted   # TwovoipOpusEncoder, created through ClassDB so this script parses without the extension
var _seq := 0
var _hang := 0.0
var _outputs := {}   # peer -> Dictionary(player, playback, radio_player, radio_playback, last_seq, talking, held, radio)
var _muted := {}
var _resume_capture := false   # enabled went false while the microphone was open (or about to be)
var stats := {"tx": 0, "rx": 0, "relayed": 0, "dropped": 0}

func _ready() -> void:
	session = NetSession.find_for(self)
	available = ClassDB.class_exists("TwovoipOpusEncoder") and ClassDB.class_exists("AudioStreamOpus")
	if not available:
		push_warning("roomcode: voice disabled, TwoVoIP extension not found (tools/fetch_extensions.sh twovoip)")
		return
	if session == null:
		push_warning("roomcode: NetVoice found no session")
		return
	_setup_encoder()
	_ensure_radio_bus()
	session.register_handler(NetSchema.Packet.VOICE, _on_voice_packet)
	session.peer_left.connect(_on_peer_left)
	session.session_ended.connect(_on_session_ended)
	if capture_on_ready and DisplayServer.get_name() != "headless":
		if enabled:
			start_capture()
		else:
			_resume_capture = true

func _setup_encoder() -> void:
	_enc = ClassDB.instantiate("TwovoipOpusEncoder")
	var mix := AudioServer.get_input_mix_rate()
	if mix <= 0:
		mix = 48000
	var denoise: int = ClassDB.class_get_integer_constant("TwovoipOpusEncoder", "DENOISER_RNNOISE")
	var agc: int = ClassDB.class_get_integer_constant("TwovoipOpusEncoder", "AGC_APPLIED")
	var err: int = _enc.initialize(int(mix), OPUS_RATE, 1, denoise, agc, OPUS_RATE * FRAME_MS / 1000)
	if err != OK:
		push_warning("roomcode: voice encoder init failed (%d)" % err)
		available = false
		return
	_enc.create_opus_encoder(bitrate, 5, true)

func _ensure_radio_bus() -> void:
	if AudioServer.get_bus_index(radio_bus) >= 0:
		return
	var idx := AudioServer.bus_count
	AudioServer.add_bus(idx)
	AudioServer.set_bus_name(idx, radio_bus)
	var bp := AudioEffectBandPassFilter.new()
	bp.cutoff_hz = 1800.0
	bp.resonance = 0.9
	AudioServer.add_bus_effect(idx, bp)
	var dist := AudioEffectDistortion.new()
	dist.mode = AudioEffectDistortion.MODE_OVERDRIVE
	dist.drive = 0.15
	AudioServer.add_bus_effect(idx, dist)

# ---------------------------------------------------------------- capture

## Open the microphone (needs audio/driver/enable_input).
func start_capture() -> void:
	if not available or capturing:
		return
	var err := AudioServer.set_input_device_active(true)
	if err != OK:
		push_warning("roomcode: could not activate microphone (%d)" % err)
		return
	capturing = true

## Close the microphone.
func stop_capture() -> void:
	if capturing:
		AudioServer.set_input_device_active(false)
	capturing = false

## Silence a peer locally. Mutes last until the session ends: peer ids are reused by the next room.
func set_muted(peer: int, muted: bool) -> void:
	_muted[peer] = muted

## Is a peer muted locally?
func is_muted(peer: int) -> bool:
	return _muted.get(peer, false)

func _process(delta: float) -> void:
	if not available or session == null or not session.active or session.local_id == 0:
		return
	var radio := InputMap.has_action(radio_action) and Input.is_action_pressed(radio_action)
	var want := mode == Mode.OPEN_MIC or (mode == Mode.PUSH_TO_TALK and InputMap.has_action(talk_action) and Input.is_action_pressed(talk_action))
	var sent_any := false
	if capturing:
		while true:
			var chunk: PackedVector2Array = AudioServer.get_input_frames(int(_enc.get_required_input_chunk_size()))
			if chunk.is_empty():
				break
			if _enc.process_chunk(chunk) < 0:
				break
			sent_any = _consume_chunk(want, radio) or sent_any
	if not sent_any and talking:
		_hang -= delta
		if _hang <= 0.0:
			_end_talk(radio)
	_update_output_positions()

## Tests and bots: feed frames as if they came from the microphone.
func feed_frames(chunk: PackedVector2Array, radio: bool = false) -> bool:
	if not available or not enabled or _enc.process_chunk(chunk) < 0:
		return false
	return _consume_chunk(true, radio)

func _consume_chunk(want: bool, radio: bool) -> bool:
	var speaking: bool = want and (synthetic_talk or mode == Mode.PUSH_TO_TALK or float(_enc.get_speech_probability()) > vox_threshold)
	if speaking:
		_hang = hang_time
	if speaking or (talking and _hang > 0.0):
		if not talking:
			talking = true
			talking_changed.emit(session.local_id, true, radio)
		_send_chunk(radio, false)
		return true
	return false

func _end_talk(radio: bool) -> void:
	talking = false
	_send_chunk(radio, true)
	talking_changed.emit(session.local_id, false, radio)

func _send_chunk(radio: bool, end: bool) -> void:
	var w := NetPacketWriter.new()
	w.put_u8(NetSchema.Packet.VOICE)
	w.put_u32(session.local_id)
	w.put_u16(_seq)
	_seq = (_seq + 1) & 0xFFFF
	w.put_u8((FLAG_RADIO if radio else 0) | (FLAG_END if end else 0))
	if not end:
		w.put_bytes_raw(_enc.encode_chunk(PackedByteArray()))
	var bytes := w.bytes()
	stats["tx"] += 1
	if session.is_host:
		session.broadcast_in_game(bytes, NetSchema.CH_VOICE, false)
	else:
		session.send(bytes, 1, NetSchema.CH_VOICE, false)

# ---------------------------------------------------------------- receive and play

func _on_voice_packet(from: int, r: NetPacketReader) -> void:
	if not enabled:
		return
	var talker := r.get_u32()
	var seq := r.get_u16()
	var flags := r.get_u8()
	if session.debug_dispatch:
		print("netvoice packet from=%d talker=%d seq=%d flags=%d local=%d host=%s" % [from, talker, seq, flags, session.local_id, str(session.is_host)])
	var opus := PackedByteArray()
	if r.remaining() > 0:
		opus = r.get_bytes_raw(r.remaining())
	if session.is_host:
		if talker != from:
			return  # clients only speak for themselves
		# Relay to everyone else, verbatim.
		var w := NetPacketWriter.new()
		w.put_u8(NetSchema.Packet.VOICE); w.put_u32(talker); w.put_u16(seq); w.put_u8(flags); w.put_bytes_raw(opus)
		session.broadcast_in_game(w.bytes(), NetSchema.CH_VOICE, false, talker)
		stats["relayed"] += 1
	elif from != 1:
		return
	if talker == session.local_id:
		return
	stats["rx"] += 1
	packet_received.emit(talker, opus.size())
	if is_muted(talker):
		return
	var out := _output_for(talker)
	var radio := (flags & FLAG_RADIO) != 0
	if (flags & FLAG_END) != 0:
		if out["talking"]:
			out["talking"] = false
			out["playback"].mark_end_opus_stream(false)
			out["radio_playback"].mark_end_opus_stream(false)
			talking_changed.emit(talker, false, radio)
		return
	# Drop out-of-order packets (16-bit wraparound aware); Opus PLC covers the gaps.
	var last: int = out["last_seq"]
	if last >= 0 and ((seq - last) & 0xFFFF) > 0x8000:
		stats["dropped"] += 1
		return
	out["last_seq"] = seq
	if not out["talking"]:
		out["talking"] = true
		out["held"] = true
		out["radio"] = radio
		talking_changed.emit(talker, true, radio)
	var pb: AudioStreamPlayback = out["radio_playback"] if radio else out["playback"]
	pb.push_opus_packet(opus, 0, 0)
	if out["held"] and pb.queue_length_frames() >= JITTER_FRAMES * OPUS_RATE * FRAME_MS / 1000:
		out["held"] = false
		pb.mark_end_opus_stream(true)

func _output_for(peer: int) -> Dictionary:
	if _outputs.has(peer):
		return _outputs[peer]
	var stream: AudioStream = ClassDB.instantiate("AudioStreamOpus")
	stream.opus_sample_rate = OPUS_RATE
	stream.opus_channels = 1
	stream.buffer_length = 0.5
	var p3 := AudioStreamPlayer3D.new()
	p3.name = "Voice%d" % peer
	p3.stream = stream
	p3.max_distance = max_distance
	p3.unit_size = unit_size
	p3.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
	add_child(p3)
	p3.play()
	var pb := p3.get_stream_playback()
	pb.mark_end_opus_stream(false)
	var rstream: AudioStream = ClassDB.instantiate("AudioStreamOpus")
	rstream.opus_sample_rate = OPUS_RATE
	rstream.opus_channels = 1
	rstream.buffer_length = 0.5
	var rp := AudioStreamPlayer.new()
	rp.name = "Radio%d" % peer
	rp.stream = rstream
	rp.bus = radio_bus if AudioServer.get_bus_index(radio_bus) >= 0 else "Master"
	add_child(rp)
	rp.play()
	var rpb := rp.get_stream_playback()
	rpb.mark_end_opus_stream(false)
	var out := {"player": p3, "playback": pb, "radio_player": rp, "radio_playback": rpb, "last_seq": -1, "talking": false, "held": true, "radio": false}
	_outputs[peer] = out
	return out

func _update_output_positions() -> void:
	for peer in _outputs:
		var player: AudioStreamPlayer3D = _outputs[peer]["player"]
		var anchor := _anchor(peer)
		if anchor:
			player.global_position = anchor.global_position
		if bus_for.is_valid():
			var bus := StringName(bus_for.call(peer))
			if bus == &"" or AudioServer.get_bus_index(bus) < 0:
				bus = &"Master"
			if player.bus != bus:
				player.bus = bus

func _anchor(peer: int) -> Node3D:
	if anchor_for.is_valid():
		var n = anchor_for.call(peer)
		if n is Node3D and is_instance_valid(n) and (n as Node3D).is_inside_tree():
			return n
	if session == null:
		return null
	var p := session.find_player(peer)
	if p and p.body:
		return p.head if p.head else p.body
	return null

func _on_peer_left(peer: int) -> void:
	if _outputs.has(peer):
		(_outputs[peer]["player"] as Node).queue_free()
		(_outputs[peer]["radio_player"] as Node).queue_free()
		_outputs.erase(peer)

func _clear_outputs() -> void:
	for peer in _outputs.keys():
		_on_peer_left(peer)

func _on_session_ended(_reason: String) -> void:
	_clear_outputs()
	_muted.clear()

func _set_enabled(value: bool) -> void:
	if value == enabled:
		return
	enabled = value
	if enabled:
		if _resume_capture:
			_resume_capture = false
			start_capture()
		return
	if talking:
		_end_talk(false)
	_resume_capture = capturing or _resume_capture
	stop_capture()
	_clear_outputs()

## Peer ids currently heard.
func talkers() -> Array:
	var out := []
	for peer in _outputs:
		if _outputs[peer]["talking"]:
			out.append(peer)
	return out

## Frames buffered for a peer (diagnostics).
func queue_frames(peer: int) -> int:
	if not _outputs.has(peer):
		return 0
	var o: Dictionary = _outputs[peer]
	var pb: AudioStreamPlayback = o["radio_playback"] if o["radio"] else o["playback"]
	return int(pb.queue_length_frames())

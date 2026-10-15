extends Node
## Scripted player for headless runs. mode "observer" only logs; "grab_throw" walks to prop #1,
## grabs it, carries it, throws it, then logs; "latency" runs latency_probe.gd (host, or a client with
## --latency-role=driver|observer) and logs only what the probe writes. Log lines are JSON, one per
## sample.

var mode := "observer"
var log_path := ""
var exit_after := 0.0
var target_id := 1
var voice_sine := false
var latency_role := "observer"
var _sine_phase := 0.0
var _latency = null   # latency_probe.gd, untyped: its members are set dynamically

func _init() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--target="):
			target_id = int(a.substr(9))
		if a.begins_with("--latency-role="):
			latency_role = a.substr(15)
		if a == "--voice-sine":
			voice_sine = true
var _t := 0.0
var _phase := "wait"
var _phase_t := 0.0
var _log: FileAccess
var _log_t := 0.0
var _stat_t := 0.0
var screenshot_path := ""      ## --screenshot=path.png ; taken at screenshot_at seconds (and _2 at +1.5 s)
var screenshot_at := 0.0
var _shots_taken := 0

func _ready() -> void:
	if log_path != "":
		_log = FileAccess.open(log_path, FileAccess.WRITE)
	if mode == "latency":
		_latency = preload("res://sample/harness/latency_probe.gd").new()
		_latency.name = "LatencyProbe"
		_latency.role = "host" if get_parent().opts.has("host") else latency_role
		_latency.prop_id = target_id
		_latency.write = _write
		_latency.stop_at = exit_after - 1.5 if exit_after > 0.0 else 0.0
		add_child(_latency)
	Roomcode.session_ended.connect(func(r: String): _write({"event": "session_ended", "reason": r, "t": snappedf(_t, 0.01)}))
	Roomcode.session_started.connect(func(h: bool): _write({"event": "session_started", "host": h, "t": snappedf(_t, 0.01)}))
	Roomcode.peer_rejoined.connect(func(id: int, prev: int): _write({"event": "peer_rejoined", "id": id, "prev": prev, "score": int(Roomcode.persist(id).get("score", 0)), "t": snappedf(_t, 0.01)}))
	Roomcode.kicked.connect(func(r: String): _write({"event": "kicked", "reason": r, "t": snappedf(_t, 0.01)}))
	# A level change frees every entity: restart the routine like game code would.
	Roomcode.level_loaded.connect(func(index: int):
		_write({"event": "level_loaded", "index": index, "t": snappedf(_t, 0.01)})
		if _phase != "wait" and mode != "rejoin":   # a rejoin reloads the level mid-routine on purpose
			_set_phase("wait"))

func _me() -> Node3D:
	var p := Roomcode.find_player(Roomcode.local_id)
	return p.body if p else null

func _prop() -> NetProp:
	var p := Roomcode.registry.get_entity(target_id) as NetProp
	if p == null:
		# Track the lowest-id prop that exists.
		var best := 0
		for e in Roomcode.registry.all():
			if e is NetProp and (best == 0 or e.net_id < best):
				best = e.net_id
		if best != 0:
			target_id = best
			p = Roomcode.registry.get_entity(best) as NetProp
	return p

func _voice() -> NetVoice:
	return get_parent().get_node_or_null("Voice") as NetVoice

## Synthetic speech: feed a 440 Hz tone as microphone input for 5 s starting at t=3.
func _feed_voice(delta: float) -> void:
	var v := _voice()
	if v == null or not v.available or not Roomcode.active or Roomcode.local_id == 0:
		return
	if _t < 3.0 or _t > 8.0:
		return
	v.synthetic_talk = true
	var n: int = v._enc.get_required_input_chunk_size()
	var mix := float(AudioServer.get_input_mix_rate())
	if mix <= 0.0:
		mix = 48000.0
	# One 20 ms chunk per frame is plenty at 60+ fps; at low fps we fall behind, which is fine.
	var chunk := PackedVector2Array()
	chunk.resize(n)
	for i in n:
		var sample := sin(_sine_phase) * 0.4
		_sine_phase += TAU * 440.0 / mix
		chunk[i] = Vector2(sample, sample)
	v.feed_frames(chunk, false)

func _process(delta: float) -> void:
	_t += delta
	_log_t += delta
	if voice_sine:
		_feed_voice(delta)
	if exit_after > 0.0 and _t >= exit_after:
		if Roomcode.transport and Roomcode.transport.lag_sim:
			print("lagsim type_stats: " + JSON.stringify(Roomcode.transport.lag_sim.type_stats))
		if Roomcode.transport is NetENetTransport:
			for pid in ([1] if not Roomcode.is_host else Roomcode.peers.keys()):
				if pid != Roomcode.local_id:
					print("enet peer %d stats: %s" % [pid, JSON.stringify((Roomcode.transport as NetENetTransport).peer_stats(pid))])
		_write({"event": "exit"})
		if _log:
			_log.close()
		get_tree().quit()
		return
	if screenshot_path != "" and DisplayServer.get_name() != "headless":
		if (_shots_taken == 0 and _t >= screenshot_at) or (_shots_taken == 1 and _t >= screenshot_at + 1.5):
			_shots_taken += 1
			_take_screenshot(screenshot_path if _shots_taken == 1 else screenshot_path.get_basename() + "_2." + screenshot_path.get_extension())
	_stat_t += delta
	if _stat_t >= (0.2 if _t < 4.0 else 2.0) and Roomcode.debug_ping and Roomcode.transport is NetENetTransport and Roomcode.active and not Roomcode.is_host:
		_stat_t = 0.0
		var st: Dictionary = (Roomcode.transport as NetENetTransport).peer_stats(1)
		print("enet t=%.1f thr=%d lastrtt=%d lastvar=%d rtt=%d var=%d epoch=%d cnt=%d" % [_t, st.get("throttle", -1), st.get("last_rtt", -1), st.get("last_var", -1), st.get("rtt", -1), st.get("rtt_var", -1), st.get("epoch", -1), st.get("counter", -1)])
	if _log_t >= 0.1 and mode != "latency":
		_log_t = 0.0
		_hook_remote_triggers()
		var p := _prop()
		if p and p.rb:
			_write({"t": snappedf(_t, 0.01), "id": target_id, "pos": [snappedf(p.rb.global_position.x, 0.001), snappedf(p.rb.global_position.y, 0.001), snappedf(p.rb.global_position.z, 0.001)], "state": p.state, "holder": p.holder, "phase": _phase, "rtt": snappedf(Roomcode.time.rtt_ms, 1), "tick": Roomcode.time.tick, "fps": int(Engine.get_frames_per_second()), "in_bps": int(Roomcode.stats["in_bps"]), "out_bps": int(Roomcode.stats["out_bps"]), "peers": Roomcode.peers.size(), "snap": [Roomcode.stats_snapshot["entries"], Roomcode.stats_snapshot["deferred"], Roomcode.stats_snapshot["packets"]], "states": _state_counts(), "holders": p.holders.size() if p.state == NetSchema.PropState.CO_HELD else (1 if p.holder != 0 else 0), "voice": _voice_stats(), "alive": _alive(), "remote": _remote_info(), "spect": _spectating(), "chat": get_parent().chat_log.size(), "scores": _scores()})
	match mode:
		"grab_throw":
			_grab_throw(delta)
		"grab_hold_quit":
			_grab_hold_quit(delta)
		"contest":
			_contest(delta)
		"walk":
			_walk(delta)
		"cohold":
			_cohold(delta)
		"hazard":
			_hazard(delta)
		"rejoin":
			_rejoin(delta)

func _cohold(delta: float) -> void:
	# Approach the heavy prop (target_id), request the co-carry, once confirmed walk +X for 3 s, let go.
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 2.0:
				_set_phase("approach")
		"approach":
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 2.0:
				ctrl.bot_move = Vector2(0, -1)
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "cohold_requested", "t": snappedf(_t, 0.01)})
					_set_phase("confirm")
		"confirm":
			if prop.holders.has(Roomcode.local_id):
				_write({"event": "cohold_confirmed", "holders": prop.holders.size(), "t": snappedf(_t, 0.01)})
				_set_phase("drag")
			elif _phase_t > 3.0:
				_write({"event": "cohold_timeout"})
				_set_phase("done")
		"drag":
			_face(ctrl, Vector3(1, 0, 0))
			ctrl.head.rotation.x = 0.0
			ctrl.bot_move = Vector2(0, -1)
			if _phase_t > 3.0:
				ctrl.bot_move = Vector2.ZERO
				ctrl.grabber.drop()
				_write({"event": "cohold_released", "t": snappedf(_t, 0.01)})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _walk(delta: float) -> void:
	# Face +Z (toward the prop grid) and sprint through it for 8 s, then stop. Exercises pushing and
	# the snapshot priority accumulator with many props moving at once.
	_phase_t += delta
	var me := _me()
	if me == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 2.0:
				_set_phase("walk")
		"walk":
			_face(ctrl, Vector3(0, 0, 1))
			ctrl.bot_move = Vector2(0, -1)
			if _phase_t > 8.0:
				_set_phase("turn")
		"turn":
			_face(ctrl, Vector3(0, 0, -1))
			ctrl.bot_move = Vector2(0, -1)
			if _phase_t > 8.0:
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _grab_hold_quit(delta: float) -> void:
	# Approach, grab, keep holding until the process exits (holder-disconnect test).
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 1.0:
				_set_phase("approach")
		"approach":
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 1.8:
				ctrl.bot_move = Vector2(0, -1)
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "grabbed", "t": snappedf(_t, 0.01)})
					_set_phase("hold")
		"hold":
			ctrl.bot_move = Vector2.ZERO

func _contest(delta: float) -> void:
	# Approach; try to grab at t=4 (expect denial while another client holds it); try again at 8.5
	# (holder has quit by then); throw at 10.
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 1.0:
				_set_phase("approach")
		"approach":
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			ctrl.bot_move = Vector2(0, -1) if to.length() > 2.2 else Vector2.ZERO
			if _t >= 3.0:
				var ok: bool = ctrl.grabber.grab_prop(prop)
				_write({"event": "grab_attempt", "n": 1, "optimistic": ok, "t": snappedf(_t, 0.01)})
				_set_phase("check1")
		"check1":
			ctrl.bot_move = Vector2.ZERO
			if _phase_t >= 1.0:
				_write({"event": "grab_result", "n": 1, "held": ctrl.grabber.held != null, "state": prop.state, "holder": prop.holder, "t": snappedf(_t, 0.01)})
				_set_phase("wait2")
		"wait2":
			if _t >= 11.0:
				var to: Vector3 = prop.rb.global_position - me.global_position
				to.y = 0.0
				_face(ctrl, to)
				var ok: bool = ctrl.grabber.grab_prop(prop)
				_write({"event": "grab_attempt", "n": 2, "optimistic": ok, "t": snappedf(_t, 0.01)})
				_set_phase("check2")
		"check2":
			if _phase_t >= 1.0:
				_write({"event": "grab_result", "n": 2, "held": ctrl.grabber.held != null, "state": prop.state, "holder": prop.holder, "t": snappedf(_t, 0.01)})
				_set_phase("carry")
		"carry":
			_face(ctrl, Vector3(1, 0, 0))
			ctrl.head.rotation.x = 0.35
			if _phase_t > 0.5:
				ctrl.grabber.throw()
				_write({"event": "thrown", "t": snappedf(_t, 0.01)})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _grab_throw(delta: float) -> void:
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me  # untyped: script members (bot_move, grabber, head) are accessed dynamically
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 2.0:
				_set_phase("approach")
		"approach":
			var to := prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 1.8:
				ctrl.bot_move = Vector2(0, -1)  # forward
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "grabbed", "t": snappedf(_t, 0.01)})
					_set_phase("carry")
				elif _phase_t > 8.0:
					_write({"event": "grab_failed"})
					_set_phase("done")
		"carry":
			# Turn to face +X (throw direction) and walk a little while carrying.
			_face(ctrl, Vector3(1, 0, 0))
			ctrl.head.rotation.x = 0.35
			ctrl.bot_move = Vector2(0, -1) if _phase_t < 0.8 else Vector2.ZERO
			if _phase_t > 1.5:
				ctrl.grabber.throw()
				_write({"event": "thrown", "t": snappedf(_t, 0.01), "rtt": snappedf(Roomcode.time.rtt_ms, 1), "tick": Roomcode.time.tick, "pos": [me.global_position.x, me.global_position.y, me.global_position.z]})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _hazard(delta: float) -> void:
	# Grab prop 1, walk toward the pit, throw it in (the throw leaves the world: it goes home), walk
	# into the pit ourselves (fall: respawn at the spawn point), then walk into the hazard zone (die,
	# spectate, respawn after the sample's delay).
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null:
		return
	var ctrl = me
	var np: NetPlayer = ctrl.net
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and _t > 2.0:
				_hook_remote_triggers()
				_set_phase("approach")
		"approach":
			if prop == null or prop.rb == null:
				return
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 1.8:
				ctrl.bot_move = Vector2(0, -1)
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "grabbed", "t": snappedf(_t, 0.01)})
					_set_phase("topit")
				elif _phase_t > 8.0:
					_write({"event": "grab_failed"})
					_set_phase("done")
		"topit":
			var to: Vector3 = Warehouse.pit_center() - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			ctrl.head.rotation.x = -0.35   # aim down into the pit
			ctrl.bot_move = Vector2(0, -1) if to.length() > 3.2 else Vector2.ZERO
			if to.length() <= 3.2 or _phase_t > 10.0:
				ctrl.throw()
				_write({"event": "thrown_into_pit", "t": snappedf(_t, 0.01), "pos": [me.global_position.x, me.global_position.y, me.global_position.z]})
				_set_phase("wait_home")
		"wait_home":
			ctrl.bot_move = Vector2.ZERO
			if prop and prop.rb and prop.state == NetSchema.PropState.AT_REST and prop.rb.global_position.distance_to(prop.home.origin) < 0.5:
				_write({"event": "prop_home", "t": snappedf(_t, 0.01)})
				_set_phase("fall")
			elif _phase_t > 8.0:
				_write({"event": "prop_home_timeout", "state": prop.state if prop else -1})
				_set_phase("fall")
		"fall":
			var to: Vector3 = Warehouse.pit_center() - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			ctrl.head.rotation.x = 0.0
			ctrl.bot_move = Vector2(0, -1)
			if me.global_position.y < -2.0:
				_write({"event": "fell", "t": snappedf(_t, 0.01)})
				ctrl.bot_move = Vector2.ZERO
				_set_phase("after_fall")
			elif _phase_t > 8.0:
				_write({"event": "fall_timeout"})
				_set_phase("tozap")
		"after_fall":
			if me.global_position.y > -0.5 and me.global_position.distance_to(np.spawn_position) < 1.5:
				_write({"event": "respawned_from_fall", "t": snappedf(_t, 0.01)})
				_set_phase("tozap")
			elif _phase_t > 6.0:
				_write({"event": "fall_respawn_timeout", "pos": [me.global_position.x, me.global_position.y, me.global_position.z]})
				_set_phase("tozap")
		"tozap":
			var to: Vector3 = Warehouse.hazard_center() - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			ctrl.bot_move = Vector2(0, -1)
			if not np.alive:
				ctrl.bot_move = Vector2.ZERO
				_write({"event": "died", "t": snappedf(_t, 0.01)})
				_set_phase("dead")
			elif _phase_t > 10.0:
				_write({"event": "zap_timeout"})
				_set_phase("done")
		"dead":
			if _phase_t > 0.5 and not _logged_spect:
				_logged_spect = true
				_write({"event": "spectating", "target": _spectating(), "t": snappedf(_t, 0.01)})
			if np.alive:
				_write({"event": "respawned", "t": snappedf(_t, 0.01), "spect": _spectating()})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _scores() -> Dictionary:
	var out := {}
	var sb: NetState = get_parent().scoreboard()
	if sb:
		for k in sb.values:
			if String(k).begins_with("score:"):
				out[String(k).trim_prefix("score:")] = sb.values[k]
	return out

var _spawn_before := Vector3.ZERO
var _my_id_before := 0

func _score_of(peer: int) -> int:
	var sb: NetState = get_parent().scoreboard()
	return int(sb.get_value("score:%d" % peer, -1)) if sb else -1

func _rejoin(delta: float) -> void:
	# Chat over @rpc, score three throws through named events, leave, rejoin, and check the host
	# restored the score and the spawn slot for the returning identity.
	_phase_t += delta
	var me := _me()
	var main = get_parent()
	match _phase:
		"wait":
			if Roomcode.active and Roomcode.local_id > 0 and me and _t > 2.0:
				_spawn_before = me.global_position
				_my_id_before = Roomcode.local_id
				main.chat.rpc_id(1, "hello from %d" % Roomcode.local_id)
				for i in 3:
					Roomcode.send_event("threw", [1], 1)
				_set_phase("scored")
		"scored":
			if _score_of(_my_id_before) == 3:
				_write({"event": "score_seen", "score": 3, "t": snappedf(_t, 0.01)})
				_set_phase("leave")
			elif _phase_t > 4.0:
				_write({"event": "score_timeout", "score": _score_of(_my_id_before)})
				_set_phase("leave")
		"leave":
			if _phase_t > 1.0:
				Roomcode.leave("left")
				_set_phase("gone")
		"gone":
			if _phase_t > 2.0:
				main._join()
				_write({"event": "rejoining", "t": snappedf(_t, 0.01)})
				_set_phase("back")
		"back":
			if Roomcode.active and Roomcode.local_id > 0 and Roomcode.local_id != _my_id_before and me:
				var restored := _score_of(Roomcode.local_id)
				var same_slot := Vector2(me.global_position.x, me.global_position.z).distance_to(Vector2(_spawn_before.x, _spawn_before.z)) < 0.75
				_write({"event": "rejoined", "id": Roomcode.local_id, "prev": _my_id_before, "score": restored, "same_slot": same_slot, "t": snappedf(_t, 0.01)})
				if restored == 3:
					main.chat.rpc_id(1, "back as %d" % Roomcode.local_id)
					_set_phase("done")
				elif _phase_t > 6.0:
					_set_phase("done")
			elif _phase_t > 10.0:
				_write({"event": "rejoin_timeout", "active": Roomcode.active, "id": Roomcode.local_id})
				_set_phase("done")
		"done":
			pass

func _take_screenshot(path: String) -> void:
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var err := img.save_png(path)
	_write({"event": "screenshot", "path": path, "err": err, "t": snappedf(_t, 0.01)})

func _face(ctrl: Node3D, dir: Vector3) -> void:
	if dir.length() < 0.001:
		return
	ctrl.rotation.y = atan2(-dir.x, -dir.z)

func _set_phase(p: String) -> void:
	_phase = p
	_phase_t = 0.0

## An event from another node (the harness: tables, host silence, a freeze), written like the bot's own.
func log_event(event: String, extra: Dictionary = {}) -> void:
	var d := {"event": event, "t": snappedf(_t, 0.01)}
	d.merge(extra)
	_write(d)

func _write(d: Dictionary) -> void:
	var line := JSON.stringify(d)
	if _log:
		if _log.is_open():   # closed on exit; the latency probe may still write in that frame
			_log.store_line(line)
			_log.flush()
	else:
		print("bot: " + line)
func _state_counts() -> Array:
	var c := [0, 0, 0, 0, 0]
	for e in Roomcode.registry.all():
		if e is NetProp and e.state >= 0 and e.state < 5:
			c[e.state] += 1
	return c
func _voice_stats() -> Array:
	var v := _voice()
	if v == null or not v.available:
		return []
	var q := 0
	for peer in v._outputs:
		q = maxi(q, v.queue_frames(peer))
	return [v.stats["tx"], v.stats["rx"], v.stats["relayed"], v.talkers().size(), q]

var _logged_spect := false
var _hooked_triggers := {}

func _alive() -> bool:
	var p := Roomcode.find_player(Roomcode.local_id)
	return p.alive if p else true

## The first remote player: alive flag and what its AnimationPlayer is doing.
func _remote_info() -> Array:
	for e in Roomcode.registry.all():
		if e is NetPlayer and e.owner_peer != Roomcode.local_id and is_instance_valid(e.body):
			var ap := e.body.get_node_or_null("Anim") as AnimationPlayer
			return [e.owner_peer, e.alive, ap.current_animation if ap else ""]
	return []

func _spectating() -> int:
	var sp := get_parent().get_node_or_null("Spectator") as NetSpectator
	return sp.target_peer if sp and sp.spectating else 0

## Log one-shot animations arriving on remote copies (proves ANIM_TRIGGER relays).
func _hook_remote_triggers() -> void:
	for e in Roomcode.registry.all():
		if e is NetPlayer and e.owner_peer != Roomcode.local_id and e.anim and not _hooked_triggers.has(e.owner_peer):
			_hooked_triggers[e.owner_peer] = true
			var who: int = e.owner_peer
			e.anim.triggered.connect(func(n: String): _write({"event": "remote_trigger", "from": who, "name": n, "t": snappedf(_t, 0.01)}))

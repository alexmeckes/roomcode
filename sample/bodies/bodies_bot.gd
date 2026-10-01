extends Node
## Scripted player and logger for the bodies sample (`--bot`), used by
## test/integration/scenario_bodies.sh and read by test/integration/compare_bodies.py. Not game code.
##   Input: holds right, then left, 1.2 s each (phase by peer id), and taps jump for one rendered frame
##     every 0.9 s, through NetInput.override_bits.
##   --log=path (JSON lines). Host, every tick: {"tick", "id", "pos"} for every NetBody (the state that
##     tick carried; clients draw it at that tick), and at exit the NetBody entry sizes. Clients, every
##     rendered frame after the proxies were placed: {"t", "id", "rt": drawn tick, "pos", "m": mode}.
##     Everyone, every second: {"event": "bw", "in_bps", "out_bps", "peers", "bodies", "entries_per_s"
##     (host: NetBody snapshot entries written in that second)}.
##   --exit-after=sec  --no-compact (plane bodies send the 25-byte 3D state: the byte comparison)

var log_path := ""
var exit_after := 0.0
var _f: FileAccess
var _t := 0.0
var _bw_t := 0.0
var _sent_before := 0
var _game: Node

func _ready() -> void:
	_game = get_parent()
	Engine.max_fps = 60
	process_priority = 1000   # clients: after NetBody placed the proxies (-20)
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--log="): log_path = a.substr(6)
		elif a.begins_with("--exit-after="): exit_after = float(a.substr(13))
	if "--no-compact" in OS.get_cmdline_user_args():
		# NetBody reads `compact` in _ready right after registering: entity_added comes first.
		Roomcode.entity_added.connect(func(e: NetEntity):
			if e is NetBody:
				(e as NetBody).compact = false)
	if log_path != "":
		_f = FileAccess.open(log_path, FileAccess.WRITE)
	Roomcode.time.ticked.connect(_on_tick)   # after the session's handler: this tick went out
	Roomcode.session_started.connect(func(is_host: bool): _log({"event": "started", "host": is_host, "id": Roomcode.local_id}))

func _bodies() -> Array:
	var out := []
	for e in Roomcode.registry.all():
		if e is NetBody:
			out.append(e)
	return out

func _on_tick(tick: int) -> void:
	if not Roomcode.is_host or _f == null:
		return
	for e: NetBody in _bodies():
		var p: Vector3 = e.sent_state[0] if e.sent_tick == tick else NetEntity.rigid_state(e.rb)[0]
		_f.store_line(JSON.stringify({"tick": tick, "id": e.net_id, "pos": [snappedf(p.x, 0.0001), snappedf(p.y, 0.0001), snappedf(p.z, 0.0001)]}))

func _process(delta: float) -> void:
	_t += delta
	var inp: NetInput = _game.input
	if Roomcode.active and Roomcode.local_id > 0:
		var phase := float(Roomcode.local_id % 7) * 0.37
		var hold := 2 if fmod(_t + phase, 2.4) < 1.2 else 1
		var tap := 4 if fmod(_t + phase, 0.9) < delta else 0
		inp.override_bits = hold | tap
	if _f and Roomcode.active and not Roomcode.is_host:
		for e: NetBody in _bodies():
			if e.drawn_tick >= 0.0:
				var p := e.rb.global_position
				_f.store_line(JSON.stringify({"t": Time.get_ticks_msec(), "id": e.net_id, "rt": snappedf(e.drawn_tick, 0.0001),
					"pos": [snappedf(p.x, 0.0001), snappedf(p.y, 0.0001), snappedf(p.z, 0.0001)], "m": e.drawn_mode}))
	_bw_t += delta
	if _bw_t >= 1.0 and Roomcode.active:
		_bw_t = 0.0
		var sent := 0
		for e: NetBody in _bodies():
			sent += e.sent_count
		_log({"event": "bw", "in_bps": Roomcode.stats["in_bps"], "out_bps": Roomcode.stats["out_bps"], "peers": Roomcode.peers.size(),
			"bodies": _bodies().size(), "entries_per_s": sent - _sent_before})
		_sent_before = sent
	if exit_after > 0.0 and _t >= exit_after:
		exit_after = 0.0
		if Roomcode.is_host:
			var entries := 0
			var bytes := 0
			for e: NetBody in _bodies():
				entries += e.sent_count
				bytes += e.sent_bytes
			_log({"event": "entries", "bodies": _bodies().size(), "entries": entries, "bytes": bytes, "tick_rate": Roomcode.time.tick_rate,
				"state_size": (_bodies()[0] as NetBody).state_size() if not _bodies().is_empty() else 0})
		_log({"event": "exit"})
		if _f:
			_f.flush()
		Roomcode.leave()
		get_tree().quit()

func _log(d: Dictionary) -> void:
	if _f:
		_f.store_line(JSON.stringify(d))

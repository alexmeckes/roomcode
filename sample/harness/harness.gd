extends Node
## Dev harness for the sample: fills Main.opts from the command line (or the URL on the web),
## adds a scripted bot, and runs timed actions. Nothing in here is game code; it sits as the first
## child of Main so it runs before Main's _ready.
##
## Args after "--" (or URL query keys on the web, e.g. index.html?host&transport=webrtc):
##   --host | --join[=address]  --transport=enet|webrtc|steam  --port=N  --signal=wss://...
##   --code=ROOM  --ice=all|relay  --lag=ms  --jitter=ms  --loss=0.05  --name=str  --ptt
##   --bot=observer|grab_throw|grab_hold_quit|contest|walk|cohold|hazard|rejoin  --log=path
##   --exit-after=sec  --screenshot=path.png [--screenshot-at=sec]  --world-bound=m  --props=N
##   --code-file=path (write the room code / lobby id there)  --kick-at=sec  --leave-at=sec
##   --change-level-at=sec  --debug-ping  --debug-dispatch  --no-lagsim
##   --log-hud  (print the HUD lines every second; the only way to read them in a browser console)
##   Netcode settings, for comparisons (every peer of a run takes the same): --tick-rate=N
##   --tick-mode=free|after_physics  --tick-in-physics (the older name of after_physics)
##   --interpolation=fixed|adaptive  --delay-ticks=N (roomcode/interpolation_delay_ticks)
##   --bot=latency --latency-role=driver|observer (clients; the host flies the probe prop)
##   Public tables (WebRTC, the default transport for these; Main does the work, see its header):
##   --public=POOL (host a listed table) --from=CODE (the table it replaces)
##   --quick=POOL[,POOL] (join the best listed table, host one in the first pool when none fits)
##   --avoid=CODE[,CODE] --follow=CODE (steer that search) --regroup=host|follow (what a guest does
##   when its table's host leaves). With --public or --quick the bot logs a "table" event per table and
##   a "host_silent" event each second the host stays silent.
##   --freeze-at=S [--freeze-for=S] stalls the whole game loop for S seconds (default 5), a host that froze

var main: Node
var opts := {}
var _t := 0.0
var _kick_at := -1.0
var _leave_at := -1.0
var _change_level_t := -1.0
var _freeze_at := -1.0
var _freeze_for := 5.0
var _log_tables := false   ## --public or --quick: log tables and host silence
var _silent_step := 0
var _bot: Node

func _ready() -> void:
	main = get_parent()
	_parse()
	main.opts = opts
	_apply_netcode_settings()
	if opts.has("world-bound"):
		ProjectSettings.set_setting("roomcode/world_bound", float(opts["world-bound"]))
	_kick_at = float(opts.get("kick-at", -1.0))
	_leave_at = float(opts.get("leave-at", -1.0))
	_change_level_t = float(opts.get("change-level-at", -1.0))
	_freeze_at = float(opts.get("freeze-at", -1.0))
	_freeze_for = float(opts.get("freeze-for", _freeze_for))
	_log_tables = opts.has("public") or opts.has("quick")
	Roomcode.debug_ping = opts.has("debug-ping")
	Roomcode.debug_dispatch = opts.has("debug-dispatch")
	Roomcode.session_started.connect(_on_session_started)
	if opts.has("bot"):
		var b := preload("res://sample/harness/bot.gd").new()
		b.name = "Bot"
		b.mode = String(opts["bot"])
		b.log_path = String(opts.get("log", ""))
		b.exit_after = float(opts.get("exit-after", 0.0))
		b.screenshot_path = String(opts.get("screenshot", ""))
		b.screenshot_at = float(opts.get("screenshot-at", 4.0))
		main.add_child.call_deferred(b)
		_bot = b

## Netcode settings from the options, before the level (and its entities) load. The session's clock
## already exists (the autoload is ready first), so it is updated too. Written through set() so a
## build without a setting ignores it (the latency probe measures older builds with this harness).
func _apply_netcode_settings() -> void:
	if opts.has("tick-rate"):
		var r := int(opts["tick-rate"])
		ProjectSettings.set_setting("roomcode/tick_rate", r)
		Roomcode.time.tick_rate = r
		Roomcode.time.tick_dt = 1.0 / float(r)
	if opts.has("delay-ticks"):
		ProjectSettings.set_setting("roomcode/interpolation_delay_ticks", int(opts["delay-ticks"]))
	if opts.has("tick-mode"):
		ProjectSettings.set_setting("roomcode/tick_mode", String(opts["tick-mode"]))
		Roomcode.time.set("tick_mode", String(opts["tick-mode"]))
	if opts.has("tick-in-physics"):
		ProjectSettings.set_setting("roomcode/tick_in_physics", true)
		Roomcode.time.set("tick_in_physics", true)
	if opts.has("interpolation"):
		ProjectSettings.set_setting("roomcode/interpolation", String(opts["interpolation"]))
		Roomcode.set("interpolation", String(opts["interpolation"]))

## `--key=value` and `--flag` from the command line; `?key=value&flag` from the URL on the web.
func _parse() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--"):
			_put(a.substr(2))
	if OS.has_feature("web"):
		var q: String = str(JavaScriptBridge.eval("window.location.search", true))
		for part in q.trim_prefix("?").split("&", false):
			_put(part.uri_decode())
		# Browsers only have WebRTC. A bare ?code=ABC123 is an invite link: join that room.
		if not opts.has("transport"):
			opts["transport"] = "webrtc"
		if opts.has("code") and not opts.has("host"):
			opts["join"] = true

func _put(kv_text: String) -> void:
	var kv := kv_text.split("=", true, 1)
	if kv[0] != "":
		opts[kv[0]] = kv[1] if kv.size() > 1 else true

func _on_session_started(is_host: bool) -> void:
	if opts.has("ptt") and main.has_node("Voice"):
		main.get_node("Voice").mode = NetVoice.Mode.PUSH_TO_TALK
	if Roomcode.debug_ping and Roomcode.transport and Roomcode.transport.lag_sim:
		Roomcode.transport.lag_sim.debug_counts = true
	var cf := String(opts.get("code-file", ""))
	if _log_tables and not is_host:
		_log_table(String(Roomcode.transport.get("room_code")), false)
	if Roomcode.transport and Roomcode.transport.has_signal("room_created"):
		Roomcode.transport.room_created.connect(func(code: String):
			print("room code: " + code)
			if _log_tables:
				_log_table(code, true)
			if cf != "":
				var f := FileAccess.open(cf, FileAccess.WRITE)
				if f:
					f.store_string(code)
					f.close())

var _hud_t := 0.0

func _process(delta: float) -> void:
	_t += delta
	if opts.has("log-hud"):
		_hud_t += delta
		if _hud_t >= 1.0:
			_hud_t = 0.0
			var hud := main.get_node_or_null("HUD") as NetHud
			if hud:
				print("hud: " + " | ".join(hud.lines()))
			print("peers: %s  registry: %d  active=%s host=%s bound=%s" % [str(Roomcode.peers.keys()), Roomcode.registry.count(), Roomcode.active, Roomcode.is_host, Roomcode._peer_bound])
	if _log_tables and Roomcode.active and not Roomcode.is_host:
		var silent := Roomcode.host_silent_s()
		if int(silent) != _silent_step:
			_silent_step = int(silent)
			_event("host_silent", {"s": snappedf(silent, 0.1)})
	if _kick_at >= 0.0 and _t >= _kick_at and Roomcode.is_host:
		_kick_at = -1.0
		for id in Roomcode.peers:
			if id != 1:
				print("harness: kicking %d" % id)
				Roomcode.kick(id, "kicked")
				break
	if _leave_at >= 0.0 and _t >= _leave_at and Roomcode.active:
		_leave_at = -1.0
		print("harness: leaving")
		Roomcode.leave("left")
	if _change_level_t >= 0.0 and _t >= _change_level_t and Roomcode.is_host:
		_change_level_t = -1.0
		print("harness: changing level (reload)")
		Roomcode.change_level(0)
	if _freeze_at >= 0.0 and _t >= _freeze_at:
		_freeze_at = -1.0
		print("harness: freezing for %.1f s" % _freeze_for)
		_event("freeze", {"for": _freeze_for})
		OS.delay_msec(int(_freeze_for * 1000.0))

## A table the session is at (its code is known): where, as host or guest, how it was reached.
func _log_table(code: String, host: bool) -> void:
	var info: Dictionary = Roomcode.transport.room_info if Roomcode.transport else {}
	_event("table", {"code": code, "host": host, "listed": bool(info.get("listed", false)), "via": main.table_via})

## Print a harness event and, with a bot, write it to the bot's log like the bot's own events.
func _event(event: String, extra: Dictionary) -> void:
	print("harness: %s %s" % [event, JSON.stringify(extra)])
	if _bot:
		_bot.log_event(event, extra)

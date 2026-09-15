extends Node
## Sample entry point and dev harness.
## Args after "--": --host | --join[=address] [--transport=enet|webrtc] [--port=N] [--signal=ws://host:port]
##                 [--code=ROOM] [--code-file=path] [--ice=all|relay] [--lag=ms] [--jitter=ms] [--loss=0.05]
##                 [--name=str] [--bot=observer|grab_throw|...] [--log=path] [--exit-after=sec] [--world-bound=m]
##                 [--kick-at=sec] (host kicks the first client) [--leave-at=sec] (this peer leaves)
## Feature tags "host" / "client" (editor: Debug > Customize Run Instances) do the same.

@export var player_scene: PackedScene = preload("res://sample/player/player.tscn")
@export var warehouse_scene: PackedScene = preload("res://sample/levels/warehouse.tscn")
var _change_level_t := -1.0
var _t := 0.0
var _kick_at := -1.0
var _leave_at := -1.0
var _last_threw_from := 0
var chat_log: Array[String] = []   ## what @rpc chat() delivered here (bots read it)

var opts := {}
var menu: Control
var lobby: NetLobby

func _ready() -> void:
	_parse_args()
	_setup_input()
	if opts.has("world-bound"):
		ProjectSettings.set_setting("netkit/world_bound", float(opts["world-bound"]))
	Net.level_container = $World
	Net.levels = [warehouse_scene]
	Net.load_level(0)
	Net.spawnable_scenes = [player_scene]
	Net.peer_joined.connect(_on_peer_joined)
	Net.peer_rejoined.connect(func(id: int, prev: int): print("main: peer %d rejoined (was %d), score %d" % [id, prev, int(Net.persist(id).get("score", 0))]))
	Net.level_ready.connect(_on_level_ready)
	Net.session_ended.connect(_on_session_ended)
	# Score: a client tells the host it threw; the host owns the scoreboard (NetState in the level)
	# and keeps each identity's score in Net.persist so a reconnecting player gets it back.
	Net.on_event("threw", _on_threw_event)
	Net.event_received.connect(func(n: String, args: Array, from: int): if n == "threw": _last_threw_from = from)
	_kick_at = float(opts.get("kick-at", -1.0))
	_leave_at = float(opts.get("leave-at", -1.0))
	_change_level_t = float(opts.get("change-level-at", -1.0))
	if opts.has("ptt"):
		$Voice.mode = NetVoice.Mode.PUSH_TO_TALK
	Net.debug_ping = opts.has("debug-ping")
	Net.debug_dispatch = opts.has("debug-dispatch")
	if opts.has("debug-ping"):
		Net.session_started.connect(func(_h): if Net.transport and Net.transport.lag_sim: Net.transport.lag_sim.debug_counts = true)
	# Lobby panel (Tab): members, ready flags, kick, and Start reloads the level for everyone.
	lobby = NetLobby.new()
	lobby.name = "Lobby"
	lobby.visible = false
	lobby.position = Vector2(12, 200)
	lobby.start_pressed.connect(func(): if Net.is_host: Net.change_level(0); lobby.visible = false)
	lobby.leave_pressed.connect(func(): Net.leave("left"); lobby.visible = false)
	$HUD.add_child(lobby)
	if opts.has("bot"):
		var b := preload("res://sample/bot.gd").new()
		b.name = "Bot"
		b.mode = String(opts["bot"])
		b.log_path = String(opts.get("log", ""))
		b.exit_after = float(opts.get("exit-after", 0.0))
		b.screenshot_path = String(opts.get("screenshot", ""))
		b.screenshot_at = float(opts.get("screenshot-at", 4.0))
		add_child(b)
	# Steam invites: launched from the overlay (+connect_lobby <id>) or accepted while running.
	var launch_lobby := NetSteamTransport.launch_lobby_from_args() if NetSteamTransport.is_available() else 0
	if NetSteamTransport.is_available():
		Engine.get_singleton("Steam").join_requested.connect(func(lobby: int, _friend: int):
			if Net.active:
				Net.leave("joining_invite")
			opts["transport"] = "steam"
			opts["code"] = str(lobby)
			opts.erase("host")
			if menu:
				menu.visible = false
			_join())
	if launch_lobby != 0:
		opts["transport"] = "steam"
		opts["code"] = str(launch_lobby)
		_join()
	elif OS.has_feature("host") or opts.has("host"):
		_host()
	elif OS.has_feature("client") or opts.has("join"):
		_join()
	else:
		_show_menu()

func _parse_args() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--"):
			var kv := a.substr(2).split("=", true, 1)
			opts[kv[0]] = kv[1] if kv.size() > 1 else true

func _make_transport() -> NetTransport:
	var kind := String(opts.get("transport", "enet"))
	if kind == "steam":
		if not NetSteamTransport.is_available():
			push_error("Steam transport unavailable: install GodotSteam (tools/fetch_extensions.sh godotsteam) and run Steam")
		var t := NetSteamTransport.new()
		t.room_created.connect(func(code: String):
			print("steam lobby: " + code)
			var cf := String(opts.get("code-file", ""))
			if cf != "":
				var f := FileAccess.open(cf, FileAccess.WRITE)
				if f:
					f.store_string(code)
					f.close())
		return t
	if kind == "webrtc":
		if not NetWebRTCTransport.is_available():
			push_error("WebRTC transport unavailable: install the webrtc-native extension (tools/fetch_extensions.sh webrtc)")
		var t := NetWebRTCTransport.new()
		t.room_created.connect(func(code: String):
			print("room code: " + code)
			var cf := String(opts.get("code-file", ""))
			if cf != "":
				var f := FileAccess.open(cf, FileAccess.WRITE)
				if f:
					f.store_string(code)
					f.close())
		return t
	return NetENetTransport.new()

func _lag_opts() -> Dictionary:
	return {
		"port": int(opts.get("port", NetENetTransport.DEFAULT_PORT)),
		"signal_url": String(opts.get("signal", NetSchema.signal_url())),
		"code": String(opts.get("code", "")),
		"ice_policy": String(opts.get("ice", "all")),
		"latency_ms": float(opts.get("lag", 0.0)),
		"jitter_ms": float(opts.get("jitter", 0.0)),
		"loss": float(opts.get("loss", 0.0)),
		"lag_sim": not opts.has("no-lagsim"),
	}

func _host() -> void:
	Net.player_name = String(opts.get("name", "host"))
	var err := Net.host(_make_transport(), _lag_opts())
	if err != OK:
		push_error("host failed: %d" % err)

func _join() -> void:
	Net.player_name = String(opts.get("name", "client"))
	var o := _lag_opts()
	var j = opts.get("join", true)
	o["address"] = String(j) if j is String else "127.0.0.1"
	if o["code"] == "" and j is String and String(j).length() == 6 and not String(j).contains("."):
		o["code"] = String(j)  # --join=ROOMCODE
	if o["code"] == "" and j is String and String(j).is_valid_int() and String(j).length() > 8:
		o["code"] = String(j)  # --join=<steam lobby id>
	var err := Net.join(_make_transport(), o)
	if err != OK:
		push_error("join failed: %d" % err)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_TAB and Net.active:
		lobby.visible = not lobby.visible
		if DisplayServer.get_name() != "headless":
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if lobby.visible else Input.MOUSE_MODE_CAPTURED

func _process(delta: float) -> void:
	_t += delta
	if _kick_at >= 0.0 and _t >= _kick_at and Net.is_host:
		_kick_at = -1.0
		for id in Net.peers:
			if id != 1:
				print("main: kicking %d" % id)
				Net.kick(id, "kicked")
				break
	if _leave_at >= 0.0 and _t >= _leave_at and Net.active:
		_leave_at = -1.0
		print("main: leaving")
		Net.leave("left")
	if _change_level_t >= 0.0 and _t >= _change_level_t and Net.is_host:
		_change_level_t = -1.0
		print("main: changing level (reload)")
		Net.change_level(0)

func _spawn_slot(id: int) -> int:
	# A returning player keeps their slot; otherwise slots go by join order, never by peer id:
	# random ids collide modulo the slot count and two capsules spawned inside each other cannot move.
	var p := Net.persist(id)
	if p.has("slot"):
		return int(p["slot"])
	var used := {}
	for other in Net.peers:
		if other != id and Net.persist(other).has("slot"):
			used[int(Net.persist(other)["slot"])] = true
	var slot := 0
	while used.has(slot):
		slot += 1
	p["slot"] = slot
	return slot

func scoreboard() -> NetState:
	return Net.level_root.get_node_or_null("Scoreboard/NetState") as NetState if Net.level_root else null

## Host: a peer reports a throw. Trusting it is fine for a sample; a real game validates.
func _on_threw_event(_prop_id: int) -> void:
	if not Net.is_host:
		return
	var from := _last_threw_from
	var sb := scoreboard()
	if sb == null or from == 0:
		return
	var key := "score:%d" % from
	var score := int(sb.get_value(key, 0)) + 1
	sb.set_value(key, score)
	Net.persist(from)["score"] = score

## Godot's own @rpc keeps working next to netkit's replication (same SceneMultiplayer).
@rpc("any_peer", "call_remote", "reliable")
func chat(msg: String) -> void:
	chat_log.append("%d: %s" % [multiplayer.get_remote_sender_id(), msg])
	print("chat from %d: %s" % [multiplayer.get_remote_sender_id(), msg])

func _on_peer_joined(id: int) -> void:
	if not Net.is_host:
		return
	# Scoreboard entry: restored from persist for a returning identity, else 0.
	var sb := scoreboard()
	if sb:
		sb.set_value("score:%d" % id, int(Net.persist(id).get("score", 0)))
		if Net.peers[id].has("rejoined_from"):
			sb.erase("score:%d" % int(Net.peers[id]["rejoined_from"]))
	if not Net._level_barrier_open:
		Net.spawn(0, id, Net.level_root.spawn_point(_spawn_slot(id)))

## Host: the level barrier opened (everyone loaded). Spawn a player for every peer in the level.
func _on_level_ready(_index: int) -> void:
	if not Net.is_host:
		return
	for id in Net.peers:
		if Net.peer_state(id) == NetSession.PeerState.IN_GAME and Net.find_player(id) == null:
			Net.spawn(0, id, Net.level_root.spawn_point(_spawn_slot(id)))

func _on_session_ended(reason: String) -> void:
	print("session ended: " + reason)
	if not opts.has("bot"):
		_show_menu()

func _show_menu() -> void:
	if menu:
		menu.visible = true
		return
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	menu = CenterContainer.new()
	menu.set_anchors_preset(Control.PRESET_FULL_RECT)
	var box := VBoxContainer.new()
	box.custom_minimum_size = Vector2(320, 0)
	menu.add_child(box)
	var title := Label.new(); title.text = "netkit sample"; box.add_child(title)
	var transport := OptionButton.new()
	transport.add_item("ENet (LAN / localhost)"); transport.add_item("WebRTC (room code via signaling)"); transport.add_item("Steam (lobby + invites)")
	transport.selected = {"enet": 0, "webrtc": 1, "steam": 2}.get(String(opts.get("transport", "enet")), 0)
	if not NetSteamTransport.is_available():
		transport.set_item_disabled(2, true)
	box.add_child(transport)
	var sig := LineEdit.new(); sig.placeholder_text = "signaling url (" + NetSchema.signal_url() + ")"; box.add_child(sig)
	var addr := LineEdit.new(); addr.placeholder_text = "address (127.0.0.1) or room code"; box.add_child(addr)
	var lag := LineEdit.new(); lag.placeholder_text = "simulated one-way lag ms (0)"; box.add_child(lag)
	var loss := LineEdit.new(); loss.placeholder_text = "simulated loss 0..1 (0)"; box.add_child(loss)
	var hostb := Button.new(); hostb.text = "Host"; box.add_child(hostb)
	var joinb := Button.new(); joinb.text = "Join"; box.add_child(joinb)
	var apply := func():
		opts["lag"] = lag.text if lag.text != "" else "0"
		opts["loss"] = loss.text if loss.text != "" else "0"
		opts["transport"] = ["enet", "webrtc", "steam"][transport.selected]
		if sig.text != "":
			opts["signal"] = sig.text
	hostb.pressed.connect(func():
		apply.call()
		menu.visible = false
		_host())
	joinb.pressed.connect(func():
		apply.call()
		opts["join"] = addr.text if addr.text != "" else "127.0.0.1"
		opts["code"] = addr.text if transport.selected >= 1 else ""
		menu.visible = false
		_join())
	var invite := Button.new(); invite.text = "Invite friends (Steam overlay)"; box.add_child(invite)
	invite.pressed.connect(func():
		if Net.transport and Net.transport.supports_invites():
			Net.transport.invite_overlay())
	$HUD.add_child(menu)

func _setup_input() -> void:
	_action("nk_forward", KEY_W); _action("nk_back", KEY_S)
	_action("nk_left", KEY_A); _action("nk_right", KEY_D)
	_action("nk_jump", KEY_SPACE); _action("nk_sprint", KEY_SHIFT); _action("nk_grab", KEY_E)
	_action("nk_talk", KEY_V); _action("nk_radio", KEY_R)
	if not InputMap.has_action("nk_throw"):
		InputMap.add_action("nk_throw")
		var mb := InputEventMouseButton.new(); mb.button_index = MOUSE_BUTTON_LEFT
		InputMap.action_add_event("nk_throw", mb)

func _action(name: String, key: Key) -> void:
	if InputMap.has_action(name):
		return
	InputMap.add_action(name)
	var ev := InputEventKey.new()
	ev.physical_keycode = key
	InputMap.action_add_event(name, ev)

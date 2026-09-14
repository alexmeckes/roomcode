extends Node
## Sample entry point and dev harness.
## Args after "--": --host | --join[=address] [--port=N] [--lag=ms] [--jitter=ms] [--loss=0.05]
##                 [--name=str] [--bot=observer|grab_throw] [--log=path] [--exit-after=sec]
## Feature tags "host" / "client" (editor: Debug > Customize Run Instances) do the same.

@export var player_scene: PackedScene = preload("res://sample/player/player.tscn")

var opts := {}
var menu: Control

func _ready() -> void:
	_setup_input()
	Net.level_root = $Level
	Net.spawnable_scenes = [player_scene]
	Net.peer_joined.connect(_on_peer_joined)
	Net.session_ended.connect(_on_session_ended)
	_parse_args()
	Net.debug_ping = opts.has("debug-ping")
	if opts.has("debug-ping"):
		Net.session_started.connect(func(_h): if Net.transport and Net.transport.lag_sim: Net.transport.lag_sim.debug_counts = true)
	if opts.has("bot"):
		var b := preload("res://sample/bot.gd").new()
		b.name = "Bot"
		b.mode = String(opts["bot"])
		b.log_path = String(opts.get("log", ""))
		b.exit_after = float(opts.get("exit-after", 0.0))
		b.screenshot_path = String(opts.get("screenshot", ""))
		b.screenshot_at = float(opts.get("screenshot-at", 4.0))
		add_child(b)
	if OS.has_feature("host") or opts.has("host"):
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

func _lag_opts() -> Dictionary:
	return {
		"port": int(opts.get("port", NetENetTransport.DEFAULT_PORT)),
		"latency_ms": float(opts.get("lag", 0.0)),
		"jitter_ms": float(opts.get("jitter", 0.0)),
		"loss": float(opts.get("loss", 0.0)),
		"lag_sim": not opts.has("no-lagsim"),
	}

func _host() -> void:
	Net.player_name = String(opts.get("name", "host"))
	var err := Net.host(NetENetTransport.new(), _lag_opts())
	if err != OK:
		push_error("host failed: %d" % err)

func _join() -> void:
	Net.player_name = String(opts.get("name", "client"))
	var o := _lag_opts()
	var j = opts.get("join", true)
	o["address"] = String(j) if j is String else "127.0.0.1"
	var err := Net.join(NetENetTransport.new(), o)
	if err != OK:
		push_error("join failed: %d" % err)

func _on_peer_joined(id: int) -> void:
	if Net.is_host:
		Net.spawn(0, id, $Level.spawn_point(id))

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
	var addr := LineEdit.new(); addr.placeholder_text = "address (127.0.0.1)"; box.add_child(addr)
	var lag := LineEdit.new(); lag.placeholder_text = "simulated one-way lag ms (0)"; box.add_child(lag)
	var loss := LineEdit.new(); loss.placeholder_text = "simulated loss 0..1 (0)"; box.add_child(loss)
	var hostb := Button.new(); hostb.text = "Host"; box.add_child(hostb)
	var joinb := Button.new(); joinb.text = "Join"; box.add_child(joinb)
	hostb.pressed.connect(func():
		opts["lag"] = lag.text if lag.text != "" else "0"
		opts["loss"] = loss.text if loss.text != "" else "0"
		menu.visible = false
		_host())
	joinb.pressed.connect(func():
		opts["lag"] = lag.text if lag.text != "" else "0"
		opts["loss"] = loss.text if loss.text != "" else "0"
		opts["join"] = addr.text if addr.text != "" else "127.0.0.1"
		menu.visible = false
		_join())
	$HUD.add_child(menu)

func _setup_input() -> void:
	_action("nk_forward", KEY_W); _action("nk_back", KEY_S)
	_action("nk_left", KEY_A); _action("nk_right", KEY_D)
	_action("nk_jump", KEY_SPACE); _action("nk_sprint", KEY_SHIFT); _action("nk_grab", KEY_E)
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

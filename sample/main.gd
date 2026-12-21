extends Node
## The sample game: a warehouse, first-person players who grab and throw boxes, a scoreboard, a
## lobby, voice. Hosts or joins over ENet, WebRTC (room codes) or Steam (lobbies). Everything
## test-related (command-line options, bots, timed kicks) lives in the Harness child node.
##
## `opts` is how the outside world configures this scene: the harness fills it from the command
## line or URL, the menu fills it from its fields. Keys: host, join, transport, port, signal, code,
## ice, lag, jitter, loss, name, no-lagsim. Feature tags "host" / "client" (editor: Debug >
## Customize Run Instances) work too.
##
## Public tables (WebRTC only, docs/concepts.md "Public tables and Quick Play"): `public=POOL` hosts a
## listed table; `quick=POOL[,POOL]` seats this player at the best listed table in those pools, first
## one preferred, and hosts a table of its own in the first pool when nothing fits; `avoid=CODE[,CODE]`
## and `follow=CODE` steer that search, `from=CODE` marks a hosted table as the one that replaced CODE.
## `regroup=host|follow` is what a guest does when its table's host is gone: host a new table with
## `from` = the old code, or search with `follow` = the old code and the old table in `avoid`.

@export var player_scene: PackedScene = preload("res://sample/player/player.tscn")
@export var warehouse_scene: PackedScene = preload("res://sample/levels/warehouse.tscn")
## A quick search waits this long (seconds) for the new host's table to be listed after `regroup=follow`.
const REGROUP_FOLLOW_DELAY_S := 1.5
## A quick join gives up on a table whose connection never opens within this many seconds of the joined frame.
const QUICK_CONNECT_TIMEOUT_S := 8.0

var _last_threw_from := 0
var chat_log: Array[String] = []   ## what @rpc chat() delivered here (bots read it)
var table_via := ""   ## how this table was reached: public, quick, quick_none, regroup_host, regroup_follow ("" for a private table); the harness logs it

var opts := {}
var menu: Control
var lobby: NetLobby

func _ready() -> void:
	_setup_input()
	Roomcode.level_container = $World
	Roomcode.levels = [warehouse_scene]
	Roomcode.load_level(0)
	Roomcode.spawnable_scenes = [player_scene]
	Roomcode.peer_joined.connect(_on_peer_joined)
	Roomcode.peer_rejoined.connect(func(id: int, prev: int): print("main: peer %d rejoined (was %d), score %d" % [id, prev, int(Roomcode.persist(id).get("score", 0))]))
	Roomcode.level_ready.connect(_on_level_ready)
	Roomcode.session_ended.connect(_on_session_ended)
	# Score: a client tells the host it threw; the host owns the scoreboard (NetState in the level)
	# and keeps each identity's score in Roomcode.persist so a reconnecting player gets it back.
	Roomcode.on_event("threw", _on_threw_event)
	Roomcode.event_received.connect(func(n: String, args: Array, from: int): if n == "threw": _last_threw_from = from)
	# Lobby panel (Tab): members, ready flags, kick, and Start reloads the level for everyone.
	lobby = NetLobby.new()
	lobby.name = "Lobby"
	lobby.visible = false
	lobby.position = Vector2(12, 200)
	lobby.start_pressed.connect(func(): if Roomcode.is_host: Roomcode.change_level(0); lobby.visible = false)
	lobby.leave_pressed.connect(func(): Roomcode.leave("left"); lobby.visible = false)
	$HUD.add_child(lobby)
	# Steam invites: launched from the overlay (+connect_lobby <id>) or accepted while running.
	var launch_lobby := NetSteamTransport.launch_lobby_from_args() if NetSteamTransport.is_available() else 0
	if NetSteamTransport.is_available():
		Engine.get_singleton("Steam").join_requested.connect(func(lobby: int, _friend: int):
			if Roomcode.active:
				Roomcode.leave("joining_invite")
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
	elif OS.has_feature("host") or opts.has("host") or opts.has("public"):
		table_via = "public" if opts.has("public") else ""
		_host()
	elif OS.has_feature("client") or opts.has("join") or opts.has("quick"):
		table_via = "quick" if opts.has("quick") else ""
		_join()
	else:
		_show_menu()

func _make_transport() -> NetTransport:
	var kind := String(opts.get("transport", "webrtc" if opts.has("public") or opts.has("quick") else "enet"))
	if kind == "steam":
		if not NetSteamTransport.is_available():
			push_error("Steam transport unavailable: install GodotSteam (tools/fetch_extensions.sh godotsteam) and run Steam")
		return NetSteamTransport.new()
	if kind == "webrtc":
		if not NetWebRTCTransport.is_available():
			push_error("WebRTC transport unavailable: install the webrtc-native extension (tools/fetch_extensions.sh webrtc)")
		return NetWebRTCTransport.new()
	return NetENetTransport.new()

## Transport options from `opts`; see NetOptions for the keys.
func _options() -> Dictionary:
	return {
		"port": int(opts.get("port", NetENetTransport.DEFAULT_PORT)),
		"signal_url": String(opts.get("signal", NetSchema.signal_url())),
		"code": String(opts.get("code", "")),
		"ice_policy": String(opts.get("ice", "all")),
		"latency_ms": float(opts.get("lag", 0.0)),
		"jitter_ms": float(opts.get("jitter", 0.0)),
		"loss": float(opts.get("loss", 0.0)),
		"lag_sim": not opts.has("no-lagsim"),
		"public": String(opts.get("public", "")),
		"from": String(opts.get("from", "")),
		"quick": _names("quick"),
		"avoid": _names("avoid"),
		"follow": String(opts.get("follow", "")),
		"connect_timeout_s": QUICK_CONNECT_TIMEOUT_S if opts.has("quick") else NetWebRTCTransport.CONNECT_TIMEOUT_S,
	}

func _host() -> void:
	Roomcode.player_name = String(opts.get("name", "host"))
	var err := Roomcode.host(_make_transport(), _options())
	if err != OK:
		push_error("host failed: %d" % err)

func _join() -> void:
	Roomcode.player_name = String(opts.get("name", "client"))
	var o := _options()
	var j = opts.get("join", true)
	o["address"] = String(j) if j is String else "127.0.0.1"
	if o["code"] == "" and j is String and String(j).length() == 6 and not String(j).contains("."):
		o["code"] = String(j)  # --join=ROOMCODE
	if o["code"] == "" and j is String and String(j).is_valid_int() and String(j).length() > 8:
		o["code"] = String(j)  # --join=<steam lobby id>
	var err := Roomcode.join(_make_transport(), o)
	if err != OK:
		push_error("join failed: %d" % err)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_TAB and Roomcode.active:
		lobby.visible = not lobby.visible
		if DisplayServer.get_name() != "headless":
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if lobby.visible else Input.MOUSE_MODE_CAPTURED

func _spawn_slot(id: int) -> int:
	# A returning player keeps their slot; otherwise slots go by join order, never by peer id:
	# random ids collide modulo the slot count and two capsules spawned inside each other cannot move.
	var p := Roomcode.persist(id)
	if p.has("slot"):
		return int(p["slot"])
	var used := {}
	for other in Roomcode.peers:
		if other != id and Roomcode.persist(other).has("slot"):
			used[int(Roomcode.persist(other)["slot"])] = true
	var slot := 0
	while used.has(slot):
		slot += 1
	p["slot"] = slot
	return slot

func scoreboard() -> NetState:
	return Roomcode.level_root.get_node_or_null("Scoreboard/NetState") as NetState if Roomcode.level_root else null

## Host: a peer reports a throw. Trusting it is fine for a sample; a real game validates.
func _on_threw_event(_prop_id: int) -> void:
	if not Roomcode.is_host:
		return
	var from := _last_threw_from
	var sb := scoreboard()
	if sb == null or from == 0:
		return
	var key := "score:%d" % from
	var score := int(sb.get_value(key, 0)) + 1
	sb.set_value(key, score)
	Roomcode.persist(from)["score"] = score

## Godot's own @rpc keeps working next to roomcode's replication (same SceneMultiplayer).
@rpc("any_peer", "call_remote", "reliable")
func chat(msg: String) -> void:
	chat_log.append("%d: %s" % [multiplayer.get_remote_sender_id(), msg])
	print("chat from %d: %s" % [multiplayer.get_remote_sender_id(), msg])

func _on_peer_joined(id: int) -> void:
	if not Roomcode.is_host:
		return
	# Scoreboard entry: restored from persist for a returning identity, else 0.
	var sb := scoreboard()
	if sb:
		sb.set_value("score:%d" % id, int(Roomcode.persist(id).get("score", 0)))
		if Roomcode.peers[id].has("rejoined_from"):
			sb.erase("score:%d" % int(Roomcode.peers[id]["rejoined_from"]))
	if not Roomcode._level_barrier_open:
		Roomcode.spawn(0, id, Roomcode.level_root.spawn_point(_spawn_slot(id)))

## Host: the level barrier opened (everyone loaded). Spawn a player for every peer in the level.
func _on_level_ready(_index: int) -> void:
	if not Roomcode.is_host:
		return
	for id in Roomcode.peers:
		if Roomcode.peer_state(id) == NetSession.PeerState.IN_GAME and Roomcode.find_player(id) == null:
			Roomcode.spawn(0, id, Roomcode.level_root.spawn_point(_spawn_slot(id)))

func _on_session_ended(reason: String) -> void:
	print("session ended: " + reason)
	var code = Roomcode.transport.get("room_code") if Roomcode.transport else ""
	if _play_on(reason, code if code is String else ""):
		return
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
	var web := OS.has_feature("web")
	var title := Label.new(); title.text = "Roomcode demo" if web else "roomcode sample"; box.add_child(title)
	if web:
		var hint := Label.new(); hint.text = "Host a room and share the code, or type a friend's code."
		hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART; hint.modulate = Color(1, 1, 1, 0.7); box.add_child(hint)
	var transport := OptionButton.new()
	transport.add_item("ENet (LAN / localhost)"); transport.add_item("WebRTC (room code via signaling)"); transport.add_item("Steam (lobby + invites)")
	transport.selected = {"enet": 0, "webrtc": 1, "steam": 2}.get(String(opts.get("transport", "enet")), 0)
	if not NetSteamTransport.is_available():
		transport.set_item_disabled(2, true)
	box.add_child(transport)
	var sig := LineEdit.new(); sig.placeholder_text = "signaling url (" + NetSchema.signal_url() + ")"; box.add_child(sig)
	var addr := LineEdit.new(); addr.placeholder_text = "room code" if web else "address (127.0.0.1) or room code"; box.add_child(addr)
	var lag := LineEdit.new(); lag.placeholder_text = "simulated one-way lag ms (0)"; box.add_child(lag)
	var loss := LineEdit.new(); loss.placeholder_text = "simulated loss 0..1 (0)"; box.add_child(loss)
	var hostb := Button.new(); hostb.text = "Host a room" if web else "Host"; box.add_child(hostb)
	var joinb := Button.new(); joinb.text = "Join" ; box.add_child(joinb)
	if web:
		# A browser can only use WebRTC, and the dev fields mean nothing to a visitor.
		transport.selected = 1
		for c in [transport, sig, lag, loss]:
			c.visible = false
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
	invite.visible = not web
	invite.pressed.connect(func():
		if Roomcode.transport and Roomcode.transport.supports_invites():
			Roomcode.transport.invite_overlay())
	$HUD.add_child(menu)

func _setup_input() -> void:
	# The player controller registers its own actions; the voice keys live here.
	preload("res://sample/player/player_controller.gd").ensure_actions()

## Public tables: what follows a session that ended. A quick search that found no seat hosts a table of
## our own in the first pool; a guest whose host left (`old_code` is its table) regroups the way
## `regroup` says. True when it started something. Deferred: this runs inside the old transport's poll.
func _play_on(reason: String, old_code: String) -> bool:
	var pools := _names("quick")
	if pools.is_empty():
		return false
	if reason == "no_public_room":
		_host_table.call_deferred("quick_none", pools[0], "")
		return true
	if reason != "host_left" or old_code == "":
		return false
	match String(opts.get("regroup", "")):
		"host":
			_host_table.call_deferred("regroup_host", pools[0], old_code)
			return true
		"follow":
			get_tree().create_timer(REGROUP_FOLLOW_DELAY_S).timeout.connect(_follow_table.bind(old_code))
			return true
	return false

## Host a listed table in `pool`; `from` is the table it replaces ("" for none).
func _host_table(via: String, pool: String, from: String) -> void:
	table_via = via
	opts["public"] = pool
	opts["from"] = from
	_host()

## Search for the table whose host moved from `old_code`, never going back to the old one.
func _follow_table(old_code: String) -> void:
	table_via = "regroup_follow"
	opts["avoid"] = old_code
	opts["follow"] = old_code
	_join()

## A comma-separated option as the Array[String] NetOptions expects.
func _names(key: String) -> Array[String]:
	var out: Array[String] = []
	var v = opts.get(key, "")
	if v is String:
		for n in (v as String).split(",", false):
			out.append(n)
	return out

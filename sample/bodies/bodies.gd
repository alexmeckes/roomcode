extends Node
## NetInput + NetBody: a side-view arena where every player drives a pusher into five balls. The
## host simulates everything physical; clients send only their buttons (NetInput) and draw the
## bodies (NetBody locked to the XY plane: 12-byte states). A ball takes the colour of the last
## pusher that touched it, a status byte drawn in step with its motion (ball.gd).
## Run two copies: `-- --host` and `-- --join=127.0.0.1` (`--port=N` for another port than 47000).
## Keys: A / D or the arrows push, Space or W jumps. `--bot` adds the scripted player and logger that
## test/integration/scenario_bodies.sh uses (bodies_bot.gd); `--lag=ms --jitter=ms --loss=0.05`
## simulate a link.

const PUSHER := preload("res://sample/bodies/pusher.tscn")
const BALL := preload("res://sample/bodies/ball.tscn")
const LEFT := 0    ## NetInput bits: the index in `input.actions`
const RIGHT := 1
const JUMP := 2
const PUSH_ACCEL := 14.0
const MAX_SPEED := 6.0
const JUMP_SPEED := 6.5

var input: NetInput
var pushers := {}   ## host: peer -> its pusher (RigidBody3D)
var _next_slot := 1
var _label := Label.new()

func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if "--bot" in args:
		var bot: Node = preload("res://sample/bodies/bodies_bot.gd").new()
		bot.name = "Bot"
		add_child(bot)
	# Host-simulated physics: ticks right after the physics step they carry (docs/concepts.md,
	# "Clock"). Set before hosting or joining. The render delay that follows the measured jitter
	# (roomcode/interpolation "adaptive") is the default.
	Roomcode.time.tick_mode = NetTime.AFTER_PHYSICS

	# One NetInput per session: bit i is actions[i].
	_bind_keys()
	input = NetInput.new()
	input.actions = [&"bodies_left", &"bodies_right", &"bodies_jump"]
	add_child(input)

	# The level: static bodies get ids in _ready order, the same on every peer.
	var level := Node3D.new()
	level.name = "Level"
	add_child(level)
	_build_arena(level)
	for i in 5:
		var ball := BALL.instantiate()
		ball.position = Vector3(-4.0 + 2.0 * i, 0.5, 0.0)
		level.add_child(ball)
	Roomcode.level_root = level
	Roomcode.spawnable_scenes = [PUSHER]

	# The host spawns a pusher per peer (its colour slot in the spawn args); a leaver's goes with it.
	Roomcode.peer_joined.connect(func(id: int):
		if Roomcode.is_host:
			var x := -9.0 if _next_slot % 2 == 1 else 9.0
			pushers[id] = Roomcode.spawn(0, id, Vector3(x, 0.7, 0.0), PackedByteArray([_next_slot])).node
			_next_slot += 1)
	Roomcode.peer_left.connect(func(id: int): pushers.erase(id))

	var port := 47000
	var address := "127.0.0.1"
	var link := {}
	for a in args:
		if a.begins_with("--port="): port = int(a.substr(7))
		elif a.begins_with("--join="): address = a.substr(7)
		elif a.begins_with("--lag="): link["latency_ms"] = float(a.substr(6))
		elif a.begins_with("--jitter="): link["jitter_ms"] = float(a.substr(9))
		elif a.begins_with("--loss="): link["loss"] = float(a.substr(7))
	var opts := {"port": port, "address": address}
	opts.merge(link)
	if OS.has_feature("host") or "--host" in args:
		Roomcode.host(NetENetTransport.new(), opts)
	else:
		Roomcode.join(NetENetTransport.new(), opts)

## Host: every pusher follows its peer's buttons, before the step (NetInput refreshed them at -50).
func _physics_process(_delta: float) -> void:
	if not Roomcode.is_host:
		return
	for peer in pushers.keys():
		var rb := pushers[peer] as RigidBody3D
		if not is_instance_valid(rb):
			pushers.erase(peer)
			continue
		var dir := float(input.held(peer, RIGHT)) - float(input.held(peer, LEFT))
		if dir != 0.0 and rb.linear_velocity.x * dir < MAX_SPEED:
			rb.apply_central_force(Vector3(dir * PUSH_ACCEL * rb.mass, 0.0, 0.0))
		# A press edge, not the held bit: a tap shorter than a packet still jumps (NetInput history).
		if input.consume_press(peer, JUMP) and rb.global_position.y < 1.0:
			rb.linear_velocity.y = JUMP_SPEED

func _process(_delta: float) -> void:
	var delay := Roomcode.render_delay(1) / float(Roomcode.time.tick_rate) * 1000.0
	_label.text = "%s  peers %d  down %.1f kB/s  up %.1f kB/s  render delay %.0f ms" % [
		"host" if Roomcode.is_host else "client", Roomcode.peers.size(), Roomcode.stats["in_bps"] / 1000.0,
		Roomcode.stats["out_bps"] / 1000.0, delay]

func _bind_keys() -> void:
	for pair in [[&"bodies_left", [KEY_A, KEY_LEFT]], [&"bodies_right", [KEY_D, KEY_RIGHT]], [&"bodies_jump", [KEY_SPACE, KEY_W, KEY_UP]]]:
		if InputMap.has_action(pair[0]):
			continue
		InputMap.add_action(pair[0])
		for k in pair[1]:
			var ev := InputEventKey.new()
			ev.physical_keycode = k
			InputMap.action_add_event(pair[0], ev)

func _build_arena(level: Node3D) -> void:
	for spec in [[Vector3(0, -0.5, 0), Vector3(30, 1, 4)], [Vector3(-15.5, 4, 0), Vector3(1, 10, 4)], [Vector3(15.5, 4, 0), Vector3(1, 10, 4)]]:
		var body := StaticBody3D.new()
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = spec[1]
		shape.shape = box
		body.add_child(shape)
		var mesh := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = spec[1]
		mesh.mesh = bm
		body.add_child(mesh)
		body.position = spec[0]
		level.add_child(body)
	var cam := Camera3D.new()
	cam.position = Vector3(0, 4, 22)
	level.add_child(cam)
	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-40, 20, 0)
	level.add_child(light)
	add_child(_label)

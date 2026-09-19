extends Node
## The whole integration in one file: a level with a floor and a few boxes, one player scene, host
## or join over ENet. Run two copies: one with `--host`, one with `--join=127.0.0.1` (or set the
## "host" / "client" feature tags in Debug > Customize Run Instances).

const PLAYER := preload("res://sample/player/player.tscn")
const BOX := preload("res://sample/props/prop_box.tscn")

func _ready() -> void:
	# 1. A level. Static entities (the boxes' NetProp children) get ids in _ready order, which is the
	#    same on every peer because everyone builds the level the same way.
	var level := Node3D.new()
	level.name = "Level"
	add_child(level)
	_add_floor(level)
	for i in 6:
		var box := BOX.instantiate()
		box.position = Vector3(-3 + i * 1.2, 0.5, 4)
		level.add_child(box)

	# 2. Tell the session where things go and what it may spawn.
	Net.level_root = level
	Net.spawnable_scenes = [PLAYER]

	# 3. The host spawns a player for every peer that finishes joining (itself included).
	Net.peer_joined.connect(func(id: int):
		print("peer joined: %d" % id)
		if Net.is_host:
			Net.spawn(0, id, Vector3(-3 + Net.peers.size() * 1.5, 1, -4)))
	Net.session_started.connect(func(is_host: bool): print("session started as %s, my id %d" % ["host" if is_host else "client", Net.local_id]))
	Net.session_ended.connect(func(reason: String): print("session ended: " + reason))

	# 4. Host or join.
	var args := OS.get_cmdline_user_args()
	if OS.has_feature("host") or "--host" in args:
		Net.host(NetENetTransport.new(), {"port": 47000})
	else:
		var address := "127.0.0.1"
		for a in args:
			if a.begins_with("--join="):
				address = a.substr(7)
		Net.join(NetENetTransport.new(), {"address": address, "port": 47000})

func _add_floor(level: Node3D) -> void:
	var body := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new(); box.size = Vector3(30, 1, 30)
	shape.shape = box
	body.add_child(shape)
	var mesh := MeshInstance3D.new()
	var bm := BoxMesh.new(); bm.size = box.size
	mesh.mesh = bm
	body.add_child(mesh)
	body.position.y = -0.5
	level.add_child(body)
	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-55, 30, 0)
	level.add_child(light)

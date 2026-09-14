extends Node3D
## Built in code so the prop count is a number, not 50 scene nodes. Runs identically on every peer,
## which is what gives static entities matching ids.

@export var prop_scene: PackedScene = preload("res://sample/props/prop_box.tscn")
@export var prop_count := 24: set = set_prop_count
@export var size := 30.0

func _ready() -> void:
	# Harness: --props=N must apply before the grid is built so static ids stay 1..N on every peer.
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--props="):
			prop_count = int(a.substr(8))
	_add_box("Floor", Vector3(0, -0.5, 0), Vector3(size, 1, size), Color(0.35, 0.37, 0.4))
	for i in 4:
		var a := i * PI / 2
		var pos := Vector3(cos(a), 0, sin(a)) * (size / 2)
		pos.y = 1.5
		var sz := Vector3(1, 3, size) if i % 2 == 0 else Vector3(size, 3, 1)
		_add_box("Wall%d" % i, pos, sz, Color(0.5, 0.5, 0.55))
	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-55, 30, 0)
	light.shadow_enabled = true
	add_child(light)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.55, 0.65, 0.8)
	e.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	e.ambient_light_color = Color(0.6, 0.6, 0.65)
	env.environment = e
	add_child(env)
	_spawn_props()

## Props in a grid on the +Z side of the room. Deterministic order gives identical static ids everywhere.
func _spawn_props() -> void:
	for c in get_children():
		if c.name.begins_with("Prop"):
			c.free()
	var cols := 6 if prop_count <= 48 else 15
	for i in prop_count:
		var p := prop_scene.instantiate()
		p.name = "Prop%03d" % i
		p.position = Vector3(-3.0 - (cols - 6) * 0.6 + (i % cols) * 1.2, 0.5, 4.0 + (i / cols) * 1.2)
		add_child(p)

func set_prop_count(n: int) -> void:
	prop_count = n
	if is_inside_tree():
		_spawn_props()

func _add_box(n: String, pos: Vector3, sz: Vector3, color: Color) -> void:
	var body := StaticBody3D.new()
	body.name = n
	body.position = pos
	var shape := CollisionShape3D.new()
	var bs := BoxShape3D.new(); bs.size = sz
	shape.shape = bs
	body.add_child(shape)
	var mesh := MeshInstance3D.new()
	var bm := BoxMesh.new(); bm.size = sz
	var m := StandardMaterial3D.new(); m.albedo_color = color
	bm.material = m
	mesh.mesh = bm
	body.add_child(mesh)
	add_child(body)

## Spread players out along the -Z side, facing the props.
func spawn_point(peer: int) -> Vector3:
	return Vector3(-4.0 + (peer % 8) * 1.5, 1.0, -4.0)

extends RigidBody3D
## A player's pusher in the bodies sample: spawned by the host for each peer with its colour slot as
## the spawn args, simulated on the host from that peer's NetInput (bodies.gd), drawn by NetBody.

const Ball := preload("res://sample/bodies/ball.gd")

func _ready() -> void:
	var nb: NetBody = $NetBody
	var m := StandardMaterial3D.new()
	m.albedo_color = Ball.color(nb.spawn_args[0] if nb.spawn_args.size() > 0 else 0)
	($Mesh as MeshInstance3D).material_override = m

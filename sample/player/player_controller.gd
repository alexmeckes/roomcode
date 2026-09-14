extends CharacterBody3D
## First-person controller. Only the local authority runs input and move_and_slide; remote copies
## are positioned by NetPlayer.

const SPEED := 5.0
const SPRINT := 8.0
const JUMP := 4.5
const MOUSE_SENS := 0.0025

@onready var head: Node3D = $Head
@onready var camera: Camera3D = $Head/Camera
@onready var net: NetPlayer = $NetPlayer
@onready var grabber: NetGrabber = $NetGrabber

var is_local := false
var bot_move := Vector2.ZERO   ## bots drive these instead of Input
var bot_jump := false
var _gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity", 9.8)

func _ready() -> void:
	is_local = net.is_local_authority()
	camera.current = is_local
	if is_local:
		rotation.y = PI  # spawn points are on the -Z side; face the props
	if is_local and DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	# Tint remote players so they are easy to tell apart.
	if not is_local:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(0.9, 0.35, 0.2)
		$Mesh.material_override = m

func _unhandled_input(event: InputEvent) -> void:
	if not is_local:
		return
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		rotate_y(-event.relative.x * MOUSE_SENS)
		head.rotation.x = clampf(head.rotation.x - event.relative.y * MOUSE_SENS, -1.5, 1.5)
	elif event.is_action_pressed("nk_grab"):
		if grabber.held:
			grabber.drop()
		else:
			grabber.try_grab()
	elif event.is_action_pressed("nk_throw"):
		grabber.throw()
	elif event.is_action_pressed("ui_cancel"):
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED else Input.MOUSE_MODE_CAPTURED

func _physics_process(delta: float) -> void:
	if not is_local:
		return
	var input := Input.get_vector("nk_left", "nk_right", "nk_forward", "nk_back") + bot_move
	if input.length() > 1.0:
		input = input.normalized()
	var dir := (global_basis * Vector3(input.x, 0.0, input.y))
	var speed := SPRINT if Input.is_action_pressed("nk_sprint") else SPEED
	if not is_on_floor():
		velocity.y -= _gravity * delta
	elif Input.is_action_just_pressed("nk_jump") or bot_jump:
		velocity.y = JUMP
		bot_jump = false
	velocity.x = dir.x * speed
	velocity.z = dir.z * speed
	move_and_slide()
	NetPlayer.push_props(self, net.push_impulse)
	net.set_flag(0, input.length() > 0.1)
	net.set_flag(1, not is_on_floor())

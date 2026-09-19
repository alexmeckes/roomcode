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
@onready var net_anim: NetAnimation = $NetAnimation
var anim: AnimationPlayer
const RESPAWN_DELAY := 3.0

var is_local := false
var bot_move := Vector2.ZERO   ## bots drive these instead of Input
var bot_jump := false
var _gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity", 9.8)

func _ready() -> void:
	ensure_actions()
	_build_animations()
	is_local = net.is_local_authority()
	camera.current = is_local
	net.alive_changed.connect(func(a: bool): $Mesh.visible = a)
	if is_local:
		net.died.connect(func(): get_tree().create_timer(RESPAWN_DELAY).timeout.connect(func():
			if is_instance_valid(self) and not net.alive:
				net.respawn()))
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
		throw()
	elif event.is_action_pressed("ui_cancel"):
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED else Input.MOUSE_MODE_CAPTURED

## Throw with the one-shot animation; bots call this too.
func throw() -> void:
	if grabber.held:
		grabber.throw()
		net_anim.trigger("throw")

func _physics_process(delta: float) -> void:
	if not is_local:
		return
	if not net.alive:
		velocity = Vector3.ZERO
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
	# Locomotion animation; a playing one-shot (throw) finishes first.
	if not (anim.current_animation == "throw" and anim.is_playing()):
		var want := "walk" if input.length() > 0.1 else "idle"
		if anim.current_animation != want:
			anim.play(want)

## The input actions this controller uses, registered if the project does not define them, so the
## scene works when copied into a fresh project.
static func ensure_actions() -> void:
	for pair in [["nk_forward", KEY_W], ["nk_back", KEY_S], ["nk_left", KEY_A], ["nk_right", KEY_D], ["nk_jump", KEY_SPACE], ["nk_sprint", KEY_SHIFT], ["nk_grab", KEY_E], ["nk_talk", KEY_V], ["nk_radio", KEY_R]]:
		var action: String = pair[0]
		if InputMap.has_action(action):
			continue
		InputMap.add_action(action)
		var ev := InputEventKey.new()
		ev.physical_keycode = pair[1]
		InputMap.action_add_event(action, ev)
	if not InputMap.has_action("nk_throw"):
		InputMap.add_action("nk_throw")
		var mb := InputEventMouseButton.new(); mb.button_index = MOUSE_BUTTON_LEFT
		InputMap.action_add_event("nk_throw", mb)

## Three animations built in code (no .tres to keep in sync): idle bob, walk bob, throw tilt.
func _build_animations() -> void:
	anim = AnimationPlayer.new()
	anim.name = "Anim"
	add_child(anim)
	var lib := AnimationLibrary.new()
	lib.add_animation("idle", _bob(0.02, 1.2))
	lib.add_animation("walk", _bob(0.1, 0.5))
	lib.add_animation("throw", _tilt())
	anim.add_animation_library("", lib)
	anim.play("idle")

func _bob(amp: float, length: float) -> Animation:
	var a := Animation.new()
	a.length = length
	a.loop_mode = Animation.LOOP_LINEAR
	var t := a.add_track(Animation.TYPE_VALUE)
	a.track_set_path(t, ^"Mesh:position")
	a.track_insert_key(t, 0.0, Vector3(0, 0.9, 0))
	a.track_insert_key(t, length * 0.5, Vector3(0, 0.9 + amp, 0))
	a.track_insert_key(t, length, Vector3(0, 0.9, 0))
	return a

func _tilt() -> Animation:
	var a := Animation.new()
	a.length = 0.35
	var t := a.add_track(Animation.TYPE_VALUE)
	a.track_set_path(t, ^"Mesh:rotation")
	a.track_insert_key(t, 0.0, Vector3.ZERO)
	a.track_insert_key(t, 0.12, Vector3(-0.5, 0, 0))
	a.track_insert_key(t, 0.35, Vector3.ZERO)
	return a

class_name NetGrabber
extends Node
## Sits on the player body. Raycasts from the camera for a NetProp, grabs it into the hand node,
## releases or throws it. Works on host and clients; the prop handles the network side.

@export var camera_path: NodePath = ^"Head/Camera"
@export var hand_path: NodePath = ^"Head/Camera/Hand"
@export var reach := 3.0
@export var throw_speed := 12.0

var held: NetProp
var camera: Camera3D
var hand: Node3D
var _body: Node3D

func _ready() -> void:
	_body = get_parent() as Node3D
	camera = _body.get_node_or_null(camera_path) as Camera3D
	hand = _body.get_node_or_null(hand_path) as Node3D
	if camera == null:
		push_warning("roomcode: NetGrabber on %s has no Camera3D at %s (set camera_path); aim_prop() will find nothing" % [_body.name, camera_path])
	if hand == null:
		push_warning("roomcode: NetGrabber on %s has no hand at %s (set hand_path)" % [_body.name, hand_path])
	# Let go when the player dies or falls out of the world; the prop then finds its own way home.
	for c in _body.get_children():
		if c is NetPlayer:
			c.died.connect(drop)
			c.fell_out_of_world.connect(drop)

## The NetProp under the camera's crosshair within `reach`, or null.
func aim_prop() -> NetProp:
	if camera == null:
		return null
	var from := camera.global_position
	var to := from + -camera.global_basis.z * reach
	var q := PhysicsRayQueryParameters3D.create(from, to)
	q.exclude = [_body.get_rid()] if _body is CollisionObject3D else []
	var hit := _body.get_world_3d().direct_space_state.intersect_ray(q)
	if hit.is_empty():
		return null
	var col: Node = hit["collider"]
	for c in col.get_children():
		if c is NetProp:
			return c
	return null

## A level change frees the held prop underneath us; treat a freed reference as "not holding".
func _check_held() -> void:
	if held != null and not is_instance_valid(held):
		held = null

## Grab whatever aim_prop() finds. Returns true if a grab was applied (optimistically on clients).
func try_grab() -> bool:
	_check_held()
	if held:
		return false
	var p := aim_prop()
	if p == null:
		return false
	return grab_prop(p)

## Grab a specific prop (bots, interaction prompts). Heavy props become a co-carry.
func grab_prop(p: NetProp) -> bool:
	_check_held()
	if held or p == null or not is_instance_valid(p):
		return false
	if p.request_grab(hand):
		held = p
		held.state_changed.connect(_on_held_state_changed)
		return true
	return false

func _on_held_state_changed(_new_state: int, _holder: int) -> void:
	# Denied, taken away, or a co-carry we are no longer part of.
	if held and is_instance_valid(held) and not held.is_held_by(held.session.local_id):
		held.state_changed.disconnect(_on_held_state_changed)
		held = null

## Release with the body's velocity (also called on death and on falling out of the world).
func drop() -> void:
	_check_held()
	if held == null:
		return
	var v: Vector3 = _body.velocity if _body is CharacterBody3D else Vector3.ZERO
	_release(v, Vector3.ZERO)

## Release forward at `throw_speed` plus the body's velocity.
func throw() -> void:
	_check_held()
	if held == null or camera == null:
		return
	var v: Vector3 = _body.velocity if _body is CharacterBody3D else Vector3.ZERO
	_release(v + -camera.global_basis.z * throw_speed, Vector3.ZERO)

func _release(lin: Vector3, ang: Vector3) -> void:
	var p := held
	held = null
	if p.state_changed.is_connected(_on_held_state_changed):
		p.state_changed.disconnect(_on_held_state_changed)
	p.release(lin, ang)

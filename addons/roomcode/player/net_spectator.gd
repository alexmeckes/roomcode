class_name NetSpectator
extends Node3D
## Follow-camera for dead (or not yet spawned) players. Add it anywhere under the session; it finds
## the local player, enters spectating when that player dies (auto_on_death) and leaves when it
## respawns. next() / prev() cycle through living remote players.

signal target_changed(peer: int)
signal entered()
signal exited()

@export var auto_on_death := true
@export var offset := Vector3(0.0, 0.5, 2.8)   ## behind and above the target's head, in head space
@export var follow_speed := 10.0

var camera: Camera3D
var spectating := false
var target_peer := 0
var _session: NetSession
var _hooked: NetPlayer

func _ready() -> void:
	camera = Camera3D.new()
	camera.name = "SpectatorCamera"
	add_child(camera)
	_session = NetSession.find_for(self)
	if _session:
		_session.peer_left.connect(func(id: int): if spectating and id == target_peer: next())
		_session.session_ended.connect(func(_r): if spectating: exit())

## Living remote players, by peer id.
func candidates() -> Array[int]:
	var out: Array[int] = []
	if _session == null:
		return out
	for e in _session.registry.all():
		if e is NetPlayer and e.owner_peer != _session.local_id and e.alive and is_instance_valid(e.body):
			out.append(e.owner_peer)
	out.sort()
	return out

## Take the camera and follow the first living player.
func enter() -> void:
	if spectating:
		return
	spectating = true
	camera.current = true
	entered.emit()
	_pick(0)

## Give the camera back to the local player's Camera3D.
func exit() -> void:
	if not spectating:
		return
	spectating = false
	target_peer = 0
	var me := _session.find_player(_session.local_id) if _session else null
	if me and is_instance_valid(me.body):
		for c in me.body.find_children("*", "Camera3D", true, false):
			(c as Camera3D).current = true
			break
	exited.emit()

## Follow the next living player.
func next() -> void:
	_step(1)

## Follow the previous living player.
func prev() -> void:
	_step(-1)

func _step(dir: int) -> void:
	var c := candidates()
	if c.is_empty():
		target_peer = 0
		target_changed.emit(0)
		return
	var i := c.find(target_peer)
	_pick(posmod(i + dir, c.size()) if i >= 0 else 0)

func _pick(index: int) -> void:
	var c := candidates()
	target_peer = c[index] if index < c.size() else 0
	target_changed.emit(target_peer)

func _process(delta: float) -> void:
	if _session == null:
		return
	if auto_on_death:
		var me := _session.find_player(_session.local_id)
		if me != _hooked:
			_hooked = me
			if me:
				me.died.connect(enter)
				me.respawned.connect(exit)
	if not spectating:
		return
	if target_peer == 0 or _session.find_player(target_peer) == null:
		_step(1)
	var tp := _session.find_player(target_peer)
	if tp == null or not is_instance_valid(tp.body):
		return
	var anchor: Node3D = tp.head if tp.head else tp.body
	var want := anchor.global_transform.translated_local(offset)
	var k := clampf(follow_speed * delta, 0.0, 1.0)
	camera.global_position = camera.global_position.lerp(want.origin, k)
	camera.look_at(anchor.global_position + Vector3(0, 0.2, 0), Vector3.UP)

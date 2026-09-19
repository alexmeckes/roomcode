class_name NetAnimation
extends Node
## Animation state for a NetPlayer's body, replicated inside the player's snapshot. Put it next to
## the NetPlayer. Two sources, either or both:
##   - an AnimationPlayer: current animation, playing flag and speed (4 bytes)
##   - AnimationTree parameters listed in `params`: float (int16 at 1/1000), bool (1 byte),
##     Vector2 (2 x int16). Remote copies ease floats toward the latest value.
## One-shots go through trigger(name): a reliable event that fires a OneShot request on the tree
## (name is the "parameters/.../request" path) or plays that animation on the player, and emits
## `triggered` for game code (sounds, particles).

signal triggered(name: String)

@export var player_path: NodePath = ^"../Anim"    ## AnimationPlayer (optional)
@export var tree_path: NodePath                   ## AnimationTree (optional)
@export var params: PackedStringArray = []        ## AnimationTree parameters to replicate
@export var smoothing := 12.0                     ## remote easing for float/Vector2 params

var player: AnimationPlayer
var tree: AnimationTree
var remote := false         ## set by NetPlayer: this copy follows the network
var _resolved := false
var _names: PackedStringArray = []
var _targets := {}
var _net: NetPlayer

func _ready() -> void:
	for c in get_parent().get_children():
		if c is NetPlayer:
			_net = c

func _resolve() -> void:
	if _resolved:
		return
	_resolved = true
	player = get_node_or_null(player_path) as AnimationPlayer
	tree = get_node_or_null(tree_path) as AnimationTree
	if player:
		_names = player.get_animation_list()
		_names.sort()

## Wire size for this configuration (constant per scene, so every peer agrees).
func write(w: NetPacketWriter) -> void:
	_resolve()
	if player:
		var idx := _names.find(player.current_animation) if player.current_animation != "" else -1
		w.put_u8(idx if idx >= 0 else 255)
		w.put_u8(1 if player.is_playing() else 0)
		w.put_s16(int(clampf(player.speed_scale, -32.0, 32.0) * 1000.0))
	if tree:
		for p in params:
			var v: Variant = tree.get(p)
			match typeof(v):
				TYPE_BOOL:
					w.put_u8(1 if v else 0)
				TYPE_VECTOR2:
					w.put_s16(int(clampf(v.x, -32.0, 32.0) * 1000.0)); w.put_s16(int(clampf(v.y, -32.0, 32.0) * 1000.0))
				_:
					w.put_s16(int(clampf(float(v), -32.0, 32.0) * 1000.0))

## Apply a remote player's animation bytes (called by NetPlayer.read_snapshot).
func read(r: NetPacketReader) -> void:
	_resolve()
	if player:
		var idx := r.get_u8()
		var playing := r.get_u8() != 0
		var speed := r.get_s16() / 1000.0
		player.speed_scale = speed
		if idx < _names.size():
			var name := _names[idx]
			if playing and (player.current_animation != name or not player.is_playing()):
				player.play(name)
			elif not playing and player.is_playing():
				player.stop()
		elif player.is_playing():
			player.stop()
	if tree:
		for p in params:
			var v: Variant = tree.get(p)
			match typeof(v):
				TYPE_BOOL:
					tree.set(p, r.get_u8() != 0)
				TYPE_VECTOR2:
					_targets[p] = Vector2(r.get_s16() / 1000.0, r.get_s16() / 1000.0)
				_:
					_targets[p] = r.get_s16() / 1000.0

func _process(delta: float) -> void:
	if not remote or tree == null or _targets.is_empty():
		return
	var k := clampf(smoothing * delta, 0.0, 1.0)
	for p in _targets:
		var cur: Variant = tree.get(p)
		var tgt: Variant = _targets[p]
		if cur is Vector2:
			tree.set(p, (cur as Vector2).lerp(tgt, k))
		else:
			tree.set(p, lerpf(float(cur), float(tgt), k))

## Owner: fire a one-shot everywhere (reliable). Applied locally at once.
func trigger(name: String) -> void:
	if _net == null or not _net.is_local_authority():
		return
	_apply_trigger(name)
	_net.send_anim_trigger(name)

func _apply_trigger(name: String) -> void:
	_resolve()
	if tree and name.begins_with("parameters/"):
		tree.set(name, AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	elif player and player.has_animation(name):
		player.play(name)
	triggered.emit(name)

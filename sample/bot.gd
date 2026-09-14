extends Node
## Scripted player for headless runs. mode "observer" only logs; "grab_throw" walks to prop #1,
## grabs it, carries it, throws it, then logs. Log lines are JSON, one per sample.

var mode := "observer"
var log_path := ""
var exit_after := 0.0
var target_id := 1
var _t := 0.0
var _phase := "wait"
var _phase_t := 0.0
var _log: FileAccess
var _log_t := 0.0

func _ready() -> void:
	if log_path != "":
		_log = FileAccess.open(log_path, FileAccess.WRITE)

func _me() -> Node3D:
	var p := Net.find_player(Net.local_id)
	return p.body if p else null

func _prop() -> NetProp:
	return Net.registry.get_entity(target_id) as NetProp

func _process(delta: float) -> void:
	_t += delta
	_log_t += delta
	if exit_after > 0.0 and _t >= exit_after:
		_write({"event": "exit"})
		if _log:
			_log.close()
		get_tree().quit()
		return
	if _log_t >= 0.1:
		_log_t = 0.0
		var p := _prop()
		if p and p.rb:
			_write({"t": snappedf(_t, 0.01), "id": target_id, "pos": [snappedf(p.rb.global_position.x, 0.001), snappedf(p.rb.global_position.y, 0.001), snappedf(p.rb.global_position.z, 0.001)], "state": p.state, "holder": p.holder, "phase": _phase, "rtt": snappedf(Net.time.rtt_ms, 1), "tick": Net.time.tick, "in_bps": int(Net.stats["in_bps"]), "out_bps": int(Net.stats["out_bps"]), "peers": Net.peers.size()})
	match mode:
		"grab_throw":
			_grab_throw(delta)
		"grab_hold_quit":
			_grab_hold_quit(delta)
		"contest":
			_contest(delta)

func _grab_hold_quit(delta: float) -> void:
	# Approach, grab, keep holding until the process exits (holder-disconnect test).
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Net.active and Net.local_id > 0 and _t > 1.0:
				_set_phase("approach")
		"approach":
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 1.8:
				ctrl.bot_move = Vector2(0, -1)
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "grabbed", "t": snappedf(_t, 0.01)})
					_set_phase("hold")
		"hold":
			ctrl.bot_move = Vector2.ZERO

func _contest(delta: float) -> void:
	# Approach; try to grab at t=4 (expect denial while another client holds it); try again at 8.5
	# (holder has quit by then); throw at 10.
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me
	match _phase:
		"wait":
			if Net.active and Net.local_id > 0 and _t > 1.0:
				_set_phase("approach")
		"approach":
			var to: Vector3 = prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			ctrl.bot_move = Vector2(0, -1) if to.length() > 2.2 else Vector2.ZERO
			if _t >= 3.0:
				var ok: bool = ctrl.grabber.grab_prop(prop)
				_write({"event": "grab_attempt", "n": 1, "optimistic": ok, "t": snappedf(_t, 0.01)})
				_set_phase("check1")
		"check1":
			ctrl.bot_move = Vector2.ZERO
			if _phase_t >= 1.0:
				_write({"event": "grab_result", "n": 1, "held": ctrl.grabber.held != null, "state": prop.state, "holder": prop.holder, "t": snappedf(_t, 0.01)})
				_set_phase("wait2")
		"wait2":
			if _t >= 11.0:
				var to: Vector3 = prop.rb.global_position - me.global_position
				to.y = 0.0
				_face(ctrl, to)
				var ok: bool = ctrl.grabber.grab_prop(prop)
				_write({"event": "grab_attempt", "n": 2, "optimistic": ok, "t": snappedf(_t, 0.01)})
				_set_phase("check2")
		"check2":
			if _phase_t >= 1.0:
				_write({"event": "grab_result", "n": 2, "held": ctrl.grabber.held != null, "state": prop.state, "holder": prop.holder, "t": snappedf(_t, 0.01)})
				_set_phase("carry")
		"carry":
			_face(ctrl, Vector3(1, 0, 0))
			ctrl.head.rotation.x = 0.35
			if _phase_t > 0.5:
				ctrl.grabber.throw()
				_write({"event": "thrown", "t": snappedf(_t, 0.01)})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _grab_throw(delta: float) -> void:
	_phase_t += delta
	var me := _me()
	var prop := _prop()
	if me == null or prop == null or prop.rb == null:
		return
	var ctrl = me  # untyped: script members (bot_move, grabber, head) are accessed dynamically
	match _phase:
		"wait":
			if Net.active and Net.local_id > 0 and _t > 2.0:
				_set_phase("approach")
		"approach":
			var to := prop.rb.global_position - me.global_position
			to.y = 0.0
			_face(ctrl, to)
			if to.length() > 1.8:
				ctrl.bot_move = Vector2(0, -1)  # forward
			else:
				ctrl.bot_move = Vector2.ZERO
				if ctrl.grabber.grab_prop(prop):
					_write({"event": "grabbed", "t": snappedf(_t, 0.01)})
					_set_phase("carry")
				elif _phase_t > 8.0:
					_write({"event": "grab_failed"})
					_set_phase("done")
		"carry":
			# Turn to face +X (throw direction) and walk a little while carrying.
			_face(ctrl, Vector3(1, 0, 0))
			ctrl.head.rotation.x = 0.35
			ctrl.bot_move = Vector2(0, -1) if _phase_t < 0.8 else Vector2.ZERO
			if _phase_t > 1.5:
				ctrl.grabber.throw()
				_write({"event": "thrown", "t": snappedf(_t, 0.01), "rtt": snappedf(Net.time.rtt_ms, 1), "tick": Net.time.tick, "pos": [me.global_position.x, me.global_position.y, me.global_position.z]})
				_set_phase("done")
		"done":
			ctrl.bot_move = Vector2.ZERO

func _face(ctrl: Node3D, dir: Vector3) -> void:
	if dir.length() < 0.001:
		return
	ctrl.rotation.y = atan2(-dir.x, -dir.z)

func _set_phase(p: String) -> void:
	_phase = p
	_phase_t = 0.0

func _write(d: Dictionary) -> void:
	var line := JSON.stringify(d)
	if _log:
		_log.store_line(line)
		_log.flush()
	else:
		print("bot: " + line)

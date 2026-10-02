extends Node
## Latency probe for test/integration/scenario_latency.sh (analyzed by
## test/integration/analyze_latency.py). The bot adds it for --bot=latency. Three roles:
##   host      flies one prop (--target, default 1) at ALTITUDE along X at PROP_SPEED in the
##             direction the driver last asked for (named event "lat_in"), holding still until the
##             first request. Logs when a request arrives (host_input), the physics frame that applies
##             it (host_apply) and the first snapshot whose carried pose moves the new way (host_sent),
##             and the carried pose of every snapshot while it flies (rows with "k": "host": the truth
##             the clients' drawn poses are compared with).
##   driver    a client (--latency-role=driver): flips the direction every 0.45-0.9 s (sooner when the
##             prop or its own player would leave its range), sends it to the host and strafes its own
##             player the same way at the controller's speed. Logs each flip.
##   observer  any other client: only watches.
## Clients log, every rendered frame, the drawn pose of the prop with the render tick and sample
## mode it was drawn at (rows with "k": "draw"), and a "turn" event when the drawn velocity of the
## prop, or of the driver's player seen by an observer, passes half its speed in a new direction.
## Times are "us": microseconds on the system clock, comparable between the processes of a machine.
## It reads the addon only through public members, so the same probe measures older builds.

const PROP_SPEED := 3.0
const PLAYER_SPEED := 5.0          ## player_controller.gd SPEED
const ALTITUDE := 5.0
const PROP_RANGE := 2.0            ## |x| the drawn prop may pass before the driver flips early
const PLAYER_CENTER := Vector3(2.0, 1.0, -7.0)
const PLAYER_RANGE := 2.5
const START_T := 3.5               ## driver: seconds after launch before the first flip
const MIN_LEG := 0.3               ## driver: shortest time between flips

var role := "observer"
var prop_id := 1
var write: Callable                ## func(row: Dictionary), the bot's log
var stop_at := 0.0                 ## driver: no flips after this (seconds since launch)

var _t := 0.0
var _us0 := 0
var _ticks0 := 0
var _rng := RandomNumberGenerator.new()
# driver
var _dir := 1
var _seq := 0
var _next_flip := 0.0
var _last_flip := -100.0
var _set_up := false
# host
var _drive := 0                    # applied direction (0: holding still)
var _want := 0
var _want_seq := 0
var _applied_seq := 0
var _sent_seq := 0
var _carried_x := NAN
var _placed := false
# clients: turn tracking, key -> [sign, x, us]
var _track := {}

func _ready() -> void:
	_rng.seed = hash(role) ^ Time.get_ticks_usec()
	_us0 = int(Time.get_unix_time_from_system() * 1000000.0)
	_ticks0 = Time.get_ticks_usec()
	Roomcode.on_event("lat_in", _on_lat_in)
	Roomcode.time.ticked.connect(_on_ticked)   # after the session's own handler: the snapshot is out

## System-clock microseconds, advanced by the monotonic clock (no jumps within a run).
func now_us() -> int:
	return _us0 + (Time.get_ticks_usec() - _ticks0)

func _prop() -> NetProp:
	return Roomcode.registry.get_entity(prop_id) as NetProp

# ---------------------------------------------------------------- host

func _on_lat_in(seq: int, dir: int) -> void:
	if not Roomcode.is_host:
		return
	write.call({"event": "host_input", "seq": seq, "dir": dir, "us": now_us()})
	if seq > _want_seq:
		_want_seq = seq
		_want = dir

func _physics_process(_delta: float) -> void:
	if role != "host" or not Roomcode.active or not Roomcode.is_host:
		return
	var p := _prop()
	if p == null or p.rb == null:
		return
	var rb := p.rb
	if not _placed:
		_placed = true
		rb.gravity_scale = 0.0
		rb.lock_rotation = true
		rb.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, ALTITUDE, 0.0))
	if _want_seq > _applied_seq:
		_applied_seq = _want_seq
		_drive = _want
		write.call({"event": "host_apply", "seq": _applied_seq, "dir": _drive, "us": now_us(), "frame": Engine.get_physics_frames()})
	var pos := rb.global_position
	rb.linear_velocity = Vector3(_drive * PROP_SPEED, (ALTITUDE - pos.y) * 5.0, -pos.z * 5.0)
	rb.angular_velocity = Vector3.ZERO

## Host: what this tick's snapshot carried for the prop (written again the same way, right after the
## session wrote it), and the first tick that carries the latest request.
func _on_ticked(tick: int) -> void:
	if role != "host" or not Roomcode.active or not Roomcode.is_host or _drive == 0:
		return
	var p := _prop()
	if p == null or not p.should_send_from_host():
		return
	var w := NetPacketWriter.new()
	p.write_snapshot(w, tick)
	var r := NetPacketReader.new(w.bytes())
	if r.get_u8() != NetSchema.PropEntry.BODY:
		return
	r.get_u32()   # host-issued ownership epoch
	var st := r.get_body_state()
	var pos: Vector3 = st[0]
	var us := now_us()
	write.call({"k": "host", "tick": tick, "pos": _v(pos), "us": us})
	var dx := pos.x - _carried_x if not is_nan(_carried_x) else 0.0
	_carried_x = pos.x
	if _applied_seq > _sent_seq and dx * _drive > 0.001:
		_sent_seq = _applied_seq
		write.call({"event": "host_sent", "seq": _sent_seq, "tick": tick, "us": us})

# ---------------------------------------------------------------- clients

func _process(delta: float) -> void:
	_t += delta
	if not Roomcode.active or Roomcode.is_host or Roomcode.local_id == 0:
		return
	var us := now_us()
	var p := _prop()
	if p and p.rb and p.buffer.size() > 0:
		var pos := p.rb.global_position
		var info := _drawn(p)
		write.call({"k": "draw", "pos": _v(pos), "rt": snappedf(info[0], 0.001), "mode": info[1], "us": us, "d": snappedf(_render_delay(), 0.001)})
		_turn("prop", pos.x, us, PROP_SPEED)
	if role == "driver":
		_drive_client(us, p)
	else:
		for e in Roomcode.registry.all():
			if e is NetPlayer and e.owner_peer != 1 and e.owner_peer != Roomcode.local_id and is_instance_valid(e.body):
				_turn("player", (e as NetPlayer).body.global_position.x, us, PLAYER_SPEED)
				break

func _drive_client(us: int, p: NetProp) -> void:
	var np := Roomcode.find_player(Roomcode.local_id)
	if np == null or not is_instance_valid(np.body):
		return
	var ctrl = np.body   # untyped: the controller's script members
	if not _set_up:
		if _t < START_T - 1.0:
			return
		_set_up = true
		ctrl.global_position = PLAYER_CENTER
		ctrl.rotation.y = 0.0     # facing -Z: the strafe axis is world X
		ctrl.head.rotation.x = 0.0
		ctrl.bot_move = Vector2.ZERO
		_next_flip = START_T
		return
	if _t >= stop_at and stop_at > 0.0:
		ctrl.bot_move = Vector2.ZERO
		return
	if p == null or p.rb == null or _t < _next_flip and not _out_of_range(ctrl, p):
		return
	if _t - _last_flip < MIN_LEG:
		return
	# First flip: start moving; later ones reverse.
	_dir = 1 if _seq == 0 else -_dir
	_seq += 1
	_last_flip = _t
	_next_flip = _t + _rng.randf_range(0.45, 0.9)
	Roomcode.send_event("lat_in", [_seq, _dir], 1)
	ctrl.bot_move = Vector2(_dir, 0)
	write.call({"event": "flip", "seq": _seq, "dir": _dir, "us": us})

## Keeps the strafing player and the flying prop near their centres: past the range while moving
## away, the next flip is due now.
func _out_of_range(ctrl: Node3D, p: NetProp) -> bool:
	if _seq == 0:
		return false
	var px := p.rb.global_position.x
	var cx: float = ctrl.global_position.x - PLAYER_CENTER.x
	return px * _dir > PROP_RANGE or cx * _dir > PLAYER_RANGE

## Drawn velocity along X past half the speed in a direction other than the last one, for
## TURN_FRAMES frames in a row: a turn, stamped at the first of them. One frame is not enough: a
## render clock that steps back draws one frame of motion the wrong way.
const TURN_FRAMES := 3

func _turn(key: String, x: float, us: int, speed: float) -> void:
	# [confirmed sign, x, us, candidate sign, candidate's first us, candidate frames]
	var st: Array = _track.get(key, [0, x, us, 0, 0, 0])
	_track[key] = st
	var dt := float(us - int(st[2])) / 1000000.0
	if dt <= 0.0:
		return
	var v := (x - float(st[1])) / dt
	st[1] = x
	st[2] = us
	var s := 0
	if v > speed * 0.5:
		s = 1
	elif v < -speed * 0.5:
		s = -1
	if s == 0 or s == int(st[0]):
		st[3] = 0
		return
	if s != int(st[3]):
		st[3] = s
		st[4] = us
		st[5] = 0
	st[5] = int(st[5]) + 1
	if int(st[5]) >= TURN_FRAMES:
		st[0] = s
		st[3] = 0
		write.call({"event": "turn", "what": key, "dir": s, "us": int(st[4])})

## [render tick, sample mode] the entity was drawn at this frame. Builds without NetEntity.drawn_tick
## drew at the buffer's stream clock minus the fixed delay: the same computed here.
func _drawn(e: NetEntity) -> Array:
	var rt = e.get("drawn_tick")
	if rt != null:
		return [float(rt), String(e.get("drawn_mode"))]
	var t := e.buffer.stream_tick() - float(NetSchema.interpolation_delay_ticks())
	return [t, String(e.buffer.sample(t, Roomcode.time.tick_dt).get("mode", ""))]

func _render_delay() -> float:
	if Roomcode.has_method("render_delay"):
		return float(Roomcode.call("render_delay"))
	return float(NetSchema.interpolation_delay_ticks())

static func _v(p: Vector3) -> Array:
	return [snappedf(p.x, 0.0001), snappedf(p.y, 0.0001), snappedf(p.z, 0.0001)]

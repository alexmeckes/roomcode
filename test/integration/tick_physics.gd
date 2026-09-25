extends SceneTree
## roomcode/tick_in_physics at tick_rate 60 = physics 60 Hz.
## Clocks alone: the host clock ticks exactly once per physics step, inside the physics frame. A
## client clock 2 ticks behind catches up by adding ticks (never a gap or a repeat in what it
## emits), 2 ticks ahead by skipping steps, 10 off snaps at once. With the setting off, or the rates
## unequal, ticks stay in _process at their own rate.
## Sessions: host and client over ENet with 60 ms latency in this mode; snapshots go out from
## physics frames, the clocks agree, and the client follows the host's NetTransform.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/tick_physics.gd

var port := NetTest.port(414)   # the PORT environment variable (default 47000) + 414

var host_t: NetTime
var cli_t: NetTime
var proc_t: NetTime
var odd_t: NetTime
var host_offsets := {}        # tick - physics frame, seen on the host clock
var host_outside := 0         # host ticks outside a physics frame
var cli_ticks: Array[int] = []
var cli_frames: Array[int] = []
var manual_at: Array[int] = []   # indices in cli_ticks where the test moved the client clock by hand
var proc_ticks := 0
var proc_inside := 0
var odd_ticks := 0
var odd_inside := 0
var host: NetSession
var client: NetSession
var host_mover: Node3D
var client_mover: Node3D
var session_ticks := 0
var session_outside := 0
var lag: Array[float] = []
var failures: Array[String] = []
var t := 0.0
var next_adopt := 0.5
var phase := 0
var added_at_catch_up := 0
var t_start_usec := 0

func _initialize() -> void:
	ProjectSettings.set_setting("roomcode/tick_in_physics", true)
	ProjectSettings.set_setting("roomcode/tick_rate", 60)
	Engine.physics_ticks_per_second = 60
	host_t = NetTime.new()
	cli_t = NetTime.new()
	cli_t.is_authority = false
	proc_t = NetTime.new()
	proc_t.tick_in_physics = false   # the default mode
	odd_t = NetTime.new()
	odd_t.tick_rate = 30             # rates differ: the setting is ignored
	for n in [host_t, cli_t, proc_t, odd_t]:
		root.add_child(n)
	host_t.ticked.connect(func(k: int):
		host_offsets[k - Engine.get_physics_frames()] = true
		if not Engine.is_in_physics_frame():
			host_outside += 1)
	cli_t.ticked.connect(func(k: int):
		cli_ticks.append(k)
		cli_frames.append(Engine.get_physics_frames()))
	proc_t.ticked.connect(func(_k: int):
		proc_ticks += 1
		if Engine.is_in_physics_frame():
			proc_inside += 1)
	odd_t.ticked.connect(func(_k: int):
		odd_ticks += 1
		if Engine.is_in_physics_frame():
			odd_inside += 1)
	var h := _build("Host")
	host = h[0]
	host_mover = h[1]
	var c := _build("Client")
	client = c[0]
	client_mover = c[1]
	host.time.ticked.connect(func(_k: int):
		session_ticks += 1
		if not Engine.is_in_physics_frame():
			session_outside += 1)
	t_start_usec = Time.get_ticks_usec()

func _build(n: String) -> Array:
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	root.add_child(s)
	var level := Node3D.new()
	level.name = "Level"
	s.add_child(level)
	s.level_root = level
	var mover := Node3D.new()
	mover.name = "Mover"
	level.add_child(mover)
	var nt := NetTransform.new()
	nt.name = "NetTransform"
	mover.add_child(nt)
	return [s, mover]

func _process(delta: float) -> bool:
	if t == 0.0:
		_expect(host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK, "host")
		_expect(client.join(NetENetTransport.new(), {"port": port, "latency_ms": 60.0}) == OK, "join")
	t += delta
	host_mover.global_position = Vector3(t, 0.0, 0.0)   # 1 m/s
	if t >= 3.0 and t < 5.0 and client.active and client.local_id > 0:
		lag.append(host_mover.global_position.x - client_mover.global_position.x)
	if t >= next_adopt:
		next_adopt += 0.5
		match phase:
			0:
				cli_t.tick = host_t.tick - 2   # 2 ticks behind
				manual_at.append(cli_ticks.size())
				phase = 1
			1:
				if t >= 4.5:
					_expect(absf(cli_t.tick_float() - host_t.tick_float()) < 0.3, "caught up from 2 behind (off by %.2f)" % (cli_t.tick_float() - host_t.tick_float()))
					added_at_catch_up = _doubles()
					_expect(added_at_catch_up >= 1, "caught up by adding ticks")
					cli_t.tick += 2   # now 2 ticks ahead
					manual_at.append(cli_ticks.size())
					phase = 2
			2:
				if t >= 8.5:
					_expect(absf(cli_t.tick_float() - host_t.tick_float()) < 0.3, "fell back from 2 ahead (off by %.2f)" % (cli_t.tick_float() - host_t.tick_float()))
					_expect(_gaps() >= 1, "fell back by skipping steps")
					cli_t.tick += 10
					manual_at.append(cli_ticks.size())
					phase = 3
			3:
				cli_t.adopt(host_t.tick_float(), 0.0)
				_expect(absf(cli_t.tick_float() - host_t.tick_float()) < 0.01, "snapped from 10 ahead (off by %.3f)" % (cli_t.tick_float() - host_t.tick_float()))
				return _finish()
		if phase > 0 and phase < 3:
			cli_t.adopt(host_t.tick_float(), 0.0)
	return false

## Client ticks emitted two to a physics frame (added).
func _doubles() -> int:
	var n := 0
	for i in range(1, cli_frames.size()):
		if cli_frames[i] == cli_frames[i - 1]:
			n += 1
	return n

## Physics frames the client skipped (no tick).
func _gaps() -> int:
	var n := 0
	for i in range(1, cli_frames.size()):
		n += maxi(cli_frames[i] - cli_frames[i - 1] - 1, 0)
	return n

func _expect(ok: bool, what: String) -> void:
	if not ok:
		failures.append(what)

func _finish() -> bool:
	var secs := (Time.get_ticks_usec() - t_start_usec) / 1000000.0
	_expect(host_t.in_physics_mode() and not proc_t.in_physics_mode() and not odd_t.in_physics_mode(), "modes as configured")
	_expect(host_outside == 0, "host clock ticked outside physics frames %d times" % host_outside)
	_expect(host_offsets.size() == 1, "host clock: one tick per physics step (tick - frame took %d values)" % host_offsets.size())
	var bad := 0
	for i in range(1, cli_ticks.size()):
		if cli_ticks[i] != cli_ticks[i - 1] + 1 and not manual_at.has(i):
			bad += 1
	_expect(bad == 0 and cli_ticks.size() > 400, "client emitted every tick once, in order (%d breaks in %d)" % [bad, cli_ticks.size()])
	_expect(proc_inside == 0 and absf(proc_ticks / secs - 60.0) < 6.0, "setting off: %d ticks in %.1f s, %d in physics frames" % [proc_ticks, secs, proc_inside])
	_expect(odd_inside == 0 and absf(odd_ticks / secs - 30.0) < 3.0, "rates unequal: %d ticks in %.1f s, %d in physics frames" % [odd_ticks, secs, odd_inside])
	_expect(session_ticks > 300 and session_outside == 0, "session host ticks in physics frames (%d ticks, %d outside)" % [session_ticks, session_outside])
	var mean := 0.0
	for v in lag:
		mean += v
	mean /= maxf(lag.size(), 1)
	var clock_gap := host.time.tick_float() - client.time.tick_float()
	print("tick physics: %d added, %d skipped client ticks; session clock gap %.2f ticks, client lag %.3f m over %d samples" % [_doubles(), _gaps(), clock_gap, mean, lag.size()])
	_expect(absf(clock_gap) < 1.5, "session clocks agree (gap %.2f ticks)" % clock_gap)
	_expect(lag.size() > 30 and mean > 0.05 and mean < 0.3, "client follows the host's transform (lag %.3f m)" % mean)
	host.leave()
	client.leave()
	if failures.is_empty():
		print("tick physics: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(failures))
		quit(1)
	return true

extends SceneTree
## roomcode/tick_mode "after_physics" (physics 60 Hz).
## Clocks alone, beside a weightless RigidBody3D coasting at 1 m/s, with a slow render frame now and
## then in the first 3 s (so frames run two or three physics steps):
##   - host at tick 60: every tick goes out in the render frame whose physics step it carries, and
##     the body's state read then (NetEntity.rigid_state) includes that step: consecutive ticks are
##     exactly one step apart, in slow frames too; tick_float() never steps back.
##   - host at tick 30: one tick per two steps, two steps apart.
##   - a client clock 2 ticks behind catches up by adding ticks, 2 ahead falls back by skipping,
##     10 off snaps at once; what it emits never has a gap or a repeat.
##   - "free" runs in _process at its own rate; tick 45 (not a divisor of 60) falls back to free.
##   - the deprecated roomcode/tick_in_physics = true still selects "after_physics".
## Sessions: host and client over ENet (60 ms) in this mode; the client follows the host's
## NetTransform and receives the host's coasting NetProp one step per tick.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/tick_after_physics.gd

var port := NetTest.port(414)   # the PORT environment variable (default 47000) + 414

var host_t: NetTime
var half_t: NetTime
var cli_t: NetTime
var free_t: NetTime
var odd_t: NetTime
var rb: RigidBody3D
var steps := 0                 # physics steps started (counted after NetTime's own handler)
var step_process_frame := {}   # step number -> process frame it ran in
var host_rows: Array = []      # [tick, steps completed, process frame of emission, x, in physics]
var half_rows: Array = []
var cli_ticks: Array[int] = []
var cli_steps: Array[int] = []
var manual_at: Array[int] = []
var free_ticks := 0
var free_inside := 0
var odd_ticks := 0
var odd_inside := 0
var tf_last := -INF
var tf_backwards := 0
var host: NetSession
var client: NetSession
var host_mover: Node3D
var client_mover: Node3D
var host_prop: NetProp
var client_prop: NetProp
var lag: Array[float] = []
var prop_fresh := 0            # host snapshots of the prop written in _process that carry the latest step
var prop_stale := 0            # ... that carry the node's pose, a step old
var failures: Array[String] = []
var t := 0.0
var next_adopt := 0.5
var phase := 0
var slow_at := 0.25
var slow_frames := 0
var t_start_usec := 0

func _initialize() -> void:
	ProjectSettings.set_setting("roomcode/tick_mode", "after_physics")
	ProjectSettings.set_setting("roomcode/tick_rate", 60)
	Engine.physics_ticks_per_second = 60
	host_t = _clock(60)
	half_t = _clock(30)
	cli_t = _clock(60)
	cli_t.is_authority = false
	free_t = _clock(60)
	free_t.tick_mode = NetTime.FREE
	odd_t = _clock(45)
	rb = RigidBody3D.new()
	rb.gravity_scale = 0.0
	rb.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	rb.linear_damp = 0.0
	rb.can_sleep = false
	var cs := CollisionShape3D.new()
	cs.shape = SphereShape3D.new()
	rb.add_child(cs)
	rb.position = Vector3(0, 50, 0)
	root.add_child(rb)
	rb.linear_velocity = Vector3(1, 0, 0)
	# Connected after the clocks: runs after NetTime's handler in the same signal emission.
	physics_frame.connect(func():
		steps += 1
		step_process_frame[steps] = Engine.get_process_frames())
	host_t.ticked.connect(func(k: int): host_rows.append([k, _completed(), Engine.get_process_frames(), NetEntity.rigid_state(rb)[0].x, Engine.is_in_physics_frame()]))
	half_t.ticked.connect(func(k: int): half_rows.append([k, _completed(), Engine.get_process_frames(), NetEntity.rigid_state(rb)[0].x, Engine.is_in_physics_frame()]))
	cli_t.ticked.connect(func(k: int):
		cli_ticks.append(k)
		cli_steps.append(_completed()))
	free_t.ticked.connect(func(_k: int):
		free_ticks += 1
		if Engine.is_in_physics_frame():
			free_inside += 1)
	odd_t.ticked.connect(func(_k: int):
		odd_ticks += 1
		if Engine.is_in_physics_frame():
			odd_inside += 1)
	var h := _build("Host")
	host = h[0]
	host_mover = h[1]
	host_prop = h[2]
	var c := _build("Client")
	client = c[0]
	client_mover = c[1]
	client_prop = c[2]
	# Connected after the session's own handler: this tick's snapshot has just been written.
	host.time.ticked.connect(_check_prop_snapshot)
	t_start_usec = Time.get_ticks_usec()

## The host's prop entry, written again as the session wrote it: outside a physics frame it must
## carry the physics server's pose (the latest step), not the node's (a step old: 1.7 cm at 1 m/s).
func _check_prop_snapshot(tick: int) -> void:
	if not host.active or Engine.is_in_physics_frame() or not host_prop.should_send_from_host():
		return
	var w := NetPacketWriter.new()
	host_prop.write_snapshot(w, tick)
	var r := NetPacketReader.new(w.bytes())
	r.get_u8()
	r.get_u32()   # host-issued ownership epoch
	var x: float = (r.get_body_state()[0] as Vector3).x
	var server_x: float = (NetEntity.rigid_state(host_prop.rb)[0] as Vector3).x
	var node_x := host_prop.rb.global_position.x
	if absf(x - server_x) < 0.006:
		prop_fresh += 1
	elif absf(x - node_x) < 0.006:
		prop_stale += 1

func _clock(rate: int) -> NetTime:
	var n := NetTime.new()
	n.tick_rate = rate
	root.add_child(n)
	return n

## Physics steps whose results exist now: inside a physics frame the current one has not run yet.
func _completed() -> int:
	return steps - 1 if Engine.is_in_physics_frame() else steps

func _build(n: String) -> Array:
	# Each peer in its own 3D world, as in its own process.
	var world := SubViewport.new()
	world.name = n + "World"
	world.own_world_3d = true
	root.add_child(world)
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	world.add_child(s)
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
	var body := RigidBody3D.new()
	body.name = "Box"
	body.gravity_scale = 0.0
	body.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	body.linear_damp = 0.0
	body.can_sleep = false
	body.position = Vector3(0, 5, 3)
	var cs := CollisionShape3D.new()
	cs.shape = SphereShape3D.new()
	body.add_child(cs)
	level.add_child(body)
	var np := NetProp.new()
	np.name = "NetProp"
	body.add_child(np)
	return [s, mover, np]

func _process(delta: float) -> bool:
	if t == 0.0:
		_expect(host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK, "host")
		_expect(client.join(NetENetTransport.new(), {"port": port, "latency_ms": 60.0}) == OK, "join")
		(host_prop.body as RigidBody3D).linear_velocity = Vector3(1, 0, 0)
	t += delta
	var tf := host_t.tick_float()
	if tf < tf_last - 0.0001:
		tf_backwards += 1
	tf_last = tf
	if t >= slow_at and t < 3.0:
		# The next frame runs two or three physics steps. Only early on: a stall inside a ping's round
		# trip inflates the RTT the session clocks align with (both peers share this process).
		slow_at += 0.37
		slow_frames += 1
		OS.delay_msec(45)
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
					_expect(_doubles() >= 1, "caught up by adding ticks")
					cli_t.tick += 2   # now 2 ticks ahead
					manual_at.append(cli_ticks.size())
					phase = 2
			2:
				if t >= 8.5:
					_expect(absf(cli_t.tick_float() - host_t.tick_float()) < 0.3, "fell back from 2 ahead (off by %.2f)" % (cli_t.tick_float() - host_t.tick_float()))
					_expect(_gaps() >= 1, "fell back by skipping ticks")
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

func _physics_process(_delta: float) -> bool:
	var tf := host_t.tick_float()
	if tf < tf_last - 0.0001:
		tf_backwards += 1
	tf_last = tf
	return false

## Client ticks that carry the same step as the tick before (added).
func _doubles() -> int:
	var n := 0
	for i in range(1, cli_steps.size()):
		if cli_steps[i] == cli_steps[i - 1]:
			n += 1
	return n

## Steps the client emitted no tick for (skipped).
func _gaps() -> int:
	var n := 0
	for i in range(1, cli_steps.size()):
		n += maxi(cli_steps[i] - cli_steps[i - 1] - 1, 0)
	return n

## Every tick of `rows` carries exactly `k` more steps than the one before, the body `k` steps
## further, and goes out in the render frame its step ran in. Returns the failures.
func _check_rows(label: String, rows: Array, k: int) -> Array[String]:
	var out: Array[String] = []
	var step_dx := k / 60.0   # 1 m/s
	var bad_steps := 0
	var bad_dx := 0
	var late := 0
	var in_physics := 0
	for i in range(1, rows.size()):
		var a: Array = rows[i - 1]
		var b: Array = rows[i]
		if int(b[0]) != int(a[0]) + 1:
			continue
		if int(b[1]) - int(a[1]) != k:
			bad_steps += 1
		if absf((float(b[3]) - float(a[3])) - step_dx) > 0.0005:
			bad_dx += 1
		if int(b[2]) != int(step_process_frame.get(int(b[1]), -1)):
			late += 1
		if b[4]:
			in_physics += 1
	if rows.size() < 300 / k:
		out.append("%s: too few ticks (%d)" % [label, rows.size()])
	if bad_steps > 0:
		out.append("%s: %d ticks did not carry exactly %d step(s)" % [label, bad_steps, k])
	if bad_dx > 0:
		out.append("%s: %d ticks read the body other than %d step(s) on (a stale node?)" % [label, bad_dx, k])
	if late > 0:
		out.append("%s: %d ticks went out in a later render frame than their step" % [label, late])
	print("tick after physics: %s %d ticks, %d sent at the start of the next step of a slow frame" % [label, rows.size(), in_physics])
	return out

func _expect(ok: bool, what: String) -> void:
	if not ok:
		failures.append(what)

func _finish() -> bool:
	var secs := (Time.get_ticks_usec() - t_start_usec) / 1000000.0
	failures.append_array(_check_rows("host tick 60", host_rows, 1))
	failures.append_array(_check_rows("host tick 30", half_rows, 2))
	var in_physics := 0
	for r in host_rows:
		if r[4]:
			in_physics += 1
	_expect(in_physics > 0, "slow frames: some ticks go out at the start of the next step (%d slow frames)" % slow_frames)
	_expect(tf_backwards == 0, "tick_float stepped back %d times" % tf_backwards)
	_expect(host_t.is_after_physics() and half_t.is_after_physics() and not free_t.is_after_physics() and not odd_t.is_after_physics(), "modes as configured")
	var bad := 0
	for i in range(1, cli_ticks.size()):
		if cli_ticks[i] != cli_ticks[i - 1] + 1 and not manual_at.has(i):
			bad += 1
	_expect(bad == 0 and cli_ticks.size() > 400, "client emitted every tick once, in order (%d breaks in %d)" % [bad, cli_ticks.size()])
	_expect(free_inside == 0 and absf(free_ticks / secs - 60.0) < 6.0, "free: %d ticks in %.1f s, %d in physics frames" % [free_ticks, secs, free_inside])
	_expect(odd_inside == 0 and absf(odd_ticks / secs - 45.0) < 5.0, "tick 45 with physics 60 runs free: %d ticks in %.1f s, %d in physics frames" % [odd_ticks, secs, odd_inside])
	# The deprecated setting.
	ProjectSettings.set_setting("roomcode/tick_mode", "")
	ProjectSettings.set_setting("roomcode/tick_in_physics", true)
	_expect(NetSchema.tick_mode() == NetTime.AFTER_PHYSICS, "roomcode/tick_in_physics = true selects after_physics")
	ProjectSettings.set_setting("roomcode/tick_in_physics", false)
	_expect(NetSchema.tick_mode() == NetTime.FREE, "both unset: free")
	var alias := NetTime.new()
	alias.tick_in_physics = true
	_expect(alias.tick_mode == NetTime.AFTER_PHYSICS and alias.tick_in_physics, "NetTime.tick_in_physics is an alias")
	alias.free()
	# Sessions.
	var mean := 0.0
	for v in lag:
		mean += v
	mean /= maxf(lag.size(), 1)
	var clock_gap := host.time.tick_float() - client.time.tick_float()
	_expect(host.time.is_after_physics() and client.time.is_after_physics(), "sessions in after_physics")
	_expect(absf(clock_gap) < 1.5, "session clocks agree (gap %.2f ticks)" % clock_gap)
	_expect(lag.size() > 30 and mean > 0.05 and mean < 0.3, "client follows the host's transform (lag %.3f m)" % mean)
	# The client's buffer of the host's coasting prop: one step (1/60 m) per tick.
	var b := client_prop.buffer
	var steps_ok := 0
	var steps_bad := 0
	var latest := b.latest()
	if b.size() >= 8:
		for tk in range(int(latest["tick"]) - 6, int(latest["tick"])):
			var s0 := b.sample(float(tk), 1.0 / 60.0)
			var s1 := b.sample(float(tk + 1), 1.0 / 60.0)
			if s0["mode"] == "interp" or s0["mode"] == "hold":
				var dx: float = (s1["pos"] as Vector3).x - (s0["pos"] as Vector3).x
				if absf(dx - 1.0 / 60.0) < 0.011:   # 1 cm quantization on the wire
					steps_ok += 1
				else:
					steps_bad += 1
	_expect(prop_fresh > 100 and prop_stale == 0, "the host's prop snapshots carry the latest step (%d fresh, %d a step old)" % [prop_fresh, prop_stale])
	_expect(steps_ok >= 4 and steps_bad == 0, "the client's prop buffer advances one step per tick (%d ok, %d off)" % [steps_ok, steps_bad])
	print("tick after physics: client %d added, %d skipped; session clock gap %.2f ticks, client lag %.3f m over %d samples" % [_doubles(), _gaps(), clock_gap, mean, lag.size()])
	host.leave()
	client.leave()
	if failures.is_empty():
		print("tick after physics: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(failures))
		quit(1)
	return true

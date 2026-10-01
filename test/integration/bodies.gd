extends SceneTree
## NetInput and NetBody in one process: a host and two clients, each in its own 3D world, over
## localhost ENet (tick 30, roomcode/interpolation "adaptive"). Client A's link: 30 ms one way, 25%
## upload loss; client B joins at 5 s.
##   Input: A taps button 0 for a single rendered frame every 0.3 s; the host counts press edges with
##     consume_press and must see every tap despite the loss (the history recovers the ones inside
##     lost packets). A holds button 1 while the host pushes a ball with it. Then A's NetInput goes
##     silent: the host releases button 1 after timeout_ms, and takes it back from the next keepalive.
##     When A leaves, the host forgets it.
##   Bodies: "Rolling" (3D) is pushed by A's button 1; "Plane" (XY, 12-byte state) carries a status
##     byte that changes every 0.4 s; "Resting" (XY) is moved away from its level position and left to
##     sleep before B joins. Every rendered frame on A: each proxy stands where the host was at A's
##     render tick (within 2 cm), status changes land in the frame whose render tick passes the
##     status's tick, and the plane body's state is 12 bytes. The sleeping body sends keyframes only.
##     B draws "Resting" at its rest pose from its first frame (BODY_SYNC), not the level's.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/bodies.gd

const TAP_EVERY := 0.3
const PUSH := 12.0

class StatusBall extends RigidBody3D:
	var flag := 0
	var applied: Array = []   # [status, drawn tick when applied, status tick]
	var entity: NetBody
	func write_status(w: NetPacketWriter) -> void:
		w.put_u8(flag)
	func read_status(r: NetPacketReader) -> Variant:
		return r.get_u8()
	func apply_status(s: Variant) -> void:
		applied.append([int(s), entity.drawn_tick, entity.status_tick])

class Probe extends Node:
	## Client A, every rendered frame (after the proxies were placed): each body against the host's
	## truth at the drawn tick, and whether the status in force matches that tick.
	var truth := {}            # body name -> {tick: [pos, rot]}
	var bodies := {}           # body name -> NetBody on client A
	var worst := {}            # body name -> worst distance
	var close := {}            # body name -> [frames within 2 cm, frames]
	var misplaced := 0.0       # worst distance between a proxy and its own buffer at its drawn tick
	var frames := 0
	var status_wrong := 0
	var status_ticks := {}     # host: tick -> flag the plane body carried
	var on := false
	var late: NetBody          # B's resting ball, and the host's
	var late_host: NetBody
	var late_first_err := -1.0
	var late_frames := 0
	func _process(_delta: float) -> void:
		# B's first drawn frames (after the proxy was placed, as the frame renders it).
		if late and late.session.active and late.drawn_tick >= 0.0:
			late_frames += 1
			if late_first_err < 0.0:
				late_first_err = late.rb.global_position.distance_to(late_host.rb.global_position)
		if not on:
			return
		for n in bodies:
			var e: NetBody = bodies[n]
			if e.drawn_tick < 0.0 or not e.session.active:
				continue
			var t0 := int(floor(e.drawn_tick))
			var tr: Dictionary = truth.get(n, {})
			if not (tr.has(t0) and tr.has(t0 + 1)):
				continue
			var f := e.drawn_tick - float(t0)
			var want: Vector3 = (tr[t0][0] as Vector3).lerp(tr[t0 + 1][0], f)
			var err := e.rb.global_position.distance_to(want)
			worst[n] = maxf(float(worst.get(n, 0.0)), err)
			var c: Array = close.get(n, [0, 0])
			c[0] += 1 if err <= 0.02 else 0
			c[1] += 1
			close[n] = c
			misplaced = maxf(misplaced, e.rb.global_position.distance_to(e.buffer.sample(e.drawn_tick, e.session.time.tick_dt)["pos"]))
			if n == "Plane":
				frames += 1
				# The status in force must be the newest one sent at or before the drawn tick.
				var best := -1
				for k in status_ticks:
					if int(k) <= t0 and int(k) > best:
						best = int(k)
				if best >= 0 and e.status != null and int(e.status) != int(status_ticks[best]):
					status_wrong += 1

var host: NetSession
var a: NetSession
var b: NetSession
var nodes := {}    # session name -> {body name: NetBody, "input": NetInput}
var probe: Probe
var port := NetTest.port(417)   # the PORT environment variable (default 47000) + 417
var t := 0.0
var started := false
var b_joined := false
var fails: Array[String] = []
var taps_sent := 0
var taps_seen := 0
var tap_frame := false
var next_tap := 2.0
var plane_entry_size := -1
var resting_sent_at_5 := -1
var resting_sent_at_8 := -1
var silent_phase := 0
var released_at := -1.0
var restored_at := -1.0
var a_id := 0

func _build(n: String) -> NetSession:
	var world := SubViewport.new()
	world.name = n + "World"
	world.own_world_3d = true
	root.add_child(world)
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	s.interpolation = NetRenderClock.ADAPTIVE
	world.add_child(s)
	var inp := NetInput.new()
	inp.name = "Input"
	inp.bit_count = 2
	inp.timeout_ms = 300
	s.add_child(inp)
	var level := Node3D.new()
	level.name = "Level"
	s.add_child(level)
	s.level_root = level
	var floor_body := StaticBody3D.new()
	var fs := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(60, 1, 10)
	fs.shape = box
	floor_body.add_child(fs)
	floor_body.position = Vector3(0, -0.5, 0)
	level.add_child(floor_body)
	var d := {"input": inp}
	d["Rolling"] = _ball(level, "Rolling", RigidBody3D.new(), Vector3(-6, 0.5, 0), NetPlane.NONE)
	var sb := StatusBall.new()
	d["Plane"] = _ball(level, "Plane", sb, Vector3(4, 0.5, 0), NetPlane.XY)
	sb.entity = d["Plane"]
	d["Resting"] = _ball(level, "Resting", RigidBody3D.new(), Vector3(12, 0.5, 0), NetPlane.XY)
	nodes[n] = d
	return s

func _ball(level: Node3D, n: String, rb: RigidBody3D, at: Vector3, plane: int) -> NetBody:
	rb.name = n
	rb.position = at
	var cs := CollisionShape3D.new()
	cs.shape = SphereShape3D.new()
	(cs.shape as SphereShape3D).radius = 0.5
	rb.add_child(cs)
	var nb := NetBody.new()
	nb.name = "NetBody"
	nb.plane = plane
	rb.add_child(nb)
	level.add_child(rb)
	return nb

func _initialize() -> void:
	Engine.physics_ticks_per_second = 60
	host = _build("Host")
	a = _build("A")
	b = _build("B")
	probe = Probe.new()
	probe.process_priority = 1000
	for n in ["Rolling", "Plane", "Resting"]:
		probe.bodies[n] = nodes["A"][n]
	probe.late = nodes["B"]["Resting"]
	probe.late_host = nodes["Host"]["Resting"]
	root.add_child(probe)
	host.time.ticked.connect(_on_host_tick)   # after the session's own handler: this tick went out

func _on_host_tick(tick: int) -> void:
	for n in ["Rolling", "Plane", "Resting"]:
		var e: NetBody = nodes["Host"][n]
		var st := e.sent_state if e.sent_tick == tick else NetEntity.rigid_state(e.rb)
		if not probe.truth.has(n):
			probe.truth[n] = {}
		probe.truth[n][tick] = [st[0], st[1]]
	var p: NetBody = nodes["Host"]["Plane"]
	if p.sent_tick == tick:
		probe.status_ticks[tick] = (p.rb as StatusBall).flag
		var w := NetPacketWriter.new()
		p.write_state(w, p.sent_state)
		plane_entry_size = w.size()

func _physics_process(_delta: float) -> bool:
	if not started or not host.active:
		return false
	# Host game code: A's button 1 pushes the rolling ball, taps are counted.
	var hin: NetInput = nodes["Host"]["input"]
	var rb: RigidBody3D = (nodes["Host"]["Rolling"] as NetBody).rb
	var dir := 1.0 if hin.held(a.local_id, 1) else -1.0
	if absf(rb.linear_velocity.x) < 3.0 or signf(rb.linear_velocity.x) != dir:
		rb.apply_central_force(Vector3(dir * PUSH * rb.mass, 0, 0))
	if hin.consume_press(a.local_id, 0):
		taps_seen += 1
	return false

func _process(delta: float) -> bool:
	if not started:
		started = true
		if host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) != OK:
			return _done(["host failed"])
		a.join(NetENetTransport.new(), {"port": port, "latency_ms": 30.0, "jitter_ms": 5.0, "loss": 0.25})
		# The resting ball goes somewhere else and sleeps there before B joins.
		var r: RigidBody3D = (nodes["Host"]["Resting"] as NetBody).rb
		r.global_position = Vector3(15.5, 0.5, 0)
	t += delta
	if a.local_id > 0:
		a_id = a.local_id
	var ain: NetInput = nodes["A"]["input"]
	var hin: NetInput = nodes["Host"]["input"]
	var sb: StatusBall = (nodes["Host"]["Plane"] as NetBody).rb as StatusBall
	sb.flag = int(t / 0.4) % 7
	sb.apply_central_force(Vector3(cos(t * 2.0) * 4.0, 0, 0))
	# A: one-frame taps of button 0 while holding button 1 for a second at a time.
	if a.local_id > 0 and t < 11.0:
		var hold := 2 if int(t) % 2 == 0 else 0
		var tap := 0
		if t >= next_tap:
			next_tap += TAP_EVERY
			tap = 1
			taps_sent += 1
		ain.override_bits = hold | tap
	probe.on = t >= 3.0 and a.local_id > 0
	if t >= 5.0 and not b_joined:
		b_joined = true
		resting_sent_at_5 = (nodes["Host"]["Resting"] as NetBody).sent_count
		b.join(NetENetTransport.new(), {"port": port, "latency_ms": 30.0})
	if t >= 8.0 and resting_sent_at_8 < 0:
		resting_sent_at_8 = (nodes["Host"]["Resting"] as NetBody).sent_count
	# A's NetInput goes silent at 11.5 s holding button 1: released after timeout_ms, back from the
	# next keepalive once it talks again.
	if t >= 11.2 and silent_phase == 0:
		ain.override_bits = 2
	if t >= 11.5 and silent_phase == 0:
		silent_phase = 1
		ain.session = null
	if silent_phase == 1 and not hin.held(a.local_id, 1) and released_at < 0.0:
		released_at = t
	if t >= 12.5 and silent_phase == 1:
		silent_phase = 2
		ain.session = a
	if silent_phase == 2 and hin.held(a.local_id, 1) and restored_at < 0.0:
		restored_at = t
	if t >= 13.5 and silent_phase == 2:
		silent_phase = 3
		a.leave()
	if t < 14.0:
		return false
	# Checks.
	print("bodies: taps %d sent, %d seen (%d recovered from history, %d packets applied, %d stale); plane state %d bytes; resting keyframes %d in 3 s; B's first draw of the resting ball %.1f cm off (%d frames); A's worst: %s, within 2 cm: %s; status checked on %d frames, %d wrong, %d applied" % [
		taps_sent, taps_seen, int(hin.stats["recovered"]), int(hin.stats["applied"]), int(hin.stats["stale"]), plane_entry_size,
		resting_sent_at_8 - resting_sent_at_5, probe.late_first_err * 100.0, probe.late_frames, str(probe.worst), str(probe.close), probe.frames, probe.status_wrong,
		((nodes["A"]["Plane"] as NetBody).rb as StatusBall).applied.size()])
	print("bodies: A's button 1 released %.2f s after going silent, back %.2f s after talking again" % [released_at - 11.5 if released_at > 0 else -1.0, restored_at - 12.5 if restored_at > 0 else -1.0])
	if taps_sent < 20 or taps_seen != taps_sent:
		fails.append("taps: %d sent, %d seen" % [taps_sent, taps_seen])
	if int(hin.stats["recovered"]) < 1:
		fails.append("no press edge came from a packet's history (25% loss should need it)")
	if plane_entry_size != 12:
		fails.append("the plane body's state is %d bytes, not 12" % plane_entry_size)
	for n in ["Rolling", "Plane", "Resting"]:
		if not probe.worst.has(n):
			fails.append("%s never compared" % n)
		else:
			var c: Array = probe.close[n]
			if float(c[0]) < 0.99 * float(c[1]) or float(probe.worst[n]) > 0.10:
				fails.append("%s: %d of %d frames within 2 cm of the host at the drawn tick, worst %.1f cm" % [n, c[0], c[1], float(probe.worst[n]) * 100.0])
	if probe.misplaced > 0.001:
		fails.append("a proxy stood %.1f mm from its buffer's pose at its drawn tick" % (probe.misplaced * 1000.0))
	if probe.frames < 100:
		fails.append("too few frames compared (%d)" % probe.frames)
	if probe.status_wrong > 0:
		fails.append("status out of step with the drawn tick on %d frames" % probe.status_wrong)
	var applied: Array = ((nodes["A"]["Plane"] as NetBody).rb as StatusBall).applied
	if applied.size() < 10:
		fails.append("apply_status called %d times" % applied.size())
	for ap in applied:
		if float(ap[1]) < float(ap[2]):
			fails.append("a status applied before its tick was drawn (%s)" % str(ap))
			break
	var quiet := resting_sent_at_8 - resting_sent_at_5
	if quiet < 1 or quiet > 10:
		fails.append("the sleeping body sent %d snapshots in 3 s (keyframes every 0.5 s: about 6)" % quiet)
	if not (nodes["Host"]["Resting"] as NetBody).quiet:
		fails.append("the resting body is not quiet on the host")
	if probe.late_frames == 0 or probe.late_first_err < 0.0 or probe.late_first_err > 0.02:
		fails.append("late joiner: resting ball first drawn %.1f cm from the host (%d frames)" % [probe.late_first_err * 100.0, probe.late_frames])
	if released_at < 0.0 or released_at - 11.5 > 0.6:
		fails.append("a silent peer's button was not released within timeout_ms (released at %.2f)" % released_at)
	if restored_at < 0.0 or restored_at - 12.5 > 0.4:
		fails.append("the button did not come back with the next keepalive (at %.2f)" % restored_at)
	if a_id == 0 or hin.known_peers().has(a_id) or hin.bits(a_id) != 0:
		fails.append("the host did not forget A after it left")
	return _done(fails)

func _done(f: Array[String]) -> bool:
	for s in [host, a, b]:
		if s.active:
			s.leave()
	if f.is_empty():
		print("bodies: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(f))
		quit(1)
	return true

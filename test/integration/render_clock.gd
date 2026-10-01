extends SceneTree
## roomcode/interpolation "adaptive" against "fixed", in one process: a host and two clients, each in
## its own 3D world, over localhost ENet with 40 ms one way and +-15 ms of jitter (tick 30). The host
## moves a NetTransform, a NetProp (a weightless RigidBody3D coasting at 3 m/s) and its own NetPlayer.
## On the adaptive client, every rendered frame: the three proxies are drawn at one render tick
## (NetSession.render_tick), it never steps back, each proxy stands exactly where its buffer gives
## for that tick, and the clock's delay settles between the floor and the fixed delay with few
## underruns. Both clients: how far behind the host's clock they draw; the adaptive one must draw
## closer than the fixed 3 ticks.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/render_clock.gd

const SPEED := 3.0
const KINDS := ["transform", "prop", "player"]

class Probe extends Node:
	var host: NetSession
	var clients := {}          # label -> [NetSession, {kind: NetEntity}]
	var on := false
	var shared_mismatch := 0
	var backwards := {}        # label -> count of drawn ticks stepping back
	var misplaced := 0.0       # largest distance between a proxy and its buffer at its drawn tick
	var ages := {}             # label -> Array[float] of host tick_float - drawn tick
	var frames := 0
	var _last := {}            # "label/kind" -> last drawn tick
	func _process(_delta: float) -> void:
		if not on:
			return
		frames += 1
		for label in clients:
			var s: NetSession = clients[label][0]
			var ents: Dictionary = clients[label][1]
			var ticks := []
			for k in ents:
				var e: NetEntity = ents[k]
				if e.drawn_tick < 0.0:
					continue
				ticks.append(e.drawn_tick)
				var key := "%s/%s" % [label, k]
				if _last.has(key) and e.drawn_tick < float(_last[key]) - 1e-9:
					backwards[label] = int(backwards.get(label, 0)) + 1
				_last[key] = e.drawn_tick
				var at := e.buffer.sample(e.drawn_tick, s.time.tick_dt)
				misplaced = maxf(misplaced, e.body.global_position.distance_to(at["pos"]))
			if label == "adaptive":
				for v in ticks:
					if absf(float(v) - float(ticks[0])) > 1e-9:
						shared_mismatch += 1
			if not ticks.is_empty():
				if not ages.has(label):
					ages[label] = []
				(ages[label] as Array).append(host.time.tick_float() - float(ticks[0]))

var host: NetSession
var host_nodes := {}
var adaptive: NetSession
var adaptive_nodes := {}
var fixed: NetSession
var fixed_nodes := {}
var probe: Probe
var t := 0.0
var started := false
var port := NetTest.port(416)   # the PORT environment variable (default 47000) + 416

func _build(n: String, nodes: Dictionary, interp: String) -> NetSession:
	var world := SubViewport.new()
	world.name = n + "World"
	world.own_world_3d = true
	root.add_child(world)
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	s.interpolation = interp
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
	var rb := RigidBody3D.new()
	rb.name = "Box"
	rb.gravity_scale = 0.0
	rb.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	rb.linear_damp = 0.0
	rb.can_sleep = false
	rb.position = Vector3(0, 5, 3)
	var shape := CollisionShape3D.new()
	shape.shape = SphereShape3D.new()
	rb.add_child(shape)
	level.add_child(rb)
	var np := NetProp.new()
	np.name = "NetProp"
	rb.add_child(np)
	var cb := CharacterBody3D.new()
	cb.name = "Player"
	cb.position = Vector3(0, 0, -3)
	var head := Node3D.new()
	head.name = "Head"
	cb.add_child(head)
	var cam := Node3D.new()
	cam.name = "Camera"
	head.add_child(cam)
	var hand := Node3D.new()
	hand.name = "Hand"
	cam.add_child(hand)
	level.add_child(cb)
	var npl := NetPlayer.new()
	npl.name = "NetPlayer"
	cb.add_child(npl)
	nodes["transform"] = nt
	nodes["prop"] = np
	nodes["player"] = npl
	return s

func _initialize() -> void:
	host = _build("Host", host_nodes, NetRenderClock.FIXED)
	adaptive = _build("Adaptive", adaptive_nodes, NetRenderClock.ADAPTIVE)
	fixed = _build("Fixed", fixed_nodes, NetRenderClock.FIXED)
	probe = Probe.new()
	probe.process_priority = 1000
	probe.host = host
	probe.clients = {"adaptive": [adaptive, adaptive_nodes], "fixed": [fixed, fixed_nodes]}
	root.add_child(probe)

func _physics_process(delta: float) -> bool:
	if not started:
		return false
	var cb := (host_nodes["player"] as NetPlayer).body as CharacterBody3D
	cb.global_position += Vector3(SPEED, 0, 0) * delta
	return false

func _process(delta: float) -> bool:
	if not started:
		started = true
		if host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) != OK:
			return _done(["host failed"])
		var link := {"port": port, "latency_ms": 40.0, "jitter_ms": 15.0}
		adaptive.join(NetENetTransport.new(), link)
		fixed.join(NetENetTransport.new(), link)
		((host_nodes["prop"] as NetProp).body as RigidBody3D).linear_velocity = Vector3(SPEED, 0, 0)
	t += delta
	(host_nodes["transform"] as NetTransform).body.global_position = Vector3(SPEED * t, 0, 0)
	probe.on = t >= 4.0 and adaptive.local_id > 0 and fixed.local_id > 0
	if t < 10.0:
		return false
	var fails: Array[String] = []
	var c := adaptive.render_clock(1)
	if c == null:
		return _done(["the adaptive client has no render clock"])
	var a_age := _median(probe.ages.get("adaptive", []))
	var f_age := _median(probe.ages.get("fixed", []))
	print("render clock: %d frames; adaptive delay %.2f ticks (lateness %.2f, bias %.2f), underruns %.2f%%, drawn %.2f ticks behind the host; fixed %.2f ticks behind, %d backward steps" % [probe.frames, c.delay, c.lateness, c.bias, c.underrun_rate() * 100.0, a_age, f_age, int(probe.backwards.get("fixed", 0))])
	if probe.frames < 200:
		fails.append("too few frames (%d)" % probe.frames)
	if probe.shared_mismatch > 0:
		fails.append("adaptive: proxies drawn at different ticks in one frame %d times" % probe.shared_mismatch)
	if int(probe.backwards.get("adaptive", 0)) > 0:
		fails.append("adaptive: the drawn tick stepped back %d times" % int(probe.backwards.get("adaptive", 0)))
	if probe.misplaced > 0.001:
		fails.append("a proxy stood %.1f mm from its buffer's pose at its drawn tick" % (probe.misplaced * 1000.0))
	if c.delay < NetRenderClock.FLOOR or c.delay > 4.0:
		fails.append("adaptive delay %.2f ticks outside [%.1f, 4]" % [c.delay, NetRenderClock.FLOOR])
	if c.underrun_rate() > 0.03:
		fails.append("adaptive underruns %.2f%%" % (c.underrun_rate() * 100.0))
	if not (a_age < f_age - 0.3):
		fails.append("adaptive draws %.2f ticks behind the host, fixed %.2f: not closer" % [a_age, f_age])
	for k in KINDS:
		if (adaptive_nodes[k] as NetEntity).drawn_mode == "":
			fails.append("adaptive: %s never drawn" % k)
	return _done(fails)

func _median(a: Array) -> float:
	if a.is_empty():
		return NAN
	var s := a.duplicate()
	s.sort()
	return float(s[s.size() / 2])

func _done(fails: Array[String]) -> bool:
	for s in [host, adaptive, fixed]:
		if s.active:
			s.leave()
	if fails.is_empty():
		print("render clock: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(fails))
		quit(1)
	return true

extends SceneTree
## Drawn position of remote proxies against their interpolation target, with physics interpolation
## on (as in the project). A host and a client session in one process over localhost ENet; the host
## moves a NetTransform, a NetProp (a RigidBody3D coasting at 3 m/s) and its own NetPlayer at 3 m/s.
## On the client, a probe that runs after every other _process each rendered frame compares where
## each proxy is drawn with the pose its buffer gives for the render tick it was drawn at this frame
## (NetEntity.drawn_tick). Drawn: what
## SceneTreeFTI hands the renderer at the end of the frame, that is the engine's interpolation for
## this frame (get_global_transform_interpolated) for an interpolated body, else the body's
## transform once every _process has run. Placing proxies in _physics_process drew them up to a
## physics step behind, a rigid proxy up to a network tick (centimetres at this speed); placed every
## frame with interpolation off they must match to within 2 mm. The host's copies keep physics
## interpolation. The host's snapshots of the coasting prop, written in _process, must carry the
## physics server's pose (its latest step), not the node's (a step, 5 cm, behind).
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/proxy_draw.gd

var port := NetTest.port(415)   # the PORT environment variable (default 47000) + 415
const SPEED := 3.0

class Probe extends Node:
	var entities: Array = []   # [label, NetEntity]
	var errors := {}           # label -> Array[float]
	var modes := {}            # label -> physics interpolation on (true/false) while sampled
	var on := false
	func _process(_delta: float) -> void:
		if not on:
			return
		for pair in entities:
			var label: String = pair[0]
			var e: NetEntity = pair[1]
			if e.buffer.size() < 2 or e.drawn_tick < 0.0:
				continue
			# The pose for the tick it was drawn at this frame (NetEntity.drawn_tick): recomputing the
			# render tick here would see a later time than the proxy did, off by the speed times the gap.
			var s := e.buffer.sample(e.drawn_tick, e.session.time.tick_dt)
			# get_global_transform_interpolated() is the frame-start pass; a body that is not
			# interpolated is drawn where it stands after _process (the frame-end pass).
			var interpolated := e.body.is_physics_interpolated_and_enabled()
			var drawn := e.body.get_global_transform_interpolated().origin if interpolated else e.body.global_position
			if not errors.has(label):
				errors[label] = []
			(errors[label] as Array).append(drawn.distance_to(s["pos"]))
			modes[label] = interpolated

var host: NetSession
var client: NetSession
var host_nodes := {}
var client_nodes := {}
var probe: Probe
var t := 0.0
var started := false
var prop_fresh := 0
var prop_stale := 0

func _build(n: String, nodes: Dictionary) -> NetSession:
	# Each peer in its own 3D world, as in its own process: the host's live box must not collide
	# with the client's proxy of it.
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
	# 1. NetTransform on a plain Node3D.
	var mover := Node3D.new()
	mover.name = "Mover"
	level.add_child(mover)
	var nt := NetTransform.new()
	nt.name = "NetTransform"
	mover.add_child(nt)
	# 2. NetProp on a weightless RigidBody3D with no damping (coasts at constant speed on the host).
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
	# 3. NetPlayer on a CharacterBody3D, owned by the host (static entity, owner_peer 1).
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
	host = _build("Host", host_nodes)
	client = _build("Client", client_nodes)
	probe = Probe.new()
	probe.process_priority = 1000
	root.add_child(probe)
	for k in ["transform", "prop", "player"]:
		probe.entities.append([k, client_nodes[k]])
	host.time.ticked.connect(_check_prop_snapshot)   # after the session's handler: the tick is written

## The host's prop entry, written again as the session wrote it for this tick.
func _check_prop_snapshot(tick: int) -> void:
	var np := host_nodes["prop"] as NetProp
	if not host.active or Engine.is_in_physics_frame() or not np.should_send_from_host():
		return
	var w := NetPacketWriter.new()
	np.write_snapshot(w, tick)
	var r := NetPacketReader.new(w.bytes())
	r.get_u8()
	r.get_u32()   # host-issued ownership epoch
	var x: float = (r.get_body_state()[0] as Vector3).x
	if absf(x - (NetEntity.rigid_state(np.rb)[0] as Vector3).x) < 0.006:
		prop_fresh += 1
	elif absf(x - np.rb.global_position.x) < 0.006:
		prop_stale += 1

func _physics_process(delta: float) -> bool:
	if not started:
		return false
	# The host's game code: its player walks in physics frames like a character controller would.
	var cb := (host_nodes["player"] as NetPlayer).body as CharacterBody3D
	cb.velocity = Vector3(SPEED, 0, 0)
	cb.global_position += cb.velocity * delta
	return false

func _process(delta: float) -> bool:
	if not started:
		started = true
		if host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) != OK:
			return _done(["host failed"])
		client.join(NetENetTransport.new(), {"port": port, "latency_ms": 30.0})
		((host_nodes["prop"] as NetProp).body as RigidBody3D).linear_velocity = Vector3(SPEED, 0, 0)
	t += delta
	(host_nodes["transform"] as NetTransform).body.global_position = Vector3(SPEED * t, 0, 0)
	probe.on = t >= 2.0 and client.local_id > 0
	if t < 5.0:
		return false
	var fails: Array[String] = []
	for k in ["transform", "prop", "player"]:
		var errs: Array = probe.errors.get(k, [])
		var mx := 0.0
		var sum := 0.0
		for v in errs:
			mx = maxf(mx, v)
			sum += v
		var mean := sum / maxf(errs.size(), 1)
		print("proxy draw: %-9s %4d frames, drawn vs interpolation target mean %.2f mm, max %.2f mm, physics interpolation %s" % [k, errs.size(), mean * 1000.0, mx * 1000.0, "on" if probe.modes.get(k, true) else "off"])
		if errs.size() < 60:
			fails.append("%s: too few frames sampled (%d)" % [k, errs.size()])
		elif mx > 0.002:
			fails.append("%s: drawn up to %.1f mm away from its interpolation target" % [k, mx * 1000.0])
		if probe.modes.get(k, true):
			fails.append("%s: the client's proxy still has physics interpolation on" % k)
		var host_body: Node3D = (host_nodes[k] as NetEntity).body
		if not host_body.is_physics_interpolated_and_enabled():
			fails.append("%s: the host's copy lost physics interpolation" % k)
	print("proxy draw: host prop snapshots %d with the latest step, %d a step old" % [prop_fresh, prop_stale])
	if prop_fresh < 50 or prop_stale > 0:
		fails.append("the host's prop snapshots carry the node's pose, a step old (%d fresh, %d stale)" % [prop_fresh, prop_stale])
	return _done(fails)

func _done(fails: Array[String]) -> bool:
	if host.active:
		host.leave()
	if client.active:
		client.leave()
	if fails.is_empty():
		print("proxy draw: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(fails))
		quit(1)
	return true

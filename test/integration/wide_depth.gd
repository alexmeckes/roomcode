extends SceneTree
## Plane-locked entities spawned far away in a wide world (roomcode/world_bound 2000 m: 2D positions
## and the SPAWN position go as int24). A host and two clients in one process over localhost ENet;
## client B joins 2.5 s after the spawns (the spawn replay and BODY_SYNC). The host spawns a NetBody
## locked to XY at a depth of -400.125 m, a NetTransform locked to XZ at a depth of -500.375 m (both
## negative half centimetres, where rounding rules disagree), and a NetBody whose rigid body is a
## sibling 7 mm along the normal (rigid_path) spawned at a depth of 500.0065 m (its snap happens off
## the cm grid), all hundreds of metres from the origin in the plane too, and moves them in their
## planes. The depth never travels in the snapshots, so the SPAWN must carry it past int16's 327.67 m
## and the host must start from the position SPAWN carries: every peer must hold each entity at the
## host's depth to within 1 mm (a disagreement is a whole cm), the host within 1 cm of the depth it
## asked for, and draw it within 0.5 m of the host in the plane (the render delay at 1.5 m/s). A
## client's bodies must sit at that depth in the physics server too (a frozen kinematic proxy that
## Jolt never moved along its locked normal kept the offset body 3 mm off between draws). The body's
## state is 14 bytes (wide).
## Then client C joins pretending its roomcode/world_bound is 100 m (int16 positions) while it reads
## WELCOME: it must push an error (expected in the log), end its session with "world_bound_mismatch"
## before session_started or any spawn, and the host must drop it.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/wide_depth.gd

const BODY_AT := Vector3(400.0, 1.0, -400.125)
const MOVER_AT := Vector3(-450.0, -500.375, 700.0)
const OFFSET_AT := Vector3(-300.0, 2.0, 500.0065)
const OFFSET_DEPTH := 0.007   # the offset body's rigid body, along the normal from the scene root
const SPEED := 1.5

var host: NetSession
var a: NetSession
var b: NetSession
var c: NetSession
var port := NetTest.port(418)   # the PORT environment variable (default 47000) + 418
var t := 0.0
var started := false
var spawned_at := -1.0
var b_joined := false
var c_joined_at := -1.0
var c_started := false
var c_reason := ""
var c_ended_at := -1.0
var host_peers_before_c := 0
var body_id := 0
var mover_id := 0
var offset_id := 0
var host_body: NetBody
var host_mover: NetTransform
var host_offset: NetBody
var fails: Array[String] = []

func _build(n: String, scenes: Array[PackedScene]) -> NetSession:
	var world := SubViewport.new()
	world.name = n + "World"
	world.own_world_3d = true
	root.add_child(world)
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	s.spawnable_scenes = scenes
	world.add_child(s)
	var level := Node3D.new()
	level.name = "Level"
	s.add_child(level)
	s.level_root = level
	return s

func _pack(root_node: Node) -> PackedScene:
	for ch in root_node.get_children():
		ch.owner = root_node
		for cc in ch.get_children():
			cc.owner = root_node
	var ps := PackedScene.new()
	ps.pack(root_node)
	root_node.free()
	return ps

func _body_scene() -> PackedScene:
	var rb := _rigid("Far")
	var nb := NetBody.new()
	nb.name = "NetBody"
	nb.plane = NetPlane.XY
	rb.add_child(nb)
	return _pack(rb)

func _offset_scene() -> PackedScene:
	var n := Node3D.new()
	n.name = "Offset"
	var rb := _rigid("Rb")
	rb.position = Vector3(0.0, 0.0, OFFSET_DEPTH)
	n.add_child(rb)
	var nb := NetBody.new()
	nb.name = "NetBody"
	nb.plane = NetPlane.XY
	nb.rigid_path = NodePath("../Rb")
	n.add_child(nb)
	return _pack(n)

func _mover_scene() -> PackedScene:
	var m := Node3D.new()
	m.name = "Mover"
	var nt := NetTransform.new()
	nt.name = "NetTransform"
	nt.plane = NetPlane.XZ
	m.add_child(nt)
	return _pack(m)

func _initialize() -> void:
	ProjectSettings.set_setting("roomcode/world_bound", 2000.0)
	Engine.physics_ticks_per_second = 60
	var scenes: Array[PackedScene] = [_body_scene(), _mover_scene(), _offset_scene()]
	host = _build("Host", scenes)
	a = _build("A", scenes)
	b = _build("B", scenes)
	c = _build("C", scenes)
	# C stands in for a peer whose roomcode/world_bound is 100 m while it reads the host's WELCOME.
	c.register_handler(NetSchema.Packet.WELCOME, func(from: int, r: NetPacketReader) -> void:
		ProjectSettings.set_setting("roomcode/world_bound", 100.0)
		c._on_welcome(from, r)
		ProjectSettings.set_setting("roomcode/world_bound", 2000.0))
	c.session_started.connect(func(_is_host: bool) -> void: c_started = true)
	c.session_ended.connect(func(reason: String) -> void:
		c_reason = reason
		c_ended_at = t)

func _process(delta: float) -> bool:
	if not started:
		started = true
		if host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) != OK:
			return _done(["host failed"])
		a.join(NetENetTransport.new(), {"port": port, "latency_ms": 30.0})
	t += delta
	if spawned_at < 0.0 and host.in_game_peers().size() == 1 and a.local_id > 0:
		spawned_at = t
		host_body = host.spawn(0, 1, BODY_AT) as NetBody
		host_body.rb.linear_velocity = Vector3(SPEED, 0.0, 0.0)
		host_mover = host.spawn(1, 1, MOVER_AT) as NetTransform
		host_offset = host.spawn(2, 1, OFFSET_AT) as NetBody
		host_offset.rb.linear_velocity = Vector3(0.0, SPEED, 0.0)
		body_id = host_body.net_id
		mover_id = host_mover.net_id
		offset_id = host_offset.net_id
	if host_mover:
		host_mover.body.global_position += Vector3(0.0, 0.0, SPEED * delta)
	if spawned_at >= 0.0 and t - spawned_at >= 2.5 and not b_joined:
		b_joined = true
		b.join(NetENetTransport.new(), {"port": port, "latency_ms": 30.0})
	if t > 20.0:
		return _done(["timed out (spawned at %.1f, B joined %s, C joined at %.1f, C ended %s)" % [spawned_at, str(b_joined), c_joined_at, c_reason]])
	if not b_joined or t - spawned_at < 5.0:
		return false
	if c_joined_at < 0.0:
		_check_depths()
		host_peers_before_c = host.peers.size()
		c_joined_at = t
		print("wide depth: C joins with a narrow world_bound; the roomcode error that follows is expected")
		c.join(NetENetTransport.new(), {"port": port})
		return false
	if c_reason == "" or t - c_ended_at < 1.0:
		return false   # C's session ends at WELCOME; then give the host a second to see it go
	if c_reason != "world_bound_mismatch":
		fails.append("C: the session ended with %s, not world_bound_mismatch" % c_reason)
	if c_started:
		fails.append("C: session_started fired despite the world_bound mismatch")
	if c.active:
		fails.append("C: still active after the world_bound mismatch")
	if c.registry.get_entity(body_id) or c.registry.get_entity(mover_id) or c.registry.get_entity(offset_id):
		fails.append("C: spawned entities arrived despite the world_bound mismatch")
	if host.peers.size() != host_peers_before_c:
		fails.append("the host has %d peers after C left, %d before C joined" % [host.peers.size(), host_peers_before_c])
	return _done(fails)

func _check_depths() -> void:
	if host_body.state_size() != 14:
		fails.append("the host's body state is %d bytes, not 14 (wide)" % host_body.state_size())
	var hb := host_body.rb.global_position
	var hm := host_mover.body.global_position
	var ho := host_offset.rb.global_position
	var line := "wide depth: host body %s, mover %s, offset body %s" % [str(hb), str(hm), str(ho)]
	if absf(hb.z - BODY_AT.z) > 0.01 or absf(hm.y - MOVER_AT.y) > 0.01 or absf(ho.z - (OFFSET_AT.z + OFFSET_DEPTH)) > 0.01:
		fails.append("the host holds its entities away from the depths it asked for")
	for s in [a, b]:
		var cb: NetBody = s.registry.get_entity(body_id) as NetBody
		var cm: NetTransform = s.registry.get_entity(mover_id) as NetTransform
		var co: NetBody = s.registry.get_entity(offset_id) as NetBody
		if cb == null or cm == null or co == null:
			fails.append("%s: spawned entities missing (body %s, mover %s, offset body %s)" % [s.name, str(cb), str(cm), str(co)])
			continue
		var pb := cb.rb.global_position
		var pm := cm.body.global_position
		var po := co.rb.global_position
		line += "; %s body %s, mover %s, offset body %s" % [s.name, str(pb), str(pm), str(po)]
		if absf(pb.z - hb.z) > 0.001:
			fails.append("%s: the body's depth is %.3f m, the host's %.3f m" % [s.name, pb.z, hb.z])
		if absf(pm.y - hm.y) > 0.001:
			fails.append("%s: the mover's depth is %.3f m, the host's %.3f m" % [s.name, pm.y, hm.y])
		if absf(po.z - ho.z) > 0.001:
			fails.append("%s: the offset body's depth is %.3f m, the host's %.3f m" % [s.name, po.z, ho.z])
		var jb := _physics_pos(cb.rb)
		var jo := _physics_pos(co.rb)
		if absf(jb.z - hb.z) > 0.001 or absf(jo.z - ho.z) > 0.001:
			fails.append("%s: the physics server has the bodies at depths %.3f and %.3f m, the host %.3f and %.3f m" % [s.name, jb.z, jo.z, hb.z, ho.z])
		if cb.drawn_tick < 0.0 or Vector2(pb.x - hb.x, pb.y - hb.y).length() > 0.5:
			fails.append("%s: the body is drawn %s, the host has it at %s" % [s.name, str(pb), str(hb)])
		if cm.drawn_tick < 0.0 or Vector2(pm.x - hm.x, pm.z - hm.z).length() > 0.5:
			fails.append("%s: the mover is drawn %s, the host has it at %s" % [s.name, str(pm), str(hm)])
		if co.drawn_tick < 0.0 or Vector2(po.x - ho.x, po.y - ho.y).length() > 0.5:
			fails.append("%s: the offset body is drawn %s, the host has it at %s" % [s.name, str(po), str(ho)])
	print(line)

func _physics_pos(rb: RigidBody3D) -> Vector3:
	var xf: Transform3D = PhysicsServer3D.body_get_state(rb.get_rid(), PhysicsServer3D.BODY_STATE_TRANSFORM)
	return xf.origin

func _rigid(n: String) -> RigidBody3D:
	var rb := RigidBody3D.new()
	rb.name = n
	rb.gravity_scale = 0.0
	rb.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	rb.linear_damp = 0.0
	rb.can_sleep = false
	var cs := CollisionShape3D.new()
	cs.shape = SphereShape3D.new()
	rb.add_child(cs)
	return rb

func _done(f: Array[String]) -> bool:
	for s in [host, a, b, c]:
		if s.active:
			s.leave()
	if f.is_empty():
		print("wide depth: OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(f))
		quit(1)
	return true

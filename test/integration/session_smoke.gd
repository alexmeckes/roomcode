extends SceneTree
## Two isolated sessions in one process over localhost ENet with 60 ms one-way simulated latency.
## The host moves a Node3D; the client must follow it through NetTransform with a small lag.
## Exit 0 on success, 1 on failure/timeout. Run: godot --headless --path . -s test/integration/session_smoke.gd

var port := NetTest.port(411)   # the PORT environment variable (default 47000) + 411
var host: NetSession
var client: NetSession
var host_mover: Node3D
var client_mover: Node3D
var t := 0.0
var client_started := false
var samples: Array[float] = []
var done := false

func _build(name: String) -> Array:
	var s := NetSession.new()
	s.name = name
	s.isolated_multiplayer = true
	s.player_name = name
	root.add_child(s)
	var level := Node3D.new(); level.name = "Level"; s.add_child(level)
	s.level_root = level
	var mover := Node3D.new(); mover.name = "Mover"; level.add_child(mover)
	var nt := NetTransform.new(); nt.name = "NetTransform"; mover.add_child(nt)
	return [s, mover]

func _initialize() -> void:
	var h := _build("Host"); host = h[0]; host_mover = h[1]
	var c := _build("Client"); client = c[0]; client_mover = c[1]
	client.session_started.connect(func(_is_host): client_started = true)
	print("smoke: sessions created")

var _started := false
func _start() -> void:
	_started = true
	assert(host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK)
	assert(client.join(NetENetTransport.new(), {"port": port, "latency_ms": 60.0}) == OK)

func _fail(msg: String) -> void:
	print("FAIL: " + msg)
	done = true
	quit(1)

func _process(delta: float) -> bool:
	if done:
		return true
	if not _started:
		_start()   # nodes are in the tree and ready by the first frame
	t += delta
	host_mover.global_position = Vector3(t * 1.0, 0.0, 0.0)  # 1 m/s along x
	if t > 12.0:
		_fail("timeout; client_started=%s host peers=%s client peers=%s" % [client_started, str(host.peers), str(client.peers)])
		return true
	if not client_started:
		return false
	# Let the stream settle, then sample the lag for 2 seconds.
	if t > 3.0 and t < 5.0:
		samples.append(host_mover.global_position.x - client_mover.global_position.x)
	if t >= 5.0:
		var sum := 0.0
		var mn := 1e9
		var mx := -1e9
		for v in samples:
			sum += v; mn = minf(mn, v); mx = maxf(mx, v)
		var mean := sum / maxf(samples.size(), 1)
		var rtt := client.time.rtt_ms
		var static_id: int = client_mover.get_node("NetTransform").net_id
		print("smoke: client lag mean=%.3f m (min %.3f max %.3f) rtt=%.0f ms static_id=%d host_tick=%d client_tick=%d" % [mean, mn, mx, rtt, static_id, host.time.tick, client.time.tick])
		# Expected lag: 60 ms latency + the render delay (adaptive, the default: from 3 ticks, 100 ms,
		# falling towards the 1.5-tick floor on this quiet link) at 1 m/s = 0.11-0.16 m. Allow slack.
		if samples.size() < 30:
			_fail("too few samples"); return true
		if mean < 0.08 or mean > 0.45:
			_fail("lag out of range"); return true
		if mx - mn > 0.25:
			_fail("client motion is jittery (spread %.3f)" % (mx - mn)); return true
		if rtt < 100.0 or rtt > 220.0:
			_fail("rtt estimate off: %.0f" % rtt); return true
		if absi(host.time.tick - client.time.tick) > 6:
			_fail("clocks not aligned"); return true
		if static_id != 1:
			_fail("static id mismatch"); return true
		print("smoke: OK")
		done = true
		host.leave(); client.leave()
		quit(0)
		return true
	return false

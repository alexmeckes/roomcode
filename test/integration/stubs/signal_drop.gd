extends SceneTree
## Run by scenario_signaldrop.sh against a local signaling Worker: only signaling connections are cut,
## each through a TCP hop of its own, while the game runs over WebRTC on localhost.
##   1. the host's connection drops: the guest plays on, the host takes its room back, the code works
##   2. the guest's connection drops: both play on
##   3. the host's connection drops and the host is silent too: the guest leaves with "host_left"

const PLAY_ON_S := 5.0   # longer than NetWebRTCTransport.DOUBT_S

## A TCP relay to the Worker whose cut() drops the connections it carries.
class Hop:
	var server := TCPServer.new()
	var pairs: Array = []   # [client side, worker side]
	var port := 0
	var worker_port := 0
	func _init(to: int) -> void:
		worker_port = to
		server.listen(0, "127.0.0.1")
		port = server.get_local_port()
	func url() -> String:
		return "ws://127.0.0.1:%d" % port
	func poll() -> void:
		while server.is_connection_available():
			var up := StreamPeerTCP.new()
			up.connect_to_host("127.0.0.1", worker_port)
			pairs.append([server.take_connection(), up])
		for p in pairs:
			p[0].poll()
			p[1].poll()
			if p[1].get_status() == StreamPeerTCP.STATUS_CONNECTED:
				_pump(p[0], p[1])
				_pump(p[1], p[0])
	func _pump(a: StreamPeerTCP, b: StreamPeerTCP) -> void:
		var n := a.get_available_bytes()
		if n > 0:
			b.put_data(a.get_data(n)[1])
	func cut() -> void:
		for p in pairs:
			p[0].disconnect_from_host()
			p[1].disconnect_from_host()
		pairs.clear()

var host: NetSession
var guest: NetSession
var late: NetSession
var host_hop: Hop
var guest_hop: Hop
var ends := {}     # session name -> reason
var step := 0
var t := 0.0
var total := 0.0
var worker_url := ""

func _build(n: String) -> NetSession:
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	root.add_child(s)
	var level := Node3D.new()
	s.add_child(level)
	s.level_root = level
	s.session_ended.connect(func(reason: String): ends[n] = reason)
	return s

func _join(s: NetSession, url: String) -> void:
	s.join(NetWebRTCTransport.new(), {"signal_url": url, "code": (host.transport as NetWebRTCTransport).room_code})

func _next() -> void:
	step += 1
	t = 0.0

func _finish(failure: String) -> bool:
	print("PASS" if failure == "" else "FAIL: " + failure)
	for s in [host, guest, late]:
		if s:
			s.leave()
	quit(0 if failure == "" else 1)
	return true

func _process(delta: float) -> bool:
	t += delta
	total += delta
	for h in [host_hop, guest_hop]:
		if h:
			h.poll()
	if total > 60.0:
		return _finish("timeout in step %d (%s)" % [step, ends])
	match step:
		0:
			var worker_port := int(OS.get_cmdline_user_args()[0])
			worker_url = "ws://127.0.0.1:%d" % worker_port
			host_hop = Hop.new(worker_port)
			guest_hop = Hop.new(worker_port)
			host = _build("host")
			guest = _build("guest")
			host.host(NetWebRTCTransport.new(), {"signal_url": host_hop.url()})
			_next()
		1:
			if (host.transport as NetWebRTCTransport).room_code != "":
				_join(guest, guest_hop.url())
				_next()
		2:
			if host.in_game_peers().size() == 1 and t > 1.0:
				host_hop.cut()
				_next()
		3:
			if t > PLAY_ON_S:
				if not guest.active or not host.active or host.in_game_peers().size() != 1:
					return _finish("the host's signaling dropped and the game ended (%s)" % ends)
				print("ok: the host's signaling dropped, the game went on")
				late = _build("late")
				_join(late, worker_url)
				_next()
		4:
			if not late.active:
				return _finish("the room code died with the host's connection (%s)" % ends)
			if host.in_game_peers().size() == 2:
				print("ok: a new guest joined with the same code")
				guest_hop.cut()
				_next()
		5:
			if t > PLAY_ON_S:
				if not guest.active or host.in_game_peers().size() != 2:
					return _finish("a guest's signaling dropped and it lost its game (%s)" % ends)
				print("ok: a guest's signaling dropped, the game went on")
				# A crash, as the guests see it: no signaling connection and no answers.
				host.register_handler(NetSchema.Packet.PING, func(_from, _r): pass)
				host_hop.cut()
				host_hop.server.stop()
				_next()
		6:
			if not guest.active and not late.active:
				if ends["guest"] != "host_left" or ends["late"] != "host_left":
					return _finish("a silent host: wrong reasons (%s)" % ends)
				print("ok: a host gone from both was noticed after %.1f s" % t)
				return _finish("")
			if t > 10.0:
				return _finish("nobody noticed the silent host")
	return false

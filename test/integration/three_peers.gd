extends SceneTree
## Three isolated sessions in one process over localhost ENet: a host and clients A and B.
## A and B leave in the same frame while the host's peer_left handler broadcasts: first with the
##    host wrapped by the lag simulator at zero (pass-through; no errors at all), then with a bare
##    ENet peer (no send errors from script; SceneMultiplayer's own relay notice to the closed peer
##    is the engine's and is only reported).
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/three_peers.gd

const PORT := 47413
const ErrorCapture := preload("res://test/error_capture.gd")
const SEND_ERRORS := ["Unable to send packet", "Invalid target peer", "isn't currently active"]

var host: NetSession
var a: NetSession
var b: NetSession
var got := {"Host": [], "A": [], "B": []}   # session name -> [[event name, args, from]]
var left: Array[int] = []
var failures: Array[String] = []
var errs: Logger
var step := 0
var round := 0     # 0: host wrapped (pass-through), 1: bare ENet host
var t := 0.0
var step_t := 0.0

func _build(n: String) -> NetSession:
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	s.player_name = n
	root.add_child(s)
	var level := Node3D.new()
	level.name = "Level"
	s.add_child(level)
	s.level_root = level
	s.event_received.connect(func(ev: String, args: Array, from: int): got[n].append([ev, args, from]))
	return s

func _initialize() -> void:
	host = _build("Host")
	a = _build("A")
	b = _build("B")
	# What a game's peer_left handler might do: tell the others (voice channel, events channel).
	host.peer_left.connect(func(id: int):
		left.append(id)
		host.broadcast_in_game(PackedByteArray([200, 1]), NetSchema.CH_VOICE, false)
		host.send_event("peer_gone", [id]))

func _process(delta: float) -> bool:
	t += delta
	step_t += delta
	if t > 30.0:
		_fail("timeout in step %d round %d" % [step, round])
		return _finish()
	match step:
		0:
			var opts := {"port": PORT} if round == 0 else {"port": PORT, "lag_sim": false}
			if host.host(NetENetTransport.new(), opts) != OK:
				_fail("host failed")
				return _finish()
			a.join(NetENetTransport.new(), {"port": PORT, "lag_sim": false})
			b.join(NetENetTransport.new(), {"port": PORT, "lag_sim": false})
			_next(1)
		1:
			if host.in_game_peers().size() == 2 and a.local_id > 0 and b.local_id > 0 and step_t > 0.5:
				_next(4)
		4:
			errs = ErrorCapture.new().install()
			left.clear()
			a.leave()
			b.leave()   # same frame: the host sees both disconnects in one poll
			_next(5)
		5:
			if step_t > 1.0:
				errs.uninstall()
				_expect(left.size() == 2, "host saw both peers leave (%s)" % str(left))
				_expect(host.peers.keys() == [1], "host's peer list is empty (%s)" % str(host.peers.keys()))
				var label := "wrapped host" if round == 0 else "bare ENet host"
				var ours: Array[String] = errs.matching(SEND_ERRORS, round == 1)
				_expect(ours.is_empty(), "%s: no sends to the closed peer: %s" % [label, str(ours)])
				var all: Array[String] = errs.matching(SEND_ERRORS)
				print("three peers: %s, same-frame leave: %d send errors from roomcode, %d in total (the engine's own relay notice)" % [label, ours.size(), all.size()])
				host.leave()
				round += 1
				_next(0 if round < 2 else 6)
		6:
			return _finish()
	return false

func _next(s: int) -> void:
	step = s
	step_t = 0.0

func _has(who: String, ev: String, args: Array, from: int) -> bool:
	for e in got[who]:
		if e[0] == ev and e[1] == args and e[2] == from:
			return true
	return false

func _expect(ok: bool, what: String) -> void:
	if not ok:
		failures.append(what)

func _fail(msg: String) -> void:
	failures.append(msg)

func _finish() -> bool:
	for s in [host, a, b]:
		if s.active:
			s.leave()
	if failures.is_empty():
		print("three peers: same-frame leave OK")
		quit(0)
	else:
		print("FAIL:\n  " + "\n  ".join(failures))
		quit(1)
	return true

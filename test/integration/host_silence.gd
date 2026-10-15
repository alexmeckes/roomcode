extends SceneTree
## Host silence and name hygiene, two isolated sessions in one process over localhost ENet.
## 1. The guest's host_silent_s(): with the host not answering (its multiplayer poll paused) it passes 2;
##    resumed it drops under 1; a 3 s stall of the guest's own frames does not count against the host.
## 2. The HELLO name cap: a 1000-character name with bidirectional and zero-width marks and a control
##    character reaches the host as 32 clean characters, and a peer list carrying such a name is cleaned
##    on the guest too.
## Exit 0 on success, 1 on failure. Run: godot --headless --path . -s test/integration/host_silence.gd

var port := NetTest.port(419)   # the PORT environment variable (default 47000) + 419
const DIRTY_NAME := "\u202eab\u200bcd" + "x" + "\u2066" + "\u0007"   # plus 1000 more x below

var host: NetSession
var guest: NetSession
var failures: Array[String] = []
var step := 0
var t := 0.0
var step_t := 0.0
var clean := "abcd" + "x".repeat(28)   # DIRTY_NAME cleaned and cut: 32 characters
var last_pong := 0
var stalled_at := 0

func _initialize() -> void:
	host = _build("Host")
	guest = _build("Guest")
	guest.player_name = DIRTY_NAME + "x".repeat(1000)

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
	return s

func _process(delta: float) -> bool:
	t += delta
	step_t += delta
	if t > 40.0:
		_expect(false, "timeout in step %d (guest silent %.2f s)" % [step, guest.host_silent_s()])
		return _finish()
	match step:
		0:
			if host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) != OK:
				_expect(false, "host failed")
				return _finish()
			guest.join(NetENetTransport.new(), {"port": port, "lag_sim": false})
			_next(1)
		1:
			# Connected, a few pongs in: silence is small, and the host holds the guest's cleaned name.
			if guest.local_id > 0 and step_t > 1.5 and host.peers.has(guest.local_id):
				_expect(guest.host_silent_s() < 1.0, "silence while the host answers: %.2f" % guest.host_silent_s())
				_expect(host.is_host and host.host_silent_s() == 0.0, "the host is never silent")
				var seen: String = host.peers[guest.local_id]["name"]
				_expect(seen == clean, "the host keeps a cleaned name of 32 characters, got %d: %s" % [seen.length(), seen.c_escape()])
				_expect(seen.length() == NetSession.MAX_NAME_LEN, "MAX_NAME_LEN")
				_expect(guest.peers.has(guest.local_id) and guest.peers[guest.local_id]["name"] == clean, "the guest's peer list carries it cleaned")
				_next(2)
		2:
			# The host stops answering (its poll is paused, the guest's is driven by hand).
			multiplayer_poll = false
			_next(3)
		3:
			guest._mp.poll()
			if guest.host_silent_s() > 2.0:
				_expect(step_t > 1.5, "silence grew with time, not at once (%.2f s)" % step_t)
				multiplayer_poll = true
				_next(4)
		4:
			if guest.host_silent_s() < 1.0:
				print("host_silence: resumed after %.2f s" % step_t)
				last_pong = guest._last_pong_ms
				_next(5)
		5:
			# Wait for a fresh pong, then stall the guest's own frames for 3 s right after it.
			if guest._last_pong_ms != last_pong:
				stalled_at = Time.get_ticks_msec()
				OS.delay_msec(3000)
				_next(6)
		6:
			var stalled := (Time.get_ticks_msec() - stalled_at) / 1000.0
			_expect(stalled >= 3.0, "the stall happened (%.2f s)" % stalled)
			_expect(guest.host_silent_s() < 1.0, "a 3 s stall of the guest's own frames is not the host's silence: %.2f s" % guest.host_silent_s())
			_next(7)
		7:
			# A peer list from a host that did not clean the name: the guest cleans it.
			var w := NetPacketWriter.new()
			w.put_u8(NetSchema.Packet.PEER_LIST)
			w.put_u16(1)
			w.put_u32(7)
			w.put_string(DIRTY_NAME + "x".repeat(1000))
			w.put_u8(0)
			w.put_u8(NetSession.PeerState.IN_GAME)
			var r := NetPacketReader.new(w.bytes())
			r.get_u8()
			guest._on_peer_list(1, r)
			_expect(guest.peers.has(7) and guest.peers[7]["name"] == clean, "the guest cleans a peer list's names")
			return _finish()
	return false

func _next(s: int) -> void:
	step = s
	step_t = 0.0

func _expect(ok: bool, msg: String) -> void:
	if not ok:
		failures.append(msg)

func _finish() -> bool:
	multiplayer_poll = true
	host.leave()
	guest.leave()
	if failures.is_empty():
		print("host_silence: OK")
		quit(0)
	else:
		for f in failures:
			print("FAIL: " + f)
		quit(1)
	return true

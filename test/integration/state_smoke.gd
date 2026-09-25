extends SceneTree
## Two isolated sessions over localhost ENet: replicated state (host set, client request, mirrored
## property), named events both ways, lobby ready flags and the peer list, kick, and a rejoin that
## the host recognises by identity. Exit 0 on success.

var port := NetTest.port(412)   # the PORT environment variable (default 47000) + 412
var host: NetSession
var client: NetSession
var host_state: NetState
var client_state: NetState
var host_door: Node
var client_door: Node
var t := 0.0
var step := 0
var step_t := 0.0
var done := false
var client_changes := []
var host_events := []
var client_events := []
var client_ended := ""
var rejoined := []
var host_seen_ready := false

func _build(name: String) -> Array:
	var s := NetSession.new()
	s.name = name
	s.isolated_multiplayer = true
	s.player_name = name
	root.add_child(s)
	var level := Node3D.new(); level.name = "Level"; s.add_child(level)
	s.level_root = level
	var score := Node.new(); score.name = "Score"; level.add_child(score)
	var st := NetState.new(); st.name = "NetState"; score.add_child(st)
	var door := Node.new(); door.name = "Door"; door.set_script(preload("res://test/integration/stubs/door_stub.gd")); level.add_child(door)
	var ds := NetState.new(); ds.name = "NetState"; ds.sync_properties = ["open"]; door.add_child(ds)
	return [s, st, door]

func _initialize() -> void:
	var h := _build("Host"); host = h[0]; host_state = h[1]; host_door = h[2]
	var c := _build("Client"); client = c[0]; client_state = c[1]; client_door = c[2]
	client_state.changed.connect(func(k, v, _old): client_changes.append([k, v]))
	host.on_event("hello", func(who, n): host_events.append([who, n]))
	client.on_event("round", func(n): client_events.append(n))
	client.session_ended.connect(func(r): client_ended = r)
	host.peer_rejoined.connect(func(id, prev): rejoined.append([id, prev]))
	host.peers_changed.connect(func(): if host.peers.size() == 2 and host.is_ready(host.peers.keys().max()): host_seen_ready = true)
	host_state.validate = func(_from, key, _v): return key != "forbidden"

var _started := false
func _start() -> void:
	_started = true
	assert(host.host(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK)
	assert(client.join(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK)

func _fail(msg: String) -> void:
	print("FAIL: " + msg)
	done = true
	quit(1)

func _client_id() -> int:
	for id in host.peers:
		if id != 1:
			return id
	return 0

func _process(delta: float) -> bool:
	if done:
		return true
	if not _started:
		_start()
	t += delta
	step_t += delta
	if t > 25.0:
		return _fail_ret("timeout at step %d" % step)
	match step:
		0:   # connected?
			if client.local_id > 0 and host.peers.size() == 2 and host.peers[_client_id()]["state"] == NetSession.PeerState.IN_GAME:
				host_state.set_value("blue", 3)
				host_state.set_value("names", ["a", "b"])
				_next()
		1:   # host -> client state
			if client_state.get_value("blue") == 3 and client_state.get_value("names") == ["a", "b"]:
				client_state.set_value("blue", 5)          # a request from a non-authority
				client_state.set_value("forbidden", 1)     # rejected by validate
				_next()
			elif step_t > 3.0: return _fail_ret("client never received state: %s" % str(client_state.values))
		2:
			if host_state.get_value("blue") == 5 and client_state.get_value("blue") == 5:
				if host_state.values.has("forbidden") or client_state.values.has("forbidden"):
					return _fail_ret("validate did not block the request")
				host_door.open = true                      # mirrored property, polled each tick
				_next()
			elif step_t > 3.0: return _fail_ret("request not applied: host %s client %s" % [str(host_state.values), str(client_state.values)])
		3:
			if client_door.open == true:
				client.send_event("hello", ["client", 7])
				host.send_event("round", [2])
				_next()
			elif step_t > 3.0: return _fail_ret("mirrored property not replicated")
		4:
			if host_events == [["client", 7]] and client_events == [2]:
				client.set_ready(true)
				_next()
			elif step_t > 3.0: return _fail_ret("events: host %s client %s" % [str(host_events), str(client_events)])
		5:
			if host_seen_ready and client.peers.size() == 2 and client.is_ready(client.local_id) and client.peers[1]["name"] == "Host":
				host.kick(_client_id(), "testing")
				_next()
			elif step_t > 3.0: return _fail_ret("ready/peer list: host %s client %s" % [str(host.peers), str(client.peers)])
		6:
			if client_ended == "testing" and host.peers.size() == 1:
				# Rejoin with the same identity: the host must recognise it.
				assert(client.join(NetENetTransport.new(), {"port": port, "lag_sim": false}) == OK)
				_next()
			elif step_t > 4.0: return _fail_ret("kick: client_ended=%s host peers=%d" % [client_ended, host.peers.size()])
		7:
			if rejoined.size() == 1 and rejoined[0][0] != rejoined[0][1] and host.peers.size() == 2:
				# The rejoined client gets the full state it missed.
				if client_state.get_value("blue") == 5 and client_door.open == true:
					print("state smoke: state, events, ready list, kick, rejoin (peer %d was %d) all ok" % [rejoined[0][0], rejoined[0][1]])
					done = true
					quit(0)
					return true
			if step_t > 5.0: return _fail_ret("rejoin: %s peers=%d client blue=%s door=%s" % [str(rejoined), host.peers.size(), str(client_state.get_value("blue")), str(client_door.open)])
	return false

func _next() -> void:
	step += 1
	step_t = 0.0

func _fail_ret(msg: String) -> bool:
	_fail(msg)
	return true

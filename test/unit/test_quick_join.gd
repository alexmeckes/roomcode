extends NetTest
## Quick Play on the WebRTC transport against a local WebSocket server standing in for the Worker:
## joining a pool without a code, giving up when no data channel opens, relay forced by the room,
## fresh ICE servers from peer_joined, and a listed host removing a seat squatter. The transport's clock
## is injected, so no test waits for real seconds.

var ws_port := NetTest.port(313)   # the PORT environment variable (default 47000) + 313
var _server := TCPServer.new()
var _ws: WebSocketPeer             # the server side of the latest connection
var _clk := 0.0

# Numeric hosts: the connection library resolves them without a lookup.
const TURN := [{"urls": ["turn:127.0.0.1:3478"], "username": "u", "credential": "c"}]
const STUN := [{"urls": ["stun:127.0.0.1:3478"]}]

## join({"quick": ...}) needs no code, takes the pools, avoid and follow, learns the room's code from the
## joined frame, and refuses a join with neither a code nor a pool.
func test_join_with_a_pool_needs_no_code() -> void:
	_listen()
	var t := _joining({"quick": ["demo"], "avoid": ["kz8pgz"], "follow": "old123"})
	assert_eq(t.room_code, "", "no code before the Worker answers")
	_ws.send_text(JSON.stringify(_joined_frame()))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t.room_code, "QWERTY", "the code comes from the joined frame")
	t.leave()
	var o := NetOptions.new()
	o.quick = ["demo"]
	o.signal_url = _url()
	var t2 := NetWebRTCTransport.new()
	assert_eq(t2.join(o.to_dict()), OK, "NetOptions carry quick")
	t2.leave()
	assert_eq(NetWebRTCTransport.new().join({"signal_url": _url()}), ERR_INVALID_PARAMETER, "neither a code nor a pool")
	assert_eq(NetWebRTCTransport.new().join({"signal_url": _url(), "code": "ABC"}), ERR_INVALID_PARAMETER, "a code join still needs 6 characters")
	var d := NetOptions.new().to_dict()
	for key in ["public", "from", "quick", "avoid", "follow", "connect_timeout_s"]:
		assert_true(d.has(key), "to_dict has " + key)
	assert_eq(d["connect_timeout_s"], NetWebRTCTransport.CONNECT_TIMEOUT_S, "NetOptions and the transport share a default")
	_server.stop()
	done()

## A joined frame followed by nothing ends in leave{why:"timeout"} and failed("timeout"), counted from the
## joined frame (the Worker's own waits before it do not count), never when the host connected in time,
## and never with the timeout off.
func test_connect_timeout() -> void:
	_listen()
	var t := _joining({"quick": ["demo"], "connect_timeout_s": 8.0})
	var failed: Array = []
	t.failed.connect(func(reason: String): failed.append(reason))
	_clk = 20.0   # the Worker was slow to find a table
	t.poll()
	assert_eq(failed, [], "no timeout before joined")
	_ws.send_text(JSON.stringify(_joined_frame()))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_clk = 27.9
	assert_eq(_sent(t.poll), [], "7.9 s after joined: nothing yet")
	assert_eq(failed, [], "no failure yet")
	_clk = 28.0
	assert_eq(_sent(t.poll), [{"t": "leave", "why": "timeout"}], "the Room is told why")
	assert_eq(failed, ["timeout"], "then failed")
	_clk = 60.0
	t.poll()
	assert_eq(failed, ["timeout"], "once")
	t.leave()
	# The host's data channel opened in time.
	t = _joining({"quick": ["demo"], "connect_timeout_s": 8.0})
	t.failed.connect(func(reason: String): failed.append(reason))
	_ws.send_text(JSON.stringify(_joined_frame()))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_clk = 5.0
	t._on_rtc_peer_connected(1)
	_clk = 100.0
	t.poll()
	assert_eq(failed, ["timeout"], "connected in time: no timeout")
	t.leave()
	# By default a guest whose host never answers gives up too.
	t = _joining({"code": "ABCDEF"})
	t.failed.connect(func(reason: String): failed.append(reason))
	_ws.send_text(JSON.stringify(_joined_frame()))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_clk = NetWebRTCTransport.CONNECT_TIMEOUT_S - 0.1
	t.poll()
	assert_eq(failed, ["timeout"], "not before CONNECT_TIMEOUT_S")
	_clk = NetWebRTCTransport.CONNECT_TIMEOUT_S
	t.poll()
	assert_eq(failed, ["timeout", "timeout"], "the default timeout")
	failed.pop_back()
	t.leave()
	# Off.
	t = _joining({"quick": ["demo"], "connect_timeout_s": 0.0})
	t.failed.connect(func(reason: String): failed.append(reason))
	_ws.send_text(JSON.stringify(_joined_frame()))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_clk = 1000.0
	t.poll()
	assert_eq(failed, ["timeout"], "connect_timeout_s 0 waits for ever")
	t.leave()
	_server.stop()
	done()

## The room's relay flag forces the relay policy, for a guest and for the host, before any connection;
## without it the policy stays what the options said.
func test_relay_forces_ice_policy() -> void:
	_listen()
	var t := _joining({"quick": ["demo"]})
	assert_eq(t.ice_policy, "all", "default policy")
	_ws.send_text(JSON.stringify(_joined_frame(true, true)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t.ice_policy, "relay", "joined relay:true")
	assert_eq(t.room_info, {"listed": true, "relay": true}, "room_info on the transport")
	t.leave()
	t = _joining({"quick": ["demo"]})
	_ws.send_text(JSON.stringify(_joined_frame(true, false)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t.ice_policy, "all", "joined relay:false")
	t.leave()
	t = _joining({"quick": ["demo"], "ice_policy": "relay"})
	_ws.send_text(JSON.stringify(_joined_frame(true, false)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t.ice_policy, "relay", "relay:false never lowers a policy the game asked for")
	t.leave()
	t = _hosting("demo")
	_ws.send_text(JSON.stringify(_created_frame(true, true, STUN)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t.ice_policy, "relay", "created relay:true")
	assert_eq(t.room_info, {"listed": true, "relay": true}, "host room_info")
	t.leave()
	_server.stop()
	done()

## Each peer_joined carries the joiner's own ICE list. The host swaps its stored servers for one with a
## turn: or turns: URL (credentials of a table older than the TURN lifetime go stale) and keeps its own
## when the list has none.
func test_peer_joined_ice_replaces_servers() -> void:
	_listen()
	var t := _hosting("")
	_ws.send_text(JSON.stringify(_created_frame(false, false, STUN)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(t._ice_servers, STUN, "the create's list")
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2, "ice": TURN}))
	_pump(t.poll, func() -> bool: return t._ice_servers == TURN)
	assert_eq(t._ice_servers, TURN, "a list with TURN replaces it, in a private room too")
	var stun2 := [{"urls": "stun:127.0.0.2:3478"}]
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 3, "ice": stun2}))
	_pump(t.poll, func() -> bool: return t.signaling.last_ice == stun2)
	assert_eq(t.signaling.last_ice, stun2, "the second list arrived")
	assert_eq(t._ice_servers, TURN, "a list without TURN does not")
	assert_true(NetWebRTCTransport._has_turn([{"urls": "turns:t.example"}]), "a single turns: URL string counts")
	assert_true(not NetWebRTCTransport._has_turn([{"urls": ["stun:s.example"]}, {"url": "turn:t.example"}, "turn:t.example"]), "only urls entries count")
	t.leave()
	_server.stop()
	done()

## The host of a listed table kicks, with a ban, a peer whose connection has not opened 20 s after its
## peer_joined; a peer that connected in time, and every peer of a private room, is left alone.
func test_squatter_is_kicked_and_banned() -> void:
	_listen()
	var t := _hosting("demo")
	_ws.send_text(JSON.stringify(_created_frame(true, false, STUN)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2, "ice": STUN}))
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 3, "ice": STUN}))
	_pump(t.poll, func() -> bool: return t._pending.size() == 2)
	_clk = 12.0
	t._on_rtc_peer_connected(3)
	_clk = 19.9
	assert_eq(_frames_of(_sent(t.poll), "kick"), [], "19.9 s: not yet")
	_clk = 20.0
	var kicks := _frames_of(_sent(t.poll), "kick")
	assert_eq(kicks.size(), 1, "20 s: one kick, the squatter; the connected peer stays")
	assert_eq([int(kicks[0]["peer"]), kicks[0]["ban"]] if kicks.size() == 1 else [], [2, true], "and it is banned")
	_clk = 40.0
	assert_eq(_frames_of(_sent(t.poll), "kick"), [], "kicked once")
	t.kick(5)
	kicks = _frames_of(_sent(t.poll), "kick")
	assert_eq([int(kicks[0]["peer"]), kicks[0]["ban"]] if kicks.size() == 1 else [], [5, false], "a plain kick bans nobody")
	t.leave()
	t = _hosting("")
	_ws.send_text(JSON.stringify(_created_frame(false, false, STUN)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2, "ice": STUN}))
	_pump(t.poll, func() -> bool: return t.signaling.last_ice == STUN)
	_clk = 100.0
	assert_eq(_frames_of(_sent(t.poll), "kick"), [], "a private room keeps its slow joiners")
	t.leave()
	_server.stop()
	done()

## Relay policy: a guest's connection with no relay candidate on one side RELAY_RETRY_S after the guest's
## answer is built again and offered anew, RELAY_RETRIES times at the most, and ICE the guest sent before
## its new answer (the dropped connection's) is ignored. Relay candidates both ways, or policy all, leave
## a connection to ICE. A guest takes a new offer on a fresh connection of its own.
func test_relay_connection_rebuilt() -> void:
	_listen()
	var t := _hosting("demo")
	_ws.send_text(JSON.stringify(_created_frame(true, true, TURN)))   # nothing serves TURN here: no relay candidate
	_pump(t.poll, func() -> bool: return t.peer != null)
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2, "ice": TURN}))
	var offer := _frame_of(t, "offer")
	assert_eq(int(offer.get("to", 0)), 2, "the first offer")
	_ws.send_text(JSON.stringify({"t": "answer", "from": 2, "sdp": _answer_for(String(offer.get("sdp", "")))}))
	_pump(t.poll, func() -> bool: return t._relay_watch.has(2))
	var first: WebRTCPeerConnection = t._conns[2]
	t.ice_stats[2] = {"local": {"relay": 1}, "remote": {"relay": 1}}
	_clk = NetWebRTCTransport.RELAY_RETRY_S
	assert_eq(_frames_of(_sent(_tick.bind(t)), "offer"), [], "relay candidates both ways: left to ICE")
	t.ice_stats[2] = {"local": {"host": 1}, "remote": {"relay": 2}}
	_clk = NetWebRTCTransport.RELAY_RETRY_S + 0.1
	var offers := _frames_of(_sent(_tick.bind(t)), "offer")
	assert_eq(offers.size(), 1, "none here: a new offer")
	assert_true(t._conns[2] != first, "on a fresh connection")
	assert_eq(first.get_connection_state(), WebRTCPeerConnection.STATE_CLOSED, "the old one closed")
	_ws.send_text(JSON.stringify({"t": "ice", "from": 2, "mid": "0", "index": 0, "sdp": "candidate:1 1 udp 1 192.0.2.1 5000 typ relay raddr 0.0.0.0 rport 0"}))
	_sent(_tick.bind(t))
	assert_eq([t.ice_stats[2]["remote"], t._pending_ice[2]], [{}, []], "the guest's ICE from before its new answer is ignored")
	for n in NetWebRTCTransport.RELAY_RETRIES:
		var sdp := String(offers[0].get("sdp", "")) if offers.size() == 1 else ""
		_ws.send_text(JSON.stringify({"t": "answer", "from": 2, "sdp": _answer_for(sdp)}))
		_pump(t.poll, func() -> bool: return float(t._relay_watch.get(2, {}).get("at", -1.0)) >= 0.0)
		_clk += NetWebRTCTransport.RELAY_RETRY_S + 0.1
		offers = _frames_of(_sent(_tick.bind(t)), "offer")
		assert_eq(offers.size(), 1 if n + 2 <= NetWebRTCTransport.RELAY_RETRIES else 0, "rebuild %d of %d at the most" % [n + 2, NetWebRTCTransport.RELAY_RETRIES])
	t._on_rtc_peer_connected(2)
	assert_true(not t._relay_watch.has(2), "an open connection is no longer watched")
	t.leave()
	# A private room's connection is left alone.
	t = _hosting("")
	_ws.send_text(JSON.stringify(_created_frame(false, false, TURN)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2, "ice": TURN}))
	offer = _frame_of(t, "offer")
	_ws.send_text(JSON.stringify({"t": "answer", "from": 2, "sdp": _answer_for(String(offer.get("sdp", "")))}))
	_pump(t.poll, func() -> bool: return t._remote_set.get(2, false))
	_clk = 30.0
	assert_eq(_frames_of(_sent(_tick.bind(t)), "offer"), [], "policy all: no rebuild")
	t.leave()
	# A guest answers a second offer from a fresh connection, quietly.
	t = _joining({"quick": ["demo"]})
	var failed: Array = []
	t.failed.connect(func(reason: String): failed.append(reason))
	_ws.send_text(JSON.stringify(_joined_frame(true, true)))
	_pump(t.poll, func() -> bool: return t.peer != null)
	_ws.send_text(JSON.stringify({"t": "offer", "from": 1, "sdp": _offer_sdp()}))
	assert_eq(_frame_of(t, "answer").get("to"), 1.0, "the first answer")
	var mine: WebRTCPeerConnection = t._conns[1]
	_ws.send_text(JSON.stringify({"t": "offer", "from": 1, "sdp": _offer_sdp()}))
	assert_eq(_frame_of(t, "answer").get("to"), 1.0, "a second answer")
	assert_true(t._conns[1] != mine and mine.get_connection_state() == WebRTCPeerConnection.STATE_CLOSED, "from a fresh connection")
	assert_true(t._rtc.has_peer(1) and failed.is_empty(), "the session goes on")
	t.leave()
	_server.stop()
	done()

func _listen() -> void:
	assert_eq(_server.listen(ws_port, "127.0.0.1"), OK, "listen")

func _url() -> String:
	return "ws://127.0.0.1:%d" % ws_port

func _open() -> bool:
	return _ws != null and _ws.get_ready_state() == WebSocketPeer.STATE_OPEN

func _now() -> float:
	return _clk

## Polls the server side and `poll` (the client) until `done` returns true or 3 s pass.
func _pump(poll: Callable, done: Callable) -> void:
	var t0 := Time.get_ticks_msec()
	while not done.call() and Time.get_ticks_msec() - t0 < 3000:
		if _server.is_connection_available():
			_ws = WebSocketPeer.new()
			_ws.accept_stream(_server.take_connection())
		if _ws:
			_ws.poll()
		poll.call()
		OS.delay_msec(1)

## A transport joining through the server with the clock at 0, the socket open.
func _joining(opts: Dictionary) -> NetWebRTCTransport:
	_ws = null
	_clk = 0.0
	var t := NetWebRTCTransport.new()
	t.clock = _now
	opts["signal_url"] = _url()
	assert_eq(t.join(opts), OK, "join")
	_pump(t.poll, _open)
	return t

## A transport hosting through the server (a listed table when `pool` is given), the socket open.
func _hosting(pool: String) -> NetWebRTCTransport:
	_ws = null
	_clk = 0.0
	var t := NetWebRTCTransport.new()
	t.clock = _now
	assert_eq(t.host({"signal_url": _url(), "public": pool}), OK, "host")
	_pump(t.poll, _open)
	return t

func _joined_frame(listed: bool = true, relay: bool = false) -> Dictionary:
	return {"t": "joined", "code": "QWERTY", "peer": 2, "ice": STUN, "peers": [1, 2], "listed": listed, "relay": relay}

func _created_frame(listed: bool, relay: bool, ice: Array) -> Dictionary:
	return {"t": "created", "code": "ABCDEF", "peer": 1, "ice": ice, "peers": [1], "listed": listed, "relay": relay}

## Polls the transport for a moment and returns the frames it sent the server meanwhile.
func _sent(poll: Callable) -> Array:
	var out := []
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 60:
		poll.call()
		_ws.poll()
		while _ws.get_available_packet_count() > 0:
			out.append(JSON.parse_string(_ws.get_packet().get_string_from_utf8()))
		OS.delay_msec(2)
	return out

func _frames_of(frames: Array, type: String) -> Array:
	return frames.filter(func(f: Dictionary) -> bool: return f.get("t") == type)

## Polls the transport until it sends a frame of `type` (3 s at the most) and returns it, or {}.
func _frame_of(t: NetWebRTCTransport, type: String) -> Dictionary:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 3000:
		var got := _frames_of(_sent(_tick.bind(t)), type)
		if not got.is_empty():
			return got[0]
	return {}

## The transport and its WebRTC peer (whose poll runs the connections), as the session does each frame.
func _tick(t: NetWebRTCTransport) -> void:
	t.poll()
	if t.peer:
		t.peer.poll()

## An answer to `offer` from a connection of the test's own.
func _answer_for(offer: String) -> String:
	var pc := WebRTCPeerConnection.new()
	pc.initialize({"iceServers": []})
	var out := [""]
	pc.session_description_created.connect(func(type: String, sdp: String) -> void: out[0] = sdp if type == "answer" else out[0])
	pc.set_remote_description("offer", offer)
	var t0 := Time.get_ticks_msec()
	while out[0] == "" and Time.get_ticks_msec() - t0 < 3000:
		pc.poll()
		OS.delay_msec(2)
	pc.close()
	return out[0]

## An offer with one data channel from a connection of the test's own.
func _offer_sdp() -> String:
	var pc := WebRTCPeerConnection.new()
	pc.initialize({"iceServers": []})
	pc.create_data_channel("x", {"negotiated": true, "id": 1})
	var out := [""]
	pc.session_description_created.connect(func(type: String, sdp: String) -> void: out[0] = sdp if type == "offer" else out[0])
	pc.create_offer()
	var t0 := Time.get_ticks_msec()
	while out[0] == "" and Time.get_ticks_msec() - t0 < 3000:
		pc.poll()
		OS.delay_msec(2)
	pc.close()
	return out[0]

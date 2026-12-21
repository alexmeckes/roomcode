extends NetTest
## NetSignalingClient and NetWebRTCTransport against a local WebSocket server standing in for the
## Worker (infra/signaling/src). The Worker explains a refusal, a kick or a departed host with a
## frame, then closes with a matching code. Desktop Godot often gets both in one poll and drops the
## frame, so the client must recover the reason from the close, once, before `disconnected` (the
## WebRTC transport fails with whichever reason comes first). Also the URLs of the public-table routes,
## the created/joined/peer_joined fields, and the transport's listing beat, with a clock the test drives.

const ErrorCapture := preload("res://test/error_capture.gd")

var ws_port := NetTest.port(312)   # the PORT environment variable (default 47000) + 312
var _server := TCPServer.new()
var _ws: WebSocketPeer             # the server side of the latest connection
var _clk := 0.0                    # the transports' injected clock, seconds

func test_refusal_reason_before_close() -> void:
	_listen()
	var refusal := {"t": "error", "reason": "room_full"}
	assert_eq(_end(refusal, 4004, "room_full", false), ["closed room_full", "disconnected 4004"], "frame and close in one poll")
	assert_eq(_end(refusal, 4004, "room_full", true), ["closed room_full", "disconnected 4004"], "frame read before the close (web)")
	_server.stop()
	done()

## The same after joining: kicked by the host, kicked for flooding, the host left.
func test_close_codes_after_join() -> void:
	_listen()
	assert_eq(_end({"t": "kicked"}, 4000, "kicked", false), ["kicked", "disconnected 4000"], "kicked")
	assert_eq(_end({"t": "kicked", "reason": "flood"}, 4005, "flood", false), ["kicked", "disconnected 4005"], "flood")
	var gone := {"t": "closed", "reason": "host_left"}
	assert_eq(_end(gone, 4002, "host left", false), ["closed host_left", "disconnected 4002"], "host left")
	assert_eq(_end(gone, 4002, "host left", true), ["closed host_left", "disconnected 4002"], "host left, frame read first")
	_server.stop()
	done()

## A leaving host closes its own socket and the Worker answers 4002 (it closes every socket in the
## room); the host gets no reason for a close it started.
func test_own_close_is_not_news() -> void:
	_listen()
	_ws = null
	var events: Array = []
	var client := _client(events)
	client.connect_join(_url(), "ABCDEF")
	_pump(client.poll, _open)
	client.close()
	_ws.close(4002, "host left")
	_pump(client.poll, _ended.bind(events))
	assert_eq(events, ["disconnected 4002"], "only the close")
	_server.stop()
	done()

## A connection lost without a word (no close from the Worker) is opened again at /resume with the token
## from the created frame, quietly; the resumed frame says who is there. A refusal ends it, once.
func test_resume_after_a_drop() -> void:
	_listen()
	_ws = null
	var events: Array = []
	var client := _client(events)
	client.resumed.connect(func(peers: Array, away: Array): events.append("resumed %s %s" % [peers, away]))
	client.connect_create(_url())
	_pump(client.poll, _open)
	_ws.send_text(JSON.stringify({"t": "created", "code": "ABCDEF", "peer": 1, "ice": [], "peers": [1], "resume": "f00d"}))
	_pump(client.poll, func() -> bool: return client._token != "")
	_drop()
	_pump(client.poll, _open)
	assert_true(_open() and _ws.get_requested_url().ends_with("/resume/ABCDEF?peer=1&token=f00d"), "back at /resume by itself")
	assert_eq(events, [], "the drop itself is not news")
	_ws.send_text(JSON.stringify({"t": "resumed", "code": "ABCDEF", "peer": 1, "ice": [], "peers": [1, 2], "away": [3], "resume": "f00d"}))
	_pump(client.poll, func() -> bool: return not events.is_empty())
	assert_eq(events, ["resumed [1, 2] [3]"], "resumed, with the peers there now")
	_drop()
	_pump(client.poll, _open)
	_ws.send_text(JSON.stringify({"t": "error", "reason": "no_such_room"}))
	_ws.close(4004, "no_such_room")
	_pump(client.poll, _ended.bind(events))
	assert_eq(events, ["resumed [1, 2] [3]", "disconnected 4004"], "refused: over, and not a refused join")
	# Without a token (an older Worker) a drop is final, as is one after close().
	for token in ["", "f00d"]:
		_ws = null
		events = []
		client = _client(events)
		client.connect_create(_url())
		_pump(client.poll, _open)
		_ws.send_text(JSON.stringify({"t": "created", "code": "ABCDEF", "peer": 1, "ice": [], "peers": [1], "resume": token}))
		_pump(client.poll, func() -> bool: return client._code != "")
		if token != "":
			client.close()
		_drop()
		_pump(client.poll, _ended.bind(events))
		assert_eq(events.size(), 1, "no attempt to come back (token \"%s\")" % token)
	_server.stop()
	done()

## A transport that hosted, offered to a guest and left is freed with its signaling client and
## its connection.
func test_transport_is_freed_after_use() -> void:
	_listen()
	var refs := _use_transport()
	for what in refs:
		assert_true((refs[what] as WeakRef).get_ref() == null, what + " freed")
	_server.stop()
	done()

## The Worker's public-table routes: the pool gets the protocol suffix, the platform rides along, codes
## are upper-cased, and a pool the Worker would refuse never leaves the client.
func test_urls() -> void:
	var sfx := "-r%d" % NetSchema.PROTOCOL_VERSION
	var base := "wss://signal.example/"
	assert_eq(NetSignalingClient.create_url(base, "", 8), "wss://signal.example/create?resume=1&max=8", "private room, no app key")
	assert_eq(NetSignalingClient.create_url(base, "k y", 4, "demo-w2", "abc123"),
		"wss://signal.example/create?resume=1&max=4&app=k%20y&pool=demo-w2" + sfx + "&plat=desk&from=ABC123", "public table")
	assert_eq(NetSignalingClient.create_url(base, "", 8, "", "abc123"), "wss://signal.example/create?resume=1&max=8", "from needs a pool")
	assert_eq(NetSignalingClient.quick_url(base, "key", ["demo-w2", "demo-w1"], ["kz8pgz", "AAAAAA"], "old123"),
		"wss://signal.example/quick?app=key&pool=demo-w2" + sfx + "&pool=demo-w1" + sfx + "&avoid=KZ8PGZ,AAAAAA&follow=OLD123", "quick")
	assert_eq(NetSignalingClient.quick_url(base, "", ["t"]), "wss://signal.example/quick?app=anonymous&pool=t" + sfx, "quick, defaults")
	assert_eq(NetSignalingClient.quick_url(base, "key", ["t"], [], "", "own123"),
		"wss://signal.example/quick?app=key&pool=t" + sfx + "&peek=1&merge=OWN123", "peek with the caller's own code")
	assert_eq(NetSignalingClient.quick_url(base, "key", ["t"], [], "", "", true),
		"wss://signal.example/quick?app=key&pool=t" + sfx + "&peek=1&merge=", "peek from an unlisted table")
	assert_eq(NetSignalingClient.resume_url(base, "ABC123", 2, "f00d"), "wss://signal.example/resume/ABC123?peer=2&token=f00d", "resume")
	assert_eq(NetSignalingClient.status_url(base, " abc123 "), "wss://signal.example/status/ABC123", "status")
	# Refused here, with the fix in the message: bad characters, a name too long once the suffix is added,
	# no pool at all.
	var errs := ErrorCapture.new().install()
	var longest := "a".repeat(40 - sfx.length())
	assert_eq(NetSignalingClient.create_url(base, "", 8, "Bad Pool"), "", "bad characters")
	assert_eq(NetSignalingClient.quick_url(base, "", ["ok", "UP"]), "", "one bad pool among good ones")
	assert_true(NetSignalingClient.create_url(base, "", 8, longest).contains(longest + sfx), "40 characters with the suffix is allowed")
	assert_eq(NetSignalingClient.create_url(base, "", 8, longest + "a"), "", "41 characters is not")
	assert_eq(NetSignalingClient.quick_url(base, "", []), "", "no pool")
	assert_eq(NetSignalingClient.new().connect_create(base, "", 8, "Bad Pool"), ERR_INVALID_PARAMETER, "connect_create refuses")
	errs.uninstall()
	assert_eq(errs.matching(["roomcode:"], true).size(), 5, "each refusal is a push_error")
	done()

## created and joined carry {listed, relay}, and peer_joined the joiner's own ICE list; the client has
## them set before it emits the signal, and a Worker that sends none means a private room.
func test_room_info_and_peer_ice() -> void:
	_listen()
	_ws = null
	var seen: Array = []
	var client := NetSignalingClient.new()
	var wr: WeakRef = weakref(client)
	client.created.connect(func(code: String, _id: int, _ice: Array, _peers: Array): seen.append(["created", code, (wr.get_ref() as NetSignalingClient).room_info.duplicate()]))
	client.joined.connect(func(code: String, _id: int, _ice: Array, _peers: Array): seen.append(["joined", code, (wr.get_ref() as NetSignalingClient).room_info.duplicate()]))
	client.peer_joined.connect(func(id: int): seen.append(["peer_joined", id, (wr.get_ref() as NetSignalingClient).last_ice.duplicate()]))
	client.connect_join(_url(), "ABCDEF")
	_pump(client.poll, _open)
	var turn := [{"urls": ["turn:turn.example:3478"], "username": "u", "credential": "c"}]
	for frame in [
		{"t": "created", "code": "AAAAAA", "peer": 1, "ice": [], "peers": [1], "listed": true, "relay": true},
		{"t": "joined", "code": "BBBBBB", "peer": 2, "ice": [], "peers": [1, 2], "listed": true, "relay": false},
		{"t": "joined", "code": "CCCCCC", "peer": 2, "ice": [], "peers": [1, 2]},
		{"t": "peer_joined", "peer": 3, "ice": turn},
		{"t": "peer_joined", "peer": 4},
	]:
		_ws.send_text(JSON.stringify(frame))
	_pump(client.poll, func() -> bool: return seen.size() == 5)
	assert_eq(seen.size(), 5, "all five frames arrived")
	if seen.size() == 5:
		assert_eq(seen[0], ["created", "AAAAAA", {"listed": true, "relay": true}], "created: listed and relayed")
		assert_eq(seen[1], ["joined", "BBBBBB", {"listed": true, "relay": false}], "joined: listed, no relay")
		assert_eq(seen[2], ["joined", "CCCCCC", {"listed": false, "relay": false}], "no fields means a private room")
		assert_eq(seen[3], ["peer_joined", 3, turn], "peer_joined: the joiner's ICE list")
		assert_eq(seen[4], ["peer_joined", 4, []], "peer_joined from an older Worker: none")
	_server.stop()
	done()

## The refusals and answers the new routes end in arrive from the close alone, when the desktop client
## loses the frame that came with it.
func test_new_reasons_from_the_close_alone() -> void:
	_listen()
	for reason in ["no_public_room", "quick_off", "banned", "no_relay", "seat_found", "host_ok", "host_away", "rate_limited"]:
		assert_eq(_end({"t": "noop"}, 4004, reason, false), ["closed " + reason, "disconnected 4004"], reason)
	_server.stop()
	done()

## A listed table's host repeats its listing every LISTING_BEAT_S from poll() (no timer of its own, so a
## frozen game loop stops the beat), sends a change at once, once, and a private room sends nothing.
func test_listing_beat() -> void:
	_listen()
	var t := _hosted(true)
	assert_eq(_sent(t.poll), [], "nothing at create: the Room holds open and warmup")
	_clk = 4.9
	assert_eq(_sent(t.poll), [], "no beat before 5 s")
	_clk = 5.0
	assert_eq(_sent(t.poll), [{"t": "listing", "open": true, "stage": "warmup"}], "the beat repeats the listing")
	_clk = 6.0
	t.set_listing(false, "round")
	t.set_listing(false, "round")
	assert_eq(_sent(t.poll), [{"t": "listing", "open": false, "stage": "round"}], "a change goes at once, once")
	_clk = 10.9
	assert_eq(_sent(t.poll), [], "the beat counts from the last listing sent")
	_clk = 11.0
	assert_eq(_sent(t.poll), [{"t": "listing", "open": false, "stage": "round"}], "beat with the current state")
	_clk = 100.0
	assert_eq(_sent(t.poll).size(), 1, "after a frozen loop one beat, not a catch-up")
	var errs := ErrorCapture.new().install()
	t.set_listing(true, "Not A Stage")
	errs.uninstall()
	assert_eq(errs.matching(["stage"], true).size(), 1, "a stage the Worker would ignore is a push_error")
	assert_eq(_sent(t.poll), [], "and is not sent")
	t.leave()
	_server.stop()
	done()

## A listing set before the Worker has answered is sent with the first frame after created; a private
## room (created without listed) never sends a listing.
func test_listing_before_created_and_private() -> void:
	_listen()
	var t := _hosted(true, false)
	t.set_listing(false, "countdown")
	_ws.send_text(JSON.stringify({"t": "created", "code": "ABCDEF", "peer": 1, "ice": [], "peers": [1], "listed": true, "relay": false}))
	_pump(t.poll, func() -> bool: return t.peer != null)
	assert_eq(_sent(t.poll), [{"t": "listing", "open": false, "stage": "countdown"}], "sent once listed is known")
	t.leave()
	t = _hosted(false)
	t.set_listing(false, "round")
	_clk = 100.0
	assert_eq(_sent(t.poll), [], "a private room sends no listing and no beat")
	t.leave()
	_server.stop()
	done()

## check_host reads the Worker's answer from a fresh socket: ok, away, left (also for a room that no
## longer exists), nothing for any other refusal or for silence, and a probe is gone once it answered.
func test_check_host() -> void:
	_listen()
	for pair in [["host_ok", "ok"], ["host_away", "away"], ["host_left", "left"], ["no_such_room", "left"], ["rate_limited", ""]]:
		var t := _probing()
		var got: Array = []
		t.host_checked.connect(func(state: String): got.append(state))
		t.check_host("abcdef")
		_pump(t.poll, _open)
		_ws.send_text(JSON.stringify({"t": "error", "reason": pair[0]}))
		_ws.close(4004, pair[0])
		_pump(t.poll, func() -> bool: return not got.is_empty())
		for i in 5:
			t.poll()
			OS.delay_msec(2)
		assert_eq(got, [pair[1]], "%s answered once" % pair[0])
		assert_true(t._probes.is_empty(), "the probe is done")
	var t2 := _probing()
	var late: Array = []
	t2.host_checked.connect(func(state: String): late.append(state))
	t2.check_host("abcdef")
	_pump(t2.poll, _open)
	_clk = 2.9
	t2.poll()
	assert_eq(late, [], "no verdict before 3 s")
	_clk = 3.0
	t2.poll()
	assert_eq(late, [""], "no answer in 3 s")
	var t3 := _probing()
	t3.host_checked.connect(func(state: String): late.append(state))
	t3.check_host("abcdef")
	_pump(t3.poll, _open)
	t3.leave()
	_clk = 10.0
	t3.poll()
	assert_eq(late, [""], "leaving drops a probe in flight without an answer")
	_server.stop()
	done()

## peek_quick: found only for seat_found; no table or no answer is false.
func test_peek_quick() -> void:
	_listen()
	for pair in [["seat_found", true], ["no_public_room", false], ["quick_off", false]]:
		var t := _probing()
		var got: Array = []
		t.quick_peeked.connect(func(found: bool): got.append(found))
		t.peek_quick(["demo"], "abcdef")
		_pump(t.poll, _open)
		_ws.send_text(JSON.stringify({"t": "error", "reason": pair[0]}))
		_ws.close(4004, pair[0])
		_pump(t.poll, func() -> bool: return not got.is_empty())
		assert_eq(got, [pair[1]], pair[0])
	var t2 := _probing()
	var late: Array = []
	t2.quick_peeked.connect(func(found: bool): late.append(found))
	t2.peek_quick(["demo"], "")
	_pump(t2.poll, _open)
	_clk = 3.0
	t2.poll()
	assert_eq(late, [false], "no answer in 3 s")
	# A pool the Worker would refuse never opens a socket: no table.
	var errs := ErrorCapture.new().install()
	var t3 := _probing()
	var none: Array = []
	t3.quick_peeked.connect(func(found: bool): none.append(found))
	t3.peek_quick(["Bad Pool"], "")
	t3.poll()
	errs.uninstall()
	assert_eq(none, [false], "a refused pool is no table")
	assert_eq(errs.matching(["roomcode:"], true).size(), 1, "and a push_error")
	_server.stop()
	done()

func _listen() -> void:
	assert_eq(_server.listen(ws_port, "127.0.0.1"), OK, "listen")

func _url() -> String:
	return "ws://127.0.0.1:%d" % ws_port

func _open() -> bool:
	return _ws != null and _ws.get_ready_state() == WebSocketPeer.STATE_OPEN

## The server's connection is gone, with no close frame.
func _drop() -> void:
	_ws = null

func _ended(events: Array) -> bool:
	return events.any(func(e: String) -> bool: return e.begins_with("disconnected"))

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

## A client recording its closed, kicked and disconnected signals into `events`.
func _client(events: Array) -> NetSignalingClient:
	var client := NetSignalingClient.new()
	client.closed.connect(func(reason: String): events.append("closed " + reason))
	client.kicked.connect(func(): events.append("kicked"))
	client.disconnected.connect(func(code: int): events.append("disconnected %d" % code))
	return client

## A client connects, the server sends `frame` and closes with `code`; returns the client's signals
## in order. read_first: the server closes only after the client has read the frame.
func _end(frame: Dictionary, code: int, reason: String, read_first: bool) -> Array:
	_ws = null
	var events: Array = []
	var client := _client(events)
	assert_eq(client.connect_join(_url(), "ABCDEF"), OK, "join")
	_pump(client.poll, _open)
	_ws.send_text(JSON.stringify(frame))
	if read_first:
		_pump(client.poll, func() -> bool: return not events.is_empty())
	_ws.close(code, reason)
	_pump(client.poll, _ended.bind(events))
	return events

## Host through the server; a guest joins (with webrtc-native the host offers to it); leave.
## Returns weak references to what must be gone once the transport is dropped.
func _use_transport() -> Dictionary:
	_ws = null
	var t := NetWebRTCTransport.new()
	assert_eq(t.host({"signal_url": _url()}), OK, "host")
	_pump(t.poll, _open)
	_ws.send_text(JSON.stringify({"t": "created", "code": "ABCDEF", "peer": 1, "ice": [], "peers": []}))
	_pump(t.poll, func() -> bool: return t.peer != null)
	var refs := {"transport": weakref(t), "signaling": weakref(t.signaling)}
	if NetWebRTCTransport.is_available():
		_ws.send_text(JSON.stringify({"t": "peer_joined", "peer": 2}))
		var sent: Array = []
		var poll_all := func():
			t.poll()
			t.peer.poll()
			while _ws.get_available_packet_count() > 0:
				sent.append(String(JSON.parse_string(_ws.get_packet().get_string_from_utf8()).get("t", "")))
		_pump(poll_all, func() -> bool: return sent.has("offer"))
		assert_true(sent.has("offer"), "the host offered to the guest")
		refs["connection"] = weakref(t._conns[2])
	else:
		print("       (webrtc-native not installed; connection part skipped)")
	t.leave()
	return refs

func _now() -> float:
	return _clk

## A transport that has only been given the Worker's address, driven by the test's clock (at 0).
func _probing() -> NetWebRTCTransport:
	_ws = null
	_clk = 0.0
	var t := NetWebRTCTransport.new()
	t.signal_url = _url()
	t.clock = _now
	return t

## Hosts through the server with the clock at 0; the server answers created with `listed` unless
## `answer` is false (then the caller does). Returns the transport, its socket open.
func _hosted(listed: bool, answer: bool = true) -> NetWebRTCTransport:
	_ws = null
	_clk = 0.0
	var t := NetWebRTCTransport.new()
	t.clock = _now
	assert_eq(t.host({"signal_url": _url(), "public": "demo" if listed else ""}), OK, "host")
	_pump(t.poll, _open)
	if answer:
		_ws.send_text(JSON.stringify({"t": "created", "code": "ABCDEF", "peer": 1, "ice": [], "peers": [1], "listed": listed, "relay": false}))
		_pump(t.poll, func() -> bool: return t.peer != null)
	return t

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

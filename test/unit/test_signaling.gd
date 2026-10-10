extends NetTest
## NetSignalingClient and NetWebRTCTransport against a local WebSocket server standing in for the
## Worker (infra/signaling/src). The Worker explains a refusal, a kick or a departed host with a
## frame, then closes with a matching code. Desktop Godot often gets both in one poll and drops the
## frame, so the client must recover the reason from the close, once, before `disconnected` (the
## WebRTC transport fails with whichever reason comes first).

var ws_port := NetTest.port(312)   # the PORT environment variable (default 47000) + 312
var _server := TCPServer.new()
var _ws: WebSocketPeer             # the server side of the latest connection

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

## A transport that hosted, offered to a guest and left is freed with its signaling client and
## its connection.
func test_transport_is_freed_after_use() -> void:
	_listen()
	var refs := _use_transport()
	for what in refs:
		assert_true((refs[what] as WeakRef).get_ref() == null, what + " freed")
	_server.stop()
	done()

func _listen() -> void:
	assert_eq(_server.listen(ws_port, "127.0.0.1"), OK, "listen")

func _url() -> String:
	return "ws://127.0.0.1:%d" % ws_port

func _open() -> bool:
	return _ws != null and _ws.get_ready_state() == WebSocketPeer.STATE_OPEN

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

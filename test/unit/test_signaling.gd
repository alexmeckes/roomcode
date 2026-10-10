extends NetTest
## NetSignalingClient joining through a local WebSocket server that refuses the way the Worker does
## (infra/signaling/src/index.ts wsError): an {t:"error"} frame, then close 4004 with the same
## reason. `closed(reason)` must come once and before `disconnected(4004)` (the WebRTC transport
## fails with whichever comes first), whether both arrive in one poll (desktop) or the frame is
## read first (the web build).

var ws_port := NetTest.port(312)   # the PORT environment variable (default 47000) + 312

func test_refusal_reason_before_close() -> void:
	var server := TCPServer.new()
	assert_eq(server.listen(ws_port, "127.0.0.1"), OK, "listen")
	assert_eq(_refused_join(server, false), ["closed room_full", "disconnected 4004"], "frame and close in one poll")
	assert_eq(_refused_join(server, true), ["closed room_full", "disconnected 4004"], "frame read before the close")
	server.stop()
	done()

## Join through `server`, which refuses with room_full; returns the client's signals in order.
## read_first: the server closes only after the client has read the error frame.
func _refused_join(server: TCPServer, read_first: bool) -> Array:
	var events: Array = []
	var client := NetSignalingClient.new()
	client.closed.connect(func(reason: String): events.append("closed " + reason))
	client.disconnected.connect(func(code: int): events.append("disconnected %d" % code))
	assert_eq(client.connect_join("ws://127.0.0.1:%d" % ws_port, "ABCDEF"), OK, "join")
	var ws: WebSocketPeer = null
	var sent := false
	var t0 := Time.get_ticks_msec()
	while not events.has("disconnected 4004") and Time.get_ticks_msec() - t0 < 3000:
		if ws == null and server.is_connection_available():
			ws = WebSocketPeer.new()
			ws.accept_stream(server.take_connection())
		if ws:
			ws.poll()
			if ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
				if not sent:
					ws.send_text(JSON.stringify({"t": "error", "reason": "room_full"}))
					sent = true
				if not read_first or not events.is_empty():
					ws.close(4004, "room_full")
		client.poll()
		OS.delay_msec(1)
	return events

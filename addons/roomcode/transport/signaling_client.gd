class_name NetSignalingClient
extends RefCounted
## WebSocket client for the roomcode signaling Worker (infra/signaling). Messages are JSON.

signal created(code: String, peer_id: int, ice: Array, peers: Array)
signal joined(code: String, peer_id: int, ice: Array, peers: Array)
signal peer_joined(id: int)
signal peer_left(id: int)
signal offer_received(from: int, sdp: String)
signal answer_received(from: int, sdp: String)
signal ice_received(from: int, mid: String, index: int, sdp: String)
signal kicked()
signal closed(reason: String)
signal disconnected(code: int)

var _ws := WebSocketPeer.new()
var _done := false
var _ever_open := false
var _explained := false  # a kicked, closed or error frame said why, or we closed it ourselves

func connect_create(url: String, app_key: String = "", max_peers: int = 8) -> Error:
	var q := "?max=%d" % max_peers
	if app_key != "":
		q += "&app=" + app_key.uri_encode()
	return _ws.connect_to_url(url.trim_suffix("/") + "/create" + q)

func connect_join(url: String, code: String) -> Error:
	return _ws.connect_to_url(url.trim_suffix("/") + "/join/" + code.strip_edges().to_upper())

func is_open() -> bool:
	return _ws.get_ready_state() == WebSocketPeer.STATE_OPEN

func send(d: Dictionary) -> void:
	if is_open():
		_ws.send_text(JSON.stringify(d))

func close() -> void:
	_explained = true
	var st := _ws.get_ready_state()
	if st == WebSocketPeer.STATE_OPEN or st == WebSocketPeer.STATE_CONNECTING:
		_ws.close()

func poll() -> void:
	if _done:
		return
	_ws.poll()
	var st := _ws.get_ready_state()
	if st == WebSocketPeer.STATE_OPEN:
		_ever_open = true
		while _ws.get_available_packet_count() > 0:
			var pkt := _ws.get_packet()
			if not _ws.was_string_packet():
				continue
			var d = JSON.parse_string(pkt.get_string_from_utf8())
			if d is Dictionary:
				_handle(d)
	elif st == WebSocketPeer.STATE_CLOSED:
		_done = true
		# The Worker sends a frame saying why, then closes with a matching code. When both arrive in
		# one poll (usual on desktop) WebSocketPeer discards the frame with the socket, so the code is
		# the only copy left; the web build reads the frame first.
		if not _explained:
			match _ws.get_close_code():
				4000, 4005:  # kicked by the host, kicked for flooding
					kicked.emit()
				4002:
					closed.emit("host_left")
				4004:  # refused; the close reason is the error frame's reason
					closed.emit(_ws.get_close_reason())
		disconnected.emit(_ws.get_close_code())

func _handle(d: Dictionary) -> void:
	match String(d.get("t", "")):
		"created":
			created.emit(String(d["code"]), int(d["peer"]), d.get("ice", []), d.get("peers", []))
		"joined":
			joined.emit(String(d["code"]), int(d["peer"]), d.get("ice", []), d.get("peers", []))
		"peer_joined":
			peer_joined.emit(int(d["peer"]))
		"peer_left":
			peer_left.emit(int(d["peer"]))
		"offer":
			offer_received.emit(int(d["from"]), String(d["sdp"]))
		"answer":
			answer_received.emit(int(d["from"]), String(d["sdp"]))
		"ice":
			ice_received.emit(int(d["from"]), String(d.get("mid", "")), int(d.get("index", 0)), String(d["sdp"]))
		"kicked":
			_explained = true
			kicked.emit()
		"closed":
			_explained = true
			closed.emit(String(d.get("reason", "")))
		"error":
			# Refused before joining: no_such_room, host_left, room_full, rate_limited.
			_explained = true
			closed.emit(String(d.get("reason", "error")))

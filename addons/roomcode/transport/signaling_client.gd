class_name NetSignalingClient
extends RefCounted
## WebSocket client for the roomcode signaling Worker (infra/signaling). Messages are JSON.

## The pattern a pool name (as sent, with its "-r<PROTOCOL_VERSION>" suffix) must match; the Worker answers 400 otherwise.
const POOL_PATTERN := "^[a-z0-9-]{1,40}$"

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

## The created or joined frame's `{listed, relay}`, set just before `created` or `joined` is emitted.
## Both are false in private rooms.
var room_info := {}
## The ICE servers of the latest `peer_joined` frame (the joiner's own list), set just before
## `peer_joined` is emitted.
var last_ice: Array = []

var _ws := WebSocketPeer.new()
var _done := false
var _ever_open := false
var _explained := false  # a kicked, closed or error frame said why, or we closed it ourselves

## Open a room as its host. A non-empty `pool` lists the table for strangers (the Worker caps it at 8
## peers); `from` is the code of the table it replaces. A pool that fails POOL_PATTERN (after the
## "-r<PROTOCOL_VERSION>" suffix) is a push_error and ERR_INVALID_PARAMETER.
func connect_create(url: String, app_key: String = "", max_peers: int = 8, pool: String = "", from: String = "") -> Error:
	var u := create_url(url, app_key, max_peers, pool, from)
	if u == "":
		return ERR_INVALID_PARAMETER
	return _ws.connect_to_url(u)

func connect_join(url: String, code: String) -> Error:
	return _ws.connect_to_url(url.trim_suffix("/") + "/join/" + code.strip_edges().to_upper())

## Ask the Worker to seat this client at the best listed table in `pools` (first preferred, up to 3),
## skipping the codes in `avoid` (up to 8) and trying the table hosted with `from` = `follow` first. The
## answer is an ordinary `joined` frame, or a refusal ("no_public_room", "quick_off", "rate_limited").
## With `peek_code` or `peek` the call takes no seat and ends in the refusal "seat_found" or
## "no_public_room": is there another table this host (`peek_code` is its own room code, "" for an
## unlisted table) could merge into.
func connect_quick(url: String, app_key: String, pools: Array, avoid: Array = [], follow: String = "", peek_code: String = "", peek: bool = false) -> Error:
	var u := quick_url(url, app_key, pools, avoid, follow, peek_code, peek)
	if u == "":
		return ERR_INVALID_PARAMETER
	return _ws.connect_to_url(u)

## Ask whether the host of room `code` is still playing. Ends in the refusal "host_ok", "host_away",
## "host_left" or "no_such_room".
func connect_status(url: String, code: String) -> Error:
	return _ws.connect_to_url(status_url(url, code))

## Host only, public tables only: may strangers come in now (false while the game is paused or the
## tab is hidden), and the table's stage (^[a-z_]{1,12}$). Also the table's liveness beat.
func send_listing(open: bool, stage: String) -> void:
	send({"t": "listing", "open": open, "stage": stage})

## Tell the Worker this client is leaving. `why` "timeout" says it gave up connecting: two such
## guests from different addresses delist a public table.
func send_leave(why: String = "") -> void:
	var d := {"t": "leave"}
	if why != "":
		d["why"] = why
	send(d)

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
			room_info = {"listed": bool(d.get("listed", false)), "relay": bool(d.get("relay", false))}
			created.emit(String(d["code"]), int(d["peer"]), d.get("ice", []), d.get("peers", []))
		"joined":
			room_info = {"listed": bool(d.get("listed", false)), "relay": bool(d.get("relay", false))}
			joined.emit(String(d["code"]), int(d["peer"]), d.get("ice", []), d.get("peers", []))
		"peer_joined":
			last_ice = d.get("ice", [])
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
			# Refused before joining: no_such_room, host_left, room_full, rate_limited; at public tables also
			# banned, no_relay; from /quick no_public_room, quick_off; and the answers of a peek or a
			# status check, which end the same way: seat_found, host_ok, host_away.
			_explained = true
			closed.emit(String(d.get("reason", "error")))

## The /create URL; "" (after a push_error) when the pool is invalid.
static func create_url(url: String, app_key: String, max_peers: int, pool: String = "", from: String = "") -> String:
	var q := "?max=%d" % max_peers
	if app_key != "":
		q += "&app=" + app_key.uri_encode()
	if pool != "":
		var key := pool_key(pool)
		if key == "":
			return ""
		q += "&pool=" + key + "&plat=" + ("web" if OS.has_feature("web") else "desk")
		if from.strip_edges() != "":
			q += "&from=" + from.strip_edges().to_upper().uri_encode()
	return url.trim_suffix("/") + "/create" + q

## The /quick URL; "" (after a push_error) when there is no pool or one is invalid.
static func quick_url(url: String, app_key: String, pools: Array, avoid: Array = [], follow: String = "", peek_code: String = "", peek: bool = false) -> String:
	if pools.is_empty():
		push_error("roomcode: quick needs at least one pool")
		return ""
	var q := "?app=" + (app_key if app_key != "" else "anonymous").uri_encode()
	for p in pools:
		var key := pool_key(String(p))
		if key == "":
			return ""
		q += "&pool=" + key
	var codes := PackedStringArray()
	for c in avoid:
		codes.append(String(c).strip_edges().to_upper().uri_encode())
	if not codes.is_empty():
		q += "&avoid=" + ",".join(codes)
	if follow.strip_edges() != "":
		q += "&follow=" + follow.strip_edges().to_upper().uri_encode()
	if peek or peek_code != "":
		q += "&peek=1&merge=" + peek_code.strip_edges().to_upper().uri_encode()
	return url.trim_suffix("/") + "/quick" + q

## The /status URL.
static func status_url(url: String, code: String) -> String:
	return url.trim_suffix("/") + "/status/" + code.strip_edges().to_upper()

## A pool as the Worker sees it: the name plus "-r<PROTOCOL_VERSION>", so builds with different wires
## never meet. "" after a push_error when the result is not a valid pool name.
static func pool_key(pool: String) -> String:
	var key := "%s-r%d" % [pool, NetSchema.PROTOCOL_VERSION]
	if RegEx.create_from_string(POOL_PATTERN).search(key) == null:
		push_error("roomcode: pool \"%s\" is not allowed: use lowercase letters, digits and dashes, and keep \"%s\" (the name plus the \"-r%d\" the addon adds) within 40 characters" % [pool, key, NetSchema.PROTOCOL_VERSION])
		return ""
	return key

class_name NetSignalingClient
extends RefCounted
## WebSocket client for the roomcode signaling Worker (infra/signaling). Messages are JSON.
## A connection that drops after the room was entered is opened again by itself (RESUME_DELAYS), with
## the token the Worker handed out, so the room keeps its code and this peer its seat.

## The pattern a pool name (as sent, with its "-r<PROTOCOL_VERSION>" suffix) must match; the Worker answers 400 otherwise.
const POOL_PATTERN := "^[a-z0-9-]{1,40}$"

signal created(code: String, peer_id: int, ice: Array, peers: Array)
signal joined(code: String, peer_id: int, ice: Array, peers: Array)
signal peer_joined(id: int)
signal peer_left(id: int)
signal offer_received(from: int, sdp: String)
signal answer_received(from: int, sdp: String)
signal ice_received(from: int, mid: String, index: int, sdp: String)
## The Worker lost the host's connection and holds the room for it to come back.
signal host_away()
## The host's connection is back.
signal host_back()
## A dropped connection is back in its seat. `peers`: the ids connected to the Worker now; `away`: the
## guests that are not, whose seats wait for the host's word (send_gone).
signal resumed(peers: Array, away: Array)
signal kicked()
signal closed(reason: String)
signal disconnected(code: int)   ## for good: after a drop, once resuming was refused or given up

## Seconds before each attempt to resume after a drop; the last one repeats until RESUME_GIVE_UP_S.
const RESUME_DELAYS: Array[float] = [0.5, 1.0, 2.0, 4.0, 8.0]
const RESUME_GIVE_UP_S := 120.0
## An attempt that has not connected after this long is dropped for the next one.
const RESUME_ATTEMPT_S := 8.0
## WebSocket pings, so a connection that died without a word (a network change) is noticed. Browsers
## watch their own.
const HEARTBEAT_S := 15.0

## The created or joined frame's `{listed, relay}`, set just before `created` or `joined` is emitted.
## Both are false in private rooms.
var room_info := {}
## The ICE servers of the latest `peer_joined` frame (the joiner's own list), set just before
## `peer_joined` is emitted.
var last_ice: Array = []

var _ws := _new_socket()
var _done := false
var _explained := false  # a kicked, closed or error frame said why, or we closed it ourselves
var _base := ""
var _code := ""
var _peer_id := 0
var _token := ""         # what /resume wants for our seat; "" while there is none (or an older Worker)
var _resuming := false   # the connection dropped and is not back yet
var _dropped_at := 0.0
var _attempts := 0
var _attempt_at := -1.0      # when the attempt under way began, -1 between attempts
var _next_attempt_at := 0.0

## Open a room as its host. A non-empty `pool` lists the table for strangers (the Worker caps it at 8
## peers); `from` is the code of the table it replaces. A pool that fails POOL_PATTERN (after the
## "-r<PROTOCOL_VERSION>" suffix) is a push_error and ERR_INVALID_PARAMETER.
func connect_create(url: String, app_key: String = "", max_peers: int = 8, pool: String = "", from: String = "") -> Error:
	var u := create_url(url, app_key, max_peers, pool, from)
	if u == "":
		return ERR_INVALID_PARAMETER
	_base = url
	return _ws.connect_to_url(u)

func connect_join(url: String, code: String) -> Error:
	_base = url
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
	_base = url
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

## Host only: a guest the Worker lost has left the game too, so its seat is free.
func send_gone(peer: int) -> void:
	send({"t": "gone", "peer": peer})

func is_open() -> bool:
	return _ws.get_ready_state() == WebSocketPeer.STATE_OPEN

func send(d: Dictionary) -> void:
	if is_open():
		_ws.send_text(JSON.stringify(d))

func close() -> void:
	_explained = true
	_resuming = false
	var st := _ws.get_ready_state()
	if st == WebSocketPeer.STATE_OPEN or st == WebSocketPeer.STATE_CONNECTING:
		_ws.close()

func poll() -> void:
	if _done:
		return
	_ws.poll()
	var st := _ws.get_ready_state()
	if st == WebSocketPeer.STATE_OPEN:
		while _ws.get_available_packet_count() > 0:
			var pkt := _ws.get_packet()
			if not _ws.was_string_packet():
				continue
			var d = JSON.parse_string(pkt.get_string_from_utf8())
			if d is Dictionary:
				_handle(d)
	elif _resuming and not _explained:
		_try_resume(st)
	elif st == WebSocketPeer.STATE_CLOSED:
		if _token != "" and not _explained and _ws.get_close_code() < 4000:   # 4000 and up: the Worker closed it on purpose
			_resuming = true
			_attempts = 0
			_attempt_at = -1.0
			_dropped_at = _now_s()
			_next_attempt_at = _dropped_at + RESUME_DELAYS[0]
			return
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

## Between a drop and the "resumed" frame: open the next socket when it is due. A refusal (the room
## closed, or removed us) or RESUME_GIVE_UP_S ends it with `disconnected`.
func _try_resume(st: WebSocketPeer.State) -> void:
	var now := _now_s()
	var refused := st == WebSocketPeer.STATE_CLOSED and _ws.get_close_code() == 4004 and _ws.get_close_reason() != "rate_limited"
	if refused or now - _dropped_at >= RESUME_GIVE_UP_S:
		_done = true
		_resuming = false
		disconnected.emit(_ws.get_close_code())
		return
	if _attempt_at >= 0.0:
		if st == WebSocketPeer.STATE_CLOSED or now - _attempt_at >= RESUME_ATTEMPT_S:
			_attempt_at = -1.0
			_next_attempt_at = now + RESUME_DELAYS[mini(_attempts, RESUME_DELAYS.size() - 1)]
		return
	if now < _next_attempt_at:
		return
	_attempts += 1
	_attempt_at = now
	_ws = _new_socket()
	_ws.connect_to_url(resume_url(_base, _code, _peer_id, _token))

func _enter_room(d: Dictionary) -> void:
	room_info = {"listed": bool(d.get("listed", false)), "relay": bool(d.get("relay", false))}
	_code = String(d["code"])
	_peer_id = int(d["peer"])
	_token = String(d.get("resume", ""))

func _handle(d: Dictionary) -> void:
	match String(d.get("t", "")):
		"resumed":
			_resuming = false
			_enter_room(d)
			last_ice = d.get("ice", [])
			resumed.emit(_ids(d.get("peers", [])), _ids(d.get("away", [])))
		"host_away":
			host_away.emit()
		"host_back":
			host_back.emit()
		"created":
			_enter_room(d)
			created.emit(String(d["code"]), int(d["peer"]), d.get("ice", []), d.get("peers", []))
		"joined":
			_enter_room(d)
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
			if _resuming:
				return   # the seat is gone; the close that follows ends the attempts
			_explained = true
			closed.emit(String(d.get("reason", "error")))

## The /create URL; "" (after a push_error) when the pool is invalid.
static func create_url(url: String, app_key: String, max_peers: int, pool: String = "", from: String = "") -> String:
	var q := "?resume=1&max=%d" % max_peers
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

## The /resume URL: this peer's own seat, with the token from its created or joined frame.
static func resume_url(url: String, code: String, peer: int, token: String) -> String:
	return url.trim_suffix("/") + "/resume/%s?peer=%d&token=%s" % [code, peer, token]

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

static func _new_socket() -> WebSocketPeer:
	var ws := WebSocketPeer.new()
	ws.heartbeat_interval = HEARTBEAT_S
	return ws

## JSON numbers are floats; peer ids are not.
static func _ids(from: Array) -> Array:
	return from.map(func(id: Variant) -> int: return int(id))

static func _now_s() -> float:
	return Time.get_ticks_msec() / 1000.0

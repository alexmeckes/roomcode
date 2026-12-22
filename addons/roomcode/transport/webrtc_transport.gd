class_name NetWebRTCTransport
extends NetTransport
## WebRTC in star topology: guests connect to the host only; SceneMultiplayer relays through the host.
## Signaling and ICE servers come from the roomcode Worker (infra/signaling). Desktop builds need the
## official webrtc-native GDExtension; web builds use the browser's WebRTC.

## Channels 1..3 on top of Godot's channel 0: snapshots unreliable, events reliable, voice unreliable.
const CHANNELS_CONFIG: Array = [
	MultiplayerPeer.TRANSFER_MODE_UNRELIABLE,
	MultiplayerPeer.TRANSFER_MODE_RELIABLE,
	MultiplayerPeer.TRANSFER_MODE_UNRELIABLE,
]

## A listed room's host sends its listing this often (seconds), changed or not; the Worker drops a table
## whose host has not been heard from for LISTING_TTL_S (12). The session's frame drives it, so a frozen
## game loop stops the beat and the table falls out of search.
const LISTING_BEAT_S := 5.0
## The host of a listed room kicks, with a ban, a peer whose connection has not opened this long (seconds)
## after its peer_joined: a seat squatter.
const CONNECT_DEADLINE_S := 20.0
## check_host and peek_quick give up (and answer "no answer") after this long (seconds).
const PROBE_TIMEOUT_S := 3.0
## Relay policy: the host builds a guest's connection again, on a fresh socket, when it has not opened
## this long (seconds) after the guest's answer and one side still has no relay candidate. Only relay
## candidates are exchanged, so such a connection can never open. A TURN allocation can fail outright
## (webrtc-native allocates over UDP only, and a TURN server may never answer a new socket, or answer
## 437), and a fresh socket gets fresh allocations.
const RELAY_RETRY_S := 2.5
## How many times the host builds one guest's connection again (see RELAY_RETRY_S).
const RELAY_RETRIES := 2
## A guest gives up ("timeout") when no data channel has opened this long (seconds) after the joined
## frame; the connect_timeout_s option changes it.
const CONNECT_TIMEOUT_S := 30.0
## The Worker sees signaling sockets, not the game. When it says a peer is gone while that peer's data
## channels are open, the peer is only doubted: until the Worker has it back, it is dropped once nothing
## was heard from it for DOUBT_S (every link carries a ping or a pong each NetSession.PING_INTERVAL).
const DOUBT_S := 4.0

var signal_url := NetSchema.signal_url()
var room_code := ""
var local_peer_id := 0
var signaling := NetSignalingClient.new()
## Tests: returns the current time in seconds, in place of the real clock, for the beat, the connect
## timeout, the relay retries and the probe timeouts.
var clock := Callable()

var _rtc: WebRTCMultiplayerPeer
var _conns := {}          # remote peer id -> WebRTCPeerConnection
var _remote_set := {}     # remote peer id -> bool (remote description applied)
var _pending_ice := {}    # remote peer id -> Array of [mid, index, sdp]
var _ice_servers: Array = []
var _is_host := false
var _opts := {}
var _connect_timeout_s := 0.0
var _joined_at_s := -1.0       # guest: when the joined frame arrived; -1 once the host connected or we gave up
var _listing_open := true      # host: what the Room holds after a create, until set_listing says otherwise
var _listing_stage := "warmup"
var _listing_sent_s := 0.0
var _beating := false          # host of a listed room, until leave(): poll() repeats the listing
var _pending := {}             # host of a listed room: peer id -> when its peer_joined arrived
var _relay_watch := {}         # host, relay policy: peer id -> {"at": its answer (-1 until the rebuilt one's), "tries": rebuilds}
var _probes := {}              # probe id -> {"client": NetSignalingClient, "kind": "host" or "peek", "deadline": float}
var _next_probe := 1
var _doubts := {}              # remote peer id -> {"at": when the Worker said it was gone, "reason": String}
var _heard := {}               # remote peer id -> when its latest packet arrived
var _kicked := {}              # host: peer id -> ban, every kick so far (the Worker may have missed one)
var _polled_at := 0.0
## "all" lets ICE pick the best path. "relay" exchanges only TURN candidates so every packet goes
## through the relay: a test of the TURN path, or a "hide my IP" option for players who want it.
var ice_policy := "all"
var ice_stats := {}  # remote peer id -> {"local": {type: count}, "remote": {type: count}}

## webrtc-native is installed (or this is a web export).
static func is_available() -> bool:
	return OS.has_feature("web") or ClassDB.class_exists("WebRTCLibPeerConnection")

## "webrtc".
func kind() -> String:
	return "webrtc"

## "webrtc room CODE".
func describe() -> String:
	return "webrtc room %s" % room_code if room_code != "" else "webrtc (signaling...)"

## No.
func supports_invites() -> bool:
	return false

## Host: evict the peer from the signaling room too. `ban` also keeps its address out of this room
## until it closes (listed rooms only; a private room ignores it).
func kick(id: int, ban: bool = false) -> void:
	if _is_host:
		_kicked[id] = ban
		signaling.send({"t": "kick", "peer": id, "ban": ban})

## Host of a listed room: may strangers come in now, and the table's stage (^[a-z_]{1,12}$: a game
## might send warmup, countdown, round, break and end). Sent on a change; poll() repeats it every
## LISTING_BEAT_S as the table's liveness beat. Call it after hosting with `public`; before the Worker
## answers the value is kept and sent with the first frame.
func set_listing(open: bool, stage: String) -> void:
	if not _is_host or (open == _listing_open and stage == _listing_stage):
		return
	if RegEx.create_from_string("^[a-z_]{1,12}$").search(stage) == null:
		push_error("roomcode: set_listing stage \"%s\" must be 1 to 12 lowercase letters or underscores" % stage)
		return
	_listing_open = open
	_listing_stage = stage
	if _beating:
		_send_listing()

## Ask the Worker whether the host of room `code` is still playing, on a fresh socket (the session's
## own signaling socket may be gone). Emits host_checked("ok") when the host's game loop is running,
## "away" when its beat is stale or its listing closed, "left" when it is gone, and "" when nothing
## answers within PROBE_TIMEOUT_S.
func check_host(code: String) -> void:
	var client := NetSignalingClient.new()
	client.connect_status(signal_url, code)
	_add_probe(client, "host")

## Ask the Worker, on a fresh socket, whether a table in `pools` other than `own_code`'s (empty for an
## unlisted table) could take this host's players. Takes no seat. Emits quick_peeked(true) for a
## qualifying table, false for none or no answer within PROBE_TIMEOUT_S.
func peek_quick(pools: Array, own_code: String) -> void:
	var client := NetSignalingClient.new()
	client.connect_quick(signal_url, _app_key(), pools, [], "", own_code, true)   # a refused pool leaves the socket closed: no answer
	_add_probe(client, "peek")

## What ICE had to work with. webrtc-native does not expose the selected pair, so with policy
## "all" this reports the candidate types exchanged; "relay" means every packet is relayed.
func path_info() -> String:
	if ice_policy == "relay":
		return "relayed (forced)"
	var ids := ice_stats.keys()
	if ids.is_empty():
		return "negotiating"
	var st: Dictionary = ice_stats[ids[0]]
	var parts := []
	for side in ["local", "remote"]:
		var kinds := []
		for k in st[side]:
			kinds.append("%s%d" % [k, st[side][k]])
		parts.append("%s %s" % [side, "/".join(kinds) if not kinds.is_empty() else "-"])
	return "ice " + ", ".join(parts)

## opts: signal_url (project setting roomcode/signal_url), ice_policy ("all"|"relay"), app_key (usage
## metering; project setting roomcode/app_key), max_peers (room cap, 8; 8 at the most for a listed room),
## public (a pool name: list the table for strangers; the addon adds "-r<PROTOCOL_VERSION>"), from (the
## code of the table this one replaces, for followers), plus lag-sim keys.
## room_created(code) fires once the Worker answers; room_info says whether the table got listed.
func host(opts: Dictionary = {}) -> Error:
	_opts = opts
	_is_host = true
	signal_url = String(opts.get("signal_url", NetSchema.signal_url()))
	ice_policy = String(opts.get("ice_policy", "all"))
	_connect_signals()
	return signaling.connect_create(signal_url, _app_key(), int(opts.get("max_peers", 8)), String(opts.get("public", "")), String(opts.get("from", "")))

## opts: code (6 characters), or quick (pool names: seat me at the best listed table, first pool
## preferred; fails with "no_public_room" when none fits) with avoid (codes to skip), follow (the code of
## the table the host moved from), either with connect_timeout_s (fail with "timeout" when no data channel
## opens that long after the joined frame; default CONNECT_TIMEOUT_S, 0 = never), plus signal_url, ice_policy and the lag-sim keys.
func join(opts: Dictionary = {}) -> Error:
	_opts = opts
	_is_host = false
	signal_url = String(opts.get("signal_url", NetSchema.signal_url()))
	ice_policy = String(opts.get("ice_policy", "all"))
	_connect_timeout_s = float(opts.get("connect_timeout_s", CONNECT_TIMEOUT_S))
	var pools: Array = opts.get("quick", [])
	if not pools.is_empty():
		_connect_signals()
		return signaling.connect_quick(signal_url, _app_key(), pools, opts.get("avoid", []), String(opts.get("follow", "")))
	room_code = String(opts.get("code", "")).strip_edges().to_upper()
	if room_code.length() != 6:
		return ERR_INVALID_PARAMETER
	_connect_signals()
	return signaling.connect_join(signal_url, room_code)

## Pumps the signaling WebSocket and the timers (listing beat, connect timeout and deadline, relay
## retries, probes); the session calls this every frame.
func poll() -> void:
	signaling.poll()
	var now := _now_s()
	if _is_host:
		if _beating and now - _listing_sent_s >= LISTING_BEAT_S:
			_send_listing()
		_kick_squatters(now)
		_retry_relays(now)
	elif _joined_at_s >= 0.0 and _connect_timeout_s > 0.0 and now - _joined_at_s >= _connect_timeout_s:
		_joined_at_s = -1.0
		signaling.send_leave("timeout")
		_fail("timeout")
	_settle_doubts(now)
	_poll_probes(now)

## The session heard from a peer; see DOUBT_S.
func heard_from(id: int) -> void:
	_heard[id] = _now_s()

## Close signaling and every peer connection.
func leave() -> void:
	signaling.close()
	for p in _probes.values():
		(p["client"] as NetSignalingClient).close()
	_probes.clear()
	_pending.clear()
	_relay_watch.clear()
	_doubts.clear()
	_heard.clear()
	_kicked.clear()
	_beating = false
	_joined_at_s = -1.0
	for c in _conns.values():
		c.close()
	_conns.clear()
	_remote_set.clear()
	_pending_ice.clear()
	super.leave()

# Bound methods here and in _new_connection, not lambdas: a lambda holds the transport, so signaling
# or a connection keeping one would keep the transport alive after it is dropped.
func _connect_signals() -> void:
	signaling.created.connect(_on_created)
	signaling.joined.connect(_on_joined)
	signaling.peer_joined.connect(_on_peer_joined)
	signaling.peer_left.connect(_on_peer_left)
	signaling.offer_received.connect(_on_offer)
	signaling.answer_received.connect(_on_answer)
	signaling.ice_received.connect(_on_ice)
	signaling.kicked.connect(_fail.bind("kicked"))
	signaling.closed.connect(_on_signaling_closed)
	signaling.host_away.connect(_on_host_away)
	signaling.host_back.connect(_on_host_back)
	signaling.resumed.connect(_on_resumed)
	signaling.disconnected.connect(_on_signaling_disconnected)

func _fail(reason: String) -> void:
	failed.emit(reason)
	if peer:
		peer.close()

## Guest: the Worker refused the join, or says the host is gone.
func _on_signaling_closed(reason: String) -> void:
	if _link_open(1):
		_doubt(1, reason)
	else:
		_fail(reason if reason != "" else "room_closed")

## Guest: the host's signaling connection dropped. While we are still connecting it may yet come back
## (the connect timeout bounds that).
func _on_host_away() -> void:
	if _link_open(1):
		_doubt(1, "host_left")

func _on_host_back() -> void:
	_doubts.erase(1)

func _on_signaling_disconnected(code: int) -> void:
	# Losing signaling before the data channels exist means the join failed. Afterwards the game
	# traffic is peer-to-peer and does not need it, so the session goes on.
	if peer == null:
		failed.emit("signaling_closed_%d" % code)
	elif not _is_host:
		_on_host_away()   # nobody will tell us now if the host leaves
	else:
		push_warning("roomcode: the signaling Worker no longer holds room %s; the game goes on, but the code takes no new players" % room_code)

## Our signaling connection dropped and is back, and frames were lost meanwhile. The host repeats its
## kicks, connects whoever arrived or was still connecting, and catches up on who dropped.
func _on_resumed(peers: Array, away: Array) -> void:
	if not _is_host:
		if peers.has(1):
			_doubts.erase(1)
		else:
			_on_host_away()
		return
	for id in _kicked:
		kick(id, _kicked[id])
	for id in peers:
		if id != 1:
			_on_peer_joined(id)
	for id in _conns.keys() + away:
		if not peers.has(id):
			_on_peer_left(id)
	if _beating:
		_send_listing()

func _on_created(code: String, id: int, ice: Array, _peers: Array) -> void:
	room_code = code
	local_peer_id = id
	_ice_servers = ice
	_apply_room_info()
	_rtc = WebRTCMultiplayerPeer.new()
	_rtc.create_server(CHANNELS_CONFIG)
	_rtc.peer_connected.connect(_on_rtc_peer_connected)
	peer = _wrap_with_lag_sim(_rtc, _opts)
	if bool(room_info.get("listed", false)):
		_beating = true
		_listing_sent_s = _now_s()
		# The Room starts a table open, at "warmup"; tell it if the game asked for something else already.
		if not _listing_open or _listing_stage != "warmup":
			_send_listing()
	room_created.emit(code)
	peer_ready.emit()

func _on_joined(code: String, id: int, ice: Array, _peers: Array) -> void:
	room_code = code
	local_peer_id = id
	_ice_servers = ice
	_apply_room_info()
	_joined_at_s = _now_s()
	_rtc = WebRTCMultiplayerPeer.new()
	_rtc.create_client(id, CHANNELS_CONFIG)
	_rtc.peer_connected.connect(_on_rtc_peer_connected)
	peer = _wrap_with_lag_sim(_rtc, _opts)
	peer_ready.emit()

## The Worker's word on the room, before any connection exists. A relay table forces the relay policy
## for the host and every guest alike.
func _apply_room_info() -> void:
	room_info = signaling.room_info.duplicate()
	if bool(room_info.get("relay", false)):
		ice_policy = "relay"

func _on_rtc_peer_connected(id: int) -> void:
	_pending.erase(id)
	_relay_watch.erase(id)
	if id == 1 and not _is_host:
		_joined_at_s = -1.0
	_print_path(id)

func _new_connection(remote: int) -> WebRTCPeerConnection:
	var c := WebRTCPeerConnection.new()
	var config := {"iceServers": _ice_servers}
	if ice_policy == "relay":
		config["iceTransportPolicy"] = "relay"
	var err := c.initialize(config)
	if err != OK:
		push_error("roomcode: WebRTCPeerConnection.initialize failed (%d); is the webrtc-native extension installed?" % err)
		return null
	c.session_description_created.connect(_on_description_created.bind(remote))
	c.ice_candidate_created.connect(_on_candidate_created.bind(remote))
	ice_stats[remote] = {"local": {}, "remote": {}}
	_conns[remote] = c
	_remote_set[remote] = false
	_pending_ice[remote] = []
	return c

func _on_description_created(type: String, sdp: String, remote: int) -> void:
	var c: WebRTCPeerConnection = _conns.get(remote)
	if c == null:
		return
	c.set_local_description(type, sdp)
	signaling.send({"t": type, "to": remote, "sdp": sdp})

func _on_candidate_created(mid: String, index: int, sdp: String, remote: int) -> void:
	var typ := _candidate_type(sdp)
	_count_candidate(remote, "local", typ)
	if ice_policy == "relay" and typ != "relay":
		return
	signaling.send({"t": "ice", "to": remote, "mid": mid, "index": index, "sdp": sdp})

func _apply_remote(remote: int, type: String, sdp: String) -> void:
	var c: WebRTCPeerConnection = _conns.get(remote)
	if c == null:
		return
	c.set_remote_description(type, sdp)
	_remote_set[remote] = true
	for cand in _pending_ice.get(remote, []):
		c.add_ice_candidate(cand[0], cand[1], cand[2])
	_pending_ice[remote] = []
	if _is_host and type == "answer" and ice_policy == "relay":
		_relay_watch[remote] = {"at": _now_s(), "tries": int(_relay_watch.get(remote, {}).get("tries", 0))}

func _on_peer_joined(id: int) -> void:
	if not _is_host or _rtc == null or _kicked.has(id):
		return
	# The Room sends each joiner's own ICE list. A table older than the TURN credentials' lifetime
	# keeps relaying new guests by taking the fresh list; a list without TURN never replaces ours.
	if _has_turn(signaling.last_ice):
		_ice_servers = signaling.last_ice
	if _link_open(id):
		_doubts.erase(id)   # only its signaling connection had dropped, and it is back
		return
	if _conns.has(id):
		_drop_connection(id)   # its offer may have been lost with our signaling connection
	if _beating:
		_pending[id] = _now_s()
	var c := _new_connection(id)
	if c == null:
		return
	_rtc.add_peer(c, id)
	c.create_offer()

func _on_offer(from: int, sdp: String) -> void:
	if _is_host or from != 1 or _rtc == null:
		return
	var old: WebRTCPeerConnection = _conns.get(1)
	if old:
		# The host built our connection again (see RELAY_RETRY_S): a fresh one, unless ours opened.
		if old.get_connection_state() == WebRTCPeerConnection.STATE_CONNECTED:
			return
		_rtc.remove_peer(1)
		old.close()
	var c := _new_connection(1)
	if c == null:
		return
	_rtc.add_peer(c, 1)
	_apply_remote(1, "offer", sdp)   # the answer is created and sent from session_description_created

func _on_answer(from: int, sdp: String) -> void:
	_apply_remote(from, "answer", sdp)

func _on_ice(from: int, mid: String, index: int, sdp: String) -> void:
	if not _conns.has(from):
		return
	if _is_host and float(_relay_watch.get(from, {}).get("at", 0.0)) < 0.0:
		return   # sent before the guest heard of the rebuild: the dropped connection's
	var typ := _candidate_type(sdp)
	_count_candidate(from, "remote", typ)
	if ice_policy == "relay" and typ != "relay":
		return
	if _remote_set.get(from, false):
		(_conns[from] as WebRTCPeerConnection).add_ice_candidate(mid, index, sdp)
	else:
		_pending_ice[from].append([mid, index, sdp])

func _on_peer_left(id: int) -> void:
	if not _is_host:
		return
	if _link_open(id):
		_doubt(id, "")
	else:
		_drop_connection(id)
		signaling.send_gone(id)

## This peer's data channels to `id` are open, whatever the Worker says.
func _link_open(id: int) -> bool:
	return _rtc != null and _rtc.has_peer(id) and bool(_rtc.get_peer(id)["connected"])

func _doubt(id: int, reason: String) -> void:
	if not _doubts.has(id):
		_doubts[id] = {"at": _now_s(), "reason": reason}

func _settle_doubts(now: float) -> void:
	var paused := now - _polled_at >= 1.0   # our own frames stopped (a hidden tab): count silence from here
	_polled_at = now
	for id in _doubts.keys():
		var d: Dictionary = _doubts[id]
		if paused:
			d["at"] = now
		var open := _link_open(id)
		if open and now - maxf(float(d["at"]), float(_heard.get(id, 0.0))) < DOUBT_S:
			continue
		_doubts.erase(id)
		if _is_host:
			_drop_connection(id)
			signaling.send_gone(id)
		elif open:
			_fail(String(d["reason"]))   # a link that closed by itself has told the session already

func _drop_connection(id: int) -> void:
	_pending.erase(id)
	_relay_watch.erase(id)
	_heard.erase(id)
	if _rtc and _rtc.has_peer(id):
		_rtc.remove_peer(id)
	_conns.erase(id)
	_remote_set.erase(id)
	_pending_ice.erase(id)
	ice_stats.erase(id)

## Candidate type from an ICE candidate line: host (local address), srflx (public address seen by
## STUN), relay (TURN). With "relay" policy only relay candidates are exchanged.
static func _candidate_type(sdp: String) -> String:
	var i := sdp.find(" typ ")
	if i < 0:
		return "?"
	var rest := sdp.substr(i + 5)
	var sp := rest.find(" ")
	return rest if sp < 0 else rest.substr(0, sp)

func _count_candidate(remote: int, side: String, typ: String) -> void:
	if not ice_stats.has(remote):
		return
	var d: Dictionary = ice_stats[remote][side]
	d[typ] = int(d.get(typ, 0)) + 1

func _print_path(id: int) -> void:
	var st: Dictionary = ice_stats.get(id, {"local": {}, "remote": {}})
	print("roomcode webrtc: peer %d connected (ice policy %s); candidates local %s remote %s" % [id, ice_policy, st["local"], st["remote"]])

func _now_s() -> float:
	return float(clock.call()) if clock.is_valid() else Time.get_ticks_msec() / 1000.0

func _app_key() -> String:
	return String(_opts.get("app_key", NetSchema.app_key()))

func _send_listing() -> void:
	_listing_sent_s = _now_s()
	signaling.send_listing(_listing_open, _listing_stage)

## Host of a listed room: a peer whose connection has not opened CONNECT_DEADLINE_S after its
## peer_joined holds a seat for nothing. Kick it and ban its address from this table.
func _kick_squatters(now: float) -> void:
	for id in _pending.keys():
		if now - float(_pending[id]) >= CONNECT_DEADLINE_S:
			_pending.erase(id)
			kick(id, true)

## Host, relay policy: a guest's connection that has not opened RELAY_RETRY_S after its answer, with no
## relay candidate gathered here or received from the guest, is built again: a fresh connection (a new
## socket, new TURN allocations) and a new offer, which the guest answers from a fresh connection of
## its own (_on_offer).
func _retry_relays(now: float) -> void:
	for id in _relay_watch.keys():
		var w: Dictionary = _relay_watch[id]
		var tries := int(w["tries"])
		if float(w["at"]) < 0.0 or now - float(w["at"]) < RELAY_RETRY_S or tries >= RELAY_RETRIES or not _conns.has(id):
			continue
		var st: Dictionary = ice_stats.get(id, {"local": {}, "remote": {}})
		var here := int(st["local"].get("relay", 0)) > 0
		var there := int(st["remote"].get("relay", 0)) > 0
		if here and there:
			continue   # a relay path can form; ICE is still checking
		print("roomcode webrtc: peer %d has no relay candidate %s %.1f s after its answer; connecting again (%d of %d)" % [
			id, "here" if not here else "from the guest", now - float(w["at"]), tries + 1, RELAY_RETRIES])
		if _rtc.has_peer(id):
			_rtc.remove_peer(id)
		(_conns[id] as WebRTCPeerConnection).close()
		_relay_watch[id] = {"at": -1.0, "tries": tries + 1}
		var c := _new_connection(id)
		if c == null:
			continue
		_rtc.add_peer(c, id)
		c.create_offer()

func _add_probe(client: NetSignalingClient, kind: String) -> void:
	var id := _next_probe
	_next_probe += 1
	_probes[id] = {"client": client, "kind": kind, "deadline": _now_s() + PROBE_TIMEOUT_S}
	client.closed.connect(_on_probe_closed.bind(id))
	client.disconnected.connect(_on_probe_disconnected.bind(id))

func _poll_probes(now: float) -> void:
	for id in _probes.keys():
		var p: Dictionary = _probes.get(id, {})
		if p.is_empty():
			continue
		(p["client"] as NetSignalingClient).poll()
		if _probes.has(id) and now >= float(p["deadline"]):
			_finish_probe(id, "")

func _on_probe_closed(reason: String, id: int) -> void:
	_finish_probe(id, reason)

func _on_probe_disconnected(_code: int, id: int) -> void:
	_finish_probe(id, "")

## A probe's answer is the reason its socket was refused with; anything else (a socket that never
## opened, a timeout) is no answer.
func _finish_probe(id: int, reason: String) -> void:
	var p: Dictionary = _probes.get(id, {})
	if p.is_empty():
		return
	_probes.erase(id)
	(p["client"] as NetSignalingClient).close()
	if p["kind"] == "peek":
		quick_peeked.emit(reason == "seat_found")
		return
	match reason:
		"host_ok":
			host_checked.emit("ok")
		"host_away":
			host_checked.emit("away")
		"host_left", "no_such_room":
			host_checked.emit("left")
		_:
			host_checked.emit("")

## Does an ICE server list have a TURN server (a turn: or turns: URL)?
static func _has_turn(ice: Array) -> bool:
	for server in ice:
		if not (server is Dictionary):
			continue
		var urls = (server as Dictionary).get("urls", [])
		for u in (urls if urls is Array else [urls]):
			if String(u).begins_with("turn:") or String(u).begins_with("turns:"):
				return true
	return false

class_name NetWebRTCTransport
extends NetTransport
## WebRTC in star topology: guests connect to the host only; SceneMultiplayer relays through the host.
## Signaling and ICE servers come from the roomcode Worker (infra/signaling). Desktop builds need the
## official webrtc-native GDExtension; web builds use the browser's WebRTC.

const DEFAULT_SIGNAL_URL := "ws://127.0.0.1:8787"
## Channels 1..3 on top of Godot's channel 0: snapshots unreliable, events reliable, voice unreliable.
const CHANNELS_CONFIG: Array = [
	MultiplayerPeer.TRANSFER_MODE_UNRELIABLE,
	MultiplayerPeer.TRANSFER_MODE_RELIABLE,
	MultiplayerPeer.TRANSFER_MODE_UNRELIABLE,
]

var signal_url := DEFAULT_SIGNAL_URL
var room_code := ""
var local_peer_id := 0
var signaling := NetSignalingClient.new()

var _rtc: WebRTCMultiplayerPeer
var _conns := {}          # remote peer id -> WebRTCPeerConnection
var _remote_set := {}     # remote peer id -> bool (remote description applied)
var _pending_ice := {}    # remote peer id -> Array of [mid, index, sdp]
var _ice_servers: Array = []
var _is_host := false
var _opts := {}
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

## Host: evict the peer from the signaling room too.
func kick(id: int) -> void:
	if _is_host:
		signaling.send({"t": "kick", "peer": id})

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
## metering; project setting roomcode/app_key), max_peers (room cap, 8), plus lag-sim keys.
## room_created(code) fires once the Worker answers.
func host(opts: Dictionary = {}) -> Error:
	_opts = opts
	_is_host = true
	signal_url = String(opts.get("signal_url", NetSchema.signal_url()))
	ice_policy = String(opts.get("ice_policy", "all"))
	_connect_signals()
	return signaling.connect_create(signal_url, String(opts.get("app_key", NetSchema.app_key())), int(opts.get("max_peers", 8)))

## opts: code (6 characters), signal_url, ice_policy, plus lag-sim keys.
func join(opts: Dictionary = {}) -> Error:
	_opts = opts
	_is_host = false
	signal_url = String(opts.get("signal_url", NetSchema.signal_url()))
	ice_policy = String(opts.get("ice_policy", "all"))
	room_code = String(opts.get("code", "")).strip_edges().to_upper()
	if room_code.length() != 6:
		return ERR_INVALID_PARAMETER
	_connect_signals()
	return signaling.connect_join(signal_url, room_code)

## Pumps the signaling WebSocket; the session calls this every frame.
func poll() -> void:
	signaling.poll()

## Close signaling and every peer connection.
func leave() -> void:
	signaling.close()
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
	signaling.disconnected.connect(_on_signaling_disconnected)

func _fail(reason: String) -> void:
	failed.emit(reason)
	if peer:
		peer.close()

func _on_signaling_closed(reason: String) -> void:
	_fail(reason if reason != "" else "room_closed")

func _on_signaling_disconnected(code: int) -> void:
	# Losing signaling before the data channels exist means the join failed. Afterwards the game
	# traffic is peer-to-peer and does not need it, so we stay quiet.
	if peer == null:
		failed.emit("signaling_closed_%d" % code)

func _on_created(code: String, id: int, ice: Array, _peers: Array) -> void:
	room_code = code
	local_peer_id = id
	_ice_servers = ice
	_rtc = WebRTCMultiplayerPeer.new()
	_rtc.create_server(CHANNELS_CONFIG)
	_rtc.peer_connected.connect(_print_path)
	peer = _wrap_with_lag_sim(_rtc, _opts)
	room_created.emit(code)
	peer_ready.emit()

func _on_joined(code: String, id: int, ice: Array, _peers: Array) -> void:
	room_code = code
	local_peer_id = id
	_ice_servers = ice
	_rtc = WebRTCMultiplayerPeer.new()
	_rtc.create_client(id, CHANNELS_CONFIG)
	_rtc.peer_connected.connect(_print_path)
	peer = _wrap_with_lag_sim(_rtc, _opts)
	peer_ready.emit()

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

func _on_peer_joined(id: int) -> void:
	if not _is_host or _rtc == null:
		return
	var c := _new_connection(id)
	if c == null:
		return
	_rtc.add_peer(c, id)
	c.create_offer()

func _on_offer(from: int, sdp: String) -> void:
	if _is_host or from != 1 or _rtc == null:
		return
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
	var typ := _candidate_type(sdp)
	_count_candidate(from, "remote", typ)
	if ice_policy == "relay" and typ != "relay":
		return
	if _remote_set.get(from, false):
		(_conns[from] as WebRTCPeerConnection).add_ice_candidate(mid, index, sdp)
	else:
		_pending_ice[from].append([mid, index, sdp])

func _on_peer_left(id: int) -> void:
	if _is_host and _rtc and _rtc.has_peer(id):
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

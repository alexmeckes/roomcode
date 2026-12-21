class_name NetTransport
extends RefCounted
## A transport creates a MultiplayerPeer for the session. Concrete transports: ENet (LAN/dev),
## Steam (GodotSteam), WebRTC (Cloudflare signaling). The session listens to the MultiplayerAPI
## for connection events; the transport only knows how to build and tear down the peer.

signal peer_ready()               ## the MultiplayerPeer exists (async transports emit this later)
signal room_created(code: String) ## host side of code-based transports
signal failed(reason: String)     ## the transport gave up (kicked, room closed, signaling lost)
## check_host answered: "ok", "away", "left", or "" (no answer in time).
signal host_checked(state: String)
## peek_quick answered: another table could take this host's players.
signal quick_peeked(found: bool)

var peer: MultiplayerPeer
var lag_sim: NetLagSimPeer  ## non-null when this transport is wrapped for simulation
## What the signaling Worker said about the room in its created or joined frame: `listed` (strangers can
## find it) and `relay` (every connection goes through TURN). Empty until then, and for transports
## without a Worker.
var room_info := {}

## Called every frame by the session, even before the session is active.
func poll() -> void:
	pass

## "enet", "webrtc" or "steam".
func kind() -> String:
	return "abstract"

## Create the host-side MultiplayerPeer (or start creating it) from opts; see each transport for keys.
func host(_opts: Dictionary = {}) -> Error:
	return ERR_UNAVAILABLE

## Create the client-side MultiplayerPeer from opts.
func join(_opts: Dictionary = {}) -> Error:
	return ERR_UNAVAILABLE

## Close the peer.
func leave() -> void:
	if peer:
		peer.close()
	peer = null
	lag_sim = null

## Called by the session when a peer connects (host side); transports may tune per-peer settings.
func on_peer_connected(_id: int) -> void:
	pass

## Called by the session once the local client is connected to the host.
func on_connected() -> void:
	pass

## Called by the session when a peer's disconnect reaches it (host: any peer; client: the host).
func on_peer_disconnected(_id: int) -> void:
	pass

## The session received a packet from peer `id`.
func heard_from(_id: int) -> void:
	pass

## False when the transport already knows peer `id` is gone although the session has not handled
## its disconnect yet: when two peers drop in the same poll, the handlers of the first disconnect
## run while the second peer's connection is already closed. The session skips sends to such peers.
func is_peer_connected(id: int) -> bool:
	return lag_sim == null or not lag_sim.is_gone(id)

## Has an invite UI (Steam overlay).
func supports_invites() -> bool:
	return false

## Host: the session is dropping this peer; transports with their own membership (signaling
## rooms, Steam lobbies) evict it there too. `ban` also keeps its address out of a listed room until
## the room closes; transports without such rooms ignore it.
func kick(_id: int, _ban: bool = false) -> void:
	pass

## Host of a listed room: may strangers come in now, and the table's stage (^[a-z_]{1,12}$). A no-op
## for transports without listed rooms.
func set_listing(_open: bool, _stage: String) -> void:
	pass

## Ask whether the host of room `code` is still playing; emits host_checked("ok" | "away" | "left"),
## or host_checked("") when nothing answers. A no-op for transports without a Worker.
func check_host(_code: String) -> void:
	pass

## Ask whether a table in `pools` other than `own_code`'s could take this host's players, without
## taking a seat; emits quick_peeked(found). A no-op for transports without a Worker.
func peek_quick(_pools: Array, _own_code: String) -> void:
	pass

## One line about the network path for the HUD ("direct", "relayed", candidate counts...).
func path_info() -> String:
	return ""

## Human-readable connect target for the HUD and lobby UI.
func describe() -> String:
	return kind()

func _wrap_with_lag_sim(p: MultiplayerPeer, opts: Dictionary) -> MultiplayerPeer:
	if not opts.get("lag_sim", true):
		return p
	lag_sim = NetLagSimPeer.new(p)
	lag_sim.latency_ms = float(opts.get("latency_ms", 0.0))
	lag_sim.jitter_ms = float(opts.get("jitter_ms", 0.0))
	lag_sim.loss = float(opts.get("loss", 0.0))
	lag_sim.duplicate = float(opts.get("duplicate", 0.0))
	# All zero: the wrapper passes packets straight through (no queue, no added frame).
	lag_sim.enabled = lag_sim.latency_ms > 0.0 or lag_sim.jitter_ms > 0.0 or lag_sim.loss > 0.0 or lag_sim.duplicate > 0.0
	return lag_sim

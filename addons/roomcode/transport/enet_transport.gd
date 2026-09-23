class_name NetENetTransport
extends NetTransport
## ENet over UDP. LAN, localhost and CI. Always wrappable with the lag simulator.

const DEFAULT_PORT := 47000
var address := "127.0.0.1"
var port := DEFAULT_PORT
var _peers := {}   # peer id -> ENetPacketPeer, kept from the handshake (get_peer errors on unknown ids)

## "enet".
func kind() -> String:
	return "enet"

## "enet address:port".
func describe() -> String:
	return "enet %s:%d" % [address, port]

## Always "direct".
func path_info() -> String:
	return "direct"

## Retransmit up to 5 times, declare the peer gone after 2-4 s of silence.
const TIMEOUT_LIMIT := 5
const TIMEOUT_MIN_MS := 2000
const TIMEOUT_MAX_MS := 4000

func _enet() -> ENetMultiplayerPeer:
	return (lag_sim.inner if lag_sim else peer) as ENetMultiplayerPeer

## ENet's packet throttle drops unreliable packets whenever it sees RTT variance, which a busy
## process produces even on localhost (measured: ~9% of snapshots lost with no simulated loss).
## Our snapshots already tolerate loss by design; the throttle only adds noise. Deceleration 0 keeps
## the throttle at full, so nothing is dropped below the transport.
func _tune(pp: ENetPacketPeer) -> void:
	if pp == null:
		return
	pp.set_timeout(TIMEOUT_LIMIT, TIMEOUT_MIN_MS, TIMEOUT_MAX_MS)
	# ENet 1.3.18 seeds its RTT baseline from the very first acknowledgement (often ~1 ms on localhost),
	# then treats every realistic RTT as congestion until the next epoch refreshes the baseline. That
	# collapsed the throttle to 1/32 in a third of runs and dropped most unreliable packets for seconds.
	# We cannot configure before the handshake (it breaks the connection), so: a 1 s epoch bounds the
	# damage, acceleration 32 restores full throttle on the first favourable ack, deceleration 0 means
	# it never steps down after this point. Snapshots tolerate loss by design; the throttle only adds noise.
	pp.throttle_configure(1000, 32, 0)

## ENet's view of a connection, for diagnostics.
func peer_stats(id: int) -> Dictionary:
	var e := _enet()
	if e == null:
		return {}
	var pp := e.get_peer(id)
	if pp == null:
		return {}
	return {
		"throttle": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE),
		"throttle_limit": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_LIMIT),
		"accel": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_ACCELERATION),
		"decel": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_DECELERATION),
		"interval": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_INTERVAL),
		"rtt": pp.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME),
		"rtt_var": pp.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME_VARIANCE),
		"loss": pp.get_statistic(ENetPacketPeer.PEER_PACKET_LOSS),
		"last_rtt": pp.get_statistic(ENetPacketPeer.PEER_LAST_ROUND_TRIP_TIME),
		"last_var": pp.get_statistic(ENetPacketPeer.PEER_LAST_ROUND_TRIP_TIME_VARIANCE),
		"epoch": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_EPOCH),
		"counter": pp.get_statistic(ENetPacketPeer.PEER_PACKET_THROTTLE_COUNTER),
	}

## Host: tune the new peer (timeouts, throttle) once the handshake is done.
func on_peer_connected(id: int) -> void:
	var e := _enet()
	if e == null:
		return
	# Clients hear about other clients through the host's relay; they hold no ENet peer for them.
	if e.get_unique_id() != 1 and id != 1:
		return
	_peers[id] = e.get_peer(id)
	_tune(_peers[id])

## Client: tune the host peer.
func on_connected() -> void:
	var e := _enet()
	if e:
		_peers[1] = e.get_peer(1)
		_tune(_peers[1])

## Forget the peer's ENet connection.
func on_peer_disconnected(id: int) -> void:
	_peers.erase(id)

## False once the peer's ENet connection is no longer connected, even before its disconnect event
## reaches the session (ENet resets every dropped peer of a service before Godot announces the first).
func is_peer_connected(id: int) -> bool:
	if not super.is_peer_connected(id):
		return false
	var pp: ENetPacketPeer = _peers.get(id)
	return pp == null or (pp.is_active() and pp.get_state() == ENetPacketPeer.STATE_CONNECTED)

## Close the peer and forget every connection.
func leave() -> void:
	_peers.clear()
	super.leave()

## opts: port (47000), max_peers (16), plus the lag-sim keys.
func host(opts: Dictionary = {}) -> Error:
	port = int(opts.get("port", DEFAULT_PORT))
	var p := ENetMultiplayerPeer.new()
	# Godot bug (verified in 4.6.2 source, behaviour reproduced on 4.7): create_server passes its
	# max_channels argument into ENet's incoming-bandwidth slot. Asking for 4 channels made the host
	# advertise a 6 byte/s inbound limit, and ENet's bandwidth throttle then clamped every client's
	# send throttle to 1/32 for seconds at a time. Pass 0: unlimited bandwidth, and ENet's default
	# channel limit (255) still lets clients negotiate the CHANNEL_COUNT they ask for in create_client.
	var err := p.create_server(port, int(opts.get("max_peers", 16)), 0)
	if err != OK:
		return err
	peer = _wrap_with_lag_sim(p, opts)
	return OK

## opts: address (127.0.0.1), port, plus the lag-sim keys.
func join(opts: Dictionary = {}) -> Error:
	address = String(opts.get("address", "127.0.0.1"))
	port = int(opts.get("port", DEFAULT_PORT))
	var p := ENetMultiplayerPeer.new()
	var err := p.create_client(address, port, NetSchema.CHANNEL_COUNT)
	if err != OK:
		return err
	# Do not touch the peer before the handshake completes: a throttle_configure sent while
	# connecting makes the server reject the connection. on_connected() tunes it.
	peer = _wrap_with_lag_sim(p, opts)
	return OK

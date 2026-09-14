class_name NetENetTransport
extends NetTransport
## ENet over UDP. LAN, localhost and CI. Always wrappable with the lag simulator.

const DEFAULT_PORT := 47000
var address := "127.0.0.1"
var port := DEFAULT_PORT

func kind() -> String:
	return "enet"

func describe() -> String:
	return "enet %s:%d" % [address, port]

## Retransmit up to 5 times, declare the peer gone after 2-4 s of silence.
const TIMEOUT_LIMIT := 5
const TIMEOUT_MIN_MS := 2000
const TIMEOUT_MAX_MS := 4000

func _enet() -> ENetMultiplayerPeer:
	return (lag_sim.inner if lag_sim else peer) as ENetMultiplayerPeer

func on_peer_connected(id: int) -> void:
	var e := _enet()
	if e == null:
		return
	var pp := e.get_peer(id)
	if pp:
		pp.set_timeout(TIMEOUT_LIMIT, TIMEOUT_MIN_MS, TIMEOUT_MAX_MS)

func host(opts: Dictionary = {}) -> Error:
	port = int(opts.get("port", DEFAULT_PORT))
	var p := ENetMultiplayerPeer.new()
	var err := p.create_server(port, int(opts.get("max_peers", 16)), NetSchema.CHANNEL_COUNT)
	if err != OK:
		return err
	peer = _wrap_with_lag_sim(p, opts)
	return OK

func join(opts: Dictionary = {}) -> Error:
	address = String(opts.get("address", "127.0.0.1"))
	port = int(opts.get("port", DEFAULT_PORT))
	var p := ENetMultiplayerPeer.new()
	var err := p.create_client(address, port, NetSchema.CHANNEL_COUNT)
	if err != OK:
		return err
	peer = _wrap_with_lag_sim(p, opts)
	return OK

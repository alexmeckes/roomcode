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

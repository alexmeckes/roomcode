extends SceneTree
## A guest whose build speaks another protocol is told "version_mismatch", not "host_left". Two isolated
## sessions over localhost ENet; the guest's HELLO is rewritten to the previous version on its way in.
## Exit 0 on success. Run: godot --headless --path . -s test/integration/version_mismatch.gd

var port := NetTest.port(421)   # the PORT environment variable (default 47000) + 421
var host: NetSession
var guest: NetSession
var ended := ""
var t := 0.0

func _build(n: String) -> NetSession:
	var s := NetSession.new()
	s.name = n
	s.isolated_multiplayer = true
	root.add_child(s)
	return s

func _hello_from_an_old_build(from: int, _r: NetPacketReader) -> void:
	var w := NetPacketWriter.new()
	w.put_u16(NetSchema.PROTOCOL_VERSION - 1)
	w.put_string("old")
	w.put_bytes(PackedByteArray())
	host._on_hello(from, NetPacketReader.new(w.bytes()))

func _process(delta: float) -> bool:
	if host == null:
		host = _build("Host")
		guest = _build("Guest")
		guest.session_ended.connect(func(reason: String): ended = reason)
		host.register_handler(NetSchema.Packet.HELLO, _hello_from_an_old_build)
		host.host(NetENetTransport.new(), {"port": port})
		guest.join(NetENetTransport.new(), {"port": port})
	t += delta
	if ended == "" and t < 8.0:
		return false
	if ended != "" and host.peers.size() > 1 and t < 8.0:
		return false   # the host lets go of it too
	var ok := ended == "version_mismatch" and host.active and host.peers.size() == 1
	print("PASS" if ok else "FAIL: the guest was told \"%s\", the host has %d peers" % [ended, host.peers.size()])
	host.leave()
	quit(0 if ok else 1)
	return true

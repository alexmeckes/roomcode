extends NetTest
## Real ENet sockets on localhost, polled synchronously. Verifies channels, the lag wrapper's
## delay, reliable ordering under latency, and unreliable loss.

const PORT := 47311

func _pump(peers: Array, ms: int) -> void:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < ms:
		for p in peers:
			p.poll()
		OS.delay_msec(1)

func _connect_pair(latency: float, loss: float) -> Array:
	var srv := NetENetTransport.new()
	assert_eq(srv.host({"port": PORT, "lag_sim": false}), OK, "host")
	var cli := NetENetTransport.new()
	assert_eq(cli.join({"port": PORT, "latency_ms": latency, "loss": loss}), OK, "join")
	var t0 := Time.get_ticks_msec()
	while cli.peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED and Time.get_ticks_msec() - t0 < 4000:
		_pump([srv.peer, cli.peer], 5)
	assert_eq(cli.peer.get_connection_status(), MultiplayerPeer.CONNECTION_CONNECTED, "client connected")
	_pump([srv.peer, cli.peer], 50)
	return [srv, cli]

func test_channels_and_delay() -> void:
	var pair := _connect_pair(120.0, 0.0)
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	var client_id := cli.peer.get_unique_id()
	assert_true(client_id > 1, "client got an id")
	# Server sends one packet on each channel 1..3 to the client.
	for ch in [1, 2, 3]:
		srv.peer.set_target_peer(client_id)
		srv.peer.transfer_channel = ch
		srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE if ch == 2 else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
		srv.peer.put_packet(PackedByteArray([ch, 42]))
	var sent_at := Time.get_ticks_msec()
	var got := {}
	var first_arrival := -1
	while got.size() < 3 and Time.get_ticks_msec() - sent_at < 2000:
		_pump([srv.peer, cli.peer], 2)
		while cli.peer.get_available_packet_count() > 0:
			var ch := cli.peer.get_packet_channel()
			var mode := cli.peer.get_packet_mode()
			var bytes := cli.peer.get_packet()
			if first_arrival < 0:
				first_arrival = Time.get_ticks_msec() - sent_at
			got[ch] = [mode, bytes]
	assert_eq(got.size(), 3, "all three channels delivered")
	assert_true(got.has(1) and got.has(2) and got.has(3), "channels preserved: %s" % str(got.keys()))
	if got.has(2):
		assert_eq(got[2][0], MultiplayerPeer.TRANSFER_MODE_RELIABLE, "mode preserved")
		assert_eq(got[2][1], PackedByteArray([2, 42]))
	assert_true(first_arrival >= 110, "delayed at least ~120 ms (got %d)" % first_arrival)
	assert_true(first_arrival < 400, "not delayed absurdly (got %d)" % first_arrival)
	srv.leave(); cli.leave()
	done()

func test_reliable_order_and_unreliable_loss() -> void:
	var pair := _connect_pair(30.0, 0.5)
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	# Client -> server: 50 reliable on ch2 (through the lossy wrapper: reliable must all arrive in order),
	# 200 unreliable on ch1 (about half should be dropped).
	for i in 50:
		cli.peer.set_target_peer(1)
		cli.peer.transfer_channel = 2
		cli.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
		cli.peer.put_packet(PackedByteArray([i]))
	for i in 200:
		cli.peer.set_target_peer(1)
		cli.peer.transfer_channel = 1
		cli.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
		cli.peer.put_packet(PackedByteArray([i % 256]))
	var reliable: Array[int] = []
	var unreliable := 0
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 1500:
		_pump([srv.peer, cli.peer], 2)
		while srv.peer.get_available_packet_count() > 0:
			var ch := srv.peer.get_packet_channel()
			var b := srv.peer.get_packet()
			if ch == 2:
				reliable.append(b[0])
			elif ch == 1:
				unreliable += 1
	assert_eq(reliable.size(), 50, "all reliable packets arrived")
	var ordered := true
	for i in reliable.size():
		if reliable[i] != i:
			ordered = false
	assert_true(ordered, "reliable packets in order")
	assert_true(unreliable > 40 and unreliable < 160, "about half the unreliable packets dropped (got %d of 200)" % unreliable)
	assert_true(cli.lag_sim.stats["dropped"] > 0, "wrapper counted drops")
	srv.leave(); cli.leave()
	done()

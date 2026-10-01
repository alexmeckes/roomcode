extends NetTest
## Real ENet sockets on localhost, polled synchronously. Verifies channels, the lag wrapper's
## delay, reliable ordering under latency, unreliable loss, pass-through when every setting is zero,
## no reference cycle, dropping packets for peers that are gone, and one frame of rounding per
## direction (not two).

var enet_port := NetTest.port(311)   # the PORT environment variable (default 47000) + 311
const ErrorCapture := preload("res://test/error_capture.gd")

func _pump(peers: Array, ms: int) -> void:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < ms:
		for p in peers:
			p.poll()
		OS.delay_msec(1)

func _connect_pair(latency: float, loss: float, host_opts: Dictionary = {"lag_sim": false}) -> Array:
	var srv := NetENetTransport.new()
	var ho := host_opts.duplicate()
	ho["port"] = enet_port
	assert_eq(srv.host(ho), OK, "host")
	var cli := NetENetTransport.new()
	assert_eq(cli.join({"port": enet_port, "latency_ms": latency, "loss": loss}), OK, "join")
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

## Every setting at zero: the wrapper stays in place but queues nothing, both ways.
func test_passthrough_when_all_zero() -> void:
	var pair := _connect_pair(0.0, 0.0)
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	assert_true(cli.lag_sim != null and not cli.lag_sim.enabled, "wrapped, simulation off")
	cli.peer.set_target_peer(1)
	cli.peer.transfer_channel = 2
	cli.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
	cli.peer.put_packet(PackedByteArray([7]))
	assert_eq(cli.lag_sim.queued(), 0, "outgoing packet went straight to ENet")
	cli.peer.poll()   # one poll: its service sends the packet
	var t0 := Time.get_ticks_msec()
	while srv.peer.get_available_packet_count() == 0 and Time.get_ticks_msec() - t0 < 500:
		_pump([srv.peer], 2)
	assert_eq(srv.peer.get_available_packet_count(), 1, "server got it after a single client poll")
	srv.peer.get_packet()
	srv.peer.set_target_peer(cli.peer.get_unique_id())
	srv.peer.transfer_channel = 2
	srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
	srv.peer.put_packet(PackedByteArray([8]))
	var max_queued := 0
	t0 = Time.get_ticks_msec()
	while cli.peer.get_available_packet_count() == 0 and Time.get_ticks_msec() - t0 < 500:
		_pump([srv.peer, cli.peer], 2)
		max_queued = maxi(max_queued, cli.lag_sim.queued())
	assert_eq(cli.peer.get_available_packet_count(), 1, "client got the reply")
	assert_eq(cli.peer.get_packet(), PackedByteArray([8]), "reply intact")
	assert_eq(max_queued, 0, "incoming packets never queued")
	srv.leave(); cli.leave()
	done()

## Only loss set: a sent packet has no delay to wait for, so it goes to ENet at once (the frame it
## was sent in, not the next poll), unreliable packets are still dropped, and order holds.
func test_loss_only_sends_at_once() -> void:
	var pair := _connect_pair(0.0, 0.0, {"lag_sim": true, "loss": 0.5})
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	assert_true(srv.lag_sim != null and srv.lag_sim.enabled, "host wrapped, simulation on")
	var cid := cli.peer.get_unique_id()
	srv.peer.set_target_peer(cid)
	srv.peer.transfer_channel = 2
	srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
	srv.peer.put_packet(PackedByteArray([1]))
	assert_eq(srv.lag_sim.queued(), 0, "reliable packet went straight to ENet")
	srv.peer.transfer_channel = 1
	srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	for i in 200:
		srv.peer.put_packet(PackedByteArray([2, i]))
	assert_eq(srv.lag_sim.queued(), 0, "unreliable packets went straight to ENet or were dropped")
	# The client reads them without the host polling again.
	var got := 0
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 300:
		_pump([cli.peer], 5)
		while cli.peer.get_available_packet_count() > 0:
			cli.peer.get_packet()
			got += 1
	assert_true(got > 40 and got < 160, "about half of 201 arrived without a host poll (got %d)" % got)
	srv.leave(); cli.leave()
	done()

## The wrapper must not keep itself alive through the inner peer's signal connections.
func test_no_reference_cycle() -> void:
	var p := ENetMultiplayerPeer.new()
	var lag := NetLagSimPeer.new(p)
	var wl: WeakRef = weakref(lag)
	var wp: WeakRef = weakref(p)
	lag = null
	p = null
	assert_true(wl.get_ref() == null, "wrapper freed once nothing references it")
	assert_true(wp.get_ref() == null, "inner peer freed with it")
	# The same after a real connection through a transport, then leave().
	var pair := _connect_pair(30.0, 0.0)
	var wc: WeakRef = weakref((pair[1] as NetENetTransport).lag_sim)
	(pair[0] as NetENetTransport).leave()
	(pair[1] as NetENetTransport).leave()
	pair.clear()
	assert_true(wc.get_ref() == null, "a used wrapper is freed after leave()")
	done()

## Packets queued for a peer that disconnected are dropped, not flushed into "Invalid target peer".
## Two peers dropping in the same poll: the first announcement's handler can send to the second
## without "Unable to send packet" (the second is already marked gone). A client whose host goes
## away keeps its id through the announcement and drops what it had queued for the host.
func test_drops_packets_for_gone_peers() -> void:
	var errs := ErrorCapture.new().install()
	# 1. Host wrapped with 80 ms; five packets queued for the client, then the client closes.
	var pair := _connect_pair(0.0, 0.0, {"lag_sim": true, "latency_ms": 80.0})
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	var cid := cli.peer.get_unique_id()
	var gone: Array[int] = []
	srv.peer.peer_disconnected.connect(func(id: int): gone.append(id))
	for i in 5:
		srv.peer.set_target_peer(cid)
		srv.peer.transfer_channel = 2
		srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
		srv.peer.put_packet(PackedByteArray([i]))
	cli.leave()
	_pump([srv.peer], 300)
	assert_eq(gone, [cid] as Array[int], "host saw the client leave")
	assert_true(srv.lag_sim.stats["dropped_gone"] >= 5, "queued packets dropped (%d)" % srv.lag_sim.stats["dropped_gone"])
	srv.leave()
	# 2. Host wrapper at zero (pass-through), two clients close in the same step.
	srv = NetENetTransport.new()
	assert_eq(srv.host({"port": enet_port}), OK, "host again")
	var a := NetENetTransport.new()
	var b := NetENetTransport.new()
	assert_eq(a.join({"port": enet_port, "lag_sim": false}), OK, "join a")
	assert_eq(b.join({"port": enet_port, "lag_sim": false}), OK, "join b")
	var ids: Array[int] = []
	srv.peer.peer_connected.connect(func(id: int): ids.append(id))
	var sent := [0]
	var srv_peer := srv.peer
	var on_gone := func(id: int):
		for other in ids:
			if other != id:
				srv_peer.set_target_peer(other)
				srv_peer.transfer_channel = 2
				srv_peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
				srv_peer.put_packet(PackedByteArray([99]))
				sent[0] += 1
	srv_peer.peer_disconnected.connect(on_gone)
	var t0 := Time.get_ticks_msec()
	while ids.size() < 2 and Time.get_ticks_msec() - t0 < 4000:
		_pump([srv.peer, a.peer, b.peer], 5)
	assert_eq(ids.size(), 2, "both clients connected")
	_pump([srv.peer, a.peer, b.peer], 50)
	a.leave(); b.leave()
	_pump([srv.peer], 300)
	assert_eq(sent[0], 2, "each disconnect handler tried the other peer")
	srv_peer.peer_disconnected.disconnect(on_gone)   # the lambda holds srv_peer: no cycle left behind
	srv.leave()
	# 3. Client wrapped with 30 ms and packets queued for the host when the host goes away. Its
	#    disconnect is announced after the inner poll closed the connection: the handlers (and
	#    SceneMultiplayer) still get the client's id, and the queue is dropped.
	pair = _connect_pair(30.0, 0.0)
	srv = pair[0]
	cli = pair[1]
	var my_id := cli.peer.get_unique_id()
	var ids_seen: Array[int] = []
	var cli_peer := cli.peer
	var on_host_gone := func(_id: int): ids_seen.append(cli_peer.get_unique_id())
	cli_peer.peer_disconnected.connect(on_host_gone)
	for i in 3:
		cli.peer.set_target_peer(1)
		cli.peer.transfer_channel = 2
		cli.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
		cli.peer.put_packet(PackedByteArray([i]))
	srv.leave()
	_pump([cli.peer], 300)
	cli_peer.peer_disconnected.disconnect(on_host_gone)
	assert_eq(ids_seen, [my_id] as Array[int], "the host's disconnect announced once, with the client's id still known")
	assert_true(cli.lag_sim.stats["dropped_gone"] >= 3, "packets queued for the host dropped (%d)" % cli.lag_sim.stats["dropped_gone"])
	cli.leave()
	errs.uninstall()
	var bad: Array[String] = errs.matching(["Invalid target peer", "Unable to send packet", "isn't currently active"])
	assert_true(bad.is_empty(), "nothing sent to or asked of a closed peer: %s" % str(bad))
	done()

## Frames of 16 ms; the client polls at the start of each, the server at a random point in it (its own
## phase, as another process). The client wraps 40 ms. A real link gives, on average, 40 + 8 ms from
## the server's send to the client reading it (one frame of rounding), and 40 + 16 ms from the client's
## send to the server reading it (the client's next poll, then the server's next poll). Counting the
## delay of an incoming packet from the poll that drained it rounds twice: 56 ms instead of 48.
func test_one_frame_of_rounding_per_direction() -> void:
	const L := 40.0
	const F := 16000
	const FRAMES := 170
	var pair := _connect_pair(L, 0.0)
	var srv: NetENetTransport = pair[0]
	var cli: NetENetTransport = pair[1]
	var cid := cli.peer.get_unique_id()
	var rng := RandomNumberGenerator.new()
	rng.seed = 20260922
	var up_sent := {}
	var down_sent := {}
	var up: Array[float] = []
	var down: Array[float] = []
	var seq := 0
	var t0 := Time.get_ticks_usec() + 5000
	for f in FRAMES:
		var base := t0 + f * F
		var sending := f < FRAMES - 10   # the last frames only drain
		var events := [[base, 0], [base + rng.randi_range(500, F - 500), 1], [base + rng.randi_range(500, F - 500), 2]]
		events.sort_custom(func(x, y): return x[0] < y[0])
		for ev in events:
			_wait_until(ev[0])
			match ev[1]:
				0:   # client frame: poll, read what is due
					cli.peer.poll()
					while cli.peer.get_available_packet_count() > 0:
						var k := cli.peer.get_packet().decode_u32(0)
						if down_sent.has(k):
							down.append((Time.get_ticks_usec() - int(down_sent[k])) / 1000.0)
				1:   # server frame: send (it leaves in this poll's service), poll, read
					if sending:
						seq += 1
						srv.peer.set_target_peer(cid)
						srv.peer.transfer_channel = 2
						srv.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
						srv.peer.put_packet(_u32(seq))
						down_sent[seq] = Time.get_ticks_usec()
					srv.peer.poll()
					while srv.peer.get_available_packet_count() > 0:
						var k := srv.peer.get_packet().decode_u32(0)
						if up_sent.has(k):
							up.append((Time.get_ticks_usec() - int(up_sent[k])) / 1000.0)
				2:   # client game code sends at some point in its frame
					if sending:
						seq += 1
						cli.peer.set_target_peer(1)
						cli.peer.transfer_channel = 2
						cli.peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE
						cli.peer.put_packet(_u32(seq))
						up_sent[seq] = Time.get_ticks_usec()
	var fms := F / 1000.0
	var up_mean := _mean(up)
	var down_mean := _mean(down)
	print("    lag sim %d ms, %d ms frames: server->client mean %.1f ms (real link %.0f), client->server mean %.1f ms (real link %.0f)" % [int(L), int(fms), down_mean, L + fms / 2.0, up_mean, L + fms])
	assert_true(down.size() >= FRAMES - 20 and up.size() >= FRAMES - 20, "packets measured (%d down, %d up)" % [down.size(), up.size()])
	assert_true(down_mean >= L, "server->client never faster than the latency (%.1f)" % down_mean)
	assert_true(down_mean < L + fms * 0.75, "server->client: one frame of rounding, not two (%.1f ms)" % down_mean)
	assert_true(up_mean >= L + fms * 0.25, "client->server plausible (%.1f)" % up_mean)
	assert_true(up_mean < L + fms * 1.5, "client->server: leaves in the due poll's service (%.1f ms)" % up_mean)
	srv.leave(); cli.leave()
	done()

func _wait_until(usec: int) -> void:
	while Time.get_ticks_usec() < usec - 1500:
		OS.delay_usec(1000)
	while Time.get_ticks_usec() < usec:
		pass

func _u32(v: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(4)
	b.encode_u32(0, v)
	return b

func _mean(a: Array[float]) -> float:
	var s := 0.0
	for v in a:
		s += v
	return s / maxf(a.size(), 1)

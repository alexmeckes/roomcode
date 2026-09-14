extends SceneTree
## Server created with 0 declared channels (the create_server bandwidth-bug workaround); client asks
## for 4. Which client->server channels get through?
func _pump(peers: Array, ms: int) -> void:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < ms:
		for p in peers:
			p.poll()
		OS.delay_msec(1)
func _initialize() -> void:
	for server_channels in [0, 4]:
		var srv := ENetMultiplayerPeer.new(); srv.create_server(47321, 4, server_channels)
		var cli := ENetMultiplayerPeer.new(); cli.create_client("127.0.0.1", 47321, 4)
		var t0 := Time.get_ticks_msec()
		while cli.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED and Time.get_ticks_msec() - t0 < 3000:
			_pump([srv, cli], 5)
		_pump([srv, cli], 50)
		for ch in [1, 2, 3]:
			cli.set_target_peer(1); cli.transfer_channel = ch
			cli.transfer_mode = MultiplayerPeer.TRANSFER_MODE_RELIABLE if ch == 2 else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
			var err := cli.put_packet(PackedByteArray([ch]))
			if err != OK: print("  put_packet ch%d err %d" % [ch, err])
		var got := []
		_pump([srv, cli], 300)
		while srv.get_available_packet_count() > 0:
			got.append(srv.get_packet_channel()); srv.get_packet()
		print("server max_channels=%d: client->server channels received: %s" % [server_channels, str(got)])
		srv.close(); cli.close()
	quit()

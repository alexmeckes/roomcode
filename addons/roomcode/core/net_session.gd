class_name NetSession
extends NetSessionSnapshots
## The session: owns the transport, the clock, the registry, the handshake, ping, spawn events and
## the per-tick snapshot exchange. Replication rides on SceneMultiplayer's raw byte channel so
## Godot's own @rpc keeps working alongside.
##
## The class is split into layers, one file each under core/session/, so a change touches one
## concern at a time:
##   NetSessionBase       state, lifecycle, raw channel, peers, identity, kick, named events, ping
##   NetSessionLevels     change_level, the ready barrier, WELCOME, static id signature check
##   NetSessionEntities   registry, spawn / despawn, peer-left cleanup
##   NetSessionSnapshots  the tick: encode, prioritise, send, receive
##   NetSession           (this file) handler registration and find_for
## The public API is documented on the layer that implements it; docs/api.md lists it all.

static func find_for(node: Node) -> NetSession:
	var n := node.get_parent()
	while n:
		if n is NetSession:
			return n
		n = n.get_parent()
	var root := (Engine.get_main_loop() as SceneTree).root
	var auto := root.get_node_or_null("Roomcode")
	return auto as NetSession

func _init() -> void:
	super()
	_register_core_handlers()

func _register_core_handlers() -> void:
	register_handler(NetSchema.Packet.HELLO, _on_hello)
	register_handler(NetSchema.Packet.WELCOME, _on_welcome)
	register_handler(NetSchema.Packet.PING, _on_ping)
	register_handler(NetSchema.Packet.PONG, _on_pong)
	register_handler(NetSchema.Packet.SPAWN, _on_spawn)
	register_handler(NetSchema.Packet.DESPAWN, _on_despawn)
	register_handler(NetSchema.Packet.SNAPSHOT, _on_snapshot)
	register_handler(NetSchema.Packet.LEVEL_CHANGE, _on_level_change)
	register_handler(NetSchema.Packet.LEVEL_READY, _on_level_ready)
	register_handler(NetSchema.Packet.READY, _on_ready_flag)
	register_handler(NetSchema.Packet.PEER_LIST, _on_peer_list)
	register_handler(NetSchema.Packet.KICKED, _on_kicked)
	register_handler(NetSchema.Packet.EVENT, _on_event)

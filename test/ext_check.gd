extends SceneTree
func _initialize() -> void:
	print("WebRTCPeerConnectionExtension: ", ClassDB.class_exists("WebRTCPeerConnectionExtension"))
	print("WebRTCLibPeerConnection: ", ClassDB.class_exists("WebRTCLibPeerConnection"))
	var pc := WebRTCPeerConnection.new()
	print("WebRTCPeerConnection.new() class: ", pc.get_class(), " init: ", pc.initialize({"iceServers": [{"urls": ["stun:stun.cloudflare.com:3478"]}]}))
	print("TwoVoIP classes: AudioEffectOpusChunked=", ClassDB.class_exists("AudioEffectOpusChunked"), " AudioStreamOpusChunked=", ClassDB.class_exists("AudioStreamOpusChunked"))
	print("GodotSteam: Steam singleton=", Engine.has_singleton("Steam"), " SteamMultiplayerPeer=", ClassDB.class_exists("SteamMultiplayerPeer"))
	quit()

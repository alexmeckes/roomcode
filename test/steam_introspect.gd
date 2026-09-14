extends SceneTree
func _sig(m: Dictionary) -> String:
	var args := []
	for a in m["args"]:
		args.append("%s: %s" % [a["name"], type_string(a["type"]) if a["type"] != TYPE_OBJECT else a["class_name"]])
	return "%s(%s)" % [m["name"], ", ".join(args)]
func _initialize() -> void:
	print("== SteamMultiplayerPeer methods ==")
	for m in ClassDB.class_get_method_list("SteamMultiplayerPeer", true):
		print("  ", _sig(m))
	print("== SteamMultiplayerPeer properties ==")
	for p in ClassDB.class_get_property_list("SteamMultiplayerPeer", true):
		print("  ", p["name"], ": ", type_string(p["type"]))
	print("== SteamMultiplayerPeer signals ==")
	for s in ClassDB.class_get_signal_list("SteamMultiplayerPeer", true):
		print("  ", _sig(s))
	print("== Steam singleton: init / callbacks / lobby / friends / networking-utils ==")
	var steam = Engine.get_singleton("Steam")
	var wanted := ["steamInit", "steamInitEx", "run_callbacks", "isSteamRunning", "getSteamID", "getPersonaName", "createLobby", "joinLobby", "leaveLobby", "setLobbyData", "getLobbyData", "setLobbyJoinable", "getNumLobbyMembers", "getLobbyMemberByIndex", "getLobbyOwner", "activateGameOverlayInviteDialog", "inviteUserToLobby", "setRichPresence", "getFriendPersonaName", "initRelayNetworkAccess", "getVoice", "getAvailableVoice", "startVoiceRecording", "stopVoiceRecording", "decompressVoice", "getVoiceOptimalSampleRate"]
	for m in steam.get_method_list():
		if m["name"] in wanted:
			print("  ", _sig(m))
	print("== Steam signals (lobby/invite/voice) ==")
	for s in steam.get_signal_list():
		var n: String = s["name"]
		if "lobby" in n or "join" in n or "invite" in n or "voice" in n or "p2p" in n or "network" in n:
			print("  ", _sig(s))
	print("== Steam init test ==")
	var r = steam.steamInitEx(480, true)
	print("  steamInitEx(480, true) -> ", r)
	print("  isSteamRunning: ", steam.isSteamRunning(), "  steamID: ", steam.getSteamID(), "  name: ", steam.getPersonaName())
	quit()

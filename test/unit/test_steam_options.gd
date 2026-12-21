extends NetTest
## The lobby_type option as the docs and NetOptions spell it. No Steam needed.

const ErrorCapture := preload("res://test/error_capture.gd")

func test_lobby_type_names() -> void:
	var T := NetSteamTransport.LobbyType
	var o := NetOptions.new()
	assert_eq(NetSteamTransport.lobby_type_of(o.to_dict()["lobby_type"]), T.FRIENDS_ONLY, "NetOptions default")
	for name in ["private", "friends", "public", "invisible"]:
		o.lobby_type = name
		assert_eq(NetSteamTransport.lobby_type_of(o.to_dict()["lobby_type"]), NetSteamTransport.LOBBY_TYPES[name], name)
	assert_eq(NetSteamTransport.lobby_type_of("public"), T.PUBLIC)
	assert_eq(NetSteamTransport.lobby_type_of(T.INVISIBLE), T.INVISIBLE, "a LobbyType still works")
	var errs := ErrorCapture.new().install()
	assert_eq(NetSteamTransport.lobby_type_of("freinds"), T.FRIENDS_ONLY, "a typo falls back to friends only")
	errs.uninstall()
	assert_eq(errs.matching(["lobby_type"], true).size(), 1, "and says so")
	assert_eq(o.to_dict()["app_id"], NetSteamTransport.DEV_APP_ID, "NetOptions carry app_id")
	done()

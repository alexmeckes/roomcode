extends SceneTree
func _initialize() -> void:
	var s = Engine.get_singleton("Steam")
	var r = s.steamInitEx(480, true)
	print("init ", r, " loggedOn=", s.loggedOn(), " id=", s.getSteamID())
	quit()

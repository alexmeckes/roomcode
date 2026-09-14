extends SceneTree
func _initialize() -> void:
	var found := []
	for c in ClassDB.get_class_list():
		if "Opus" in c or "VoIP" in c or "Voip" in c or "RNNoise" in c or "Speex" in c:
			found.append(c)
	print("voice-related classes: ", found)
	quit()

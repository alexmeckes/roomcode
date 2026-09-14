extends SceneTree
func _sig(m: Dictionary) -> String:
	var args := []
	for a in m["args"]:
		args.append("%s: %s" % [a["name"], type_string(a["type"]) if a["type"] != TYPE_OBJECT else a["class_name"]])
	var ret := ""
	if m.has("return") and m["return"]["type"] != TYPE_NIL:
		ret = " -> " + (type_string(m["return"]["type"]) if m["return"]["type"] != TYPE_OBJECT else String(m["return"]["class_name"]))
	return "%s(%s)%s" % [m["name"], ", ".join(args), ret]
func _initialize() -> void:
	for c in ["TwovoipOpusEncoder", "AudioStreamOpus", "AudioStreamPlaybackOpus"]:
		print("== ", c, " (parent ", ClassDB.get_parent_class(c), ")")
		for m in ClassDB.class_get_method_list(c, true):
			print("  m ", _sig(m))
		for p in ClassDB.class_get_property_list(c, true):
			print("  p ", p["name"], ": ", type_string(p["type"]))
		for s in ClassDB.class_get_signal_list(c, true):
			print("  s ", _sig(s))
	quit()

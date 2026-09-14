extends SceneTree
## Headless test runner: godot --headless --path . -s test/run_tests.gd [filter]
## Discovers res://test/unit/test_*.gd, instantiates each, runs every test_* method.

var _ran := false

## Tests run on the first frame, not in _initialize, so the tree is active (audio players, nodes).
func _process(_delta: float) -> bool:
	if _ran:
		return true
	_ran = true
	_run_all()
	return true

func _run_all() -> void:
	var filter := ""
	for a in OS.get_cmdline_user_args():
		filter = a
	var dir := DirAccess.open("res://test/unit")
	var total_checks := 0
	var total_fail := 0
	var files: Array[String] = []
	if dir:
		for f in dir.get_files():
			if f.begins_with("test_") and f.ends_with(".gd"):
				files.append(f)
	files.sort()
	for f in files:
		if filter != "" and not f.contains(filter):
			continue
		var script: GDScript = load("res://test/unit/" + f)
		if script == null or not script.can_instantiate():
			print("  FAIL %s: script failed to load (see errors above)" % f)
			total_fail += 1
			continue
		var inst = script.new()
		for m in inst.get_method_list():
			var name: String = m["name"]
			if not name.begins_with("test_"):
				continue
			inst.failures.clear()
			inst.checks = 0
			inst.completed = false
			inst.call(name)
			total_checks += inst.checks
			if not inst.completed:
				inst.failures.append("test did not reach done(): aborted by a script error above, or done() missing")
			if inst.failures.is_empty():
				print("  ok   %s::%s (%d checks)" % [f, name, inst.checks])
			else:
				total_fail += inst.failures.size()
				print("  FAIL %s::%s" % [f, name])
				for fl in inst.failures:
					print("       " + fl)
	print("---- %d checks, %d failures" % [total_checks, total_fail])
	quit(0 if total_fail == 0 else 1)

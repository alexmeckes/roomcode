extends Logger
## Collects engine and script errors while installed, for tests that must stay error-free:
##   var errs = preload("res://test/error_capture.gd").new().install()
##   ...
##   errs.uninstall(); assert errs.matching(["Invalid target peer"]).is_empty()
## Warnings are not collected. _log_error can be called from any thread, hence the mutex.

var _lock := Mutex.new()
var _errors: Array[String] = []
var _from_script: Array[bool] = []   # a GDScript frame was on the stack (roomcode or game code sent it)

## Start collecting (OS.add_logger). Returns self.
func install() -> Logger:
	OS.add_logger(self)
	return self

## Stop collecting.
func uninstall() -> void:
	OS.remove_logger(self)

## Every collected error whose text contains one of `needles` (every error when `needles` is empty).
## `script_only`: only errors raised with GDScript on the stack, not the engine's own calls.
func matching(needles: Array = [], script_only: bool = false) -> Array[String]:
	var out: Array[String] = []
	_lock.lock()
	for i in _errors.size():
		var e := _errors[i]
		if script_only and not _from_script[i]:
			continue
		if needles.is_empty():
			out.append(e)
			continue
		for n in needles:
			if e.contains(String(n)):
				out.append(e)
				break
	_lock.unlock()
	return out

func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	if error_type == Logger.ERROR_TYPE_WARNING:
		return
	var scripted := false
	for bt in script_backtraces:
		if bt.get_frame_count() > 0:
			scripted = true
	_lock.lock()
	_errors.append("%s | %s | %s (%s:%d)" % [rationale, code, function, file, line])
	_from_script.append(scripted)
	_lock.unlock()

func _log_message(_message: String, _error: bool) -> void:
	pass

extends Logger
## Collects engine and script errors while installed, for tests that must stay error-free:
##   var errs = preload("res://test/error_capture.gd").new().install()
##   ...
##   errs.uninstall(); assert errs.matching(["Invalid target peer"]).is_empty()
## Warnings are not collected. _log_error can be called from any thread, hence the mutex.

var _lock := Mutex.new()
var _errors: Array[String] = []

## Start collecting (OS.add_logger). Returns self.
func install() -> Logger:
	OS.add_logger(self)
	return self

## Stop collecting.
func uninstall() -> void:
	OS.remove_logger(self)

## Every collected error whose text contains one of `needles` (every error when `needles` is empty).
func matching(needles: Array = []) -> Array[String]:
	var out: Array[String] = []
	_lock.lock()
	for e in _errors:
		if needles.is_empty():
			out.append(e)
			continue
		for n in needles:
			if e.contains(String(n)):
				out.append(e)
				break
	_lock.unlock()
	return out

func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
	if error_type == Logger.ERROR_TYPE_WARNING:
		return
	_lock.lock()
	_errors.append("%s | %s | %s (%s:%d)" % [rationale, code, function, file, line])
	_lock.unlock()

func _log_message(_message: String, _error: bool) -> void:
	pass

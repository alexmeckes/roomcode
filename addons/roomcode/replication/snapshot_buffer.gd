class_name NetSnapshotBuffer
extends RefCounted
## Ring of timestamped rigid states for one entity. Sample at a render tick (float) to interpolate
## between the two neighbouring snapshots, or extrapolate a little past the newest one.

const MAX_ENTRIES := 32
const MAX_EXTRAPOLATE_TICKS := 2.0

var _ticks := PackedFloat64Array()
var _pos := PackedVector3Array()
var _rot: Array[Quaternion] = []
var _lin := PackedVector3Array()
var _ang := PackedVector3Array()
var _latest_arrival_usec := 0
var _stream_tick := -1.0
var tick_dt := 1.0 / 30.0   ## set by the owning entity from the session clock

## Forget every sample (teleports, authority changes).
func clear() -> void:
	_ticks.clear(); _pos.clear(); _rot.clear(); _lin.clear(); _ang.clear()

## Samples held.
func size() -> int:
	return _ticks.size()

## Tick of the newest sample, or -1.
func latest_tick() -> float:
	return _ticks[-1] if _ticks.size() > 0 else -1.0

## Newest sample as {pos, rot, vel, ang} or {}.
func latest() -> Dictionary:
	if _ticks.is_empty():
		return {}
	var i := _ticks.size() - 1
	return {"tick": _ticks[i], "pos": _pos[i], "rot": _rot[i], "lin": _lin[i], "ang": _ang[i]}

## Inserts in tick order; drops anything older than the oldest kept entry, and duplicates unless
## `replace` (then the sample already held at `tick` is overwritten: a guess meeting the real one).
func push(tick: float, pos: Vector3, rot: Quaternion, lin: Vector3 = Vector3.ZERO, ang: Vector3 = Vector3.ZERO, replace: bool = false) -> void:
	var n := _ticks.size()
	if n > 0 and tick <= _ticks[n - 1]:
		# Out of order: insert in place unless it's a duplicate or too old.
		if tick < _ticks[0]:
			return
		for i in range(n - 1, -1, -1):
			if _ticks[i] == tick:
				if replace:
					_pos[i] = pos; _rot[i] = rot; _lin[i] = lin; _ang[i] = ang
				return
			if _ticks[i] < tick:
				_ticks.insert(i + 1, tick); _pos.insert(i + 1, pos); _rot.insert(i + 1, rot)
				_lin.insert(i + 1, lin); _ang.insert(i + 1, ang)
				break
	else:
		_ticks.append(tick); _pos.append(pos); _rot.append(rot); _lin.append(lin); _ang.append(ang)
		_note_arrival(tick)
	while _ticks.size() > MAX_ENTRIES:
		_ticks.remove_at(0); _pos.remove_at(0); _rot.remove_at(0); _lin.remove_at(0); _ang.remove_at(0)

## Arrival clock: estimates the sender's current tick from when its newest snapshot arrived,
## so render time does not depend on RTT estimates. Snaps when a newer packet disagrees by
## more than a tick, nudges otherwise.
func _note_arrival(tick: float) -> void:
	var now := Time.get_ticks_usec()
	if _stream_tick < 0.0 or _latest_arrival_usec == 0:
		_stream_tick = tick
	else:
		var elapsed_ticks := float(now - _latest_arrival_usec) / 1000000.0 / tick_dt
		var predicted := _stream_tick + elapsed_ticks
		_stream_tick = tick if absf(predicted - tick) > 1.0 else lerpf(predicted, tick, 0.1)
	_latest_arrival_usec = now

## The sender's estimated current tick, advanced locally since the last arrival.
func stream_tick() -> float:
	if _stream_tick < 0.0:
		return -1.0
	var elapsed := float(Time.get_ticks_usec() - _latest_arrival_usec) / 1000000.0
	return _stream_tick + elapsed / tick_dt

## Returns {pos, rot, lin, ang, mode} where mode is "interp", "extrap", "hold" or "" when empty.
func sample(render_tick: float, tick_dt: float) -> Dictionary:
	var n := _ticks.size()
	if n == 0:
		return {}
	if render_tick <= _ticks[0]:
		return {"pos": _pos[0], "rot": _rot[0], "lin": _lin[0], "ang": _ang[0], "mode": "hold"}
	if render_tick >= _ticks[n - 1]:
		var i := n - 1
		var ahead := minf(render_tick - _ticks[i], MAX_EXTRAPOLATE_TICKS)
		var dt := ahead * tick_dt
		return {"pos": _pos[i] + _lin[i] * dt, "rot": _rot[i], "lin": _lin[i], "ang": _ang[i],
			"mode": "extrap" if ahead > 0.0 else "hold"}
	# Find the bracket. Buffers are short, so a linear scan from the end is fine.
	var hi := n - 1
	while hi > 0 and _ticks[hi - 1] > render_tick:
		hi -= 1
	var lo := hi - 1
	var span := _ticks[hi] - _ticks[lo]
	var t := 0.0 if span <= 0.0 else (render_tick - _ticks[lo]) / span
	return {
		"pos": _pos[lo].lerp(_pos[hi], t),
		"rot": _rot[lo].slerp(_rot[hi], t),
		"lin": _lin[lo].lerp(_lin[hi], t),
		"ang": _ang[lo].lerp(_ang[hi], t),
		"mode": "interp",
	}

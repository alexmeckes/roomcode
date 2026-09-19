class_name NetTime
extends Node
## Fixed-rate network tick, decoupled from physics. The host is the reference clock; clients
## align to it from PONG replies (snap when far, time-dilate when close).

signal ticked(tick: int)

var tick_rate: int = NetSchema.tick_rate()
var tick_dt := 1.0 / 30.0
var tick := 0
var rtt_ms := 0.0
var is_authority := true
var _acc := 0.0
var _speed := 1.0

func _ready() -> void:
	tick_dt = 1.0 / float(tick_rate)
	process_priority = -100

func _process(delta: float) -> void:
	_acc += delta * _speed
	# Never run more than a few ticks in one frame (hitches, debugger pauses).
	var guard := 0
	while _acc >= tick_dt and guard < 4:
		_acc -= tick_dt
		tick += 1
		guard += 1
		ticked.emit(tick)
	if guard == 4:
		_acc = 0.0

## Current tick with the fractional part since it started (for smooth interpolation).
func tick_float() -> float:
	return float(tick) + _acc / tick_dt

## Milliseconds expressed in ticks at the configured tick rate.
func ms_to_ticks(ms: float) -> float:
	return ms / 1000.0 / tick_dt

## Client side: align to the host clock given the host's tick at the time it answered our ping.
func adopt(host_tick_at_pong: float, rtt: float) -> void:
	rtt_ms = lerpf(rtt_ms, rtt, 0.3) if rtt_ms > 0.0 else rtt
	var target := host_tick_at_pong + ms_to_ticks(rtt * 0.5)
	var diff := target - tick_float()
	if absf(diff) > 3.0:
		tick = int(floor(target))
		_acc = (target - float(tick)) * tick_dt
		_speed = 1.0
	else:
		_speed = clampf(1.0 + diff * 0.05, 0.95, 1.05)

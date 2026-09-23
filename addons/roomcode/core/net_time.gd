class_name NetTime
extends Node
## Fixed-rate network tick. The host is the reference clock; clients align to it from PONG
## replies (snap when far, time-dilate when close).
## By default the tick runs on its own clock in _process, decoupled from physics, so a tick can land
## anywhere between two physics steps (a snapshot then carries state 0 to one step old, the phase
## fixed for a run, and a frame can carry two ticks and one step or the reverse: judder).
## With the project setting roomcode/tick_in_physics on and tick_rate equal to
## Engine.physics_ticks_per_second, it ticks once per physics step instead, first thing in
## _physics_process (process_physics_priority -100): every network tick carries exactly one physics
## step and reads the state right after it. On the host that is exact. A client cannot stretch a
## physics step to time-dilate, so the dilation accumulates as a fraction of a tick, and when that
## reaches a whole tick the client emits two ticks in one step (it was behind) or none (it was
## ahead). At the 5% dilation cap that is one added or skipped tick per 20 steps at most; a client
## in step with the host adds or skips none. With the rates unequal the setting is ignored (warning).

signal ticked(tick: int)

var tick_rate: int = NetSchema.tick_rate()
var tick_dt := 1.0 / 30.0
var tick := 0
var rtt_ms := 0.0
var is_authority := true
## Tick from _physics_process (see the class doc). Read from roomcode/tick_in_physics at creation.
var tick_in_physics: bool = NetSchema.tick_in_physics()
var _acc := 0.0
var _speed := 1.0
var _phase := 0.0     # physics mode: dilation not yet turned into a whole tick, in ticks
var _warned := false

func _ready() -> void:
	tick_dt = 1.0 / float(tick_rate)
	process_priority = -100
	process_physics_priority = -100

## True while ticks come from physics steps: tick_in_physics is on and tick_rate equals
## Engine.physics_ticks_per_second.
func in_physics_mode() -> bool:
	if not tick_in_physics:
		return false
	if Engine.physics_ticks_per_second == tick_rate:
		return true
	if not _warned:
		_warned = true
		push_warning("roomcode: roomcode/tick_in_physics needs tick_rate (%d) equal to the physics tick rate (%d); ticking on its own clock instead" % [tick_rate, Engine.physics_ticks_per_second])
	return false

func _process(delta: float) -> void:
	if in_physics_mode():
		return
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

func _physics_process(_delta: float) -> void:
	if not in_physics_mode():
		return
	var n := 1
	if not is_authority:
		# Dilation: whole ticks of drift become one added or skipped tick in this step.
		_phase += _speed - 1.0
		if _phase >= 1.0:
			_phase -= 1.0
			n = 2
		elif _phase <= -1.0:
			_phase += 1.0
			n = 0
	for i in n:
		tick += 1
		ticked.emit(tick)

## Current tick with the fractional part since it started (for smooth interpolation). In physics
## mode: the tick plus the fraction of the physics step elapsed (0 inside a physics frame) plus the
## client's pending dilation, so it can differ from `tick` by up to a tick either way.
func tick_float() -> float:
	if in_physics_mode():
		return float(tick) + _step_fraction() + _phase
	return float(tick) + _acc / tick_dt

## Forget the client-side alignment (dilation, pending phase, RTT estimate): a new session starts.
func reset_alignment() -> void:
	_speed = 1.0
	_phase = 0.0
	rtt_ms = 0.0

## Milliseconds expressed in ticks at the configured tick rate.
func ms_to_ticks(ms: float) -> float:
	return ms / 1000.0 / tick_dt

## Client side: align to the host clock given the host's tick at the time it answered our ping.
func adopt(host_tick_at_pong: float, rtt: float) -> void:
	rtt_ms = lerpf(rtt_ms, rtt, 0.3) if rtt_ms > 0.0 else rtt
	var target := host_tick_at_pong + ms_to_ticks(rtt * 0.5)
	var diff := target - tick_float()
	if absf(diff) > 3.0:
		if in_physics_mode():
			var base := target - _step_fraction()
			tick = int(floor(base))
			_phase = base - float(tick)
		else:
			tick = int(floor(target))
			_acc = (target - float(tick)) * tick_dt
		_speed = 1.0
	else:
		_speed = clampf(1.0 + diff * 0.05, 0.95, 1.05)

func _step_fraction() -> float:
	return 0.0 if Engine.is_in_physics_frame() else Engine.get_physics_interpolation_fraction()

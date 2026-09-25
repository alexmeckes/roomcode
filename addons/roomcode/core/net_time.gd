class_name NetTime
extends Node
## Fixed-rate network tick. The host is the reference clock; clients align to it from PONG
## replies (snap when far, time-dilate when close). Each tick emits `ticked`, from which the session
## writes and sends that tick's snapshot. Two modes (project setting roomcode/tick_mode):
## "free" (the default): the tick runs on its own clock in _process, decoupled from physics. On the
## host a tick lands 0 to one physics step after the step whose state it sends, the phase fixed for a
## run, and a frame can carry two ticks and one step or the reverse (judder).
## "after_physics": the physics tick rate must be a whole multiple of tick_rate (equal, or 2x, ...).
## Every tick then carries the physics step that completes it and goes out as soon as that step's
## results can be read: first thing in the render frame's _process (priority -100) after the step,
## or, when the frame runs another physics step first, at the start of that step (SceneTree
## physics_frame, before any _physics_process), where the engine has just copied the results into
## the nodes. No tick waits for a later step, none repeats a step, and every snapshot carries exactly
## the steps since the last. NetProp reads a live body from the physics server (NetEntity.rigid_state),
## which already holds the step's result in _process. A client cannot stretch a physics step to
## time-dilate, so its dilation accumulates as a fraction of a tick and becomes one added tick (two
## at once, when behind) or one skipped tick (none, when ahead): at most one per 20 ticks at the 5%
## cap, none once aligned. With the physics rate not a multiple of tick_rate the mode falls back to
## "free" with a warning. The older setting roomcode/tick_in_physics = true selects "after_physics"
## (deprecated; it used to tick at the start of the next physics frame, a step late).

signal ticked(tick: int)   ## a network tick; the session sends its snapshot from here, handlers connected later run after it

const FREE := "free"                    ## roomcode/tick_mode: the tick runs on its own clock
const AFTER_PHYSICS := "after_physics"  ## roomcode/tick_mode: each tick right after its physics step

## Network ticks per second (roomcode/tick_rate at creation). Every peer must use the same.
var tick_rate: int = NetSchema.tick_rate()
## Seconds per tick: 1 / tick_rate, set in _ready (set both when changing the rate later).
var tick_dt := 1.0 / 30.0
## The latest tick emitted.
var tick := 0
## Client: the smoothed round trip to the host, from pongs (ms).
var rtt_ms := 0.0
## True on the host, whose clock is the reference; clients align theirs to it (adopt).
var is_authority := true
## FREE or AFTER_PHYSICS (see the class doc). Read from roomcode/tick_mode at creation; set it before
## the session starts.
var tick_mode: String = NetSchema.tick_mode()
## Deprecated alias: true is tick_mode AFTER_PHYSICS, false FREE.
var tick_in_physics: bool:
	get:
		return tick_mode == AFTER_PHYSICS
	set(value):
		tick_mode = AFTER_PHYSICS if value else FREE
var _acc := 0.0        # free: time toward the next tick (seconds)
var _speed := 1.0      # client: time dilation
var _phase := 0.0      # after_physics: dilation not yet a whole tick, in ticks
var _steps := 0        # after_physics: physics steps into the current tick
var _pending := 0      # after_physics: ticks whose step has run, not emitted yet
var _tick_frame := -1  # after_physics: the physics frame whose step completed the latest tick
var _warned := false

func _ready() -> void:
	tick_dt = 1.0 / float(tick_rate)
	process_priority = -100

func _enter_tree() -> void:
	if not get_tree().physics_frame.is_connected(_on_physics_frame):
		get_tree().physics_frame.connect(_on_physics_frame)

func _exit_tree() -> void:
	if get_tree().physics_frame.is_connected(_on_physics_frame):
		get_tree().physics_frame.disconnect(_on_physics_frame)

## Physics steps per network tick: Engine.physics_ticks_per_second / tick_rate when that is a whole
## number, else 0.
func steps_per_tick() -> int:
	var p := Engine.physics_ticks_per_second
	if tick_rate <= 0 or p < tick_rate or p % tick_rate != 0:
		return 0
	return p / tick_rate

## True while ticks follow physics steps: tick_mode is AFTER_PHYSICS and the physics rate is a whole
## multiple of tick_rate (otherwise the clock runs free, with a warning once).
func is_after_physics() -> bool:
	if tick_mode != AFTER_PHYSICS:
		return false
	if steps_per_tick() > 0:
		return true
	if not _warned:
		_warned = true
		push_warning("roomcode: roomcode/tick_mode \"after_physics\" needs the physics tick rate (%d) to be a whole multiple of tick_rate (%d); ticking on its own clock instead" % [Engine.physics_ticks_per_second, tick_rate])
	return false

## Deprecated name of is_after_physics().
func in_physics_mode() -> bool:
	return is_after_physics()

func _process(delta: float) -> void:
	if is_after_physics():
		_emit_pending()   # the step that just ran: its results are in the physics server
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

## Start of every physics step, before any _physics_process: the previous step's results were just
## copied into the nodes, so a tick it completed goes out now; then this step is counted.
func _on_physics_frame() -> void:
	if not is_after_physics():
		_pending = 0
		_steps = 0
		_tick_frame = -1
		return
	_emit_pending()
	_steps += 1
	if _steps < steps_per_tick():
		return
	_steps = 0
	_tick_frame = Engine.get_physics_frames()
	var n := 1
	if not is_authority:
		# Dilation: a whole tick of drift becomes one added or skipped tick.
		_phase += _speed - 1.0
		if _phase >= 1.0:
			_phase -= 1.0
			n = 2
		elif _phase <= -1.0:
			_phase += 1.0
			n = 0
	_pending += n

func _emit_pending() -> void:
	while _pending > 0:
		_pending -= 1
		tick += 1
		ticked.emit(tick)

## Current tick with the fractional part since it started (for smooth interpolation). After physics:
## the tick the latest completed step belongs to (counted from the start of that step, before it is
## emitted), plus the steps since, plus the fraction of the current one (0 inside a physics frame),
## plus the client's pending dilation; it can differ from `tick` by up to a tick either way.
func tick_float() -> float:
	if is_after_physics():
		var since := 0.0
		if _tick_frame >= 0:
			since = float(Engine.get_physics_frames() - _tick_frame)
			if not Engine.is_in_physics_frame():
				since += Engine.get_physics_interpolation_fraction()
		return float(tick + _pending) + since / float(steps_per_tick()) + _phase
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
		if is_after_physics():
			# Keep the step phase: move the whole ticks, carry the rest as pending dilation.
			var base := target - (tick_float() - float(tick) - _phase)
			tick = int(floor(base))
			_phase = base - float(tick)
		else:
			tick = int(floor(target))
			_acc = (target - float(tick)) * tick_dt
		_speed = 1.0
	else:
		_speed = clampf(1.0 + diff * 0.05, 0.95, 1.05)

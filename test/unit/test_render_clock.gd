extends NetTest
## NetRenderClock with made-up arrivals. Time is in ticks (tick 60): the sender emits tick k at time
## k, it arrives at k + latency + jitter, the receiver notes arrivals at its next frame (144 fps) and
## draws once per frame. A frame is an underrun when the render tick is past the newest tick arrived.

const RATE := 60
const FRAME := 60.0 / 144.0   # ticks per drawn frame

var _sims := {}   # clock instance id -> the stream in flight

## Runs `c` from `t0` to `t1` (ticks). `late(k)` gives tick k's delay beyond `latency` (ticks), or a
## negative number for a lost packet; `sent(k)` is when tick k leaves (default k). Returns stats over
## [measure_from, t1]: frames, underruns (render past the newest arrived), backwards steps, the
## largest per-frame advance, the mean age (now - render tick) and the delay at the end.
## Consecutive calls on one clock continue the same stream (packets in flight stay in flight).
func _run(c: NetRenderClock, t0: float, t1: float, latency: float, late: Callable, measure_from: float = -1.0, sent: Callable = Callable()) -> Dictionary:
	var id := c.get_instance_id()
	if not _sims.has(id):
		_sims[id] = {"k": int(ceilf(t0)), "arrivals": [], "newest": -1, "last_rt": -INF}
	var sim: Dictionary = _sims[id]
	var arrivals: Array = sim["arrivals"]   # [time, tick], sorted
	var k: int = sim["k"]
	var delays := PackedFloat64Array()
	var st := {"frames": 0, "under": 0, "back": 0, "max_step": 0.0, "age_sum": 0.0}
	var newest: int = sim["newest"]
	var last_rt: float = sim["last_rt"]
	var now := t0
	while now < t1:
		# Queue what is sent up to now plus the longest delay we use.
		while float(k) <= now + 1.0:
			var d: float = late.call(k)
			if d >= 0.0:
				var at: float = (float(sent.call(k)) if sent.is_valid() else float(k)) + latency + d
				arrivals.append([at, k])
			k += 1
		arrivals.sort_custom(func(a, b): return a[0] < b[0])
		while not arrivals.is_empty() and float(arrivals[0][0]) <= now:
			var a: Array = arrivals.pop_front()
			c.note(int(a[1]), now)
			newest = maxi(newest, int(a[1]))
		var rt := c.render_tick(now)
		if rt >= 0.0 and now >= measure_from:
			st["frames"] += 1
			if rt > float(newest):
				st["under"] += 1
			if rt < last_rt - 1e-9:
				st["back"] += 1
			if last_rt > -INF:
				st["max_step"] = maxf(st["max_step"], rt - last_rt)
			st["age_sum"] += now - rt
			delays.append(c.delay)
		if rt >= 0.0:
			last_rt = rt
		now += FRAME
	sim["k"] = k
	sim["newest"] = newest
	sim["last_rt"] = last_rt
	st["delays"] = delays
	st["age"] = st["age_sum"] / maxf(st["frames"], 1)
	st["under_pct"] = 100.0 * st["under"] / maxf(st["frames"], 1)
	return st

func _uniform(rng: RandomNumberGenerator, j: float) -> Callable:
	return func(_k: int) -> float: return rng.randf_range(0.0, 2.0 * j)

func _range(a: PackedFloat64Array) -> float:
	if a.is_empty():
		return INF
	var lo := INF
	var hi := -INF
	for v in a:
		lo = minf(lo, v)
		hi = maxf(hi, v)
	return hi - lo

## A quiet link: the delay falls from the fixed 3 ticks to about the floor and stays there, with
## no underruns, and the render tick runs forward at the stream's rate.
func test_quiet_link_settles_near_the_floor() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var st := _run(c, 0.0, 20.0 * RATE, 2.4, func(_k: int) -> float: return 0.0, 10.0 * RATE)
	assert_true(c.delay >= NetRenderClock.FLOOR and c.delay < 1.8, "delay settles near the floor (%.2f)" % c.delay)
	assert_true(st["under_pct"] < 0.5, "no underruns on a quiet link (%.2f%%)" % st["under_pct"])
	assert_eq(st["back"], 0, "never backwards")
	assert_true(st["max_step"] < FRAME * 1.1, "advances at most a few percent faster than time (%.3f per %.3f)" % [st["max_step"], FRAME])
	assert_almost(st["age"], 2.4 + c.delay, 0.6, "drawn age = latency + delay")
	done()

## +-15 ms of jitter at tick 60 (up to 1.8 ticks late): the delay covers it, underruns stay rare, and
## it does not wander once settled.
func test_jitter_is_covered() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var c := NetRenderClock.new(RATE, 3.0)
	var st := _run(c, 0.0, 30.0 * RATE, 1.5, _uniform(rng, 0.9), 12.0 * RATE)
	assert_true(c.delay > 2.5 and c.delay < 4.2, "delay covers the jitter (%.2f ticks, lateness %.2f)" % [c.delay, c.lateness])
	assert_true(st["under_pct"] < 2.0, "underruns under 2%% (%.2f%%)" % st["under_pct"])
	assert_eq(st["back"], 0, "never backwards")
	assert_true(_range(st["delays"]) < 0.35, "the delay holds still once settled (range %.2f ticks)" % _range(st["delays"]))
	done()

## +-30 ms of jitter at tick 60 (up to 3.6 ticks late): packets overtake each other, so a frame
## rarely finds nothing at or past its tick even when the next snapshot is late. The delay builds on
## how old the newest snapshot gets (staleness), below 1 tick + the 98th percentile of the lateness,
## and underruns stay rare.
func test_reordering_jitter_covers_staleness() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var c := NetRenderClock.new(RATE, 3.0)
	var st := _run(c, 0.0, 40.0 * RATE, 0.6, _uniform(rng, 1.8), 15.0 * RATE)
	assert_true(c.staleness < 1.0 + c.lateness - 0.2, "staleness under 1 + lateness (%.2f, %.2f)" % [c.staleness, 1.0 + c.lateness])
	assert_almost(c.need, c.staleness, 0.0001, "the delay builds on the staleness")
	assert_true(c.delay < 1.0 + c.lateness + NetRenderClock.MARGIN - 0.2, "delay under the lateness cover (%.2f)" % c.delay)
	assert_true(st["under_pct"] < 1.0, "underruns under 1%% (%.2f%%)" % st["under_pct"])
	assert_eq(st["back"], 0, "never backwards")
	done()

## Late packets whose successors arrive in time do not starve the render; 2% loss is not an underrun
## either unless the newest is lost.
func test_loss_is_mostly_covered() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	var c := NetRenderClock.new(RATE, 3.0)
	var lossy := func(_k: int) -> float: return -1.0 if rng.randf() < 0.02 else rng.randf_range(0.0, 1.8)
	var st := _run(c, 0.0, 30.0 * RATE, 1.5, lossy, 12.0 * RATE)
	assert_true(st["under_pct"] < 2.0, "underruns under 2%% with 2%% loss (%.2f%%)" % st["under_pct"])
	assert_eq(st["back"], 0, "never backwards")
	done()

## Stalls the percentile does not cover (every 4 s, four ticks held back up to four ticks: 1.7% of
## the packets): underrun feedback raises the bias until they are rare, and the delay settles instead
## of cycling. Once the stalls stop, the bias decays again.
func test_underrun_feedback_settles() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var stalls := func(k: int) -> float: return 4.0 - float(k % 240) if k % 240 < 4 else 0.0
	_run(c, 0.0, 60.0 * RATE, 2.4, stalls)
	assert_true(c.bias >= 0.5, "feedback raised the bias for the stalls (%.2f)" % c.bias)
	# Then 90 s more of the same: the bias may still step (the hold doubles each time underruns come
	# back after a decay), but the delay stays within a small band.
	var biases: Array[float] = []
	var st := {}
	for i in 9:
		st = _run(c, (60.0 + i * 10.0) * RATE, (70.0 + i * 10.0) * RATE, 2.4, stalls, (60.0 + i * 10.0) * RATE)
		biases.append(c.bias)
		assert_true(st["under_pct"] < 1.5, "stall underruns kept rare (%.2f%% at %d s)" % [st["under_pct"], 70 + i * 10])
	var lo := INF
	var hi := -INF
	for b in biases:
		lo = minf(lo, b)
		hi = maxf(hi, b)
	assert_true(hi - lo <= 0.3, "the bias settles instead of cycling (%.2f .. %.2f over 90 s)" % [lo, hi])
	var raised := c.bias
	_run(c, 150.0 * RATE, 360.0 * RATE, 2.4, func(_k: int) -> float: return 0.0)
	assert_true(c.bias < raised - 0.2, "decays once the stalls stop (%.2f -> %.2f)" % [raised, c.bias])
	done()

## One burst the percentile does not cover (four ticks held back 12 ticks: the stream has a hole
## until the next on-time tick) raises the bias once; it holds for HOLD_S, then decays.
func test_bias_holds_then_decays() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var quiet := func(_k: int) -> float: return 0.0
	_run(c, 0.0, 10.0 * RATE, 2.4, quiet)
	assert_almost(c.bias, 0.0, 0.001, "no bias on a quiet link")
	var stall := func(k: int) -> float: return 12.0 if k >= 600 and k < 604 else 0.0
	_run(c, 10.0 * RATE, 13.0 * RATE, 2.4, stall)
	var raised := c.bias
	assert_true(raised > 0.0, "the stall raised the bias (%.2f)" % raised)
	_run(c, 13.0 * RATE, 13.0 * RATE + NetRenderClock.HOLD_S * RATE * 0.7, 2.4, quiet)
	assert_almost(c.bias, raised, 0.001, "held after the stall")
	_run(c, 13.0 * RATE + NetRenderClock.HOLD_S * RATE * 0.7, 40.0 * RATE, 2.4, quiet)
	assert_true(c.bias < raised, "then decays (%.2f -> %.2f)" % [raised, c.bias])
	# Underruns come back after that decay: the next hold is twice as long.
	var again := func(k: int) -> float: return 12.0 if k >= 2400 and k < 2404 else 0.0
	_run(c, 40.0 * RATE, 43.0 * RATE, 2.4, again)
	var raised2 := c.bias
	assert_true(raised2 > raised - 0.05, "raised again (%.2f)" % raised2)
	_run(c, 43.0 * RATE, 43.0 * RATE + NetRenderClock.HOLD_S * RATE * 1.6, 2.4, quiet)
	assert_almost(c.bias, raised2, 0.001, "held for twice as long the second time")
	done()

## A pause (nothing moves on the host, no snapshots) is not an underrun and raises nothing.
func test_pause_is_not_an_underrun() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var paused := func(k: int) -> float: return -1.0 if (k > 300 and k < 600) or (k > 900 and k < 1200) else 0.0
	_run(c, 0.0, 30.0 * RATE, 2.4, paused)
	assert_true(c.underrun_rate() < 0.005, "pauses not counted (%.3f)" % c.underrun_rate())
	assert_almost(c.bias, 0.0, 0.001, "no bias from pauses")
	done()

## The sender's timeline moves 10 ticks later (a hitch it could not tick through): the anchor
## follows at once, so the render holds for the lost ticks instead of extrapolating for seconds, and
## never steps back.
func test_moved_timeline_reanchors() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var sent := func(k: int) -> float: return float(k) if k < 600 else float(k) + 10.0
	var st := _run(c, 0.0, 20.0 * RATE, 2.4, func(_k: int) -> float: return 0.0, 612.0, sent)
	assert_eq(st["back"], 0, "never backwards")
	assert_true(st["under"] < 1.5 * RATE / FRAME, "under 1.5 s of underruns after the shift, not seconds (%d frames)" % st["under"])
	assert_almost(st["age"], 2.4 + 10.0 + c.delay, 3.0, "then drawn from the new timeline")
	done()

## Fixed mode: the arrival clock minus the fixed delay, as NetSnapshotBuffer's stream_tick() does.
func test_fixed_mode() -> void:
	var c := NetRenderClock.new(RATE, 3.0, false)
	for k in 50:
		c.note(k, float(k) + 2.0)
	assert_eq(c.newest_tick(), 49)
	assert_almost(c.render_tick(51.5), c.stream_tick(51.5) - 3.0, 0.0001, "render = arrival clock - fixed delay")
	assert_almost(c.stream_tick(51.5), 49.5, 0.3, "arrival clock at the newest tick plus the time since")
	assert_almost(c.delay, 3.0, 0.0, "delay is the fixed one")
	done()

## roomcode/interpolation unset is "adaptive": a new session draws every entity from a peer at that
## peer's NetRenderClock, which starts at roomcode/interpolation_delay_ticks (never below FLOOR).
## "fixed" still selects the old path: each entity draws its own buffer's arrival clock minus
## interpolation_delay_ticks, and render_delay() is that constant. The clock here has newer ticks
## (100) than the entity's buffer (10), so the two paths land ~90 ticks apart.
func test_default_is_adaptive_and_fixed_opts_out() -> void:
	var key := "roomcode/interpolation"
	var saved: Variant = ProjectSettings.get_setting(key) if ProjectSettings.has_setting(key) else null
	var d := float(NetSchema.interpolation_delay_ticks())
	ProjectSettings.set_setting(key, null)   # erase: the addon's own default
	assert_eq(NetSchema.interpolation(), NetRenderClock.ADAPTIVE, "unset: adaptive")
	var a := NetSession.new()
	assert_eq(a.interpolation, NetRenderClock.ADAPTIVE, "a new session is adaptive")
	var e := NetEntity.new()
	e.buffer.push(10.0, Vector3.ZERO, Quaternion.IDENTITY)
	e.session = a
	assert_almost(e.render_tick(), 10.0 - d, 0.5, "adaptive, no snapshot at the clock yet: the buffer's arrival clock - delay")
	var ac := a._render_clock_for(1)
	assert_true(ac.adaptive, "the session's clock runs adaptive")
	assert_almost(ac.delay, maxf(d, NetRenderClock.FLOOR), 0.0, "and starts at interpolation_delay_ticks")
	ac.note(100, a._now_in_ticks())
	assert_almost(e.render_tick(), 100.0 - ac.delay, 0.5, "adaptive: drawn at the session's render tick")
	assert_almost(e.render_tick(), a.render_tick(1), 0.0, "the same tick the session hands every entity this frame")
	assert_almost(a.render_delay(1), ac.delay, 0.0, "render_delay is the clock's")

	ProjectSettings.set_setting(key, NetRenderClock.FIXED)
	assert_eq(NetSchema.interpolation(), NetRenderClock.FIXED, "\"fixed\" opts out")
	var f := NetSession.new()
	assert_eq(f.interpolation, NetRenderClock.FIXED, "a session made then is fixed")
	var fc := f._render_clock_for(1)
	assert_true(not fc.adaptive, "its clock runs fixed")
	fc.note(100, f._now_in_ticks())
	e.session = f
	assert_almost(e.render_tick(), e.buffer.stream_tick() - d, 0.05, "fixed: the buffer's own arrival clock - interpolation_delay_ticks")
	assert_almost(e.render_tick(), 10.0 - d, 0.5, "not the session's clock")
	assert_almost(f.render_delay(1), d, 0.0, "render_delay is interpolation_delay_ticks")

	ProjectSettings.set_setting(key, saved)
	e.free(); a.free(); f.free()
	done()

## The pure helpers.
func test_percentile_and_moved() -> void:
	var offs := PackedFloat64Array()
	for k in 100:
		offs.append(-2.0 - float(k % 10) * 0.1)   # lateness 0 .. 0.9
	assert_almost(NetRenderClock.late_percentile(offs, -2.0, 98.0), 0.9, 0.001, "98th percentile of the lateness")
	assert_true(not NetRenderClock.moved(offs, 30, 0.5), "a steady stream has not moved")
	for k in 30:
		offs.append(-12.0)
	assert_true(NetRenderClock.moved(offs, 30, 0.5), "30 arrivals 10 ticks late: moved")
	done()

## stale_quantile: the time share each stretch of one newest tick spends older than the delay.
func test_stale_quantile() -> void:
	var from := PackedFloat64Array()
	var to := PackedFloat64Array()
	assert_eq(NetRenderClock.stale_quantile(from, to, 0.0, 0.01), INF, "no stretches: INF")
	for i in 10:
		from.append(-1.0)   # each newest arrived 1 tick behind the fastest path
		to.append(-2.0)     # and was the newest for 1 tick: its age went 1 -> 2
	assert_almost(NetRenderClock.stale_quantile(from, to, 0.0, 0.1), 1.9, 0.0001, "10% of the time older than 1.9 ticks")
	to[3] = -4.0   # one held 3 ticks (the next one lost): 12 ticks in all, 1.2 of them past 2.8
	assert_almost(NetRenderClock.stale_quantile(from, to, 0.0, 0.1), 2.8, 0.0001, "the long stretch is the tail")
	assert_almost(NetRenderClock.stale_quantile(from, to, 1.0, 0.1), 3.8, 0.0001, "ages count from `fast`")
	done()

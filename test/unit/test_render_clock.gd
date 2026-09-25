extends NetTest
## NetRenderClock with made-up arrivals. Time is in ticks (tick 60): the sender emits tick k at time
## k, it arrives at k + latency + jitter, the receiver notes arrivals at its next frame (144 fps) and
## draws once per frame. A frame is an underrun when the render tick is past the newest tick arrived.

const RATE := 60
const FRAME := 60.0 / 144.0   # ticks per drawn frame

var _sims := {}   # clock instance id -> the stream in flight

## Runs `c` from `t0` to `t1` (ticks). `late(k)` gives tick k's delay beyond `latency` (ticks), or a
## negative number for a lost packet; `sent(k)` is when tick k leaves (default k). `hitch` [from, to]
## (ticks): the receiver draws no frames then, and notes what arrived at the first frame after, with
## stalled = `flag_stall` (NetSession's frame-gap check). Returns stats over [measure_from, t1]:
## frames, underruns (render past the newest arrived), backwards steps, the largest per-frame advance,
## the mean age (now - render tick) and the delay at the end.
## Consecutive calls on one clock continue the same stream (packets in flight stay in flight).
func _run(c: NetRenderClock, t0: float, t1: float, latency: float, late: Callable, measure_from: float = -1.0, sent: Callable = Callable(), hitch: Array = [], flag_stall: bool = true) -> Dictionary:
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
	var after_hitch := false
	while now < t1:
		if hitch.size() == 2 and now >= float(hitch[0]) and now < float(hitch[1]):
			after_hitch = true
			now += FRAME
			continue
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
			c.note(int(a[1]), now, after_hitch and flag_stall)
			newest = maxi(newest, int(a[1]))
		after_hitch = false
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
	# But the decay did not bring it back (the hole is deeper than the bias it took off, so it would
	# have come at the old bias too): the hold stays HOLD_S instead of doubling.
	assert_almost(c._hold, NetRenderClock.HOLD_S, 0.001, "no longer hold for underruns the decay did not cause")
	_run(c, 43.0 * RATE, 43.0 * RATE + NetRenderClock.HOLD_S * RATE * 1.6, 2.4, quiet)
	assert_true(c.bias < raised2, "decays after one hold (%.2f -> %.2f)" % [raised2, c.bias])
	done()

## The hold doubles when a decay brought the underruns back (without the frames the decayed bias
## covered, the check would have passed), not when they are deeper than that; and a whole hold with
## no raise halves it again.
func test_hold_doubles_only_for_underruns_the_decay_caused() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var check := func(under: int, deep: int, now: float) -> void:
		c._fb_start = now - NetRenderClock.FEEDBACK_S * RATE
		c._fb_frames = 300
		c._fb_under = under
		c._fb_deep = deep
		c._feedback(now)
	c._decayed = true
	c._decayed_by = 0.25
	check.call(6, 1, 1000.0)
	assert_almost(c._hold, 2.0 * NetRenderClock.HOLD_S, 0.001, "shallow underruns after a decay: the hold doubles")
	c._decayed = true
	c._decayed_by = 0.25
	check.call(6, 6, 1100.0)
	assert_almost(c._hold, 2.0 * NetRenderClock.HOLD_S, 0.001, "deeper than the decay: raised, the hold stays")
	var quiet_at: float = c._hold_until + c._hold * RATE
	check.call(0, 0, quiet_at + 1.0)
	assert_almost(c._hold, NetRenderClock.HOLD_S, 0.001, "a whole hold with no raise halves it")
	done()

## A long hole every minute (400 ms of packets held back, as a Wi-Fi scan does) that no bias up to
## BIAS_MAX could cover: each one may raise the bias a step, but the hold does not ratchet, so the
## bias decays in between instead of climbing over the minutes.
func test_periodic_deep_spike_does_not_ratchet() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var hole := int(0.4 * RATE)
	var spikes := func(k: int) -> float:
		var p := k % (60 * RATE)
		return float(hole - p) if p < hole else 0.0
	_run(c, 0.0, 600.0 * RATE, 2.4, spikes)
	assert_true(c.bias <= 0.5, "bias stays low after 10 minutes of spikes (%.2f)" % c.bias)
	assert_almost(c._hold, NetRenderClock.HOLD_S, 0.001, "the hold did not grow")
	done()

## The receiver stalls 0.3 s (a load, a shader compile): what arrived meanwhile is noted at once.
## With NetSession's stalled flag those arrivals do not count as late; without it (a stall too short
## for the check), the burst after the gap counts as one late arrival. Either way the delay holds.
func test_local_stall_does_not_raise_the_delay() -> void:
	for flag: bool in [true, false]:
		var rng := RandomNumberGenerator.new()
		rng.seed = 3
		var c := NetRenderClock.new(RATE, 3.0)
		_run(c, 0.0, 20.0 * RATE, 2.4, _uniform(rng, 0.3))
		var before := c.delay
		var st := _run(c, 20.0 * RATE, 30.0 * RATE, 2.4, _uniform(rng, 0.3), 20.0 * RATE, Callable(), [20.0 * RATE, 20.3 * RATE], flag)
		assert_true(absf(c.delay - before) < 0.5, "delay %.2f -> %.2f after the stall (flagged %s)" % [before, c.delay, flag])
		assert_true(st["age"] < 2.4 + before + 1.0, "drawn age stays near the settled one (%.2f ticks)" % st["age"])
		assert_eq(st["back"], 0, "never backwards")
	done()

## The sender hitches 0.3 s, sends 4 catch-up ticks at once and loses the rest (its timeline moves
## later): the burst counts once, and the few on-time arrivals after the gap re-anchor the clock
## within a few ticks, instead of the render running past the newest for SHIFT_S.
func test_sender_hitch_reanchors_after_the_gap() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var h0 := 20 * RATE
	var hn := int(0.3 * RATE)
	# Tick k (k >= h0) leaves at h0 + hn for the 4 caught up, then lost ticks shift the rest later.
	var sent := func(k: int) -> float:
		if k < h0:
			return float(k)
		if k < h0 + 4:
			return float(h0 + hn)
		return float(k + hn - 4)
	_run(c, 0.0, 20.0 * RATE, 2.4, func(_k: int) -> float: return 0.0)
	var before := c.delay
	var st := _run(c, 20.0 * RATE, 30.0 * RATE, 2.4, func(_k: int) -> float: return 0.0, 20.0 * RATE, sent)
	assert_eq(st["back"], 0, "never backwards")
	# The hole (0.3 s) and the hold for the ticks it lost (as long again): the render cannot step back.
	assert_true(st["under"] < 0.6 * RATE / FRAME, "under 0.6 s of underruns, not SHIFT_S more (%d frames)" % st["under"])
	assert_true(absf(c.delay - before) < 0.5, "the delay holds (%.2f -> %.2f)" % [before, c.delay])
	done()

## The timeline moves earlier: the sender's numbering jumps 10 ticks ahead (a client's clock snapping
## forward, as the host sees it), or the latency drops by 6 ticks (a queue draining). The older
## arrivals would all count as late against the new fastest path; they are forgotten and the anchor
## catches up, so within 2 s the drawn age is back within a tick of the settled one, never backwards.
func test_earlier_timeline_catches_up() -> void:
	var c := NetRenderClock.new(RATE, 3.0)
	var j0 := 20 * RATE
	# In local time the jump is: ticks before j0 numbered 10 lower (they come 10 later than their
	# number), j0 .. j0 + 9 never sent, then on time. The sender's numbering was now - 10 before.
	var jump := func(k: int) -> float: return 10.0 if k < j0 else (-1.0 if k < j0 + 10 else 0.0)
	var settled := _run(c, 0.0, 20.0 * RATE, 2.4, jump, 15.0 * RATE)
	var st := _run(c, 20.0 * RATE, 26.0 * RATE, 2.4, jump, 22.0 * RATE)
	assert_almost(st["age"] + 10.0, settled["age"], 1.0, "numbering +10: drawn age back within a tick in 2 s (%.2f vs %.2f)" % [st["age"] + 10.0, settled["age"]])
	assert_eq(st["back"], 0, "never backwards")
	assert_true(c.delay < settled["delays"][-1] + 0.5, "the delay did not climb (%.2f)" % c.delay)

	var d := NetRenderClock.new(RATE, 3.0)
	var drop := func(k: int) -> float: return 6.0 if k >= 10 * RATE and k < 20 * RATE else 0.0
	settled = _run(d, 0.0, 10.0 * RATE, 2.4, drop, 5.0 * RATE)
	_run(d, 10.0 * RATE, 20.0 * RATE, 2.4, drop)
	st = _run(d, 20.0 * RATE, 26.0 * RATE, 2.4, drop, 22.0 * RATE)
	assert_almost(st["age"], settled["age"], 1.0, "latency back down: drawn age back within a tick in 2 s (%.2f vs %.2f)" % [st["age"], settled["age"]])
	assert_eq(st["back"], 0, "never backwards")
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

## Set in code, the session takes "adaptive" or "fixed"; anything else is an error and means adaptive,
## as for the project setting (the harness's --interpolation goes through here).
func test_interpolation_value_is_validated() -> void:
	var s := NetSession.new()
	s.interpolation = NetRenderClock.FIXED
	assert_eq(s.interpolation, NetRenderClock.FIXED, "\"fixed\" is kept")
	s.interpolation = "Fixed"
	assert_eq(s.interpolation, NetRenderClock.ADAPTIVE, "a typo falls back to adaptive, as the project setting does")
	s.set("interpolation", "fixed")
	assert_eq(s.interpolation, NetRenderClock.FIXED, "set() goes through the same check")
	s.free()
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
	assert_true(not NetRenderClock.moved_earlier(offs, 30, -2.0, 0.5), "later is not earlier")
	var early := PackedFloat64Array()
	for k in 100:
		early.append(-2.0 - float(k % 10) * 0.1)
	assert_true(not NetRenderClock.moved_earlier(early, 30, -2.0, 0.5), "a steady stream has not moved earlier")
	for k in 30:
		early.append(8.0 - float(k % 10) * 0.1 - (20.0 if k % 3 == 0 else 0.0))   # a third still on the old path
	assert_true(NetRenderClock.moved_earlier(early, 30, -2.0, 0.5), "most of 30 arrivals 10 ticks ahead of the anchor: moved earlier")
	assert_true(not NetRenderClock.moved_earlier(early, 30, 8.0, 0.5), "not once the anchor has caught up")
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

class_name NetRenderClock
extends RefCounted
## The render clock of one stream of snapshots (on a client: the host's), shared by everything drawn
## from it, so every proxy shows the same moment. NetSession keeps one per sending peer, feeds it each
## snapshot's tick and arrival time, and hands proxies render_tick() once per frame
## (NetSession.render_tick). Pure: the caller passes the time in ticks (seconds x tick_rate), so it
## is unit-tested with made-up arrivals (test/unit/test_render_clock.gd).
## Adaptive (roomcode/interpolation = "adaptive", the default): render tick = now + anchor - delay.
## `anchor` follows the fastest recent arrivals (the largest tick - arrival over the last WINDOW_S:
## the path with the least delay and no jitter), and `delay` is how far behind that the render runs:
## `need` + MARGIN + `bias`, never below FLOOR. `need` is the smaller of two covers. One is 1 tick
## (the gap to the next snapshot) + the PCT percentile of how late snapshots arrive against the
## fastest path, so the next snapshot is almost always in. The other, `staleness`, is how old the
## newest snapshot got (against the fastest path) for all but STALE_SHARE of the time: a frame only
## underruns when nothing at or past its tick has arrived, and when jitter spans several ticks the
## packets overtake each other, so a later one is usually in before a late one. The second is the
## smaller on such links (tick 60 with +-30 ms: about 0.4 ticks less), the first on links that keep
## their order. So the delay follows the jitter the link has: at the floor on a quiet one, growing on
## a jittery one until underruns stay rare. Underrun
## feedback: when more than half of UNDER_TARGET of the frames in FEEDBACK_S were drawn past the
## newest snapshot (while the stream was flowing: frames past a snapshot that turns out to be the
## last before a pause are not underruns), `bias` rises by BIAS_STEP; it decays by BIAS_DECAY per
## quiet check only after a hold that doubles every time underruns come back after a decay, so the
## delay settles instead of cycling. The anchor and the delay move at bounded rates (the render's
## speed changes by a few percent at most) and the render tick never runs backwards. One exception
## to the slow anchor: when even the fastest of the last SHIFT_S of arrivals is later than the
## lateness explains, the sender's timeline has moved (a hitch it could not tick through): the anchor
## follows at once and the older arrivals are forgotten, so the render holds for the lost ticks once
## instead of extrapolating while the old fastest path ages out.
## Fixed (roomcode/interpolation = "fixed", the opt-out): render tick = the stream's arrival clock (the
## newest tick advanced by the time since it arrived, smoothed as NetSnapshotBuffer does) -
## fixed_delay; NetProp, NetPlayer and NetTransform use their own buffers' arrival clocks then, which
## run within a fraction of a tick of this one. The one measured case where fixed draws closer: tick
## 60 with +-30 ms of jitter, about 5 ms (13 before the staleness cover), because in-order (early)
## packets pull its arrival clock ahead of the average path; it pays with about 1.4% underruns and the
## drawn world stepping back about 7 times a second (PERF.md, "Latency").

const FIXED := "fixed"         ## roomcode/interpolation: a fixed delay behind each buffer's arrival clock
const ADAPTIVE := "adaptive"   ## roomcode/interpolation: this clock's adaptive delay, shared

const WINDOW_S := 4.0        ## seconds of arrivals kept
const FLOOR := 1.5           ## ticks: the least delay behind the fastest arrivals
const CEIL := 8.0            ## ticks: the most
const PCT := 98.0            ## lateness percentile the delay covers
const STALE_SHARE := 0.01    ## share of time the newest snapshot may be older than `staleness`
const MARGIN := 0.1          ## ticks on top of it
const UNDER_TARGET := 0.02   ## share of frames drawn past the newest snapshot that is too many
const FEEDBACK_S := 2.0      ## seconds of frames per underrun check
const BIAS_STEP := 0.25      ## ticks added when a check sees over half of UNDER_TARGET
const BIAS_DECAY := 0.05     ## ticks taken off when a check sees under a tenth of it (after the hold)
const BIAS_MAX := 3.0         ## ticks: the most the feedback adds
const HOLD_S := 10.0         ## seconds without decay after a raise; doubles when underruns return after a decay
const HOLD_MAX_S := 160.0    ## seconds: the longest hold
const RISE := 0.05           ## ticks per tick the delay may grow
const FALL := 0.01           ## ticks per tick it may shrink
const ANCHOR_SLEW := 0.02    ## ticks per tick the anchor may move once running
const SHIFT_S := 0.5         ## the latest arrivals that show a moved timeline when all come late
const SHIFT_MARGIN := 0.5    ## ticks past the lateness percentile that count as late
const LIVE_TICKS := 6        ## a next snapshot more ticks on than this ends a pause, not a late stretch

## Ticks per second of the stream (the windows are in seconds).
var tick_rate := 30
## True: adaptive; false: fixed_delay behind the arrival clock.
var adaptive := true
## Fixed mode's delay (ticks), and where the adaptive delay starts (roomcode/interpolation_delay_ticks).
var fixed_delay := 3.0
## The current delay (ticks): adaptive, behind the fastest arrivals; fixed, fixed_delay.
var delay := 3.0
## Underrun feedback on top of the jitter estimate (ticks).
var bias := 0.0
## The measured PCT lateness against the fastest arrivals (ticks).
var lateness := 0.0
## How old the newest snapshot was, against the fastest arrivals, for all but STALE_SHARE of the time
## (ticks); INF until a second of the stream is in.
var staleness := INF
## The cover the delay is built on: min(1 + lateness, staleness) (ticks).
var need := 0.0
## Frames counted since the start (render_tick calls while the stream was flowing).
var frames := 0
## Of those, frames drawn past the newest snapshot (extrapolating or holding): underruns.
var underruns := 0

var _offs := PackedFloat64Array()   # tick - arrival time (ticks), one per tick, newest last
var _seen := {}                     # ticks already stamped (the first arrival counts)
var _held_from := PackedFloat64Array()  # per newest tick: its offset (tick - time) when it arrived
var _held_to := PackedFloat64Array()    # and when the next newer one arrived (it was the newest between)
var _newest := -1
var _newest_at := 0.0
var _stream := -1.0                 # fixed: smoothed stream tick at _stream_at
var _stream_at := 0.0
var _anchor := NAN
var _last_now := -1.0
var _last_rt := -INF
var _recalc := 0
var _past_newest := 0               # frames drawn past the newest snapshot, judged when the next arrives
var _fb_start := -1.0
var _fb_frames := 0
var _fb_under := 0
var _hold := HOLD_S
var _hold_until := -INF
var _decayed := false

func _init(rate: int = 30, start_delay: float = 3.0, is_adaptive: bool = true) -> void:
	tick_rate = maxi(rate, 1)
	fixed_delay = start_delay
	adaptive = is_adaptive
	delay = maxf(start_delay, FLOOR) if is_adaptive else start_delay

## A snapshot of `tick` arrived at local time `now` (ticks). Only its first arrival counts.
func note(tick: int, now: float) -> void:
	if _seen.has(tick):
		return
	_seen[tick] = true
	if tick > _newest:
		if _past_newest > 0:
			# Frames drawn past the previous newest: late snapshots if the stream went on, a pause if
			# it resumes much further on.
			if _newest >= 0 and tick - _newest <= LIVE_TICKS:
				underruns += _past_newest
				frames += _past_newest
				_fb_under += _past_newest
				_fb_frames += _past_newest
			_past_newest = 0
		if _newest >= 0 and tick - _newest <= LIVE_TICKS:
			_held_from.append(float(_newest) - _newest_at)
			_held_to.append(float(_newest) - now)
		if _stream < 0.0:
			_stream = float(tick)
		else:
			var predicted := _stream + (now - _stream_at)
			_stream = float(tick) if absf(predicted - float(tick)) > 1.0 else lerpf(predicted, float(tick), 0.1)
		_stream_at = now
		_newest = tick
		_newest_at = now
	if _seen.size() > 1024:
		for k in _seen.keys():
			if int(k) < _newest - 512:
				_seen.erase(k)
	_offs.append(float(tick) - now)
	var cap := int(WINDOW_S * float(tick_rate))
	if _offs.size() > cap:
		_offs = _offs.slice(_offs.size() - cap)
	if _held_from.size() > cap:
		_held_from = _held_from.slice(_held_from.size() - cap)
		_held_to = _held_to.slice(_held_to.size() - cap)

## Has any snapshot arrived yet?
func ready() -> bool:
	return _newest >= 0

## The newest tick received, or -1.
func newest_tick() -> int:
	return _newest

## The sender's tick now by the arrival clock (fixed mode's reference), or -1.
func stream_tick(now: float) -> float:
	return _stream + (now - _stream_at) if _stream >= 0.0 else -1.0

## Share of counted frames drawn past the newest snapshot since the start.
func underrun_rate() -> float:
	return float(underruns) / float(frames) if frames > 0 else 0.0

## The render tick at local time `now` (ticks), or -1 before the first arrival. Call once per drawn
## frame (NetSession caches it per frame): every call counts a frame for the underrun feedback.
func render_tick(now: float) -> float:
	if _newest < 0:
		return -1.0
	var step := clampf(now - _last_now, 0.0, 30.0) if _last_now >= 0.0 else 0.0
	_last_now = now
	var rt: float
	if adaptive:
		rt = _adaptive_tick(now, step)
	else:
		delay = fixed_delay
		rt = stream_tick(now) - fixed_delay
	if rt > float(_newest):
		_past_newest += 1
	else:
		frames += 1
		_fb_frames += 1
	if adaptive:
		_feedback(now)
	return rt

func _adaptive_tick(now: float, step: float) -> float:
	var fast := _fastest()
	_recalc -= 1
	if _recalc <= 0:
		_recalc = 15
		var shift := int(SHIFT_S * float(tick_rate))
		if not is_nan(_anchor) and _offs.size() >= shift * 2 and moved(_offs, shift, SHIFT_MARGIN):
			_offs = _offs.slice(_offs.size() - shift)
			_held_from = _held_from.slice(maxi(_held_from.size() - shift, 0))
			_held_to = _held_to.slice(maxi(_held_to.size() - shift, 0))
			fast = _fastest()
			_anchor = fast
		lateness = late_percentile(_offs, fast, PCT)
		staleness = stale_quantile(_held_from, _held_to, fast, STALE_SHARE) if _held_from.size() >= tick_rate else INF
		need = minf(1.0 + lateness, staleness)
	_anchor = fast if is_nan(_anchor) else move_toward(_anchor, fast, ANCHOR_SLEW * step)
	var target := clampf(need + MARGIN + bias, FLOOR, CEIL)
	delay = move_toward(delay, target, (RISE if target > delay else FALL) * step)
	var rt := maxf(now + _anchor - delay, _last_rt)
	_last_rt = rt
	return rt

func _fastest() -> float:
	var fast := -INF
	for o in _offs:
		fast = maxf(fast, o)
	return fast

func _feedback(now: float) -> void:
	if _fb_start < 0.0:
		_fb_start = now
	if now - _fb_start < FEEDBACK_S * float(tick_rate) or _fb_frames < 30:
		return
	var rate := float(_fb_under) / float(_fb_frames)
	if rate > UNDER_TARGET * 0.5:
		if _decayed:
			_hold = minf(_hold * 2.0, HOLD_MAX_S)
			_decayed = false
		bias = minf(bias + BIAS_STEP, BIAS_MAX)
		_hold_until = now + _hold * float(tick_rate)
	elif rate < UNDER_TARGET * 0.1 and bias > 0.0 and now >= _hold_until:
		bias = maxf(bias - BIAS_DECAY, 0.0)
		_decayed = true
	_fb_start = now
	_fb_frames = 0
	_fb_under = 0

## Pure: has the timeline moved? Even the fastest of the last `window` offsets is later than the
## older ones' fastest by more than their PCT lateness plus `margin` (ticks): every recent snapshot
## came later than the jitter the link had explains.
static func moved(offs: PackedFloat64Array, window: int, margin: float) -> bool:
	var n := offs.size()
	if n <= window:
		return false
	var older := offs.slice(0, n - window)
	var fast_old := -INF
	for o in older:
		fast_old = maxf(fast_old, o)
	var recent := -INF
	for k in range(n - window, n):
		recent = maxf(recent, offs[k])
	return fast_old - recent > late_percentile(older, fast_old, PCT) + margin

## Pure: the `pct` percentile of how late the arrivals in `offs` came against the fastest (`fast`,
## the largest offset), in ticks.
static func late_percentile(offs: PackedFloat64Array, fast: float, pct: float) -> float:
	if offs.is_empty():
		return 0.0
	var late := PackedFloat64Array()
	late.resize(offs.size())
	for i in offs.size():
		late[i] = fast - offs[i]
	late.sort()
	var k := clampi(int(ceilf(pct / 100.0 * float(late.size()))) - 1, 0, late.size() - 1)
	return late[k]

## Pure: the least age D (ticks behind `fast`) the newest snapshot passed for at most `share` of the
## time. Entry i is one stretch with the same newest tick: its offset (tick - time) when it arrived,
## `from[i]`, and when the next newer one arrived, `to[i]`; its age rose from fast - from[i] to
## fast - to[i] meanwhile. A render `delay` behind `fast` is past the newest snapshot exactly while
## that age is over the delay. INF when there are no stretches.
static func stale_quantile(from: PackedFloat64Array, to: PackedFloat64Array, fast: float, share: float) -> float:
	var n := mini(from.size(), to.size())
	if n == 0:
		return INF
	var lo := PackedFloat64Array()
	var hi := PackedFloat64Array()
	lo.resize(n)
	hi.resize(n)
	var total := 0.0
	for i in n:
		lo[i] = fast - from[i]
		hi[i] = fast - to[i]
		total += hi[i] - lo[i]
	if total <= 0.0:
		return INF
	lo.sort()
	hi.sort()
	# Walk the ages down from the oldest: `cover` stretches were at least `level` old, and `area` is
	# the time spent older than `level`. Stop where it reaches share of the total.
	var want := share * total
	var area := 0.0
	var cover := 0
	var ih := n - 1
	var il := n - 1
	var level := hi[ih]
	while ih >= 0 or il >= 0:
		var is_end := ih >= 0 and (il < 0 or hi[ih] >= lo[il])
		var p: float = hi[ih] if is_end else lo[il]
		var a := float(cover) * (level - p)
		if cover > 0 and area + a >= want:
			return level - (want - area) / float(cover)
		area += a
		level = p
		if is_end:
			cover += 1
			ih -= 1
		else:
			cover -= 1
			il -= 1
	return level

class_name NetHud
extends CanvasLayer
## Debug overlay: session, RTT, bandwidth, network path, render delay and underruns (clients), lag
## simulator, entity counts, peers, voice.
## Add it to any scene; it finds the session (autoload `Roomcode` or an ancestor NetSession). Set
## `extra_lines` to a Callable returning an Array of Strings for game-specific lines.

@export var font_size := 14
@export var refresh_interval := 0.2
@export var help_text := ""
var extra_lines: Callable = Callable()
var voice: NetVoice   ## optional; found automatically if left null

var label: Label
var _session: NetSession
var _t := 0.0

func _ready() -> void:
	label = Label.new()
	label.name = "Label"
	label.position = Vector2(12, 12)
	label.add_theme_font_size_override("font_size", font_size)
	add_child(label)
	_session = NetSession.find_for(self)

func _process(delta: float) -> void:
	_t += delta
	if _t < refresh_interval:
		return
	_t = 0.0
	if _session == null:
		_session = NetSession.find_for(self)
	if voice == null:
		var found := get_tree().root.find_children("*", "NetVoice", true, false)
		if not found.is_empty():
			voice = found[0]
	label.text = "\n".join(lines())

## The overlay's lines; override or set extra_lines to add yours.
func lines() -> Array:
	var s := _session
	var out := []
	if s == null or not s.active:
		out.append("roomcode: offline")
	else:
		var path := s.transport.path_info() if s.transport else ""
		out.append("roomcode %s  id=%d  peers=%d  tick=%d   %s%s" % ["HOST" if s.is_host else "CLIENT", s.local_id, s.peers.size(), s.time.tick, s.transport.describe() if s.transport else "", ("  [" + path + "]") if path != "" else ""])
		out.append("rtt %.0f ms   in %.1f kB/s %.0f pps   out %.1f kB/s %.0f pps" % [s.time.rtt_ms, s.stats["in_bps"] / 1000.0, s.stats["in_pps"], s.stats["out_bps"] / 1000.0, s.stats["out_pps"]])
		var rc := s.render_clock(1) if not s.is_host else null
		if not s.is_host and s.interpolation == NetRenderClock.ADAPTIVE:
			if rc:
				out.append("render: adaptive, %.2f ticks behind the fastest arrivals (lateness %.2f, staleness %.2f, bias %.2f)   underruns %.2f%%" % [rc.delay, rc.lateness, rc.staleness, rc.bias, rc.underrun_rate() * 100.0])
			else:
				out.append("render: adaptive, waiting for the host's snapshots")
		elif not s.is_host:
			out.append("render: fixed, %d ticks behind the arrival clock" % NetSchema.interpolation_delay_ticks())
		if s.transport and s.transport.lag_sim and s.transport.lag_sim.enabled:
			var l := s.transport.lag_sim
			out.append("lag sim: %.0f ms +-%.0f  loss %.0f%%  dropped %d" % [l.latency_ms, l.jitter_ms, l.loss * 100.0, l.stats["dropped"]])
		var counts := {}
		var players := 0
		var dead := 0
		var states := 0
		for e in s.registry.all():
			if e is NetProp:
				counts[e.state] = counts.get(e.state, 0) + 1
			elif e is NetPlayer:
				players += 1
				if not e.alive:
					dead += 1
			elif e is NetState:
				states += 1
		out.append("props: rest %d  sim %d  held %d  released %d  co-held %d   players %d (%d dead)   state nodes %d   snapshot: %d entries, %d deferred, %d pkts" % [counts.get(0, 0), counts.get(1, 0), counts.get(2, 0), counts.get(3, 0), counts.get(4, 0), players, dead, states, s.stats_snapshot["entries"], s.stats_snapshot["deferred"], s.stats_snapshot["packets"]])
		var names := []
		var ids := s.peers.keys()
		ids.sort()
		for id in ids:
			var p: Dictionary = s.peers[id]
			names.append("%s%s%s" % [String(p.get("name", "?")), " (you)" if id == s.local_id else "", " ready" if p.get("ready", false) else ""])
		out.append("peers: " + ", ".join(names))
	if voice:
		if not voice.available:
			out.append("voice: TwoVoIP not installed")
		else:
			out.append("voice: %s%s  tx %d rx %d relayed %d  talking: %s" % [["open mic", "push-to-talk", "muted"][voice.mode], "" if voice.capturing else " (no mic)", voice.stats["tx"], voice.stats["rx"], voice.stats["relayed"], str(voice.talkers())])
	if extra_lines.is_valid():
		for l in extra_lines.call():
			out.append(String(l))
	if help_text != "":
		out.append(help_text)
	return out

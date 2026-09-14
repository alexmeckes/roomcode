extends CanvasLayer

@onready var label: Label = $Label
var _t := 0.0

func _process(delta: float) -> void:
	_t += delta
	if _t < 0.2:
		return
	_t = 0.0
	var s := Net
	var lines := []
	if not s.active:
		lines.append("netkit: offline")
	else:
		lines.append("netkit %s  id=%d  peers=%d  tick=%d   %s" % ["HOST" if s.is_host else "CLIENT", s.local_id, s.peers.size(), s.time.tick, s.transport.describe() if s.transport else ""])
		lines.append("rtt %.0f ms   in %.1f kB/s %.0f pps   out %.1f kB/s %.0f pps" % [s.time.rtt_ms, s.stats["in_bps"] / 1000.0, s.stats["in_pps"], s.stats["out_bps"] / 1000.0, s.stats["out_pps"]])
		if s.transport and s.transport.lag_sim and s.transport.lag_sim.enabled:
			var l := s.transport.lag_sim
			lines.append("lag sim: %.0f ms +-%.0f  loss %.0f%%  dropped %d" % [l.latency_ms, l.jitter_ms, l.loss * 100.0, l.stats["dropped"]])
		var counts := {}
		var held := 0
		for e in s.registry.all():
			if e is NetProp:
				counts[e.state] = counts.get(e.state, 0) + 1
				if e.holder != 0:
					held += 1
		lines.append("props: rest %d  sim %d  held %d  released %d   entities %d   snapshot: %d entries, %d deferred, %d pkts" % [counts.get(0, 0), counts.get(1, 0), counts.get(2, 0), counts.get(3, 0), s.registry.count(), s.stats_snapshot["entries"], s.stats_snapshot["deferred"], s.stats_snapshot["packets"]])
		var me := s.find_player(s.local_id)
		if me and me.body:
			var g: NetGrabber = me.body.get_node_or_null("NetGrabber")
			if g and g.held:
				lines.append("holding prop %d (seq %d)" % [g.held.net_id, g.held.ownership_seq])
			else:
				var aim := g.aim_prop() if g else null
				if aim:
					lines.append("aim: prop %d state %d holder %d" % [aim.net_id, aim.state, aim.holder])
	var v: NetVoice = get_parent().get_node_or_null("Voice")
	if v:
		if not v.available:
			lines.append("voice: TwoVoIP not installed")
		else:
			lines.append("voice: %s%s  tx %d rx %d relayed %d  talking: %s" % [["open mic", "push-to-talk (V)", "muted"][v.mode], "" if v.capturing else " (no mic)", v.stats["tx"], v.stats["rx"], v.stats["relayed"], str(v.talkers())])
	if s.active and s.transport and s.transport.supports_invites() and s.is_host:
		lines.append("Shift+Tab overlay > invite, or Esc > Invite friends button")
	lines.append("E grab/drop  LMB throw  Shift sprint  Esc mouse")
	label.text = "\n".join(lines)

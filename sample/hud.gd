extends NetHud
## The sample's overlay: the addon HUD plus what the local player is holding or aiming at.

func _ready() -> void:
	super()
	help_text = "E grab/drop  LMB throw  Shift sprint  Tab lobby  Esc mouse"
	extra_lines = _game_lines

func _game_lines() -> Array:
	var out := []
	var s := Roomcode
	if not s.active:
		return out
	var me := s.find_player(s.local_id)
	if me and me.body:
		var g: NetGrabber = me.body.get_node_or_null("NetGrabber")
		if g and g.held:
			out.append("holding prop %d (seq %d)" % [g.held.net_id, g.held.ownership_seq])
		else:
			var aim := g.aim_prop() if g else null
			if aim:
				out.append("aim: prop %d state %d holder %d" % [aim.net_id, aim.state, aim.holder])
		if not me.alive:
			out.append("DEAD: spectating peer %d  (respawn in a moment)" % $"../Spectator".target_peer)
	if s.active and s.transport and s.transport.supports_invites() and s.is_host:
		out.append("Shift+Tab overlay > invite, or Esc > Invite friends button")
	return out

extends NetHud
## The sample's overlay: the addon HUD plus what the local player is holding or aiming at, and a
## room-code banner with an invite link for room-code sessions. In a browser the debug lines are
## hidden unless the URL has ?debug (the public demo shows controls and players only).

var _banner: PanelContainer
var _code_label: Label
var _copy: Button
var _public := false

func _ready() -> void:
	super()
	help_text = "E grab/drop  LMB throw  Shift sprint  Tab lobby  Esc mouse"
	extra_lines = _game_lines
	var main_opts: Dictionary = get_parent().get("opts") if get_parent().get("opts") != null else {}
	_public = OS.has_feature("web") and not main_opts.has("debug") and not main_opts.has("log-hud")
	_build_banner()

func lines() -> Array:
	if not _public:
		return super()
	var s := Roomcode
	var out := []
	if s.active:
		out.append("%d player%s in the room   %s" % [s.peers.size(), "" if s.peers.size() == 1 else "s", ("ping %d ms" % s.time.rtt_ms) if not s.is_host else "you are hosting"])
	out.append_array(_game_lines())
	out.append(help_text)
	return out

func _process(delta: float) -> void:
	super(delta)
	_update_banner()

func _game_lines() -> Array:
	var out := []
	var s := Roomcode
	if not s.active:
		return out
	var me := s.find_player(s.local_id)
	if me and me.body:
		var g: NetGrabber = me.body.get_node_or_null("NetGrabber")
		if not _public:
			if g and g.held:
				out.append("holding prop %d (seq %d)" % [g.held.net_id, g.held.ownership_seq])
			else:
				var aim := g.aim_prop() if g else null
				if aim:
					out.append("aim: prop %d state %d holder %d" % [aim.net_id, aim.state, aim.holder])
		if not me.alive:
			out.append("You died. Spectating, back in a moment.")
	if s.active and s.transport and s.transport.supports_invites() and s.is_host:
		out.append("Shift+Tab overlay > invite, or Esc > Invite friends button")
	return out

# ---------------------------------------------------------------- room-code banner

func _build_banner() -> void:
	_banner = PanelContainer.new()
	_banner.name = "RoomBanner"
	_banner.visible = false
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.09, 0.08, 0.11, 0.9)
	sb.border_color = Color(1.0, 0.71, 0.28, 0.8)
	sb.set_border_width_all(2)
	sb.set_corner_radius_all(12)
	sb.content_margin_left = 16; sb.content_margin_right = 16; sb.content_margin_top = 10; sb.content_margin_bottom = 10
	_banner.add_theme_stylebox_override("panel", sb)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 14)
	_banner.add_child(row)
	_code_label = Label.new()
	_code_label.add_theme_font_size_override("font_size", 22)
	row.add_child(_code_label)
	_copy = Button.new()
	_copy.text = "Copy invite link"
	_copy.focus_mode = Control.FOCUS_NONE
	_copy.pressed.connect(_copy_invite)
	row.add_child(_copy)
	add_child(_banner)

func _room_code() -> String:
	var t = Roomcode.transport
	if Roomcode.active and t is NetWebRTCTransport and String(t.room_code) != "":
		return String(t.room_code)
	return ""

func _invite_link(code: String) -> String:
	var origin := "https://demo.roomcode.dev"
	if OS.has_feature("web"):
		origin = str(JavaScriptBridge.eval("window.location.origin", true))
	return "%s/?code=%s" % [origin, code]

func _update_banner() -> void:
	var code := _room_code()
	_banner.visible = code != ""
	if code == "":
		return
	_code_label.text = "Room  %s" % code
	_copy.visible = Roomcode.is_host
	var vp := get_viewport().get_visible_rect().size
	_banner.position = Vector2((vp.x - _banner.size.x) * 0.5, 14)

func _copy_invite() -> void:
	var code := _room_code()
	if code == "":
		return
	DisplayServer.clipboard_set(_invite_link(code))
	_copy.text = "Copied"
	get_tree().create_timer(1.5).timeout.connect(func(): if is_instance_valid(_copy): _copy.text = "Copy invite link")

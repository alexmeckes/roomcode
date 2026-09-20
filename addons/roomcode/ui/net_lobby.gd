class_name NetLobby
extends PanelContainer
## Lobby panel: room code or lobby id, members with ready state, kick buttons for the host, a Ready
## toggle, Start (host), Leave, and Invite when the transport supports it. Built in code so it works
## with any theme; restyle by giving it a theme or subclassing. Show and hide it yourself.
##
## Signals tell the game what the buttons mean: start_pressed is where you call Roomcode.change_level(...)
## or spawn everyone; leave_pressed is where you call Roomcode.leave().

signal start_pressed()
signal leave_pressed()

@export var require_all_ready := true   ## Start stays disabled until everyone is ready
@export var refresh_interval := 0.5

var _session: NetSession
var _title: Label
var _members: VBoxContainer
var _ready_btn: CheckButton
var _start_btn: Button
var _leave_btn: Button
var _invite_btn: Button
var _t := 0.0

func _ready() -> void:
	_session = NetSession.find_for(self)
	var box := VBoxContainer.new()
	box.custom_minimum_size = Vector2(360, 0)
	add_child(box)
	_title = Label.new(); box.add_child(_title)
	_members = VBoxContainer.new(); box.add_child(_members)
	var row := HBoxContainer.new(); box.add_child(row)
	_ready_btn = CheckButton.new(); _ready_btn.text = "Ready"; row.add_child(_ready_btn)
	_ready_btn.toggled.connect(func(on: bool): if _session: _session.set_ready(on))
	_start_btn = Button.new(); _start_btn.text = "Start"; row.add_child(_start_btn)
	_start_btn.pressed.connect(func(): start_pressed.emit())
	_leave_btn = Button.new(); _leave_btn.text = "Leave"; row.add_child(_leave_btn)
	_leave_btn.pressed.connect(func(): leave_pressed.emit())
	_invite_btn = Button.new(); _invite_btn.text = "Invite"; row.add_child(_invite_btn)
	_invite_btn.pressed.connect(func():
		if _session and _session.transport and _session.transport.supports_invites():
			_session.transport.invite_overlay())
	if _session:
		_session.peers_changed.connect(refresh)
		_session.session_started.connect(func(_h): refresh())
		_session.session_ended.connect(func(_r): refresh())
	refresh()

func _process(delta: float) -> void:
	_t += delta
	if _t >= refresh_interval:
		_t = 0.0
		refresh()

## Rebuild the member list from the session (called automatically on peers_changed).
func refresh() -> void:
	if _session == null:
		_session = NetSession.find_for(self)
	for c in _members.get_children():
		c.queue_free()
	var s := _session
	if s == null or not s.active:
		_title.text = "not connected"
		_ready_btn.disabled = true; _start_btn.disabled = true; _invite_btn.visible = false
		return
	var where := s.transport.describe() if s.transport else ""
	_title.text = "%s   %s" % [("hosting" if s.is_host else "joined"), where]
	var ids := s.peers.keys()
	ids.sort()
	for id in ids:
		var p: Dictionary = s.peers[id]
		var row := HBoxContainer.new()
		var name := Label.new()
		name.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var state := int(p.get("state", NetSession.PeerState.IN_GAME))
		name.text = "%s%s%s%s" % [String(p.get("name", "?")), " (you)" if id == s.local_id else "", " (host)" if id == 1 else "", "" if state == NetSession.PeerState.IN_GAME else "  loading..."]
		row.add_child(name)
		var rdy := Label.new(); rdy.text = "ready" if p.get("ready", false) else "-"; row.add_child(rdy)
		if s.is_host and id != s.local_id:
			var k := Button.new(); k.text = "Kick"; row.add_child(k)
			var target: int = id
			k.pressed.connect(func(): s.kick(target))
		_members.add_child(row)
	_ready_btn.disabled = false
	_ready_btn.set_pressed_no_signal(s.is_ready(s.local_id))
	_start_btn.visible = s.is_host
	_start_btn.disabled = require_all_ready and not s.all_ready()
	_invite_btn.visible = s.transport != null and s.transport.supports_invites()

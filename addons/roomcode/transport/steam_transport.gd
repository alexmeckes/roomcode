class_name NetSteamTransport
extends NetTransport
## Steam lobbies + Steam Datagram Relay via GodotSteam's SteamMultiplayerPeer (GDExtension, 4.22+).
## Host: createLobby -> lobby_created -> host_with_lobby. Guest: joinLobby -> lobby_joined -> connect_to_lobby.
## Invites: the overlay dialog, `join_requested` while running, `+connect_lobby <id>` at launch.
## Needs steam_appid.txt (480 = Spacewar, Valve's dev sandbox) or your own App ID.

const DEV_APP_ID := 480
enum LobbyType { PRIVATE = 0, FRIENDS_ONLY = 1, PUBLIC = 2, INVISIBLE = 3 }
const LOBBY_TYPES := {"private": LobbyType.PRIVATE, "friends": LobbyType.FRIENDS_ONLY, "public": LobbyType.PUBLIC, "invisible": LobbyType.INVISIBLE}
const CHAT_ROOM_ENTER_SUCCESS := 1

static var _initialized := false
static var _init_status := -1

var app_id := DEV_APP_ID
var lobby_id := 0
var lobby_type: int = LobbyType.FRIENDS_ONLY
var max_members := 8
var _steam: Object
var _smp: MultiplayerPeer   # SteamMultiplayerPeer, created through ClassDB so this parses without GodotSteam
var _is_host := false
var _opts := {}
var _connected_signals := false

## GodotSteam is installed and the Steam client is running.
static func is_available() -> bool:
	return Engine.has_singleton("Steam") and ClassDB.class_exists("SteamMultiplayerPeer")

## Initialise Steam once per process. Returns true when the Steam client is running and logged in.
static func ensure_init(app: int = DEV_APP_ID) -> bool:
	if _initialized:
		return true
	if not is_available():
		return false
	var steam := Engine.get_singleton("Steam")
	var r: Dictionary = steam.steamInitEx(app, true)   # embed_callbacks: GodotSteam runs callbacks itself
	_init_status = int(r.get("status", -1))
	_initialized = _init_status == 0
	if not _initialized:
		push_warning("roomcode: Steam init failed (%d): %s" % [_init_status, String(r.get("verbal", ""))])
	return _initialized

## Lobby id passed by Steam when the game was launched from an invite, else 0.
static func launch_lobby_from_args() -> int:
	var args := OS.get_cmdline_args()
	for i in args.size():
		if args[i] == "+connect_lobby" and i + 1 < args.size():
			return int(args[i + 1])
	return 0

## This user's SteamID64, or 0.
static func local_steam_id() -> int:
	return int(Engine.get_singleton("Steam").getSteamID()) if is_available() else 0

## "steam".
func kind() -> String:
	return "steam"

## "steam lobby ID".
func describe() -> String:
	return "steam lobby %d" % lobby_id if lobby_id != 0 else "steam (lobby...)"

## Yes: invite_overlay().
func supports_invites() -> bool:
	return true

## Open the Steam overlay's invite dialog for the current lobby.
func invite_overlay() -> void:
	if _steam and lobby_id != 0:
		_steam.activateGameOverlayInviteDialog(lobby_id)

## opts: lobby_type ("private", "friends" (the default), "public" or "invisible", or a LobbyType), max_peers (8),
## app_id (480, Valve's sandbox; set your own before you ship), plus lag-sim keys. room_created(lobby id) fires when Steam answers.
func host(opts: Dictionary = {}) -> Error:
	if not ensure_init(int(opts.get("app_id", DEV_APP_ID))):
		return ERR_UNAVAILABLE
	_opts = opts
	_is_host = true
	_steam = Engine.get_singleton("Steam")
	lobby_type = lobby_type_of(opts.get("lobby_type", LobbyType.FRIENDS_ONLY))
	max_members = int(opts.get("max_peers", 8))
	_connect_steam_signals()
	_smp = ClassDB.instantiate("SteamMultiplayerPeer")
	_smp.set("server_relay", true)
	_steam.createLobby(lobby_type, max_members)
	return OK

## opts: code (lobby id as a string), plus lag-sim keys.
func join(opts: Dictionary = {}) -> Error:
	if not ensure_init(int(opts.get("app_id", DEV_APP_ID))):
		return ERR_UNAVAILABLE
	_opts = opts
	_is_host = false
	_steam = Engine.get_singleton("Steam")
	lobby_id = int(opts.get("lobby", opts.get("code", 0)))
	if lobby_id == 0:
		return ERR_INVALID_PARAMETER
	_connect_steam_signals()
	_steam.joinLobby(lobby_id)
	return OK

## A lobby_type option as a LobbyType: one of LOBBY_TYPES by name, or the number itself.
static func lobby_type_of(v: Variant) -> int:
	if not (v is String or v is StringName):
		return int(v)
	if LOBBY_TYPES.has(String(v)):
		return LOBBY_TYPES[String(v)]
	push_error("roomcode: lobby_type \"%s\" is not one of %s (using \"friends\")" % [v, ", ".join(LOBBY_TYPES.keys())])
	return LobbyType.FRIENDS_ONLY

## Leave the lobby and close the peer.
func leave() -> void:
	if _steam and lobby_id != 0:
		_steam.leaveLobby(lobby_id)
	_disconnect_steam_signals()
	lobby_id = 0
	super.leave()

func _connect_steam_signals() -> void:
	if _connected_signals:
		return
	_connected_signals = true
	_steam.lobby_created.connect(_on_lobby_created)
	_steam.lobby_joined.connect(_on_lobby_joined)
	_steam.lobby_chat_update.connect(_on_lobby_chat_update)
	_steam.lobby_kicked.connect(_on_lobby_kicked)

func _disconnect_steam_signals() -> void:
	if not _connected_signals or _steam == null:
		return
	_connected_signals = false
	for pair in [["lobby_created", _on_lobby_created], ["lobby_joined", _on_lobby_joined], ["lobby_chat_update", _on_lobby_chat_update], ["lobby_kicked", _on_lobby_kicked]]:
		if _steam.is_connected(pair[0], pair[1]):
			_steam.disconnect(pair[0], pair[1])

func _on_lobby_created(connect: int, id: int) -> void:
	if not _is_host:
		return
	if connect != 1:
		failed.emit("lobby_create_failed_%d" % connect)
		return
	lobby_id = id
	_steam.setLobbyData(id, "roomcode", str(NetSchema.PROTOCOL_VERSION))
	_steam.setLobbyData(id, "name", String(_opts.get("name", "roomcode")))
	_steam.setLobbyJoinable(id, true)
	_steam.setRichPresence("connect", "+connect_lobby %d" % id)
	_smp.call("host_with_lobby", id)
	peer = _wrap_with_lag_sim(_smp, _opts)
	room_created.emit(str(id))
	peer_ready.emit()

func _on_lobby_joined(lobby: int, _permissions: int, _locked: bool, response: int) -> void:
	if _is_host:
		return
	if response != CHAT_ROOM_ENTER_SUCCESS:
		failed.emit("lobby_join_failed_%d" % response)
		return
	lobby_id = lobby
	_smp = ClassDB.instantiate("SteamMultiplayerPeer")
	_smp.set("server_relay", true)
	_smp.call("connect_to_lobby", lobby)
	peer = _wrap_with_lag_sim(_smp, _opts)
	peer_ready.emit()

func _on_lobby_chat_update(lobby: int, _changed: int, _maker: int, _state: int) -> void:
	# Membership changes; the MultiplayerPeer handles connections itself. Kept for the HUD later.
	if lobby != lobby_id:
		return

func _on_lobby_kicked(lobby: int, _admin: int, _due_to_disconnect: int) -> void:
	if lobby == lobby_id:
		_fail("lobby_kicked")

func _fail(reason: String) -> void:
	failed.emit(reason)
	if peer:
		peer.close()

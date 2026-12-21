class_name NetOptions
extends Resource
## Every option host() and join() understand, as a Resource you can edit in the inspector, save as
## a .tres, or build in code. Dictionaries with the same keys still work everywhere.
##
##   var o := NetOptions.new(); o.port = 47001; o.latency_ms = 120
##   Roomcode.host(NetENetTransport.new(), o)

@export_group("ENet")
@export var port := 47000              ## host and join
@export var address := "127.0.0.1"     ## join only
@export var max_peers := 16            ## host only (Steam: lobby size, default 8 there)

@export_group("WebRTC")
@export var signal_url := ""           ## empty = project setting roomcode/signal_url
@export var app_key := ""              ## empty = project setting roomcode/app_key (usage metering on Roomcode Cloud)
@export var code := ""                 ## join: 6-character room code, or a Steam lobby id
@export_enum("all", "relay") var ice_policy := "all"   ## "relay" forces every packet through TURN

@export_group("Public tables")
@export var public := ""               ## host: list this table under this pool, so strangers can join with `quick`. The addon adds "-r<PROTOCOL_VERSION>" to the pool name
@export var from := ""                 ## host: the room code of the table this one replaces; followers searching with `follow` find it first. Kept only when that room vouches for this address
@export var quick: Array[String] = []  ## join: seat me at the best listed table in these pools, first one preferred (no code needed). Fails with "no_public_room" when none fits
@export var avoid: Array[String] = []  ## join with `quick`: room codes not to try (up to 8)
@export var follow := ""               ## join with `quick`: try the table hosted with `from` = this code first
@export var connect_timeout_s := 30.0   ## join: give up when no data channel opens within this many seconds of the joined frame (0 = never); fails with "timeout"

@export_group("Steam")
@export_enum("private", "friends", "public", "invisible") var lobby_type := "friends"
@export var app_id := 480              ## your Steam App ID; 480 is Valve's development sandbox

@export_group("Lag simulator")
@export var lag_sim := true            ## wrap the peer so the settings below apply (zero = pass-through)
@export var latency_ms := 0.0          ## one-way
@export var jitter_ms := 0.0
@export_range(0.0, 1.0) var loss := 0.0
@export_range(0.0, 1.0) var duplicate := 0.0

func to_dict() -> Dictionary:
	var d := {
		"port": port, "address": address, "max_peers": max_peers,
		"code": code, "ice_policy": ice_policy, "lobby_type": lobby_type, "app_id": app_id,
		"public": public, "from": from, "quick": quick, "avoid": avoid, "follow": follow, "connect_timeout_s": connect_timeout_s,
		"lag_sim": lag_sim, "latency_ms": latency_ms, "jitter_ms": jitter_ms, "loss": loss, "duplicate": duplicate,
	}
	if signal_url != "":
		d["signal_url"] = signal_url
	if app_key != "":
		d["app_key"] = app_key
	return d

## Accepts a NetOptions, a Dictionary, or null; always returns a Dictionary the transports read.
static func to_dictionary(opts) -> Dictionary:
	if opts is NetOptions:
		return (opts as NetOptions).to_dict()
	if opts is Dictionary:
		return opts
	if opts == null:
		return {}
	push_error("roomcode: options must be a NetOptions or a Dictionary, got %s" % type_string(typeof(opts)))
	return {}

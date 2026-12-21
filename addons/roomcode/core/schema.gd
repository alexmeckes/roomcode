class_name NetSchema
## Wire constants shared by every peer. Changing anything here bumps PROTOCOL_VERSION.

const PROTOCOL_VERSION := 8   # 8: host-issued prop epochs, correlated grab replies, cohold grant tokens and PROP_SYNC

## Channel layout. One transfer mode per channel so it maps onto WebRTC data channels.
const CH_RPC := 0        # Godot @rpc traffic
const CH_SNAPSHOT := 1   # unreliable
const CH_EVENT := 2      # reliable
const CH_VOICE := 3      # unreliable
const CHANNEL_COUNT := 4

## Packet types (first byte of every raw packet).
enum Packet {
	SNAPSHOT = 1,
	PING = 2,
	PONG = 3,
	HELLO = 4,       # client -> host: protocol version, name
	WELCOME = 5,     # host -> client: your peer id, tick, level, static signature, world_bound
	READY = 6,       # client -> host: [u8 ready] lobby readiness
	PEER_LIST = 7,   # host -> all: [u16 n]{[u32 id][string name][u8 ready][u8 state]}
	KICKED = 8,      # host -> one: [string reason]; the peer leaves
	SPAWN = 10,
	DESPAWN = 11,
	GRAB = 20,
	GRAB_ACK = 21,
	GRAB_DENIED = 22,
	RELEASE = 23,
	REST = 24,
	COHOLD_TARGET = 25,
	RELEASE_END = 26,   # releaser -> host: [tick u32][request u32][pos][quat]
	HANDBACK = 27,      # host -> releaser: canonical prop descriptor, naming the retired request
	COHOLD_UPDATE = 28, # host -> all: canonical prop descriptor, including per-holder request/token
	COHOLD_RELEASE = 29,# holder -> host: [tick u32][request u32][velocity hint]
	LEVEL_CHANGE = 30,   # host -> all: [u8 index][u16 generation]
	LEVEL_READY = 31,    # client -> host: [u16 generation]
	LATE_JOIN = 32,
	STATE_SET = 34,     # authority -> host -> all: [u16 n]{[string key][bytes value]} (NetState)
	STATE_REQUEST = 35, # client -> host: same body; applied if the host's validate callback allows
	ANIM_TRIGGER = 36,  # owner -> host -> all: [string name] one-shot animation (NetAnimation)
	BODY_SYNC = 37,     # host -> one: [u32 tick][state][status bytes] a NetBody's state for a peer that joined
	PROP_SYNC = 38,     # host -> one: canonical prop descriptor, even when SIMULATING (epoch bootstrap)
	EVENT = 39,         # named event: [u32 origin][u32 to][string name][bytes args]
	VOICE = 40,
	INPUT = 41,         # client -> host, CH_SNAPSHOT: [u16 seq][u8 n][n x bits, newest first][axes s8] (NetInput)
}

## Entity-scoped event ranges: dispatched straight to the entity named by the u16 after the type.
static func is_entity_event(type: int) -> bool:
	return (type >= Packet.GRAB and type <= Packet.COHOLD_RELEASE) or (type >= Packet.STATE_SET and type <= Packet.PROP_SYNC)

## Prop snapshot entry subtypes (first byte of a PROP entry body).
enum PropEntry { BODY = 0, COHOLD_TARGET = 1 }

## Entity kinds carried in snapshots.
enum Kind { PROP = 0, PLAYER = 1, TRANSFORM = 2, STATE = 3, BODY = 4 }

## Prop states. Mirrors section 8 of the research report.
enum PropState { AT_REST = 0, SIMULATING = 1, HELD = 2, RELEASED = 3, CO_HELD = 4 }

## Quantization. Position is int16 centimetres inside +-WORLD_BOUND; velocities int16 mm/s.
const POS_SCALE := 100.0
const VEL_SCALE := 1000.0
const ANGVEL_SCALE := 100.0
const QUAT_SCALE := 32767.0
const S16_MAX := 32767.0
const S16_MIN := -32768.0
const S24_MAX := 8388607.0
const S24_MIN := -8388608.0
const ANGLE_SCALE := 65536.0 / TAU   ## one angle (2D states): a full turn in a u16

const DEFAULT_SIGNAL_URL := "wss://signal.roomcode.dev"

static func world_bound() -> float:
	return float(ProjectSettings.get_setting("roomcode/world_bound", 300.0))

## Do 2D positions and the SPAWN position need int24 per axis? Only when roomcode/world_bound is past
## what int16 centimetres hold (327.67 m). Every peer must agree, so it comes from the project setting;
## WELCOME carries the host's, and a joining peer that disagrees leaves ("world_bound_mismatch"),
## since it would misparse every SPAWN.
static func wide_positions() -> bool:
	return wide_for(world_bound())

## wide_positions() for a given world bound (the host's, from WELCOME).
static func wide_for(bound: float) -> bool:
	return bound > S16_MAX / POS_SCALE

## A coordinate on the wire's cm grid, rounded as NetPacketWriter.put_pos rounds it.
static func snap_cm(v: float) -> float:
	return roundf(v * POS_SCALE) / POS_SCALE

static func tick_rate() -> int:
	return int(ProjectSettings.get_setting("roomcode/tick_rate", 30))

## Project setting roomcode/tick_mode: "free" (the default) or "after_physics"; see NetTime. Unset,
## the deprecated roomcode/tick_in_physics = true still selects "after_physics" (with a warning).
static func tick_mode() -> String:
	var m := String(ProjectSettings.get_setting("roomcode/tick_mode", ""))
	if m == "":
		if bool(ProjectSettings.get_setting("roomcode/tick_in_physics", false)):
			push_warning("roomcode: roomcode/tick_in_physics is deprecated; set roomcode/tick_mode=\"after_physics\" instead")
			return "after_physics"
		return "free"
	if m != "free" and m != "after_physics":
		push_error("roomcode: roomcode/tick_mode is \"%s\"; use \"free\" or \"after_physics\" (running free)" % m)
		return "free"
	return m

## Deprecated: tick_mode() is "after_physics".
static func tick_in_physics() -> bool:
	return tick_mode() == "after_physics"

## Project setting roomcode/interpolation_delay_ticks (default 3). With roomcode/interpolation
## "adaptive" (the default): the delay each peer's render clock starts at (never below
## NetRenderClock.FLOOR) before it moves, at a bounded rate, to what the measured jitter needs, and the
## delay an entity draws at behind its own buffer while no snapshot from its peer has reached that
## clock yet (a pose set by an event). With "fixed": the render delay itself. Either way, a
## NetTransform whose own interpolation_delay_ticks is >= 0 keeps that fixed delay instead.
static func interpolation_delay_ticks() -> int:
	return int(ProjectSettings.get_setting("roomcode/interpolation_delay_ticks", 3))

## Project setting roomcode/interpolation: "adaptive" (the default) or "fixed"; see NetRenderClock.
## "fixed" is the opt-out: a constant interpolation_delay_ticks behind each buffer's arrival clock.
static func interpolation() -> String:
	var m := String(ProjectSettings.get_setting("roomcode/interpolation", "adaptive"))
	if m != "fixed" and m != "adaptive":
		push_error("roomcode: roomcode/interpolation is \"%s\"; use \"adaptive\" or \"fixed\" (using adaptive)" % m)
		return "adaptive"
	return m

## Signaling Worker for the WebRTC transport (project setting roomcode/signal_url); the hosted one by default.
static func signal_url() -> String:
	return String(ProjectSettings.get_setting("roomcode/signal_url", DEFAULT_SIGNAL_URL))

## App key sent to the signaling Worker for usage metering (project setting roomcode/app_key).
static func app_key() -> String:
	return String(ProjectSettings.get_setting("roomcode/app_key", ""))

static func snapshot_byte_cap() -> int:
	return int(ProjectSettings.get_setting("roomcode/snapshot_byte_cap", 1200))

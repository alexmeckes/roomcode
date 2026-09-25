extends RigidBody3D
## A ball of the bodies sample. On the host it takes the colour of the last pusher that touched it;
## that colour slot is the ball's NetBody status byte (write_status / read_status / apply_status), so
## a client recolours it in the frame its drawn motion reaches the touch, not a render delay early.

const COLORS: Array[Color] = [Color(0.85, 0.85, 0.8), Color(0.9, 0.3, 0.25), Color(0.25, 0.55, 0.95),
	Color(0.3, 0.8, 0.35), Color(0.95, 0.75, 0.2), Color(0.7, 0.35, 0.85), Color(0.2, 0.8, 0.8), Color(0.95, 0.5, 0.7)]

var slot := 0   ## the colour slot of the last pusher that touched it (0: nobody yet)
var _mat := StandardMaterial3D.new()

## A colour slot's colour.
static func color(i: int) -> Color:
	return COLORS[posmod(i, COLORS.size())]

func _ready() -> void:
	($Mesh as MeshInstance3D).material_override = _mat
	_mat.albedo_color = color(0)
	body_entered.connect(_on_body_entered)

func _on_body_entered(other: Node) -> void:
	var nb := other.get_node_or_null("NetBody") as NetBody
	if Roomcode.is_host and nb and nb.spawn_args.size() > 0:
		apply_status(nb.spawn_args[0])

## Host, NetBody: the status bytes of this tick's snapshot.
func write_status(w: NetPacketWriter) -> void:
	w.put_u8(slot)

## Clients, NetBody: parse what write_status wrote.
func read_status(r: NetPacketReader) -> Variant:
	return r.get_u8()

## Clients, NetBody: the status in force at the drawn tick (the host calls it on a touch).
func apply_status(s: Variant) -> void:
	slot = int(s)
	_mat.albedo_color = color(slot)

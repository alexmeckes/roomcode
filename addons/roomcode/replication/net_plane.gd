class_name NetPlane
## Helpers for things locked to a plane (a side view, a top-down table): NetBody and NetTransform
## with `plane` set send 2D state (NetPacketWriter.put_body_state_2d) and rebuild the 3D pose with
## these. A plane is one of the constants below; the normal is the axis the thing never moves along
## and the only one it turns about. In-plane coordinates: XY (x, y), XZ (x, z), YZ (y, z). Angles are
## right-handed about the normal (+Z, +Y, +X).
## The depth along the normal and a base rotation (the one the node had in _ready) are the same on
## every peer, so only the in-plane position and the angle about the normal travel: the pose is
## Quaternion(normal, angle) * base at in-plane position + depth * normal.

const NONE := 0   ## not locked: full 3D state
const XY := 1     ## side view: moves in X and Y, turns about Z
const XZ := 2     ## top down: moves in X and Z, turns about Y
const YZ := 3     ## moves in Y and Z, turns about X

## The axis a thing in `plane` never moves along (Vector3.ZERO for NONE).
static func normal(plane: int) -> Vector3:
	match plane:
		XY: return Vector3(0, 0, 1)
		XZ: return Vector3(0, 1, 0)
		YZ: return Vector3(1, 0, 0)
	return Vector3.ZERO

## The in-plane coordinates of `v`.
static func to_2d(plane: int, v: Vector3) -> Vector2:
	match plane:
		XZ: return Vector2(v.x, v.z)
		YZ: return Vector2(v.y, v.z)
	return Vector2(v.x, v.y)

## Back to 3D: in-plane coordinates `v` at `depth` along the normal.
static func from_2d(plane: int, v: Vector2, depth: float) -> Vector3:
	match plane:
		XZ: return Vector3(v.x, depth, v.y)
		YZ: return Vector3(depth, v.x, v.y)
	return Vector3(v.x, v.y, depth)

## The component of `v` along the normal.
static func depth(plane: int, v: Vector3) -> float:
	return v.dot(normal(plane))

## The angle of `q` about the normal, in [-PI, PI] (the twist: whatever `q` turns about other axes
## is dropped). For a node that only turned about the normal since its base rotation, pass
## q * base.inverse().
static func twist(plane: int, q: Quaternion) -> float:
	var n := normal(plane)
	return wrapf(2.0 * atan2(Vector3(q.x, q.y, q.z).dot(n), q.w), -PI, PI)

## The rotation by `angle` about the normal.
static func rotation(plane: int, angle: float) -> Quaternion:
	return Quaternion(normal(plane), angle)

## Locks a rigid body to `plane`: no motion along the normal, no rotation about the in-plane axes.
static func lock_body(rb: RigidBody3D, plane: int) -> void:
	match plane:
		XY:
			rb.axis_lock_linear_z = true
			rb.axis_lock_angular_x = true
			rb.axis_lock_angular_y = true
		XZ:
			rb.axis_lock_linear_y = true
			rb.axis_lock_angular_x = true
			rb.axis_lock_angular_z = true
		YZ:
			rb.axis_lock_linear_x = true
			rb.axis_lock_angular_y = true
			rb.axis_lock_angular_z = true

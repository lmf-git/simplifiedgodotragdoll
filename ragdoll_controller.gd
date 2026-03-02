class_name RagdollController
extends Node

## Manages transitions between animation and ragdoll physics.
## Also configures humanoid joint limits at startup (Mixamo rig).

signal ragdoll_started
signal ragdoll_stopped

@export var skeleton_path: NodePath = ^"../Skeleton3D"
@export var animation_player_path: NodePath = ^"../AnimationPlayer"
@export var idle_animation: String = ""

var is_ragdoll_active: bool = false

var _skeleton: Skeleton3D = null
var _animation_player: AnimationPlayer = null


func _ready() -> void:
	_skeleton = get_node_or_null(skeleton_path) as Skeleton3D
	_animation_player = get_node_or_null(animation_player_path) as AnimationPlayer

	if not _skeleton:
		push_error("RagdollController: Skeleton3D not found at '%s'." % skeleton_path)
		return

	var bones := _get_physical_bones()
	print("RagdollController ready — skeleton: %s, physical bones found: %d" % [_skeleton.name, bones.size()])

	_configure_joints()


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

func start_ragdoll(impulse: Vector3 = Vector3.ZERO) -> void:
	if is_ragdoll_active or not _skeleton:
		return

	is_ragdoll_active = true

	if _animation_player and _animation_player.is_playing():
		_animation_player.stop()

	# In Godot 4.1+, PhysicalBoneSimulator3D is the preferred entry point.
	# Skeleton3D.physical_bones_start_simulation() proxies to it, but calling
	# the simulator directly is more reliable.
	var sim := _skeleton.get_node_or_null(^"PhysicalBoneSimulator3D")
	if sim and sim.has_method(&"physical_bones_start_simulation"):
		sim.physical_bones_start_simulation()
	else:
		_skeleton.physical_bones_start_simulation()

	print("Simulation started — simulator: ", sim)

	if impulse != Vector3.ZERO:
		await get_tree().physics_frame
		_apply_impulse_to_all_bones(impulse)

	ragdoll_started.emit()


func stop_ragdoll() -> void:
	if not is_ragdoll_active or not _skeleton:
		return

	is_ragdoll_active = false

	var sim := _skeleton.get_node_or_null(^"PhysicalBoneSimulator3D")
	if sim and sim.has_method(&"physical_bones_stop_simulation"):
		sim.physical_bones_stop_simulation()
	else:
		_skeleton.physical_bones_stop_simulation()

	if _animation_player and not idle_animation.is_empty():
		if _animation_player.has_animation(idle_animation):
			_animation_player.play(idle_animation)

	ragdoll_stopped.emit()


func apply_explosion_force(origin: Vector3, force: float = 500.0, radius: float = 5.0) -> void:
	if not is_ragdoll_active or not _skeleton:
		return

	for bone_body in _get_physical_bones():
		var dir := bone_body.global_position - origin
		var distance := dir.length()
		if distance < radius and distance > 0.001:
			var strength := (1.0 - distance / radius) * force
			bone_body.apply_central_impulse(dir.normalized() * strength)


func apply_hit_force(bone_name: String, force: Vector3, spread_radius: float = 0.5) -> void:
	if not is_ragdoll_active or not _skeleton:
		return

	var hit_bone := _find_physical_bone(bone_name)
	if not hit_bone:
		push_warning("RagdollController: PhysicalBone3D for '%s' not found." % bone_name)
		return

	hit_bone.apply_central_impulse(force)

	for bone_body in _get_physical_bones():
		if bone_body == hit_bone:
			continue
		var dist := bone_body.global_position.distance_to(hit_bone.global_position)
		if dist < spread_radius:
			bone_body.apply_central_impulse(force * (1.0 - dist / spread_radius) * 0.4)


# ---------------------------------------------------------------------------
# Joint configuration — mass / damping per bone
# ---------------------------------------------------------------------------
#
# Sets mass/damping/swing/twist on every bone at ready-time (before simulation
# starts), then realigns joint_offset so CONE_TWIST frames have zero initial
# deviation in bind pose.
# ---------------------------------------------------------------------------

func _configure_joints() -> void:
	for bone_body in _get_physical_bones():
		_apply_bone_profile(bone_body, bone_body.bone_name)
	_fix_cone_twist_joint_offsets()
	_setup_self_collision()


func _apply_bone_profile(bone: PhysicalBone3D, bname: String) -> void:
	# Default physics — overridden per region below.
	bone.linear_damp  = 1.5
	bone.angular_damp = 8.0

	# swing / twist in radians, bias in 0..1.
	# These are written to the PhysicalBone3D before simulation starts so
	# they override whatever is baked into character.tscn.
	var swing := 0.30
	var twist := 0.25
	var apply_constraints := true

	# --- Root (Hips): heaviest segment, high angular_damp resists backward tilt ---
	if bname.ends_with("Hips"):
		bone.mass         = 20.0
		bone.linear_damp  = 2.0
		bone.angular_damp = 30.0
		apply_constraints = false  # root bone has no meaningful parent joint

	# --- Lumbar / thoracic spine ---
	elif bname.ends_with("Spine") or bname.ends_with("Spine1"):
		bone.mass         = 5.0
		bone.linear_damp  = 2.0
		bone.angular_damp = 20.0
		swing = 0.20; twist = 0.20

	elif bname.ends_with("Spine2"):
		bone.mass         = 4.0
		bone.linear_damp  = 2.0
		bone.angular_damp = 20.0
		swing = 0.17; twist = 0.17

	# --- Neck ---
	elif bname.ends_with("Neck"):
		bone.mass         = 1.5
		bone.angular_damp = 24.0
		swing = 0.20; twist = 0.20

	# --- Head ---
	elif bname.ends_with("Head"):
		bone.mass         = 5.0
		bone.angular_damp = 24.0
		swing = 0.17; twist = 0.13

	# --- Clavicles ---
	elif bname.ends_with("LeftShoulder") or bname.ends_with("RightShoulder"):
		bone.mass = 1.5
		swing = 0.35; twist = 0.35

	# --- Upper arms ---
	elif bname.ends_with("LeftArm") or bname.ends_with("RightArm"):
		bone.mass = 2.0
		swing = 0.80; twist = 0.80

	# --- Forearms ---
	elif bname.ends_with("LeftForeArm") or bname.ends_with("RightForeArm"):
		bone.mass = 1.2
		swing = 0.60; twist = 0.35

	# --- Hands ---
	elif bname.ends_with("LeftHand") or bname.ends_with("RightHand"):
		bone.mass         = 0.4
		bone.angular_damp = 6.0
		swing = 0.50; twist = 0.35

	# --- Thighs ---
	elif bname.ends_with("LeftUpLeg") or bname.ends_with("RightUpLeg"):
		bone.mass         = 8.0
		bone.angular_damp = 10.0
		swing = 0.50; twist = 0.30

	# --- Shins (knees flex significantly, minimal twist) ---
	elif bname.ends_with("LeftLeg") or bname.ends_with("RightLeg"):
		bone.mass = 4.0
		swing = 0.50; twist = 0.10

	# --- Feet ---
	elif bname.ends_with("LeftFoot") or bname.ends_with("RightFoot"):
		bone.mass         = 1.2
		bone.angular_damp = 6.0
		swing = 0.30; twist = 0.20

	# --- Toes / fingers ---
	else:
		bone.mass         = 0.2
		bone.linear_damp  = 3.0
		bone.angular_damp = 15.0
		swing = 0.20; twist = 0.15

	if apply_constraints:
		bone.set("cone_twist_joint/swing_span", swing)
		bone.set("cone_twist_joint/twist_span", twist)
		bone.set("joint_constraints/bias", 0.5)


func _fix_cone_twist_joint_offsets() -> void:
	# The "Create Physical Skeleton" wizard builds joint_offset with identity
	# rotation (fine for PIN joints, which ignore rotation).  For CONE_TWIST the
	# two reference frames must be co-aligned in world space at bind pose, or the
	# solver sees a large initial violation and explodes.
	#
	# Fix: joint_offset.basis = parent_global_basis⁻¹ × child_global_basis × body_offset.basis
	# This makes both frames point in the same world direction at rest → 0° initial deviation.
	var bones := _get_physical_bones()
	var bone_map: Dictionary = {}
	for b in bones:
		bone_map[b.bone_name] = b

	for b in bones:
		var bone_idx  := _skeleton.find_bone(b.bone_name)
		var parent_idx := _skeleton.get_bone_parent(bone_idx)
		if parent_idx < 0:
			continue
		var parent_phys: PhysicalBone3D = bone_map.get(_skeleton.get_bone_name(parent_idx))
		if not parent_phys:
			continue

		var parent_basis: Basis = parent_phys.global_transform.basis
		var child_basis:  Basis = b.global_transform.basis
		var body_basis:   Basis = b.body_offset.basis

		var aligned: Basis = (parent_basis.inverse() * child_basis * body_basis).orthonormalized()
		b.joint_offset = Transform3D(aligned, b.joint_offset.origin)


func _setup_self_collision() -> void:
	var bones := _get_physical_bones()

	# Build name→body map for fast lookup.
	var bone_map: Dictionary = {}
	for bone in bones:
		bone_map[bone.bone_name] = bone

	# Layer 2 (bit 1) is the ragdoll self-collision layer.
	# Bones remain on layer 1 so they still interact with the environment.
	for bone in bones:
		bone.collision_layer |= 2
		bone.collision_mask  |= 2

	# Exclude direct parent-child pairs — they're already linked by joints and
	# their capsules overlap by design. Every other pair can collide freely.
	for bone in bones:
		var bone_idx := _skeleton.find_bone(bone.bone_name)
		var parent_idx := _skeleton.get_bone_parent(bone_idx)
		if parent_idx < 0:
			continue
		var parent_phys: PhysicalBone3D = bone_map.get(
				_skeleton.get_bone_name(parent_idx))
		if parent_phys:
			PhysicsServer3D.body_add_collision_exception(
					bone.get_rid(), parent_phys.get_rid())


# ---------------------------------------------------------------------------
# Private helpers
# ---------------------------------------------------------------------------

func _apply_impulse_to_all_bones(impulse: Vector3) -> void:
	var bones := _get_physical_bones()
	if bones.is_empty():
		return
	var per_bone := impulse / bones.size()
	for bone_body in bones:
		# Small fixed jitter so each bone tumbles slightly differently.
		var jitter := Vector3(
			randf_range(-0.5, 0.5),
			randf_range(-0.2, 0.5),
			randf_range(-0.5, 0.5)
		)
		bone_body.apply_central_impulse(per_bone + jitter)


func _get_physical_bones() -> Array[PhysicalBone3D]:
	var result: Array[PhysicalBone3D] = []
	if _skeleton:
		_collect_physical_bones(_skeleton, result)
	return result


func _collect_physical_bones(node: Node, result: Array[PhysicalBone3D]) -> void:
	for child in node.get_children():
		if child is PhysicalBone3D:
			result.append(child)
		if child.get_child_count() > 0:
			_collect_physical_bones(child, result)


func _find_physical_bone(bone_name: String) -> PhysicalBone3D:
	for bone_body in _get_physical_bones():
		if bone_body.name == "Physical Bone " + bone_name or bone_body.name == bone_name:
			return bone_body
	return null

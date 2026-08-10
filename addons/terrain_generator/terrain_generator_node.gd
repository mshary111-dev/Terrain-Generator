@tool
extends Node3D
class_name TerrainGenerator3D

@export_group("Chunk Settings")
@export var chunk_size: int = 32:
	set(val):
		chunk_size = maxi(val, 8)
		_request_rebuild()
@export var height_scale: float = 10.0:
	set(val):
		height_scale = val
		_request_rebuild()
@export var view_distance: int = 4
@export var unload_distance: int = 6

@export_group("Noise Settings")
@export var noise: FastNoiseLite:
	set(val):
		if noise and noise.changed.is_connected(_on_noise_changed):
			noise.changed.disconnect(_on_noise_changed)
		noise = val
		if noise:
			noise.changed.connect(_on_noise_changed)
		_request_rebuild()

@export_group("Material")
@export var terrain_material: Material:
	set(val):
		terrain_material = val
		_apply_material()

@export_group("Collision")
@export var use_collision: bool = false:
	set(val):
		use_collision = val
		_update_all_collision()
@export_flags_3d_physics var collision_layer: int = 1
@export_flags_3d_physics var collision_mask: int = 1

@export_group("Scatter")
@export var enable_scatter: bool = true:
	set(val):
		enable_scatter = val
		if enable_scatter:
			_scatter_all()
		else:
			_clear_scatter()
@export var scatter_seed: int = 12345:
	set(val):
		scatter_seed = val
		if enable_scatter:
			_scatter_all()
@export var scatter_groups: Array[ScatterGroup] = []:
	set(val):
		scatter_groups = val
		if enable_scatter:
			_scatter_all()

@export_group("Performance")
@export var update_every: float = 0.15
@export var work_in_editor: bool = true

@export_group("Buttons")
@export var auto_update: bool = true
@export var generate_button: bool = false:
	set(val):
		if val:
			generate_terrain()
		generate_button = false
@export var clear_button: bool = false:
	set(val):
		if val:
			_clear_all()
		clear_button = false
@export var rescatter_button: bool = false:
	set(val):
		if val:
			_scatter_all()
		rescatter_button = false

# ===================== RUNTIME =====================
var chunks: Dictionary = {}                 # Vector2i → MeshInstance3D
var collision_bodies: Dictionary = {}       # Vector2i → StaticBody3D
var scatter_containers: Dictionary = {}     # Vector2i → Node3D
var _scatter_root: Node3D
var _mesh_cache: Dictionary = {}            # PackedScene → Mesh
var _timer: float = 0.0
var _last_chunk := Vector2i(999999, 999999)
var _needs_rebuild := false

# Pre-allocated buffers (reused across chunks)
var _vertices: PackedVector3Array
var _uvs: PackedVector2Array
var _normals: PackedVector3Array
var _indices: PackedInt32Array
var _heights: PackedFloat32Array


func _ready() -> void:
	if noise == null:
		noise = FastNoiseLite.new()
		noise.frequency = 0.03
		noise.noise_type = FastNoiseLite.TYPE_PERLIN

	if not noise.changed.is_connected(_on_noise_changed):
		noise.changed.connect(_on_noise_changed)

	_ensure_buffers()

	if not Engine.is_editor_hint():
		generate_terrain()


func _process(delta: float) -> void:
	if Engine.is_editor_hint() and not work_in_editor:
		return

	if _needs_rebuild and auto_update:
		_needs_rebuild = false
		generate_terrain()
		return

	_timer += delta
	if _timer >= update_every:
		_timer = 0.0
		_update_chunks()


func _on_noise_changed() -> void:
	_request_rebuild()


func _request_rebuild() -> void:
	if auto_update:
		_needs_rebuild = true


func _ensure_buffers() -> void:
	var size := chunk_size
	var vert_count := size * size
	var idx_count := (size - 1) * (size - 1) * 6

	if _vertices.size() != vert_count:
		_vertices.resize(vert_count)
		_uvs.resize(vert_count)
		_normals.resize(vert_count)
		_heights.resize(vert_count)
	if _indices.size() != idx_count:
		_indices.resize(idx_count)


# ===================== CORE =====================
func generate_terrain() -> void:
	_clear_all()
	_ensure_buffers()
	_update_chunks(true)


func _clear_all() -> void:
	for c in chunks.values():
		if is_instance_valid(c):
			c.queue_free()
	chunks.clear()

	for b in collision_bodies.values():
		if is_instance_valid(b):
			b.queue_free()
	collision_bodies.clear()

	_clear_scatter()
	_last_chunk = Vector2i(999999, 999999)


func _update_chunks(force := false) -> void:
	if not is_inside_tree():
		return

	var pos := _get_player_pos()
	var current := Vector2i(
		floori(pos.x / (chunk_size - 1)),
		floori(pos.z / (chunk_size - 1))
	)

	if not force and current == _last_chunk:
		return
	_last_chunk = current

	# Load new chunks
	for z in range(current.y - view_distance, current.y + view_distance + 1):
		for x in range(current.x - view_distance, current.x + view_distance + 1):
			var key := Vector2i(x, z)
			if not chunks.has(key):
				_create_chunk(key)
				if enable_scatter:
					_scatter_chunk(key)

	# Unload far chunks
	var to_remove: Array[Vector2i] = []
	for key in chunks:
		if abs(key.x - current.x) > unload_distance or abs(key.y - current.y) > unload_distance:
			to_remove.append(key)

	for key in to_remove:
		_remove_chunk(key)


func _create_chunk(key: Vector2i) -> void:
	var mesh_inst := _build_mesh(key)
	add_child(mesh_inst)
	if Engine.is_editor_hint():
		mesh_inst.owner = get_tree().edited_scene_root
	chunks[key] = mesh_inst

	if use_collision:
		_create_collision(key)


func _remove_chunk(key: Vector2i) -> void:
	if chunks.has(key):
		var c = chunks[key]
		if is_instance_valid(c):
			c.queue_free()
		chunks.erase(key)

	if collision_bodies.has(key):
		var b = collision_bodies[key]
		if is_instance_valid(b):
			b.queue_free()
		collision_bodies.erase(key)

	_remove_scatter(key)


# ===================== MESH =====================
func _build_mesh(key: Vector2i) -> MeshInstance3D:
	var size := chunk_size
	var ox := key.x * (size - 1)
	var oz := key.y * (size - 1)

	_ensure_buffers()

	# Generate heights + vertices + normals in one tight pass
	var inv_size := 1.0 / float(size - 1)
	var i := 0
	for z in size:
		var wz := float(oz + z)
		var uv_z := float(z) * inv_size
		for x in size:
			var wx := float(ox + x)
			var h := noise.get_noise_2d(wx, wz) * height_scale
			_heights[i] = h
			_vertices[i] = Vector3(wx, h, wz)
			_uvs[i] = Vector2(float(x) * inv_size, uv_z)

			# Approximate normal (cheap & good enough for terrain)
			var hx := noise.get_noise_2d(wx + 1.0, wz) * height_scale
			var hz := noise.get_noise_2d(wx, wz + 1.0) * height_scale
			_normals[i] = Vector3(h - hx, 1.0, h - hz).normalized()
			i += 1

	# Indices (can be generated once and reused if size never changes, but size can change)
	var idx := 0
	for z in size - 1:
		var row := z * size
		for x in size - 1:
			var base := row + x
			_indices[idx]     = base
			_indices[idx + 1] = base + size
			_indices[idx + 2] = base + 1
			_indices[idx + 3] = base + 1
			_indices[idx + 4] = base + size
			_indices[idx + 5] = base + size + 1
			idx += 6

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _vertices
	arrays[Mesh.ARRAY_NORMAL] = _normals
	arrays[Mesh.ARRAY_TEX_UV] = _uvs
	arrays[Mesh.ARRAY_INDEX]  = _indices

	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)

	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.name = "Chunk_%d_%d" % [key.x, key.y]
	if terrain_material:
		mi.material_override = terrain_material
	return mi


# ===================== COLLISION =====================
func _create_collision(key: Vector2i) -> void:
	var size := chunk_size
	var ox := key.x * (size - 1)
	var oz := key.y * (size - 1)

	# Re-use heights if we just built the mesh for this chunk
	# (in practice we rebuild heights here for simplicity & correctness)
	_ensure_buffers()
	var i := 0
	for z in size:
		var wz := float(oz + z)
		for x in size:
			var wx := float(ox + x)
			_heights[i] = noise.get_noise_2d(wx, wz) * height_scale
			i += 1

	var shape := HeightMapShape3D.new()
	shape.map_width = size
	shape.map_depth = size
	shape.map_data = _heights.duplicate()   # must own its data

	var body := StaticBody3D.new()
	body.name = "Col_%d_%d" % [key.x, key.y]
	body.collision_layer = collision_layer
	body.collision_mask = collision_mask
	# HeightMapShape3D is centered on the body origin
	body.position = Vector3(
		ox + (size - 1) * 0.5,
		0.0,
		oz + (size - 1) * 0.5
	)

	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)

	add_child(body)
	if Engine.is_editor_hint():
		body.owner = get_tree().edited_scene_root
		col.owner = get_tree().edited_scene_root

	collision_bodies[key] = body


func _update_all_collision() -> void:
	for b in collision_bodies.values():
		if is_instance_valid(b):
			b.queue_free()
	collision_bodies.clear()

	if not use_collision:
		return

	for key in chunks:
		_create_collision(key)


# ===================== SCATTER =====================
func _ensure_scatter_root() -> void:
	if is_instance_valid(_scatter_root):
		return
	_scatter_root = Node3D.new()
	_scatter_root.name = "ScatterRoot"
	add_child(_scatter_root)
	if Engine.is_editor_hint():
		_scatter_root.owner = get_tree().edited_scene_root


func _clear_scatter() -> void:
	if is_instance_valid(_scatter_root):
		_scatter_root.queue_free()
	_scatter_root = null
	scatter_containers.clear()
	_mesh_cache.clear()


func _remove_scatter(key: Vector2i) -> void:
	if scatter_containers.has(key):
		var c = scatter_containers[key]
		if is_instance_valid(c):
			c.queue_free()
		scatter_containers.erase(key)


func _scatter_all() -> void:
	_clear_scatter()
	if not enable_scatter:
		return
	for key in chunks:
		_scatter_chunk(key)


func _scatter_chunk(key: Vector2i) -> void:
	if not enable_scatter or scatter_groups.is_empty():
		return

	_ensure_scatter_root()
	_remove_scatter(key)

	var container := Node3D.new()
	container.name = "S_%d_%d" % [key.x, key.y]
	_scatter_root.add_child(container)
	if Engine.is_editor_hint():
		container.owner = get_tree().edited_scene_root
	scatter_containers[key] = container

	var size := chunk_size
	var ox := float(key.x * (size - 1))
	var oz := float(key.y * (size - 1))
	var area := float((size - 1) * (size - 1))
	var size_f := float(size - 1)

	var rng := RandomNumberGenerator.new()
	rng.seed = hash(Vector3i(key.x, key.y, scatter_seed))

	for group in scatter_groups:
		if group == null or group.scenes.is_empty() or group.density <= 0.0:
			continue

		var count := int(area * group.density)
		if count <= 0:
			continue

		if group.use_multimesh and group.scenes.size() == 1:
			_scatter_multimesh(container, group, count, ox, oz, size_f, rng)
		else:
			_scatter_instances(container, group, count, ox, oz, size_f, rng)


func _get_cached_mesh(scene: PackedScene) -> Mesh:
	if _mesh_cache.has(scene):
		return _mesh_cache[scene]

	var temp = scene.instantiate()
	var mesh: Mesh = null
	if temp is MeshInstance3D:
		mesh = temp.mesh
	else:
		for c in temp.get_children():
			if c is MeshInstance3D:
				mesh = c.mesh
				break
	temp.queue_free()

	_mesh_cache[scene] = mesh
	return mesh


func _scatter_multimesh(container: Node3D, group: ScatterGroup, count: int,
		ox: float, oz: float, size_f: float, rng: RandomNumberGenerator) -> void:

	var scene: PackedScene = group.scenes[0]
	var mesh := _get_cached_mesh(scene)
	if mesh == null:
		_scatter_instances(container, group, count, ox, oz, size_f, rng)
		return

	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = mesh
	mm.instance_count = count

	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	container.add_child(mmi)
	if Engine.is_editor_hint():
		mmi.owner = get_tree().edited_scene_root

	var valid := 0
	var max_slope := group.max_slope_degrees
	var check_slope := max_slope < 89.0
	var min_h := group.min_height
	var max_h := group.max_height
	var align := group.align_to_normal
	var rand_rot := group.random_rotation
	var scale_var := group.scale_variation

	for i in count:
		var lx := rng.randf() * size_f
		var lz := rng.randf() * size_f
		var wx := ox + lx
		var wz := oz + lz
		var h := noise.get_noise_2d(wx, wz) * height_scale

		if h < min_h or h > max_h:
			continue

		if check_slope:
			var h1 := noise.get_noise_2d(wx + 1.0, wz) * height_scale
			var h2 := noise.get_noise_2d(wx, wz + 1.0) * height_scale
			var slope := rad_to_deg(atan(maxf(absf(h1 - h), absf(h2 - h))))
			if slope > max_slope:
				continue

		var xform := Transform3D(Basis(), Vector3(wx, h, wz))

		if align:
			var n := _estimate_normal(wx, wz)
			var b := Basis()
			b.y = n
			b.x = b.y.cross(Vector3.FORWARD).normalized()
			if b.x.length_squared() < 0.0001:
				b.x = b.y.cross(Vector3.RIGHT).normalized()
			b.z = b.x.cross(b.y).normalized()
			xform.basis = b

		if rand_rot:
			xform = xform.rotated_local(Vector3.UP, rng.randf() * TAU)

		if scale_var > 0.0:
			var s := 1.0 + rng.randf_range(-scale_var, scale_var)
			xform = xform.scaled(Vector3(s, s, s))

		mm.set_instance_transform(valid, xform)
		valid += 1

	mm.instance_count = valid


func _scatter_instances(container: Node3D, group: ScatterGroup, count: int,
		ox: float, oz: float, size_f: float, rng: RandomNumberGenerator) -> void:

	var max_slope := group.max_slope_degrees
	var check_slope := max_slope < 89.0
	var min_h := group.min_height
	var max_h := group.max_height
	var align := group.align_to_normal
	var rand_rot := group.random_rotation
	var scale_var := group.scale_variation
	var scenes := group.scenes
	var scene_count := scenes.size()

	for i in count:
		var lx := rng.randf() * size_f
		var lz := rng.randf() * size_f
		var wx := ox + lx
		var wz := oz + lz
		var h := noise.get_noise_2d(wx, wz) * height_scale

		if h < min_h or h > max_h:
			continue

		if check_slope:
			var h1 := noise.get_noise_2d(wx + 1.0, wz) * height_scale
			var h2 := noise.get_noise_2d(wx, wz + 1.0) * height_scale
			var slope := rad_to_deg(atan(maxf(absf(h1 - h), absf(h2 - h))))
			if slope > max_slope:
				continue

		var scene: PackedScene = scenes[rng.randi() % scene_count]
		if scene == null:
			continue

		var inst = scene.instantiate()
		container.add_child(inst)
		if Engine.is_editor_hint():
			inst.owner = get_tree().edited_scene_root

		inst.position = Vector3(wx, h, wz)

		if align:
			var n := _estimate_normal(wx, wz)
			var b := Basis()
			b.y = n
			b.x = b.y.cross(Vector3.FORWARD).normalized()
			if b.x.length_squared() < 0.0001:
				b.x = b.y.cross(Vector3.RIGHT).normalized()
			b.z = b.x.cross(b.y).normalized()
			inst.transform.basis = b

		if rand_rot:
			inst.rotate_object_local(Vector3.UP, rng.randf() * TAU)

		if scale_var > 0.0:
			var s := 1.0 + rng.randf_range(-scale_var, scale_var)
			inst.scale = Vector3(s, s, s)


# ===================== HELPERS =====================
func _get_player_pos() -> Vector3:
	var vp := get_viewport()
	if vp:
		var cam := vp.get_camera_3d()
		if cam:
			return cam.global_position

	var player := get_tree().get_first_node_in_group("player")
	if player:
		return player.global_position

	return global_position


func _estimate_normal(wx: float, wz: float) -> Vector3:
	var h  := noise.get_noise_2d(wx, wz) * height_scale
	var hx := noise.get_noise_2d(wx + 1.0, wz) * height_scale
	var hz := noise.get_noise_2d(wx, wz + 1.0) * height_scale
	return Vector3(h - hx, 1.0, h - hz).normalized()


func _apply_material() -> void:
	for c in chunks.values():
		if is_instance_valid(c):
			c.material_override = terrain_material

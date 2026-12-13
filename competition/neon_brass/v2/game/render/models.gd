class_name Models
extends RefCounted
## 3D model loading for EntityVisual / WorldView (#16). Reads "model.*" ids from
## art_manifest.json (CC0 Kenney packs under assets/models/, see ASSETS.md). Every lookup
## returns {} / null when a model is missing so callers keep the procedural primitives.
##
## Entry fields (all optional except path):
##   path         glTF scene (.glb)
##   height       target height in tiles (units), or
##   fit          largest footprint side as a fraction of the entity footprint (buildings)
##   yaw          degrees about +Y applied after load; EntityVisual models face +X
##   recolor      {material name: "#rrggbb"} faction palette for the pack's flat materials
##   team         [material names] replaced by the owner's team colour (glowing trim)
##   team_glow    {material name: energy} dark glass lit in the team colour
##   vertex_color [material names] whose colour comes from the mesh's vertex colours
##                (one-material characters, see assets/tools/blender/nb_characters.py)
##   emit         {material name: ["#rrggbb", energy]} fixed-colour glowing surfaces
##   parts        [{path, pos: [x, y, z] in footprint units, yaw, size (fraction of footprint)}]
##   rim          {intensity, power, base} team rim light on a unit (default 0.4, 3.4, look base)
##   anims        {idle, move, work, attack: animation names} (skinned characters)
##   stride       tiles covered by one cycle of the `move` clip: its speed then follows the
##                unit's real speed (no foot sliding)
##   shot_clip    true = the `attack` clip is one shot's recoil: it plays once per shot fired
##   carry        [x, y, z] carried-brass crate, as fractions of the unit height
##   hand         {path, bone, pos, rot, size} prop held in a bone (infantry weapon)
##   turret       {path, pos: [x, y, z] in height units, yaw, size} rotating tank turret, or
##                {node} = a named node of the unit's own scene that becomes the turret
##                (pivots about that node's origin; a "Muzzle" marker node sets the barrel tip)
##   legs         {nodes: [names], swing: degrees, stride: tiles per cycle, max_rate: cycles/s}
##                rigid leg nodes of a walker, swung about their own origins (the hips) in
##                code while the unit moves
##   center       false = keep the model's own origin (models authored about their footprint
##                centre with the base at y = 0); default true recentres on the bounds
##   height       (buildings) visual height for the health bar and baked shadow, if the
##                bounds would overstate it (masts)
##   legacy       the entry used instead when the bespoke models are switched off
##                (`-- --look-off=models`, Look feature "models"): the Kenney kit stand-in
## Marker nodes in a building scene named "Vent*" add steam vents (same as `vents`).

static var enabled := true
static var _mesh_cache := {}

static func entry(id: String) -> Dictionary:
	if not enabled:
		return {}
	var e := Art.entry(id)
	if e.get("legacy") is Dictionary and not Look.on("models"):
		e = e.legacy
	var p := str(e.get("path", ""))
	if p == "" or not ResourceLoader.exists(p):
		return {}
	return e

## First id in `ids` with a loadable model ({} if none).
static func first(ids: Array) -> Dictionary:
	for id in ids:
		var e := entry(id)
		if not e.is_empty():
			return e
	return {}

static func scene(p: String) -> Node3D:
	if p == "" or not ResourceLoader.exists(p):
		return null
	var ps := Art.res(p) as PackedScene
	var n: Node3D = ps.instantiate() as Node3D if ps else null
	if n:
		Mats.adapt_model(n)   # compat-equivalent colours on Metal (#25)
	return n

## Bounds of every mesh under `n`, in n's local space.
static func bounds(n: Node3D) -> AABB:
	var box := AABB()
	var first_box := true
	var inv := n.global_transform.affine_inverse() if n.is_inside_tree() else Transform3D.IDENTITY
	for c in n.find_children("*", "MeshInstance3D", true, false):
		var mi: MeshInstance3D = c
		var xf := _rel(mi, n) if not n.is_inside_tree() else inv * mi.global_transform
		var b: AABB = xf * mi.get_aabb()
		box = b if first_box else box.merge(b)
		first_box = false
	return box

static func _rel(c: Node3D, root: Node3D) -> Transform3D:
	var xf := Transform3D.IDENTITY
	var n: Node = c
	while n != root and n is Node3D:
		xf = (n as Node3D).transform * xf
		n = n.get_parent()
	return xf

## Load `p`, centre its footprint on the origin with the base at y = 0, scale it so its height
## is `height` (if > 0) or its largest footprint side is `fit_size`, then rotate by `yaw_deg`.
## Returns a holder node (scale/yaw live on the holder, the instance keeps its own transform).
## `center` false keeps the model's own origin (see the `center` entry field).
static func placed(p: String, height: float, fit_size: float, yaw_deg: float = 0.0, center := true) -> Node3D:
	var inst := scene(p)
	if inst == null:
		return null
	var holder := Node3D.new()
	holder.name = p.get_file().get_basename()
	holder.add_child(inst)
	var b := bounds(inst)
	var s := 1.0
	if height > 0.0:
		s = height / maxf(b.size.y, 0.01)
	elif fit_size > 0.0:
		s = fit_size / maxf(maxf(b.size.x, b.size.z), 0.01)
	if center:
		var c := b.get_center()
		inst.position -= Vector3(c.x, b.position.y, c.z)
	holder.scale = Vector3.ONE * s
	holder.rotation.y = deg_to_rad(yaw_deg)
	return holder

## Faction palette (`recolor`), glowing surfaces (`emit`: {name: ["#rrggbb", energy]}) and team
## colour (`team`) on the pack's named materials, from a manifest entry. Returns
## [[MeshInstance3D, surface, glow material], ...] for the team/emit surfaces so EntityVisual can
## dim them on construction sites and remembered buildings.
static func paint(n: Node3D, e: Dictionary, team: Color) -> Array:
	var recolor: Dictionary = e.get("recolor", {})
	var emit: Dictionary = e.get("emit", {})
	var team_names: Array = e.get("team", [])
	var team_energy := float(e.get("team_energy", 1.3))
	var team_glow: Dictionary = e.get("team_glow", {})   # {name: energy}: team-tinted glass
	var vcol: Array = e.get("vertex_color", [])
	var glow: Array = []
	for c in n.find_children("*", "MeshInstance3D", true, false):
		var mi: MeshInstance3D = c
		if mi.mesh == null:
			continue
		for i in mi.mesh.get_surface_count():
			var m := mi.mesh.surface_get_material(i)
			var nm := m.resource_name if m else ""
			var mat: Material = null
			if nm in team_names:
				mat = Mats.emissive(team, team_energy, Color(team.r, team.g, team.b) * 0.35)
				glow.append([mi, i, mat])
			elif team_glow.has(nm):
				mat = Mats.emissive(team, float(team_glow[nm]), Color(0.02, 0.03, 0.05))
				glow.append([mi, i, mat])
			elif emit.has(nm):
				var es: Array = emit[nm]
				var ec := Color(str(es[0]))
				mat = Mats.emissive(ec, float(es[1]) if es.size() > 1 else 1.3, ec * 0.4)
				glow.append([mi, i, mat])
			elif nm in vcol:
				mat = _vertex_paint()
			elif recolor.has(nm):
				var spec = recolor[nm]
				var col := Color(str(spec[0] if spec is Array else spec))
				var rough := float(spec[1]) if spec is Array and spec.size() > 1 else 0.45
				var metal := float(spec[2]) if spec is Array and spec.size() > 2 else 0.6
				mat = Mats.metal(col, rough, metal)
			if mat:
				mi.set_surface_override_material(i, mat)
	return glow

static var _vpaint: StandardMaterial3D

## Matte material showing the vertex colours. They hold the palette's sRGB values as they
## are: Metal shows them unconverted, like Mats.col material colours; GL decodes them, like
## its material colours.
static func _vertex_paint() -> StandardMaterial3D:
	if _vpaint == null:
		_vpaint = StandardMaterial3D.new()
		_vpaint.vertex_color_use_as_albedo = true
		_vpaint.vertex_color_is_srgb = not Mats.rd
		_vpaint.roughness = 0.7
	return _vpaint

const KIT_SHADER := preload("res://render/kit/kit_night.gdshader")
const KIT_FADE_SHADER := preload("res://render/kit/kit_night_fade.gdshader")
static var _kit_cache := {}

## Night material for a City Kit mesh (see kit/kit_night.gdshaderinc), sampling the pack
## colormap of `src` (the mesh's own material). `tint.a` > 0 recolours the lit windows.
static func kit_material(src: Material, seed: float, tint: Color = Color(0, 0, 0, 0), fade := false) -> ShaderMaterial:
	var tex: Texture2D = (src as BaseMaterial3D).albedo_texture if src is BaseMaterial3D else null
	var key := "%s|%.1f|%s|%s" % [tex.resource_path if tex else "-", seed, tint.to_html(), fade]
	if not _kit_cache.has(key):
		var m := ShaderMaterial.new()
		m.shader = KIT_FADE_SHADER if fade else KIT_SHADER
		if tex:
			m.set_shader_parameter("colormap", Mats.tex(tex))   # compat-equivalent on Metal (#25)
		m.set_shader_parameter("seed", seed)
		m.set_shader_parameter("tint", tint)
		_kit_cache[key] = m
	return _kit_cache[key]

## First mesh of a single-mesh scene (city kit buildings) with its transform, cached.
## Returns [Mesh, Transform3D, AABB] or [] if missing.
static func mesh_of(p: String) -> Array:
	if _mesh_cache.has(p):
		return _mesh_cache[p]
	var out: Array = []
	var inst := scene(p)
	if inst:
		var mis := inst.find_children("*", "MeshInstance3D", true, false)
		if mis.size() > 0:
			var mi: MeshInstance3D = mis[0]
			var xf := _rel(mi, inst)
			out = [mi.mesh, xf, xf * mi.get_aabb()]
		inst.free()
	_mesh_cache[p] = out
	return out

## Replace rigidly-weighted skinned meshes under `n` (Kenney Mini Characters: every vertex on
## one bone) by per-bone static meshes riding BoneAttachment3Ds. Used on GL Compatibility,
## which re-skins each animated character with transform feedback every frame (~0.4 ms each
## on Apple GL); rigid parts only move nodes. Meshes with blended weights are left skinned.
static var _rigid_cache := {}

static func rigidify(n: Node3D) -> void:
	for c in n.find_children("*", "MeshInstance3D", true, false):
		var mi: MeshInstance3D = c
		if mi.skin == null or mi.mesh == null or mi.mesh.get_surface_count() != 1:
			continue
		var sk := mi.get_node_or_null(mi.skeleton) as Skeleton3D
		if sk == null:
			continue
		var parts := _rigid_parts(mi.mesh, mi.skin, sk)
		if parts.is_empty():
			continue
		var mat := mi.get_surface_override_material(0)
		for bp in parts:
			var ba := BoneAttachment3D.new()
			ba.bone_name = sk.get_bone_name(int(bp[0]))
			sk.add_child(ba)
			var pm := MeshInstance3D.new()
			pm.name = "%s_%s" % [mi.name, ba.bone_name]
			pm.mesh = bp[1]
			if mat:
				pm.set_surface_override_material(0, mat)
			ba.add_child(pm)
		mi.get_parent().remove_child(mi)
		mi.free()

## [[bone index, ArrayMesh in bone space], ...], cached per mesh; [] if any vertex is blended.
static func _rigid_parts(mesh: Mesh, skin: Skin, sk: Skeleton3D) -> Array:
	var key := mesh.get_instance_id()
	if _rigid_cache.has(key):
		return _rigid_cache[key]
	var out: Array = []
	_rigid_cache[key] = out
	var a := mesh.surface_get_arrays(0)
	var verts: PackedVector3Array = a[Mesh.ARRAY_VERTEX]
	var norms: PackedVector3Array = a[Mesh.ARRAY_NORMAL]
	var uvs: PackedVector2Array = a[Mesh.ARRAY_TEX_UV] if a[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
	var cols: PackedColorArray = a[Mesh.ARRAY_COLOR] if a[Mesh.ARRAY_COLOR] != null else PackedColorArray()
	var bones: PackedInt32Array = a[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = a[Mesh.ARRAY_WEIGHTS]
	var idx: PackedInt32Array = a[Mesh.ARRAY_INDEX] if a[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
	var nv := verts.size()
	if nv == 0 or bones.size() < nv or idx.is_empty():
		return out
	var k := bones.size() / nv
	for i in nv:
		if weights[i * k] < 0.999:
			return out
	# skin bind -> skeleton bone and bind pose
	var bind_bone := {}
	var bind_pose := {}
	for b in skin.get_bind_count():
		var bone := skin.get_bind_bone(b)
		if bone < 0:
			bone = sk.find_bone(skin.get_bind_name(b))
		bind_bone[b] = bone
		bind_pose[b] = skin.get_bind_pose(b)
	var groups := {}   # bind -> PackedInt32Array of triangle-corner indices
	for t in range(0, idx.size(), 3):
		var b := bones[idx[t] * k]
		if not groups.has(b):
			groups[b] = PackedInt32Array()
		groups[b].append_array([idx[t], idx[t + 1], idx[t + 2]])
	var src_mat := mesh.surface_get_material(0)
	for b in groups:
		if int(bind_bone.get(b, -1)) < 0:
			out.clear()
			return out
		var xf: Transform3D = bind_pose[b]
		var nb := xf.basis.inverse().transposed()
		var remap := {}
		var pv := PackedVector3Array()
		var pn := PackedVector3Array()
		var pu := PackedVector2Array()
		var pc := PackedColorArray()
		var pi := PackedInt32Array()
		for v in groups[b]:
			if not remap.has(v):
				remap[v] = pv.size()
				pv.append(xf * verts[v])
				pn.append((nb * norms[v]).normalized() if norms.size() == nv else Vector3.UP)
				if uvs.size() == nv:
					pu.append(uvs[v])
				if cols.size() == nv:
					pc.append(cols[v])
			pi.append(remap[v])
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = pv
		arr[Mesh.ARRAY_NORMAL] = pn
		if pu.size() == pv.size():
			arr[Mesh.ARRAY_TEX_UV] = pu
		if pc.size() == pv.size():
			arr[Mesh.ARRAY_COLOR] = pc
		arr[Mesh.ARRAY_INDEX] = pi
		var am := ArrayMesh.new()
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		am.surface_set_material(0, src_mat)
		out.append([int(bind_bone[b]), am])
	return out

static func v3(a: Variant, fallback := Vector3.ZERO) -> Vector3:
	if a is Array and a.size() >= 3:
		return Vector3(float(a[0]), float(a[1]), float(a[2]))
	return fallback

class_name Mats
extends RefCounted
## Cached procedural materials. Keeps the material count small (batching) and
## gives one place to swap in textured materials when assets arrive.

static var _cache: Dictionary = {}
static var fog_materials: Array[ShaderMaterial] = []

const NEON_SHADER := preload("res://render/shaders/neon.gdshader")

## True on the Metal/Vulkan renderers (mobile, forward_plus), false on the gl_compatibility
## fallback the look was first tuned on (#25). Used for the few values that render
## differently between the two; see WorldView.compat_curve().
static var rd: bool = RenderingServer.get_current_rendering_method() != "gl_compatibility"
## compat shades metals closer to diffuse than the RD renderers do: brass units read tan
## there and dark maroon on Metal at the same metallic. 0.75x sits between the 0.5x (too
## pale) and 1.0x (too dark) captures against the compat frames (#25).
const RD_METALLIC := 0.75

## Material colour as gl_compatibility shows it. compat feeds StandardMaterial3D colours and
## `source_color` shader uniforms to lighting without sRGB -> linear conversion; the RD
## renderers convert them. Pre-encoding them on RD gives the lit result the palette was tuned
## against (e.g. barracks roofs lavender, not black; brass tan, not maroon). Identity on compat.
static func col(c: Color) -> Color:
	return Color(c.linear_to_srgb(), c.a) if rd else c

## Texture on a 3D material / Sprite3D as compat samples it (#25): compat does not sRGB-decode
## them, the RD renderers do, so on RD an sRGB-re-encoded copy gives the compat result (brass
## nodes orange, not dark red). Cached per texture. Use for 3D only; 2D/UI keeps the original.
## Identity on compat and on the headless dummy renderer (no image to read).
static func tex(t: Texture2D) -> Texture2D:
	if not rd or t == null:
		return t
	var key := "_tex%d" % t.get_instance_id()
	if not _cache.has(key):
		var img := t.get_image()
		if img == null:
			return t
		if img.is_compressed():
			img.decompress()
		img.clear_mipmaps()
		img.convert(Image.FORMAT_RGBA8)
		img.linear_to_srgb()
		img.generate_mipmaps()
		_cache[key] = ImageTexture.create_from_image(img)
	return _cache[key]

static func texs(a: Array) -> Array:
	return a.map(func(t): return tex(t))

## A loaded model scene (glTF etc.) as compat shows it: on RD, duplicates each
## StandardMaterial3D under `root` with col() / tex() applied (albedo, emission). Call once
## per instanced model; materials are cached per source material.
static func adapt_model(root: Node) -> void:
	if not rd:
		return
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		var mesh: Mesh = (mi as MeshInstance3D).mesh
		if mesh == null:
			continue
		for i in mesh.get_surface_count():
			var m: Material = (mi as MeshInstance3D).get_surface_override_material(i)
			if m == null:
				m = mesh.surface_get_material(i)
			if m is StandardMaterial3D:
				(mi as MeshInstance3D).set_surface_override_material(i, _adapted(m))

static func _adapted(m: StandardMaterial3D) -> StandardMaterial3D:
	var key := "_mdl%d" % m.get_instance_id()
	if not _cache.has(key):
		var d: StandardMaterial3D = m.duplicate()
		d.albedo_color = col(m.albedo_color)
		d.albedo_texture = tex(m.albedo_texture)
		d.emission = col(m.emission)
		d.emission_texture = tex(m.emission_texture)
		d.metallic = m.metallic * RD_METALLIC
		_cache[key] = d
	return _cache[key]

static func metal(c: Color, rough: float = 0.4, metallic: float = 0.85) -> StandardMaterial3D:
	var key := "metal%s%.2f%.2f" % [c.to_html(), rough, metallic]
	if not _cache.has(key):
		var m := StandardMaterial3D.new()
		m.albedo_color = col(c)
		m.roughness = rough
		m.metallic = metallic * (RD_METALLIC if rd else 1.0)
		m.metallic_specular = 0.6
		_cache[key] = m
	return _cache[key]

static func matte(c: Color, rough: float = 0.8) -> StandardMaterial3D:
	return metal(c, rough, 0.0)

static func glow(c: Color, energy: float = 2.0) -> StandardMaterial3D:
	var key := "glow%s%.2f" % [c.to_html(), energy]
	if not _cache.has(key):
		var m := StandardMaterial3D.new()
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		m.albedo_color = col(Color(c.r * energy, c.g * energy, c.b * energy))
		_cache[key] = m
	return _cache[key]

## Lit surface that also emits (screens, visors, sign boxes)
static func emissive(c: Color, energy: float = 1.5, base: Color = Color(0.05, 0.05, 0.06)) -> StandardMaterial3D:
	var key := "emis%s%.2f%s" % [c.to_html(), energy, base.to_html()]
	if not _cache.has(key):
		var m := StandardMaterial3D.new()
		m.albedo_color = col(base)
		m.emission_enabled = true
		m.emission = col(c)
		m.emission_energy_multiplier = energy
		m.roughness = 0.3
		_cache[key] = m
	return _cache[key]

## Additive, unshaded, billboard-able: projectiles, flashes, sparks.
static func additive(c: Color, billboard: bool = false, tex: Texture2D = null) -> StandardMaterial3D:
	var key := "add%s%s%s" % [c.to_html(), billboard, tex]
	if not _cache.has(key):
		var m := StandardMaterial3D.new()
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
		m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		m.albedo_color = col(c)
		m.no_depth_test = false
		m.disable_receive_shadows = true
		m.cull_mode = BaseMaterial3D.CULL_DISABLED
		m.vertex_color_use_as_albedo = true
		if tex:
			m.albedo_texture = tex
		if billboard:
			m.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
			m.billboard_keep_scale = true
		_cache[key] = m
	return _cache[key]

## Per-instance additive (we animate its alpha) — not cached.
static func additive_unique(c: Color, billboard: bool = true) -> StandardMaterial3D:
	var m: StandardMaterial3D = additive(c, billboard).duplicate()
	return m

static func neon(c: Color, intensity: float = 2.5, flicker: float = 0.0, seed: float = 0.0, fog: bool = false) -> ShaderMaterial:
	var key := "neon%s%.2f%.2f%.1f%s" % [c.to_html(), intensity, flicker, seed, fog]
	if not _cache.has(key):
		var m := ShaderMaterial.new()
		m.shader = NEON_SHADER
		m.set_shader_parameter("color", col(c))
		m.set_shader_parameter("intensity", intensity)
		m.set_shader_parameter("flicker", flicker)
		m.set_shader_parameter("seed", seed)
		m.set_shader_parameter("fog_enabled", 1.0 if fog else 0.0)
		if fog:
			fog_materials.append(m)
		_cache[key] = m
	return _cache[key]

const SIGN_SHADER := preload("res://render/shaders/sign.gdshader")
const SIGN_DIR := "res://assets/props/neon_brass_concept/"
## Painted street signs cut from the concept art (#49, ASSETS.md "AI-generated"):
## [file, light colour, light energy scale, neon?]. Plates get a dim warm pool.
const SIGNS := [
	["sign_gearworks", Color(0.15, 0.95, 1.0), 1.0, true],
	["sign_steam_baths", Color(1.0, 0.2, 0.75), 1.0, true],
	["sign_brass_and_sons", Color(1.0, 0.8, 0.55), 0.45, false],
	["sign_noodles", Color(1.0, 0.5, 0.18), 1.0, true],
	["sign_telegraph", Color(0.15, 0.95, 1.0), 1.0, true],
	["sign_boilers", Color(1.0, 0.8, 0.55), 0.45, false],
	["sign_oil_24h", Color(1.0, 0.7, 0.2), 1.0, true],
]

## Material for SIGNS[i]; one per sign (they share nothing but the shader). Returns null if
## the texture is missing, so callers can fall back to a neon box.
static func sign_mat(i: int, flicker: float, seed: float) -> ShaderMaterial:
	var path: String = SIGN_DIR + SIGNS[i][0] + ".png"
	if not ResourceLoader.exists(path):
		return null
	var m := ShaderMaterial.new()
	m.shader = SIGN_SHADER
	m.set_shader_parameter("tex", load(path))
	m.set_shader_parameter("plate", 0.5 if SIGNS[i][3] else 0.85)
	m.set_shader_parameter("glow", 3.0 if SIGNS[i][3] else 0.0)
	m.set_shader_parameter("flicker", flicker)
	m.set_shader_parameter("seed", seed)
	return m

const RIM_SHADER := preload("res://render/shaders/rim.gdshader")

## Team-coloured fresnel outline, used as GeometryInstance3D.material_overlay on units.
static func rim(c: Color, intensity: float = 2.2) -> ShaderMaterial:
	var key := "rim%s%.2f" % [c.to_html(), intensity]
	if not _cache.has(key):
		var m := ShaderMaterial.new()
		m.shader = RIM_SHADER
		m.set_shader_parameter("color", col(c))
		m.set_shader_parameter("intensity", intensity)
		# look (#49): a little flat team light on the whole part, so units read against
		# the dark street now that the glowing disc under them is gone
		m.set_shader_parameter("base", 0.16 if Look.on("discs") else 0.0)
		_cache[key] = m
	return _cache[key]

const UNIT_BASE_SHADER := preload("res://render/shaders/unit_base.gdshader")

## Contact shadow + thin team ring under a unit (#49, Look "discs"). ring 0 = shadow only.
static func unit_base(c: Color, ring: float = 0.85, shadow: float = 0.6) -> ShaderMaterial:
	var key := "ubase%s%.2f%.2f" % [c.to_html(), ring, shadow]
	if not _cache.has(key):
		var m := ShaderMaterial.new()
		m.shader = UNIT_BASE_SHADER
		m.render_priority = -110   # under the ink / mist pass
		m.set_shader_parameter("color", col(c))
		m.set_shader_parameter("ring", ring)
		m.set_shader_parameter("shadow", shadow)
		_cache[key] = m
	return _cache[key]

static func soft_dot_texture() -> Texture2D:
	if not _cache.has("_softdot"):
		var g := Gradient.new()
		g.set_color(0, Color(1, 1, 1, 1))
		g.set_color(1, Color(1, 1, 1, 0))
		g.add_point(0.25, Color(1, 1, 1, 0.75))
		var t := GradientTexture2D.new()
		t.gradient = g
		t.fill = GradientTexture2D.FILL_RADIAL
		t.fill_from = Vector2(0.5, 0.5)
		t.fill_to = Vector2(0.5, 0.0)
		t.width = 64
		t.height = 64
		_cache["_softdot"] = t
	return _cache["_softdot"]

## CC0 ambientCG surface maps (#33), see assets/terrain/ambientcg/SOURCE.txt.
const SURF := "res://assets/terrain/ambientcg/"

static func surface(name: String) -> Texture2D:
	var key := "_surf" + name
	if not _cache.has(key):
		_cache[key] = load(SURF + name + ".jpg")
	return _cache[key]

## Texture slots shared by tower.gdshaderinc users (city blocks, Suits HQ glass).
static func tower_textures(m: ShaderMaterial) -> void:
	m.set_shader_parameter("wall_albedo", surface("Concrete034_1K-JPG_Color"))
	m.set_shader_parameter("wall_normal", surface("Concrete034_1K-JPG_NormalGL"))
	m.set_shader_parameter("roof_albedo", surface("MetalPlates006_1K-JPG_Color"))
	m.set_shader_parameter("roof_normal", surface("MetalPlates006_1K-JPG_NormalGL"))

const CONCEPT_GROUND := "res://assets/terrain/neon_brass_concept/"

static func ground_textures(m: ShaderMaterial) -> void:
	m.set_shader_parameter("asphalt_albedo", surface("Asphalt031_1K-JPG_Color"))
	m.set_shader_parameter("asphalt_normal", surface("Asphalt031_1K-JPG_NormalGL"))
	m.set_shader_parameter("asphalt_rough", surface("Asphalt031_1K-JPG_Roughness"))
	m.set_shader_parameter("sidewalk_albedo", surface("Concrete034_1K-JPG_Color"))
	m.set_shader_parameter("sidewalk_normal", surface("Concrete034_1K-JPG_NormalGL"))
	# look-dev (#49): tiling ground paintings made from the concept art, see ASSETS.md
	m.set_shader_parameter("cobble_albedo", load(CONCEPT_GROUND + "ground_cobble.jpg"))
	m.set_shader_parameter("road_albedo", load(CONCEPT_GROUND + "ground_road.jpg"))

const TOWER_SHADER := preload("res://render/shaders/tower.gdshader")

## Dark glass curtain wall with team-coloured lit windows (Suits HQ). Replaces the solid
## emissive slab that read as a flat magenta/cyan block (#33 R7.1).
static func windows(team: Color) -> ShaderMaterial:
	var key := "win%s" % team.to_html()
	if not _cache.has(key):
		var m := ShaderMaterial.new()
		m.shader = TOWER_SHADER
		m.set_shader_parameter("fog_enabled", 0.0)
		m.set_shader_parameter("wall", Vector3(0.05, 0.06, 0.08))
		m.set_shader_parameter("trim", Vector3(team.r, team.g, team.b) * 0.35)
		m.set_shader_parameter("window_density", 0.55)
		m.set_shader_parameter("window_energy", 1.3)
		m.set_shader_parameter("tint", Color(team.r, team.g, team.b, 0.85))
		m.set_shader_parameter("seed", 5.0)
		m.set_shader_parameter("detail", 0.4)
		tower_textures(m)
		_cache[key] = m
	return _cache[key]

static func clear() -> void:
	fog_materials.clear()

class_name WorldView
extends Node3D
## Draws a Sim: night-city terrain, towers, neon, rain/steam, entities, VFX, fog.
## Pure consumer of Sim.view()/events_since() dicts (spec §2/§4) + the map JSON.

const GROUND_SHADER := preload("res://render/shaders/ground.gdshader")
const TOWER_SHADER := preload("res://render/shaders/tower.gdshader")
const TOWER_FADE_SHADER := preload("res://render/shaders/tower_fade.gdshader")
const CHUNK := 8

## Every event that passed the fog / off-screen gate and was drawn (IntentOverlay floaters).
signal event_played(ev: Dictionary, pos: Vector3, owner: int)

var map: Dictionary
var W := 64
var H := 64
var factions: Array = ["hackers", "suits"]
var local_player := 0
var fog_enabled := true

var cam: CameraRig
var vfx: Vfx
var visuals: Dictionary = {}    # id -> EntityVisual
var alpha := 1.0                # interpolation fraction supplied by the driver
var hovered_id := -1

var _fog_img: Image
var _fog_tex: ImageTexture
var _fog_mats: Array[ShaderMaterial] = []
var _visible := PackedByteArray()
var _env: WorldEnvironment
var _rain: CPUParticles3D
var _rng := RandomNumberGenerator.new()
var _vents: Array = []
var fog_version := 0

## Tower fade (#33): in-map city blocks that stand between the camera and a unit or building
## turn see-through above their footprint. Each entry: {meshes: [MeshInstance3D], tank: Node3D
## or null, box: AABB, faded: bool, hold: float}. _tower_at maps a blocked tile to its block.
const FADE_MAX := 6           # blocks faded at once (overlapping transparent towers sort badly)
const FADE_EVERY := 0.15      # seconds between occlusion checks
const FADE_HOLD := 0.6        # a block stays faded this long after its last hit (no flicker)
var fade_towers := true
var _blocks: Array = []
var _tower_at := {}           # Vector2i tile -> block index
var _fade_mats := {}          # opaque tower material -> faded twin
var _fade_t := 0.0
var _max_tower_h := 0.0
## ids of entities still hidden behind a tower that was not faded (cap) -> for OcclusionMarkers
var tower_hidden := {}
var _kit_ready := {}          # kit night materials already wired to this world's fog / fade
## Look-dev pass (#49, render/look.gd): baked light + occlusion texture and its consumers
var lightmap: LightMap
var _look_mats: Array[ShaderMaterial] = []
var _lm_key := ""
var _ink_mat: ShaderMaterial
var _ink_fx: LookInkEffect
var marks: BattleMarks
var _moon: DirectionalLight3D

func setup(p_map: Dictionary, p_factions: Array, p_local: int, p_fog: bool) -> void:
	map = p_map
	W = int(map.get("width", 64))
	H = int(map.get("height", 64))
	factions = p_factions
	local_player = p_local
	fog_enabled = p_fog and p_local >= 0
	_rng.seed = hash(str(map.get("name", "map")))
	Mats.clear()
	_fog_img = Image.create(W, H, false, Image.FORMAT_L8)
	_fog_img.fill(Color(1, 1, 1) if not fog_enabled else Color(0, 0, 0))
	_fog_tex = ImageTexture.create_from_image(_fog_img)
	lightmap = LightMap.new()
	var blocked := PackedByteArray()
	blocked.resize(W * H)
	for y in H:
		for x in W:
			blocked[y * W + x] = 1 if _tile(x, y) == "#" else 0
	lightmap.setup(W, H, blocked)
	_build_environment()
	_build_ground()
	_build_city()
	_build_props()
	_apply_look()
	_build_rain()
	set_rain(bool(Settings.get_value("render", "rain", true)))   # Settings > Rain (#33)
	vfx = Vfx.new()
	add_child(vfx)
	if Look.on("marks") or Look.on("debris"):
		marks = BattleMarks.new()
		add_child(marks)
		vfx.ground_scorch = not Look.on("marks")   # the decals replace the fading sprite
	cam = CameraRig.new()
	cam.bounds = Rect2(0, 0, W, H)
	add_child(cam)
	vfx.shake.connect(func(a): cam.add_shake(a))
	if (Look.on("ink") or Look.on("mist")) and Look.on("inkfx"):
		# compositor effect: one compute pass after the scene pass (cheap on mobile)
		_ink_fx = LookInkEffect.new()
		_ink_fx.ink = 0.9 if Look.on("ink") else 0.0
		_ink_fx.mist = 0.4 if Look.on("mist") else 0.0
		_ink_fx.map_size = Vector2(W, H)
		_ink_fx.fog_enabled = fog_enabled
		_ink_fx.light_tex = lightmap.texture
		_ink_fx.fog_tex = _fog_tex
		_ink_fx.noise_tex = LookPost.noise()
		_ink_fx.camera = cam.camera
		var comp := Compositor.new()
		comp.compositor_effects = [_ink_fx]
		_env.compositor = comp
	elif Look.on("ink") or Look.on("mist"):
		_ink_mat = LookPost.ink_pass(cam.camera)
		_ink_mat.set_shader_parameter("light_tex", lightmap.texture)
		_register_fog(_ink_mat)
	if Look.on("vignette") or Look.on("grain"):
		LookPost.film_overlay(self)
	OcclusionMarkers.attach(self)
	for m in Mats.fog_materials:
		_register_fog(m)
	if not OS.get_cmdline_user_args().has("--no-prewarm"):
		_warm_step = 0

## Bake the light map and hand it (and the look switches) to every world shader.
func _apply_look() -> void:
	if Look.on("lightmap"):
		# moon shadows are baked into the light map; the real shadow pass is switched off
		var to_light := _moon.global_transform.basis.z if _moon.is_inside_tree() else _moon.transform.basis.z
		lightmap.sun_offset = Vector2(to_light.x, to_light.z) / maxf(to_light.y, 0.2)
		var hs := PackedFloat32Array()
		hs.resize(W * H)
		for p in _tower_at:
			hs[p.y * W + p.x] = (_blocks[_tower_at[p]].box as AABB).size.y
		lightmap.heights = hs
		_moon.shadow_enabled = false
		var t0 := Time.get_ticks_msec()
		lightmap.bake()
		if OS.get_cmdline_user_args().has("--look-timing"):
			print("lightmap bake ms: ", Time.get_ticks_msec() - t0)
	else:
		# neutral texture: no light, fully open
		var img := Image.create(1, 1, false, Image.FORMAT_RGBAH)
		img.set_pixel(0, 0, Color(0, 0, 0, 1))
		lightmap.texture = ImageTexture.create_from_image(img)
	for m in _look_mats:
		m.set_shader_parameter("light_tex", lightmap.texture)
		m.set_shader_parameter("look", Look.k("value"))
		m.set_shader_parameter("look_detail", Look.k("detail"))

## Buildings and brass nodes change during a match: restamp them when that set changes.
func _update_lightmap() -> void:
	if not Look.on("lightmap"):
		return
	var rects: Array = []
	var points: Array = []
	var key := PackedStringArray()
	for id in visuals:
		var v: EntityVisual = visuals[id]
		if v.kind == "building" and float(v.data.get("progress", 1.0)) >= 1.0 and not v.last_known:
			var half := v.footprint * 0.5
			var c := Art.team_color(v.owner_id)
			rects.append([Rect2(v.position.x - half, v.position.z - half, v.footprint, v.footprint), c, 0.75 if v.type == "hq" else 0.55, v.height * 0.8])
			key.append("b%d" % id)
		elif v.kind == "building":
			var half := v.footprint * 0.5
			rects.append([Rect2(v.position.x - half, v.position.z - half, v.footprint, v.footprint), Color.BLACK, 0.0])
			key.append("c%d" % id)
		elif v.kind == "resource":
			points.append([Vector2(v.position.x, v.position.z), Art.AMBER, 1.5, 0.9])
			key.append("r%d" % id)
		elif v.kind == "mast":
			points.append([Vector2(v.position.x, v.position.z), v.mast_color(), 2.6, 1.1])
			key.append("m%d_%d" % [id, v.owner_id])
	var ks := ",".join(key)
	if ks == _lm_key:
		return
	_lm_key = ks
	var pt := Perf.t0()
	var t_us := Time.get_ticks_usec()
	lightmap.compose(rects, points)
	Perf.add("lightmap", pt)
	if OS.get_cmdline_user_args().has("--look-timing"):
		print("lightmap compose us: ", Time.get_ticks_usec() - t_us, " rects ", rects.size(), " points ", points.size())

func _register_fog(m: ShaderMaterial) -> void:
	_look_mats.append(m)
	m.set_shader_parameter("fog_tex", _fog_tex)
	m.set_shader_parameter("map_size", Vector2(W, H))
	m.set_shader_parameter("fog_enabled", 1.0 if fog_enabled else 0.0)
	_fog_mats.append(m)

func set_fog_enabled(on: bool) -> void:
	fog_enabled = on
	if _ink_fx:
		_ink_fx.fog_enabled = on
	for m in _fog_mats:
		m.set_shader_parameter("fog_enabled", 1.0 if on else 0.0)

# ------------------------------------------------------------------ environment
func _build_environment() -> void:
	var env := Environment.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.13, 0.08, 0.2)
	sky_mat.sky_horizon_color = Color(0.5, 0.2, 0.45)
	sky_mat.ground_horizon_color = Color(0.3, 0.12, 0.4)
	sky_mat.ground_bottom_color = Color(0.05, 0.08, 0.16)
	sky_mat.sky_curve = 0.12
	sky_mat.ground_curve = 0.06
	sky_mat.sun_angle_max = 1.0
	sky_mat.sky_energy_multiplier = 1.15
	var sky := Sky.new()
	sky.sky_material = sky_mat
	env.sky = sky
	env.background_mode = Environment.BG_SKY
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.42, 0.42, 0.56)
	env.ambient_light_energy = 0.95
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.tonemap_exposure = 1.25
	env.glow_enabled = true
	env.glow_intensity = 0.75
	env.glow_strength = 1.05
	env.glow_bloom = 0.04
	env.glow_hdr_threshold = 1.0
	env.glow_blend_mode = Environment.GLOW_BLEND_MODE_ADDITIVE
	env.set_glow_level(0, 0.0)
	env.set_glow_level(1, 1.0)
	env.set_glow_level(2, 0.8)
	env.set_glow_level(3, 0.6)
	env.set_glow_level(4, 0.3)
	env.fog_enabled = true
	# compat adds its fog colour un-linearised; on Metal the same look needs the sRGB-encoded
	# value (fog then lifts the far city into purple instead of crushing it to black, #25)
	env.fog_light_color = Color(0.313, 0.272, 0.437) if Mats.rd else Color(0.08, 0.06, 0.16)
	env.fog_density = 0.0026   # camera sits CameraRig.DIST_K further out than the old lens
	env.fog_sky_affect = 0.0
	env.adjustment_enabled = true
	env.adjustment_contrast = 1.08
	env.adjustment_saturation = 1.0
	if Mats.rd:
		env.adjustment_color_correction = LookPost.grade_lut() if Look.on("grade") else compat_curve()
	if Look.on("value"):
		# value structure (#49): near-black, neutral street; light only where there is a source.
		# Ambient and moon drop and lose their violet, haze goes deep teal, glow only on neon.
		env.ambient_light_color = Color(0.40, 0.43, 0.455)
		env.ambient_light_energy = 0.46
		sky_mat.sky_top_color = Color(0.07, 0.09, 0.13)
		sky_mat.sky_horizon_color = Color(0.20, 0.22, 0.27)
		sky_mat.ground_horizon_color = Color(0.16, 0.18, 0.22)
		sky_mat.sky_energy_multiplier = 0.9
		env.fog_light_color = Color(0.10, 0.14, 0.19)
		env.fog_density = 0.0016
		env.glow_bloom = 0.0
		env.glow_hdr_threshold = 1.15
		env.glow_intensity = 0.85
		env.tonemap_exposure = 1.2
	_env = WorldEnvironment.new()
	_env.environment = env
	add_child(_env)
	var moon := DirectionalLight3D.new()
	moon.light_color = Color(0.62, 0.68, 1.0)
	moon.light_energy = 0.85
	if Look.on("value"):
		moon.light_color = Color(0.66, 0.76, 0.92)
		moon.light_energy = 0.62
	moon.rotation = Vector3(deg_to_rad(-55), deg_to_rad(30), 0)
	moon.shadow_enabled = true
	moon.directional_shadow_max_distance = 110.0
	# the steeper, longer-throw camera sees one narrow depth band: two cascades cover it and
	# save ~200 shadow draws per frame over four (#33)
	moon.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	add_child(moon)
	_moon = moon

## Renderer look match (#25). The game's look was tuned on gl_compatibility, whose 3D output
## measures as the mobile/forward renderers' output with an sRGB -> linear curve applied
## (darker mids, deeper blacks, more saturated neon; per-pixel error 0.23 -> 0.03 once the
## curve is applied; same on native GL and ANGLE). On Metal/Vulkan this 1D colour-correction
## LUT puts that curve back, so every light, emission and shader value tuned on compat keeps
## its meaning. Float texels so the darks don't band.
static var _curve: ImageTexture

static func compat_curve() -> ImageTexture:
	if _curve == null:
		var img := Image.create(256, 1, false, Image.FORMAT_RGBAF)
		for i in 256:
			var x := i / 255.0
			var y := x / 12.92 if x <= 0.04045 else pow((x + 0.055) / 1.055, 2.4)
			img.set_pixel(i, 0, Color(y, y, y, 1.0))
		_curve = ImageTexture.create_from_image(img)
	return _curve

# ------------------------------------------------------------------ pre-warm
## First-use hitches (#25): a material's shader and pipelines are built the first time it is
## drawn, which stalled the first fights 60-140 ms (cold shader cache, both renderers). On the
## first frame after setup every effect and every unit / building look (both factions, built,
## under construction, remembered) is spawned 8 units under the street below the camera, so
## it is drawn but depth-hidden; WARM_FRAMES later it is all freed. --no-prewarm skips it (A/B).
const WARM_FRAMES := 3
const WARM_DEPTH := -8.0
var _warm_step := -1
var _warm_nodes: Array = []

func _prewarm() -> void:
	if _warm_step == 0:
		_prewarm_spawn()
	elif _warm_step >= WARM_FRAMES:
		for n in _warm_nodes:
			if is_instance_valid(n):
				n.queue_free()
		_warm_nodes.clear()
		_warm_step = -1
		return
	_warm_step += 1

func _prewarm_spawn() -> void:
	var f := cam.focus_tile()
	var at := Vector3(f.x, WARM_DEPTH, f.y)
	var shake := cam._shake
	var before := {}
	for c in vfx.get_children():
		before[c] = true
	for i in 2:
		var c := Art.team_color(i)
		var p := at + Vector3(i * 3.0, 0, 0)
		vfx.bolt(p, p + Vector3(3, 0, 0), c, "laser")
		vfx.bolt(p, p + Vector3(3, 0, 0), Art.LIME, "tesla")
		vfx.bolt(p, p + Vector3(3, 0, 0), Art.AMBER, "shell")
		vfx.muzzle(p, c, 0.5)
		vfx.impact(p, c, 0.4)
		vfx.sparks(p, c, 3, 1.5)
		vfx.pulse(p, c, 1.0, 0.5)
		vfx.arc(p, p + Vector3(2, 0, 0), Art.LIME)
		vfx.click_marker(p, c)
		for ut in ["infantry", "tank", "hq"]:
			vfx.death(p, ut, c)
		if GameData.is_v2():
			vfx.mortar(p, p + Vector3(4, 0, 0), Art.AMBER, c, 0.2)
			vfx.charge(p, p + Vector3(2, 0, 0), c)
			vfx.jam_static(p, 2.0, 1.5)
			vfx.mast_flash(p, c)
			_end_sweep(vfx.sweep(p, 3.0, c))
	vfx.explosion(at, 4.0, Art.team_color(0))
	vfx.steam_burst(at, 4)
	vfx.steam_puff(at)
	vfx.scorch(at, 1.0)
	vfx.smoke(at, 1.0)
	for c in vfx.get_children():
		if not before.has(c):
			_warm_nodes.append(c)
	cam._shake = shake
	# every entity look (ASSETS models included), plus the faded-tower twins
	var types := {}
	if GameData.is_v2():
		# ruleset v2: its own type lists, plus the masts (neutral and both owners)
		types = {"unit": GameData.unit_types(), "building": GameData.building_types(), "mast": ["mast"]}
	else:
		for kind in ["unit", "building"]:
			var d = JSON.parse_string(FileAccess.get_file_as_string("res://data/%ss.json" % kind))
			types[kind] = (d as Dictionary).keys().filter(func(k): return not str(k).begins_with("_")) if d is Dictionary else []
	var n := 0
	for owner in factions.size():
		for kind in types:
			for t in types[kind]:
				if kind != "mast" and GameData.is_v2() and not GameData.faction_has(t, str(factions[owner])):
					continue   # drone (Suits) / sensor (Hackers): not this faction's
				for progress in ([1.0, 0.5] if kind == "building" else [1.0]):
					n += 1
					var e := {"id": -100000 - n, "kind": kind, "type": t, "owner": owner, "x": at.x + (n % 8) * 3.0,
						"y": at.z + (n / 8) * 3.0, "hp": 100, "progress": progress, "carrying": 5}
					var v := EntityVisual.new()
					add_child(v)
					v.setup(e, str(factions[owner]), float(GameData.footprint(t)) if kind == "building" else 1.0)
					v.position.y = WARM_DEPTH
					if kind == "building" and owner == 1 and progress >= 1.0:
						v.set_last_known(true)
					_warm_nodes.append(v)
	var box := BoxMesh.new()
	for m in _fade_mats.values():
		var mi := MeshInstance3D.new()
		mi.mesh = box
		mi.material_override = m
		mi.position = at
		add_child(mi)
		_warm_nodes.append(mi)

# ------------------------------------------------------------------ ground
func _tile(x: int, y: int) -> String:
	if x < 0 or y < 0 or x >= W or y >= H:
		return "#"
	var rows: Array = map.get("tiles", [])
	if y >= rows.size():
		return "."
	var row: String = rows[y]
	return row[x] if x < row.length() else "."

func _build_ground() -> void:
	var mimg := Image.create(W, H, false, Image.FORMAT_RGB8)
	for y in H:
		for x in W:
			var c := _tile(x, y)
			var blocked := 1.0 if c == "#" else 0.0
			var deco := 1.0 if c == "~" else 0.0
			var side := 0.0
			if c != "#":
				for d in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1), Vector2i(1, 1), Vector2i(-1, -1), Vector2i(1, -1), Vector2i(-1, 1)]:
					var nx: int = x + d.x
					var ny: int = y + d.y
					if nx >= 0 and ny >= 0 and nx < W and ny < H and _tile(nx, ny) == "#":
						side = 1.0
			mimg.set_pixel(x, y, Color(blocked, deco, side))
	var mtex := ImageTexture.create_from_image(mimg)
	var mat := ShaderMaterial.new()
	mat.shader = GROUND_SHADER
	mat.set_shader_parameter("map_tex", mtex)
	Mats.ground_textures(mat)
	_register_fog(mat)
	# chunked so each chunk gets its own nearby lights (gl_compatibility per-object light limit)
	var pm := PlaneMesh.new()
	pm.size = Vector2(CHUNK, CHUNK)
	pm.subdivide_width = 0
	pm.subdivide_depth = 0
	for cy in range(0, H, CHUNK):
		for cx in range(0, W, CHUNK):
			var mi := MeshInstance3D.new()
			mi.mesh = pm
			mi.material_override = mat
			mi.position = Vector3(cx + CHUNK * 0.5, 0, cy + CHUNK * 0.5)
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(mi)
	# outer apron so the map edge isn't a void
	var apron := MeshInstance3D.new()
	var ap := PlaneMesh.new()
	ap.size = Vector2(W + 80, H + 80)
	apron.mesh = ap
	apron.position = Vector3(W * 0.5, -0.02, H * 0.5)
	apron.material_override = Mats.matte(Color(0.012, 0.013, 0.02), 0.9) if not Mats.rd else _rd_apron()
	add_child(apron)

## gl_compatibility lights the near-black apron to a flat navy (the moon does it there; the
## same material is black on Metal). Keep that backdrop on the RD renderers with an unshaded
## colour picked to match the compat frames (#25).
func _rd_apron() -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.albedo_color = APRON_RD if not Look.on("value") else Color(0.045, 0.05, 0.07)
	return m

const APRON_RD := Color(0.19, 0.165, 0.35)

# ------------------------------------------------------------------ city
func _components() -> Array:
	var seen := {}
	var comps: Array = []
	for y in H:
		for x in W:
			if _tile(x, y) != "#" or seen.has(Vector2i(x, y)):
				continue
			var comp: Array = []
			var stack: Array = [Vector2i(x, y)]
			seen[Vector2i(x, y)] = true
			while not stack.is_empty():
				var p: Vector2i = stack.pop_back()
				comp.append(p)
				for d in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
					var q: Vector2i = p + d
					if q.x >= 0 and q.y >= 0 and q.x < W and q.y < H and _tile(q.x, q.y) == "#" and not seen.has(q):
						seen[q] = true
						stack.append(q)
			comps.append(comp)
	return comps

func _tower_mat(seed: float, fog: bool) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = TOWER_SHADER
	m.set_shader_parameter("seed", seed)
	m.set_shader_parameter("window_density", 0.3 + _rng.randf() * 0.2)
	Mats.tower_textures(m)
	if fog:
		_register_fog(m)
	else:
		m.set_shader_parameter("fog_enabled", 0.0)
		_look_mats.append(m)
	return m

func _build_city() -> void:
	var box := BoxMesh.new()
	box.size = Vector3.ONE
	var kit := _city_kit()   # CC0 City Kit buildings (#16); {} -> procedural box towers
	var mats := [_tower_mat(1.0, true), _tower_mat(2.0, true), _tower_mat(3.0, true)]
	var neon_cols := [Art.CYAN, Art.MAGENTA, Art.AMBER, Art.VIOLET, Art.LIME]
	var light_budget := 14
	for comp in _components():
		# render-only height (blocked tiles come from the map); drawn 2.5..4.5 so blocks hide less
		# of the street behind them. Same _rng call as before, so the layout is unchanged.
		var h := 2.5 + (_rng.randf_range(2.5, 7.5) - 2.5) * 0.4
		var mn := Vector2i(9999, 9999)
		var mx := Vector2i(-1, -1)
		for p in comp:
			mn = Vector2i(mini(mn.x, p.x), mini(mn.y, p.y))
			mx = Vector2i(maxi(mx.x, p.x), maxi(mx.y, p.y))
		var rect_full: bool = comp.size() == (mx.x - mn.x + 1) * (mx.y - mn.y + 1)
		var mat: ShaderMaterial = mats[_rng.randi() % mats.size()]
		var blk := {"meshes": [], "tank": null, "box": AABB(Vector3(mn.x, 0, mn.y), Vector3(mx.x - mn.x + 1, h, mx.y - mn.y + 1)), "faded": false, "hold": 0.0}
		if not kit.is_empty():
			# kit buildings: own seeded RNG, so the shared _rng sequence (signs, lights, skyline)
			# and the block layout stay exactly as before
			var top := _kit_block(kit, blk, comp, mn, mx, rect_full, h)
			var bb: AABB = blk.box
			bb.size.y = top
			blk.box = bb
			_max_tower_h = maxf(_max_tower_h, top)
		elif rect_full:
			blk.meshes.append(_tower(box, mat, Vector3(mn.x, 0, mn.y), Vector3(mx.x - mn.x + 1, h, mx.y - mn.y + 1)))
		else:
			for p in comp:
				blk.meshes.append(_tower(box, mat, Vector3(p.x, 0, p.y), Vector3(1, h, 1)))
		for p in comp:
			_tower_at[p] = _blocks.size()
		_blocks.append(blk)
		_max_tower_h = maxf(_max_tower_h, h)
		# neon sign on the street-facing side + brass roof tank / pipes
		var cx := (mn.x + mx.x + 1) * 0.5
		var cz := (mn.y + mx.y + 1) * 0.5
		var col: Color = neon_cols[_rng.randi() % neon_cols.size()]
		var sign_h := _rng.randf_range(1.2, minf(h - 0.4, 3.5))
		var vertical := _rng.randf() < 0.5
		var size := Vector3(0.12, 1.6, 0.4) if vertical else Vector3(0.12, 0.35, 1.4)
		var face := _rng.randi() % 4
		var pos := Vector3(cx, sign_h, cz)
		var ext := Vector2((mx.x - mn.x + 1) * 0.5 + 0.08, (mx.y - mn.y + 1) * 0.5 + 0.08)
		match face:
			0: pos.x += ext.x
			1: pos.x -= ext.x
			2:
				pos.z += ext.y
				size = Vector3(size.z, size.y, size.x)
			3:
				pos.z -= ext.y
				size = Vector3(size.z, size.y, size.x)
		var flick := 0.3 if _rng.randf() < 0.3 else 0.0
		var fseed := _rng.randf() * 10.0
		var sign := MeshInstance3D.new()
		var smat: ShaderMaterial = null
		var si := (mn.x * 7 + mn.y * 13 + _blocks.size()) % Mats.SIGNS.size()
		if Look.on("signs"):
			smat = Mats.sign_mat(si, flick, fseed)
		if smat != null:
			# painted sign: a quad that always faces the camera side (south) and leans back
			# toward it. East / west walls carry it as a blade sign; a north wall is hidden
			# from the camera, so that sign moves to the south wall.
			var tex: Texture2D = smat.get_shader_parameter("tex")
			var sw := 2.1
			var sh := sw * tex.get_height() / float(tex.get_width())
			if sh > 1.2:
				sw *= 1.2 / sh
				sh = 1.2
			pos = Vector3(cx, clampf(sign_h, 1.1, 2.2), cz)
			match face:
				0: pos.x += ext.x + sw * 0.5
				1: pos.x -= ext.x + sw * 0.5
				_: pos.z += ext.y + 0.3
			if face < 2:
				# bracket arm from the wall along the top of a blade sign
				var arm := MeshInstance3D.new()
				var am := BoxMesh.new()
				am.size = Vector3(sw + 0.25, 0.05, 0.05)
				arm.mesh = am
				arm.material_override = Mats.metal(Art.BRASS_DARK, 0.5, 0.8)
				arm.position = pos + Vector3(0.1 if face == 1 else -0.1, sh * 0.5 * cos(0.45) + 0.03, -sh * 0.5 * sin(0.45))
				arm.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				add_child(arm)
			var qm := QuadMesh.new()
			qm.size = Vector2(sw, sh)
			sign.mesh = qm
			sign.rotation.x = -0.45
			_register_fog(smat)
			sign.material_override = smat
			col = Mats.SIGNS[si][1]
		else:
			var sm := BoxMesh.new()
			sm.size = size
			sign.mesh = sm
			sign.material_override = Mats.neon(col, 2.6, flick, fseed, true)
		sign.position = pos
		sign.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(sign)
		var sign_out := (pos - Vector3(cx, pos.y, cz)).normalized()
		var sign_e: float = 1.5 * (Mats.SIGNS[si][2] if smat != null else 1.0)
		lightmap.add_light(Vector2(pos.x + sign_out.x * 0.9, pos.z + sign_out.z * 0.9), col, 3.4, sign_e)
		if light_budget > 0 and _rng.randf() < 0.75:
			light_budget -= 1
			var l := OmniLight3D.new()
			l.visible = not Look.on("lightmap")   # the baked pool replaces the real light
			l.light_color = col
			l.light_energy = 1.6
			l.omni_range = 5.5
			l.omni_attenuation = 1.2
			var out := (pos - Vector3(cx, pos.y, cz)).normalized()
			l.position = pos + out * 0.8 - Vector3(0, sign_h * 0.6, 0)
			add_child(l)
		if _rng.randf() < 0.6 and kit.is_empty():   # kit roofs carry their own clutter
			var tank := MeshInstance3D.new()
			var cm := CylinderMesh.new()
			cm.top_radius = 0.3
			cm.bottom_radius = 0.3
			cm.height = 0.7
			tank.mesh = cm
			tank.material_override = Mats.metal(Art.BRASS_DARK, 0.5, 0.8)
			tank.position = Vector3(cx, h + 0.35, cz)
			add_child(tank)
			blk.tank = tank
	# skyline ring outside the playable map (no fog, dimmer)
	var sky_mat := _tower_mat(9.0, false)
	sky_mat.set_shader_parameter("window_density", 0.22)
	for i in 90:
		var side := i % 4
		var t := _rng.randf()
		var depth := _rng.randf_range(1.0, 10.0)
		var w := _rng.randf_range(2.0, 5.0)
		var d := _rng.randf_range(2.0, 5.0)
		var h := _rng.randf_range(4.0, 16.0)
		if side != 0:
			# only the north (far) ring is backdrop; south/west/east sit in or near the frame,
			# so keep them low (2..5). Same _rng call as before.
			h = 2.0 + (h - 4.0) * 0.25
		var p := Vector3.ZERO
		match side:
			0: p = Vector3(t * (W + 16) - 8, 0, -depth - d)
			1: p = Vector3(t * (W + 16) - 8, 0, H + depth)
			2: p = Vector3(-depth - w, 0, t * (H + 16) - 8)
			3: p = Vector3(W + depth, 0, t * (H + 16) - 8)
		if kit.is_empty() or not _kit_skyline(kit, i, side, p, Vector3(w, h, d)):
			_tower(box, sky_mat, p, Vector3(w, h, d))
		if _rng.randf() < 0.35:
			var s := MeshInstance3D.new()
			var sm := BoxMesh.new()
			sm.size = Vector3(w * 0.7, 0.3, d * 0.7) if _rng.randf() < 0.5 else Vector3(0.15, h * 0.4, 0.15)
			s.mesh = sm
			s.material_override = Mats.neon(neon_cols[_rng.randi() % neon_cols.size()], 2.0, 0.0, 0.0, false)
			s.position = p + Vector3(w * 0.5, h * _rng.randf_range(0.5, 1.0), d * 0.5)
			add_child(s)
	for m in mats:
		var f: ShaderMaterial = m.duplicate()
		f.shader = TOWER_FADE_SHADER
		_register_fog(f)
		_fade_mats[m] = f

# ------------------------------------------------------------------ city kit (#16)
## Model pools from art_manifest.json ("model.city.*"); {} when the pack is missing.
func _city_kit() -> Dictionary:
	if not Models.enabled:
		return {}
	var k := {"mid": Art.paths("model.city.mid"), "ind": Art.paths("model.city.industrial"),
		"tower": Art.paths("model.city.tower"), "low": Art.paths("model.city.low")}
	for pool in k.values():
		if (pool as Array).is_empty():
			return {}
	return k

## Lot sizes along one block side: 3s and 2s (a 1-wide block stays 1).
func _lots(n: int) -> Array:
	var out: Array = []
	var left := n
	while left > 0:
		var take := 3 if left >= 5 or left == 3 else mini(2, left)
		out.append(take)
		left -= take
	return out

## Fill a map block with kit buildings, one per lot (per tile for irregular blocks), heights
## near the procedural height `h`. Adds the meshes to the block (tower fade); returns the top.
func _kit_block(kit: Dictionary, blk: Dictionary, comp: Array, mn: Vector2i, mx: Vector2i, rect_full: bool, h: float) -> float:
	var lrng := RandomNumberGenerator.new()
	lrng.seed = hash(mn) ^ 0x6b1d
	var lots: Array = []
	if rect_full:
		var zx := mn.x
		for wx in _lots(mx.x - mn.x + 1):
			var zz := mn.y
			for wz in _lots(mx.y - mn.y + 1):
				lots.append(Rect2i(zx, zz, wx, wz))
				zz += wz
			zx += wx
	else:
		for p in comp:
			lots.append(Rect2i(p, Vector2i.ONE))
	var top := 0.0
	for lot in lots:
		var small: bool = lot.size.x <= 2 and lot.size.y <= 2
		var pool: Array = kit.mid if small or lrng.randf() < 0.5 else kit.ind
		var path: String = pool[lrng.randi() % pool.size()]
		var mi := _kit_mesh(path, Vector3(lot.position.x, 0, lot.position.y), Vector3(lot.size.x, h * lrng.randf_range(0.85, 1.15), lot.size.y), lrng.randi() % 4, float(1 + lrng.randi() % 3), true, 0.97)
		if mi:
			blk.meshes.append(mi)
			top = maxf(top, _kit_top(mi))
	return maxf(top, 1.0)

func _kit_top(mi: MeshInstance3D) -> float:
	return (mi.transform * mi.get_aabb()).end.y

## Skyline backdrop: a skyscraper (tall north ring) or low-detail block stretched to the box.
func _kit_skyline(kit: Dictionary, i: int, side: int, corner: Vector3, size: Vector3) -> bool:
	var lrng := RandomNumberGenerator.new()
	lrng.seed = i * 7919 + 17
	var pool: Array = kit.tower if side == 0 and size.y > 7.0 else kit.low
	var mi := _kit_mesh(pool[lrng.randi() % pool.size()], corner, size, lrng.randi() % 4, 9.0, false, 1.0, true)
	return mi != null

## One kit building filling `size` (x, z: footprint; y: target height) at `corner`. In-map
## lots keep the model's proportions within limits; the skyline stretches to the box.
func _kit_mesh(path: String, corner: Vector3, size: Vector3, quarter: int, seed: float, fog: bool, fill: float, stretch := false) -> MeshInstance3D:
	var md := Models.mesh_of(path)
	if md.is_empty():
		return null
	var mesh: Mesh = md[0]
	var b: AABB = md[2]
	var odd := quarter % 2 == 1
	var bx := b.size.z if odd else b.size.x
	var bz := b.size.x if odd else b.size.z
	var sx := size.x * fill / maxf(bx, 0.01)
	var sz := size.z * fill / maxf(bz, 0.01)
	var sy := size.y / maxf(b.size.y, 0.01)
	if not stretch:
		var avg := (sx + sz) * 0.5
		sy = clampf(sy, avg * 0.7, avg * 1.5)
	var bc := b.get_center()
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	var centre := corner + Vector3(size.x * 0.5, 0, size.z * 0.5)
	mi.transform = Transform3D(Basis.from_scale(Vector3(sx, sy, sz)) * Basis(Vector3.UP, quarter * PI * 0.5), centre) \
		* Transform3D(Basis.IDENTITY, -Vector3(bc.x, b.position.y, bc.z)) * (md[1] as Transform3D)
	mi.material_override = _kit_mat(mesh.surface_get_material(0), seed, fog)
	add_child(mi)
	return mi

## Night material per (pack colormap, window seed); in-map ones are fog aware and get a
## see-through twin for the tower fade, the skyline ones are dimmer and fog free.
func _kit_mat(src: Material, seed: float, fog: bool) -> ShaderMaterial:
	var m := Models.kit_material(src, seed)
	if not _kit_ready.has(m):
		_kit_ready[m] = true
		if fog:
			_register_fog(m)
			var f := Models.kit_material(src, seed, Color(0, 0, 0, 0), true)
			_register_fog(f)
			_fade_mats[m] = f
		else:
			_look_mats.append(m)
			m.set_shader_parameter("fog_enabled", 0.0)
			m.set_shader_parameter("window_density", 0.3)
			m.set_shader_parameter("wall_k", 0.45)
	return m

func _tower(box: BoxMesh, mat: Material, corner: Vector3, size: Vector3) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = box
	mi.material_override = mat
	mi.scale = size
	mi.position = corner + Vector3(size.x * 0.5, size.y * 0.5, size.z * 0.5)
	add_child(mi)
	return mi

## Fade the blocks that hide units/buildings from the camera (#33). For each entity, walk the
## ground track of its sight line toward the camera until the line is above every tower, and
## test only the blocks on those tiles. The FADE_MAX blocks hiding the most entities fade;
## entities still hidden go to `tower_hidden` (drawn as markers by OcclusionMarkers).
func _update_tower_fade(dt: float) -> void:
	if cam == null or _blocks.is_empty():
		return
	var from := cam.camera.global_position
	var view := _view_rect(1.0)   # off-screen entities must not use up the fade budget
	var hits := {}            # block index -> number of entities it hides
	var hidden_by := {}       # entity id -> [block indices]
	for id in visuals:
		var v: EntityVisual = visuals[id]
		if v.last_known or (v.kind != "unit" and v.kind != "building"):
			continue
		if not view.has_point(Vector2(v.global_position.x, v.global_position.z)):
			continue
		var to := v.global_position + Vector3(0, minf(0.4, v.height * 0.5), 0)
		var flat := Vector2(from.x - to.x, from.z - to.z)
		var run := flat.length()
		if run < 0.01:
			continue
		var rise := (from.y - to.y) / run          # height gained per tile toward the camera
		var reach := minf(run, (_max_tower_h + 0.2 - to.y) / maxf(rise, 0.05))
		var dir := flat / run
		var seen := {}
		var s := 0.3
		while s <= reach + 0.5:
			var q := Vector2(to.x, to.z) + dir * s
			var bi: Variant = _tower_at.get(Vector2i(floori(q.x), floori(q.y)))
			if bi != null and not seen.has(bi):
				seen[bi] = true
				var b: Dictionary = _blocks[bi]
				if (b.box as AABB).grow(0.1).intersects_segment(from, to) != null:
					hits[bi] = int(hits.get(bi, 0)) + 1
					if not hidden_by.has(id):
						hidden_by[id] = []
					hidden_by[id].append(bi)
			s += 0.5
	var order := hits.keys()
	order.sort_custom(func(a, b): return hits[a] > hits[b])
	var want := {}
	if fade_towers:
		for i in mini(order.size(), FADE_MAX):
			want[order[i]] = true
	for bi in _blocks.size():
		var b: Dictionary = _blocks[bi]
		if want.has(bi):
			b.hold = FADE_HOLD
		else:
			b.hold = maxf(0.0, float(b.hold) - dt)
		var on: bool = float(b.hold) > 0.0
		if on != bool(b.faded):
			b.faded = on
			for mi in b.meshes:
				var m: Material = (mi as MeshInstance3D).material_override
				if on:
					mi.set_meta("opaque_mat", m)
					mi.material_override = _fade_mats.get(m, m)
				else:
					mi.material_override = mi.get_meta("opaque_mat", m)
			if b.tank:
				(b.tank as Node3D).visible = not on
	tower_hidden.clear()
	for id in hidden_by:
		for bi in hidden_by[id]:
			if not bool(_blocks[bi].faded):
				tower_hidden[id] = true
				break

# ------------------------------------------------------------------ props
func _build_props() -> void:
	var brass := Mats.metal(Art.BRASS, 0.35, 0.9)
	var dark := Mats.metal(Art.IRON, 0.6, 0.5)
	for y in H:
		for x in W:
			if _tile(x, y) != "~":
				continue
			# steam vent: brass pipe stack + continuous steam
			var base := Vector3(x + 0.5, 0, y + 0.5)
			var pipe := MeshInstance3D.new()
			var cm := CylinderMesh.new()
			cm.top_radius = 0.12
			cm.bottom_radius = 0.16
			cm.height = 0.9
			pipe.mesh = cm
			pipe.material_override = brass
			pipe.position = base + Vector3(0, 0.45, 0)
			add_child(pipe)
			var elbow := MeshInstance3D.new()
			var bm := CylinderMesh.new()
			bm.top_radius = 0.08
			bm.bottom_radius = 0.08
			bm.height = 0.8
			elbow.mesh = bm
			elbow.material_override = dark
			elbow.rotation = Vector3(0, 0, PI / 2)
			elbow.position = base + Vector3(0.35, 0.25, 0)
			add_child(elbow)
			_vents.append(base + Vector3(0, 0.95, 0))
			lightmap.add_light(Vector2(base.x, base.z), Color(1.0, 0.6, 0.3), 1.3, 0.5)
			var p := CPUParticles3D.new()
			p.amount = 10
			p.lifetime = 2.5
			var q := QuadMesh.new()
			q.size = Vector2(0.7, 0.7)
			p.mesh = q
			var m := StandardMaterial3D.new()
			m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			m.vertex_color_use_as_albedo = true
			m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
			m.albedo_texture = Mats.soft_dot_texture()
			p.material_override = m
			p.direction = Vector3.UP
			p.spread = 12.0
			p.initial_velocity_min = 0.6
			p.initial_velocity_max = 1.1
			p.gravity = Vector3(0.25, 0.1, 0.0)
			p.scale_amount_min = 0.8
			p.scale_amount_max = 1.8
			var sc := Curve.new()
			sc.add_point(Vector2(0, 0.4))
			sc.add_point(Vector2(1, 1.8))
			p.scale_amount_curve = sc
			var g := Gradient.new()
			g.set_color(0, Color(0.75, 0.8, 0.9, 0.22))
			g.set_color(1, Color(0.5, 0.55, 0.7, 0.0))
			p.color_ramp = g
			p.position = base + Vector3(0, 0.95, 0)
			add_child(p)
	# street lamps along open tiles next to sidewalks, sparse
	var lamp_mat := Mats.glow(Color(1.0, 0.75, 0.45), 2.2)
	var count := 0
	var mast_tiles := {}    # v2 maps: keep lamps off the Neon Mast tiles (v1 maps have none)
	for mt in map.get("masts", []):
		if mt is Dictionary:
			for dy in range(-1, 2):
				for dx in range(-1, 2):
					mast_tiles[Vector2i(int(mt.get("x", -9)) + dx, int(mt.get("y", -9)) + dy)] = true
	for y in range(2, H - 2, 6):
		for x in range(2, W - 2, 6):
			if _tile(x, y) != "." or count > 40 or mast_tiles.has(Vector2i(x, y)):
				continue
			var near_block := false
			for d in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				if _tile(x + d.x, y + d.y) == "#":
					near_block = true
			if not near_block and _rng.randf() > 0.25:
				continue
			count += 1
			var pole := MeshInstance3D.new()
			var cm := CylinderMesh.new()
			cm.top_radius = 0.04
			cm.bottom_radius = 0.06
			cm.height = 1.8
			cm.radial_segments = 6
			pole.mesh = cm
			pole.material_override = dark
			pole.position = Vector3(x + 0.15, 0.9, y + 0.15)
			add_child(pole)
			var bulb := MeshInstance3D.new()
			var sm := SphereMesh.new()
			sm.radius = 0.1
			sm.height = 0.2
			bulb.mesh = sm
			bulb.material_override = lamp_mat
			bulb.position = Vector3(x + 0.15, 1.85, y + 0.15)
			bulb.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(bulb)
			lightmap.add_light(Vector2(x + 0.15, y + 0.15), Color(1.0, 0.80, 0.58), 2.9, 1.5)
			if count % 2 == 0 and count <= 24:
				var l := OmniLight3D.new()
				l.visible = not Look.on("lightmap")
				l.light_color = Color(1.0, 0.72, 0.42)
				l.light_energy = 1.3
				l.omni_range = 4.5
				l.position = Vector3(x + 0.15, 1.6, y + 0.15)
				add_child(l)

func _build_rain() -> void:
	_rain = CPUParticles3D.new()
	_rain.amount = 250   # 900 streaks read as noise over the units (#33)
	_rain.lifetime = 0.9
	_rain.preprocess = 1.0
	var q := QuadMesh.new()
	q.size = Vector2(0.015, 0.5)
	_rain.mesh = q
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.albedo_color = Mats.col(Color(0.55, 0.65, 0.9, 0.28))
	m.billboard_mode = BaseMaterial3D.BILLBOARD_FIXED_Y
	_rain.material_override = m
	_rain.emission_shape = CPUParticles3D.EMISSION_SHAPE_BOX
	_rain.emission_box_extents = Vector3(22, 0.5, 18)
	_rain.direction = Vector3(0.15, -1, 0)
	_rain.spread = 2.0
	_rain.initial_velocity_min = 16.0
	_rain.initial_velocity_max = 20.0
	_rain.gravity = Vector3.ZERO
	_rain.local_coords = false
	add_child(_rain)

func set_rain(on: bool) -> void:
	if _rain:
		_rain.emitting = on
		_rain.visible = on

# ------------------------------------------------------------------ per-frame
func _process(delta: float) -> void:
	var pt := Perf.t0()
	_process_inner(delta)
	Perf.add("world_interp", pt)

func _process_inner(delta: float) -> void:
	if _warm_step >= 0:
		_prewarm()
	if cam and _rain:
		_rain.global_position = cam.global_position + Vector3(0, 12, 2)
	if cam:
		vfx.focus = cam.global_position
	_fade_t += delta
	if _fade_t >= FADE_EVERY:
		var ft := Perf.t0()
		_update_tower_fade(_fade_t)
		_fade_t = 0.0
		Perf.add("tower_fade", ft)
	_puff_t += delta
	if _puff_t > 0.18:
		_puff_t = 0.0
		_puff_steam()
	if not _jam_until.is_empty() or GameData.is_v2():
		_jam_sparks(delta)
	# Units grow a little as the camera pulls back so armies stay readable when zoomed out.
	var us := clampf(cam.dist / 26.0, 1.0, 1.45) if cam else 1.0
	for id in visuals:
		var v: EntityVisual = visuals[id]
		if v.kind == "unit":
			v.scale = Vector3(us, 1.0, us)
		var tp: Variant = null
		var tid := int(v.data.get("target", -1))
		if tid >= 0 and visuals.has(tid):
			tp = visuals[tid].global_position
		v.interpolate(alpha, delta, tp)

var _puff_t := 0.0
## Steam from a random on-screen building vent (and city vent props).
func _puff_steam() -> void:
	if visuals.is_empty() or cam == null:
		return
	var keys := visuals.keys()
	for tries in 4:
		var v: EntityVisual = visuals[keys[randi() % keys.size()]]
		if v.kind != "building" or v.vents.is_empty() or v.last_known or float(v.data.get("progress", 1.0)) < 1.0:
			continue
		if Vector2(v.position.x - cam.position.x, v.position.z - cam.position.z).length() > cam.dist * 1.2:
			continue
		var vent: Vector3 = v.vents[randi() % v.vents.size()]
		vfx.steam_puff(v.to_global(vent), 0.8)
		return

## Feed one Sim.view(player) result (docs/sim.md): x,y are centres in float tiles for
## every kind (buildings also carry top-left tx,ty and w,h); "ghost" marks a last-known
## enemy building; visible/explored are W*H byte arrays (1 = yes).
func sync(view: Dictionary) -> void:
	var seen := {}
	_visible = view.get("visible", PackedByteArray())
	for e in view.get("entities", []):
		var id := int(e.id)
		seen[id] = true
		var v: EntityVisual = visuals.get(id)
		if v == null or v.owner_id != int(e.get("owner", -1)):
			if v:
				v.queue_free()
			v = EntityVisual.new()
			add_child(v)
			var owner := int(e.get("owner", -1))
			var fac: String = factions[owner] if owner >= 0 and owner < factions.size() else ""
			var fp := float(e.get("w", GameData.footprint(str(e.type)))) if str(e.kind) == "building" else 1.0
			v.setup(e, fac, fp)
			visuals[id] = v
		else:
			v.update_from(e)
		if str(e.kind) == "building" and int(e.get("owner", -1)) != local_player:
			v.set_last_known(bool(e.get("ghost", false)))
		if v.type == "sensor" and v.kind == "building":
			# stealth (v2): its owner (and a spectator) sees it cloaked; the enemy sees it
			# only while the sim reports it, then plainly
			v.set_cloak(local_player < 0 or v.owner_id == local_player)
	for id in visuals.keys():
		if not seen.has(id):
			visuals[id].queue_free()
			visuals.erase(id)
	_sync_v2(int(view.get("tick", 0)))
	_update_lightmap()
	if fog_enabled:
		var pt := Perf.t0()
		_update_fog(view.get("visible", PackedByteArray()), view.get("explored", PackedByteArray()))
		Perf.add("fog", pt)

func _tile_visible(x: float, y: float) -> bool:
	var i := clampi(int(y), 0, H - 1) * W + clampi(int(x), 0, W - 1)
	return i < _visible.size() and _visible[i] != 0

func _update_fog(vis: PackedByteArray, expl: PackedByteArray) -> void:
	if vis.size() < W * H:
		return
	var data := PackedByteArray()
	data.resize(W * H)
	for i in W * H:
		data[i] = 255 if vis[i] != 0 else (110 if (i < expl.size() and expl[i] != 0) else 0)
	if data == _fog_img.get_data():
		return
	_fog_img.set_data(W, H, false, Image.FORMAT_L8, data)
	_fog_tex.update(_fog_img)
	fog_version += 1

func fog_image() -> Image:
	return _fog_img

# ------------------------------------------------------------------ ruleset v2 state
## Mast state is public (spec-v2 §6): its events skip the fog gate.
const PUBLIC_EVENTS := ["mast_capture", "mast_victory"]
## Effects that outlive the moment (a sweep circle) or end the match: never culled off-screen.
const UNCULLED_EVENTS := ["mast_victory", "sweep"]
var _sim_speed := 1.0
var _tick := 0
var _jam_until := {}        # building id -> tick its jam ends (from jam events)
var _sweeps: Array = []     # [{node, until}] live sweep circles, freed at their end tick
var _v2_seen := {}          # "type:from:tick" of jam / sweep events already drawn
var _jam_fx_t := 0.0

## A jam lasts the jamming tank's jam_ticks on its target building (spec-v2 §C4).
func _track_jam(ev: Dictionary) -> void:
	var owner := int(ev.get("owner", -1))
	var fac: String = factions[owner] if owner >= 0 and owner < factions.size() else "hackers"
	var dur := int(GameData.stat("tank", fac, "jam_ticks", GameData.stat("tank", "hackers", "jam_ticks", 200)))
	_jam_until[int(ev.get("to", -1))] = int(ev.get("until", int(ev.get("tick", _tick)) + dur))

## Per view: jam flags on buildings, sweep circles that have run out, dedupe memory.
func _sync_v2(tick: int) -> void:
	_tick = tick
	for bid in _jam_until.keys():
		var on: bool = tick < int(_jam_until[bid])
		var v: EntityVisual = visuals.get(bid)
		if v:
			v.jam_event = on
			v.jammed = on or v._view_jammed
		if not on:
			_jam_until.erase(bid)
	for s in _sweeps.duplicate():
		if tick >= int(s.until) or not is_instance_valid(s.node):
			_end_sweep(s.node)
			_sweeps.erase(s)
	if _v2_seen.size() > 64:
		for k in _v2_seen.keys():
			if int(_v2_seen[k]) < tick - 40:
				_v2_seen.erase(k)

func _end_sweep(n: Variant) -> void:
	if n is Node and is_instance_valid(n) and n.has_method("finish"):
		n.finish()

## The mast an event is about: by id, else the nearest mast within 2 tiles of `p`.
func _mast_at(p: Vector3, id: int) -> EntityVisual:
	var v: EntityVisual = visuals.get(id)
	if v and v.kind == "mast":
		return v
	var best: EntityVisual = null
	var bd := 4.0
	for m in visuals.values():
		var mv: EntityVisual = m
		if mv.kind == "mast":
			var d := Vector2(mv.position.x - p.x, mv.position.z - p.z).length_squared()
			if d < bd:
				bd = d
				best = mv
	return best

## Static crackle on jammed buildings in view, a few times a second.
func _jam_sparks(dt: float) -> void:
	_jam_fx_t += dt
	if _jam_fx_t < 0.22:
		return
	_jam_fx_t = 0.0
	var view := _view_rect(2.0)
	for v in visuals.values():
		var ev: EntityVisual = v
		if ev.jammed and not ev.last_known and view.has_point(Vector2(ev.position.x, ev.position.z)):
			vfx.jam_static(ev.global_position, ev.footprint, ev.height)

# ------------------------------------------------------------------ ground rings (v2 UI)
## Turret anchor rings (placing a turret: radius around each own hq / depot) and the sweep
## target preview, drawn with ground_ring.gdshader. GameScreen drives them.
var _rings: Array = []

func show_rings(rings: Array) -> void:
	# rings: [[centre Vector2 (tiles), radius, Color]]
	while _rings.size() < rings.size():
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(2, 2)
		mi.mesh = pm
		var m := ShaderMaterial.new()
		m.shader = EntityVisual.GROUND_RING
		m.set_shader_parameter("width", 0.03)
		m.set_shader_parameter("fill", 0.1)
		m.set_shader_parameter("dashes", 40.0)
		mi.material_override = m
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)
		_rings.append(mi)
	for i in _rings.size():
		var mi: MeshInstance3D = _rings[i]
		mi.visible = i < rings.size()
		if not mi.visible:
			continue
		var r: Array = rings[i]
		var c: Color = r[2]
		mi.position = Vector3((r[0] as Vector2).x, 0.05, (r[0] as Vector2).y)
		mi.scale = Vector3(float(r[1]), 1.0, float(r[1]))
		(mi.material_override as ShaderMaterial).set_shader_parameter("base", c)
		# keep the ring width ~0.12 tiles whatever the radius
		(mi.material_override as ShaderMaterial).set_shader_parameter("width", clampf(0.12 / maxf(float(r[1]), 0.5), 0.01, 0.2))

func hide_rings() -> void:
	for mi in _rings:
		(mi as MeshInstance3D).visible = false

# ------------------------------------------------------------------ events -> VFX
var cull_fx := true   # skip effects outside the view (perf A/B: --perf-exp=nocull)

## Ground-plane bounds (tiles) of what the camera sees, grown by margin.
func _view_rect(margin: float) -> Rect2:
	if cam == null:
		return Rect2(-1e6, -1e6, 2e6, 2e6)
	var sz := get_viewport().get_visible_rect().size
	var r := Rect2()
	var first := true
	for c in [Vector2(0, 0), Vector2(sz.x, 0), Vector2(sz.x, sz.y), Vector2(0, sz.y)]:
		var t = cam.screen_to_tile(c)
		if t == null:   # a screen corner above the horizon: no useful bound
			return Rect2(-1e6, -1e6, 2e6, 2e6)
		r = Rect2(t, Vector2.ZERO) if first else r.expand(t)
		first = false
	return r.grow(margin)

func play_events(events: Array, sim_speed: float = 1.0) -> void:
	vfx.quality = clampf(1.5 / maxf(sim_speed, 1.0), 0.25, 1.0)
	_sim_speed = sim_speed
	# Effects far outside the view are never seen; skip them (#18). Shots also test their target.
	var view := _view_rect(4.0) if cull_fx else Rect2(-1e6, -1e6, 2e6, 2e6)
	for ev in events:
		var p := Vector3(float(ev.get("x", 0)), 0, float(ev.get("y", 0)))
		var et := str(ev.get("type", ""))
		if et == "ability" and str(ev.get("unit_type", "")) in ["jam", "sweep"]:
			# a v2 ability may come as "ability" and / or as its own event type: draw it once
			et = str(ev.unit_type)
			ev = ev.duplicate()
			ev.type = et
		if et == "jam" or et == "sweep":
			var key := "%s:%d:%d" % [et, int(ev.get("from", -1)), int(ev.get("tick", 0))]
			if _v2_seen.has(key):
				continue
			_v2_seen[key] = int(ev.get("tick", 0))
			if et == "jam":
				_track_jam(ev)
			elif ev.has("tx"):
				p = Vector3(float(ev.tx), 0, float(ev.get("ty", 0)))   # the swept spot, not the HQ
		if fog_enabled and not _tile_visible(p.x, p.z) and int(ev.get("owner", -2)) != local_player and not et in PUBLIC_EVENTS:
			continue
		if not view.has_point(Vector2(p.x, p.z)) and et != "hq_destroyed" and not et in UNCULLED_EVENTS:
			var tgt: EntityVisual = visuals.get(int(ev.get("to", -1))) if str(ev.type) == "shot" else null
			if tgt == null or not view.has_point(Vector2(tgt.position.x, tgt.position.z)):
				continue
		var owner := int(ev.get("owner", -1))
		var col := Art.team_color(owner)
		var pe := Perf.t0()
		_play_event(ev, p, owner, col)
		event_played.emit(ev, p, owner)
		if Perf.enabled:
			Perf.add("vfx." + str(ev.type), pe)

func _play_event(ev: Dictionary, p: Vector3, owner: int, col: Color) -> void:
	match str(ev.type):
		"shot":
			var src: EntityVisual = visuals.get(int(ev.get("from", -1)))
			var dst: EntityVisual = visuals.get(int(ev.get("to", -1)))
			var a := src.muzzle_world() if src else p + Vector3(0, 0.5, 0)
			var b := dst.aim_world() if dst else a + Vector3(1, 0, 0)
			var ut := str(ev.get("unit_type", src.type if src else "infantry"))
			if src:
				src.on_fire()
			var fac: String = factions[owner] if owner >= 0 and owner < factions.size() else "hackers"
			match ut:
				"tank":
					if fac == "hackers":
						vfx.bolt(a, b, Art.LIME, "tesla")
						vfx.muzzle(a, Art.LIME, 0.8)
					else:
						vfx.bolt(a, b, Art.AMBER, "shell")
						vfx.muzzle(a, Color(1.0, 0.7, 0.3), 1.1)
						vfx.steam_burst(a, 4)
						cam.add_shake(0.06)
				"worker":
					vfx.impact(b, col, 0.3)
				"siege":
					# slow high lob: flight time follows the sim's travel_ticks at the current speed
					var fl := clampf(float(ev.get("travel_ticks", 18)) / Sim.TICKS_PER_SEC / maxf(_sim_speed, 0.25), 0.25, 1.6)
					var shell := Color(1.0, 0.78, 0.4) if fac == "hackers" else Art.AMBER
					vfx.mortar(a, dst.global_position if dst else b, shell, col, fl)
					vfx.muzzle(a, Color(1.0, 0.7, 0.3), 1.0)
					vfx.steam_burst(a, 5)
					cam.add_shake(0.04)
				"antiarmor":
					vfx.charge(a, b, col)
					vfx.muzzle(a, EntityVisual.CHARGE_COL, 0.6)
				"turret":
					if fac == "hackers":
						vfx.arc(a, b, Art.LIME, 0.22)
						vfx.muzzle(a, Art.LIME, 0.6)
					else:
						vfx.bolt(a, b, col, "laser")
						vfx.muzzle(a, col, 0.6)
				_:
					vfx.bolt(a, b, col, "laser")
					vfx.muzzle(a, col, 0.45)
		"hit":
			if vfx.quality > 0.5:
				vfx.sparks(p + Vector3(0, 0.5, 0), Color(1.0, 0.8, 0.4), 3, 2.0)
		"death":
			var ut := str(ev.get("unit_type", ""))
			var size := 0.7
			var heavy := ut == "tank" or ut == "siege" or ut == "turret"
			if heavy:
				size = 1.4
			elif ut in ["hq", "barracks", "factory", "depot", "lab"]:
				size = 2.6
			vfx.death(p, ut, col)
			if marks:
				# what the fight leaves behind (#49): scorch (cracked paving under big blasts)
				# and a few chunks of the thing that died
				var big := size > 2.0
				marks.scorch(p, size * (1.9 if big else 1.7), 1.0 if big else (0.6 if heavy else 0.0))
				marks.debris(p, 14 if big else (7 if heavy else 3), size * 0.8, col)
		"build_start":
			vfx.pulse(p, Art.AMBER, 2.0, 0.6)
		"build_done":
			vfx.pulse(p, col, 2.5, 0.8)
			vfx.steam_burst(p + Vector3(0, 0.5, 0), 12)
		"train_done":
			vfx.pulse(p, col, 0.8, 0.5)
		"deposit":
			vfx.sparks(p + Vector3(0, 0.4, 0), Art.AMBER, 4, 1.5)
		"gather":
			vfx.sparks(p + Vector3(0, 0.5, 0), Art.AMBER, 3, 1.2)
		"ability":
			var src2: EntityVisual = visuals.get(int(ev.get("from", -1)))
			var a2 := src2.global_position + Vector3(0, 0.5, 0) if src2 else p + Vector3(-1, 0.5, 0)
			vfx.arc(a2, p + Vector3(0, 0.4, 0), Art.LIME)
		"hq_destroyed":
			vfx.explosion(p, 4.0, col)
			cam.add_shake(1.0)
			if marks:
				marks.scorch(p, 8.0, 1.0)
				marks.debris(p, 30, 3.2, col)
		"sweep":
			# sim event: x,y = the swept spot, radius in tiles, until = the end tick
			var r := float(ev.get("radius", float(GameData.stat("hq", "suits", "sweep_radius", 10000)) / 1000.0))
			var ticks := int(GameData.stat("hq", "suits", "sweep_ticks", 160))
			var until := int(ev.get("until", int(ev.get("tick", _tick)) + ticks))
			_sweeps.append({"node": vfx.sweep(p, r, col), "until": until})
			var hq: EntityVisual = visuals.get(int(ev.get("from", -1)))
			if hq:
				vfx.pulse(hq.global_position, col, 3.0, 0.7)
		"jam":
			var src3: EntityVisual = visuals.get(int(ev.get("from", -1)))
			var dst3: EntityVisual = visuals.get(int(ev.get("to", -1)))
			var b3 := dst3.aim_world() if dst3 else p + Vector3(0, 0.8, 0)
			if src3:
				vfx.arc(src3.muzzle_world(), b3, Art.LIME, 0.4)
				src3.on_fire()
			if dst3:
				vfx.jam_static(dst3.global_position, dst3.footprint, dst3.height)
		"mast_capture":
			var mv := _mast_at(p, int(ev.get("to", ev.get("from", -1))))
			vfx.mast_flash(mv.global_position if mv else p, col)
		"mast_victory":
			for v in visuals.values():
				if (v as EntityVisual).kind == "mast" and (v as EntityVisual).owner_id == owner:
					vfx.mast_flash((v as EntityVisual).global_position, col)
			cam.add_shake(0.5)
		"research_done":
			if local_player < 0 or owner == local_player:   # the enemy's research stays secret
				vfx.pulse(p, Art.VIOLET, 2.6, 0.9)
				vfx.sparks(p + Vector3(0, 1.6, 0), Art.VIOLET, 14, 2.5)

# ------------------------------------------------------------------ picking
## Picking: units / brass by a screen radius around their body, buildings by their projected
## box. A click near a unit's centre beats the building behind it; elsewhere on the building
## the building wins (so a unit parked at a door doesn't steal clicks on the building).
func entity_at_screen(sp: Vector2) -> int:
	var best := -1
	var best_s := 1e9
	for id in visuals:
		var v: EntityVisual = visuals[id]
		if v.last_known or cam.camera.is_position_behind(v.global_position):
			continue
		var gp := v.global_position
		var score := 1e9
		if v.kind == "building":
			var h := maxf(v.height, 0.5)
			var half := v.footprint * 0.5
			# silhouette of the footprint box = convex hull of its 8 projected corners
			var pts := PackedVector2Array()
			for cx in [-half, half]:
				for cz in [-half, half]:
					for cy in [0.0, h]:
						pts.append(cam.camera.unproject_position(gp + Vector3(cx, cy, cz)))
			var hull := Geometry2D.convex_hull(pts)
			if Geometry2D.is_point_in_polygon(sp, hull):
				var rect := Rect2(pts[0], Vector2.ZERO)
				for q in pts:
					rect = rect.expand(q)
				var d := sp.distance_to(rect.get_center()) / maxf(rect.size.length() * 0.5, 1.0)
				score = 0.6 + 0.4 * d
		else:
			var c := cam.camera.unproject_position(gp + Vector3(0, v.pick_height(v.height * 0.4), 0))
			var ppt := cam.camera.unproject_position(gp).distance_to(cam.camera.unproject_position(gp + Vector3(1, 0, 0)))
			var r := maxf(14.0, ppt * maxf(v.footprint, 0.8) * 0.7)
			var d := c.distance_to(sp)
			if d < r:
				score = d / r
		if score < best_s:
			best_s = score
			best = id
	return best

func entities_in_rect(r: Rect2) -> Array:
	var out: Array = []
	for id in visuals:
		var v: EntityVisual = visuals[id]
		var c := cam.camera.unproject_position(v.global_position + Vector3(0, v.pick_height(0.3), 0))
		if r.has_point(c):
			out.append(id)
	return out

func screen_pos(id: int, h_extra: float = 0.0) -> Variant:
	var v: EntityVisual = visuals.get(id)
	if v == null or cam.camera.is_position_behind(v.global_position):
		return null
	return cam.camera.unproject_position(v.global_position + Vector3(0, v.height + h_extra, 0))

func set_selected(ids: Array) -> void:
	var s := {}
	for i in ids:
		s[i] = true
	for id in visuals:
		var v: EntityVisual = visuals[id]
		v.selected = s.has(id)
		if v.selected:
			var c := Color(0.3, 1.0, 0.45)
			if v.owner_id >= 0 and v.owner_id != local_player and local_player >= 0:
				c = Color(1.0, 0.25, 0.25)
			elif v.owner_id < 0:
				c = Art.AMBER
			v.set_ring_color(c)

# ------------------------------------------------------------------ build ghost
var _ghost: Node3D
var _ghost_mat: StandardMaterial3D
var _ghost_type := ""

## Footprint preview at top-left tile `tile` (int coords); valid tints green/red.
func show_ghost(type: String, tile: Vector2i, valid: bool, faction: String) -> void:
	var fp := GameData.footprint(type)
	if _ghost == null or _ghost_type != type:
		if _ghost:
			_ghost.queue_free()
		_ghost_type = type
		_ghost = Node3D.new()
		add_child(_ghost)
		_ghost_mat = StandardMaterial3D.new()
		_ghost_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_ghost_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		_ghost_mat.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
		var box := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(fp - 0.1, 1.2, fp - 0.1)
		box.mesh = bm
		box.material_override = _ghost_mat
		box.position = Vector3(fp * 0.5, 0.6, fp * 0.5)
		_ghost.add_child(box)
		var pad := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(fp, fp)
		pad.mesh = pm
		pad.material_override = _ghost_mat
		pad.position = Vector3(fp * 0.5, 0.03, fp * 0.5)
		_ghost.add_child(pad)
	_ghost.visible = true
	_ghost.position = Vector3(tile.x, 0, tile.y)
	_ghost_mat.albedo_color = Mats.col(Color(0.2, 1.0, 0.45, 0.35) if valid else Color(1.0, 0.15, 0.2, 0.4))

func hide_ghost() -> void:
	if _ghost:
		_ghost.visible = false

func tile_blocked(x: int, y: int) -> bool:
	return _tile(x, y) == "#"

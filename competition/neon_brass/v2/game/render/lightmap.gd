class_name LightMap
extends RefCounted
## CPU-baked light + occlusion texture for the street (#49), after the idea of Hollowcore's
## world lightmap (MIT, Kevin Ngo; no code copied): PX texels per tile, RGB = coloured light
## arriving at the ground (HDR, half float), A = openness (1 = open street, lower next to
## walls and building footprints). Sampled by the ground, city and mist shaders, so light
## pools, contact darkening and tinted mist cost one texture read each and no real lights.
## 4 texels per tile so a pool keeps a crisp rim.
##
## Static part (neon signs, street lamps, vents, city blocks) is baked once at match start;
## buildings and brass nodes are stamped on top whenever that set changes (compose()).

const PX := 4

var W := 64
var H := 64
var texture: ImageTexture
var _blocked := PackedByteArray()     # W*H, 1 = city block
var _lights: Array = []               # [Vector2 tile pos, Color, radius, energy]
var _static := PackedFloat32Array()   # baked RGBA per texel (rgb light, a openness)
const OPX := 2                        # openness is baked at this many texels per tile, then upsampled
var _img: Image
## Baked moon shadows: ground offset toward the light per unit of height, and the roof
## height of each blocked tile (W*H). Zero offset = no baked shadows.
var sun_offset := Vector2.ZERO
var heights := PackedFloat32Array()
const SHADOW_FLOOR := 0.5     # openness inside a baked moon shadow

func setup(w: int, h: int, blocked: PackedByteArray) -> void:
	W = w
	H = h
	_blocked = blocked

func add_light(pos: Vector2, color: Color, radius: float, energy: float) -> void:
	_lights.append([pos, color, radius, energy])

func _is_blocked(x: float, y: float) -> bool:
	var ix := int(x)
	var iy := int(y)
	if ix < 0 or iy < 0 or ix >= W or iy >= H:
		return false
	return _blocked[iy * W + ix] != 0

## Smooth falloff that reaches 0 at the radius (no hard pool edge).
static func _falloff(d: float, r: float) -> float:
	# a bright core, a quick fall and a defined rim: pools read as pools, not as haze
	var t := clampf(1.0 - d / r, 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t) * (0.12 + 0.88 * t * t)

func _stamp(rgba: PackedFloat32Array, pos: Vector2, c: Color, radius: float, energy: float, shadows: bool) -> void:
	var tw := W * PX
	var th := H * PX
	var x0 := maxi(0, int((pos.x - radius) * PX))
	var x1 := mini(tw - 1, int((pos.x + radius) * PX))
	var y0 := maxi(0, int((pos.y - radius) * PX))
	var y1 := mini(th - 1, int((pos.y + radius) * PX))
	for py in range(y0, y1 + 1):
		for px in range(x0, x1 + 1):
			var t := Vector2((px + 0.5) / PX, (py + 0.5) / PX)
			var d := t.distance_to(pos)
			if d >= radius:
				continue
			var k := _falloff(d, radius) * energy
			if shadows and d > 0.6:
				# walk from the light to the texel; a city block in between shadows it
				var steps := int(ceil(d * 2.0))
				for s in range(1, steps):
					var q := pos.lerp(t, float(s) / steps)
					if _is_blocked(q.x, q.y):
						k *= 0.12
						break
			var i := (py * tw + px) * 4
			rgba[i] += c.r * k
			rgba[i + 1] += c.g * k
			rgba[i + 2] += c.b * k

## Bake the static layer. Call once after add_light() for every fixed source.
func bake() -> void:
	var tw := W * PX
	var th := H * PX
	# openness at OPX texels per tile: blurred city-block mask (about one tile wide, read as
	# contact darkening) and the blocks' moon shadows; upsampled to the light resolution
	var ow := W * OPX
	var oh := H * OPX
	var m := PackedFloat32Array()
	m.resize(ow * oh)
	for py in oh:
		for px in ow:
			m[py * ow + px] = 1.0 if _blocked[(py / OPX) * W + px / OPX] != 0 else 0.0
	for pass_i in 2:
		var o := PackedFloat32Array()
		o.resize(ow * oh)
		for py in oh:
			for px in ow:
				var acc := 0.0
				for k in range(-OPX, OPX + 1):
					if pass_i == 0:
						acc += m[py * ow + clampi(px + k, 0, ow - 1)]
					else:
						acc += m[clampi(py + k, 0, oh - 1) * ow + px]
				o[py * ow + px] = acc / (2 * OPX + 1)
		m = o
	var shadows := sun_offset != Vector2.ZERO and heights.size() == W * H
	var per_tile := maxf(sun_offset.length(), 0.001)   # ground distance per unit of height
	var dir := sun_offset / per_tile
	for py in oh:
		for px in ow:
			var i := py * ow + px
			var open := 1.0 - clampf(m[i] * 1.7, 0.0, 1.0)
			var t := Vector2((px + 0.5) / OPX, (py + 0.5) / OPX)
			if shadows and not _is_blocked(t.x, t.y):
				# walk toward the light; a block tall enough at that distance shadows the texel
				var sh := 0.0
				var d := 0.25
				while d < 6.0:
					var q := t + dir * d
					var ix := int(q.x)
					var iy := int(q.y)
					if q.x >= 0.0 and q.y >= 0.0 and ix < W and iy < H and _blocked[iy * W + ix] != 0:
						sh = maxf(sh, clampf((heights[iy * W + ix] * per_tile - d) / 0.6, 0.0, 1.0))
						if sh >= 1.0:
							break
					d += 0.25
				open = minf(open, lerpf(1.0, SHADOW_FLOOR, sh))
			m[i] = open
	var oimg := Image.create_from_data(ow, oh, false, Image.FORMAT_RF, m.to_byte_array())
	oimg.resize(tw, th, Image.INTERPOLATE_BILINEAR)
	var up := oimg.get_data().to_float32_array()
	_static = PackedFloat32Array()
	_static.resize(tw * th * 4)
	for i in tw * th:
		_static[i * 4 + 3] = up[i]
	for l in _lights:
		_stamp(_static, l[0], l[1], l[2], l[3], true)
	compose([], [])

## Static layer + dynamic stamps. `rects`: [Rect2 footprint (tiles), Color, energy, height] per
## building (darkens its base, pools its team colour); `points`: [Vector2, Color, radius,
## energy] for small sources (brass nodes). Only the stamped texels are touched in script.
func compose(rects: Array, points: Array) -> void:
	var tw := W * PX
	var th := H * PX
	var data := _static.duplicate()
	for p in points:
		_stamp(data, p[0], p[1], p[2], p[3], false)
	for r in rects:
		var rect: Rect2 = r[0]
		var c: Color = r[1]
		var e: float = r[2]
		var reach := 1.7
		var bh: float = r[3] if r.size() > 3 else 0.0
		var cast := sun_offset * bh                  # roof corner -> shadow tip
		var cast_len := cast.length()
		var steps := int(ceil(cast_len * 3.0))
		var g := rect.grow(reach).merge(Rect2(rect.position - cast, rect.size).grow(0.5))
		for py in range(maxi(0, int(g.position.y * PX)), mini(th, int(g.end.y * PX) + 1)):
			for px in range(maxi(0, int(g.position.x * PX)), mini(tw, int(g.end.x * PX) + 1)):
				var t := Vector2((px + 0.5) / PX, (py + 0.5) / PX)
				var dx := maxf(maxf(rect.position.x - t.x, t.x - rect.end.x), 0.0)
				var dy := maxf(maxf(rect.position.y - t.y, t.y - rect.end.y), 0.0)
				var d := sqrt(dx * dx + dy * dy)
				var i := (py * tw + px) * 4
				if cast_len > 0.01 and d > 0.0:
					# inside the footprint swept away from the light?
					for k in range(1, steps + 1):
						var f := float(k) / steps
						if rect.has_point(t + cast * f):
							var sh := clampf((1.0 - f) * cast_len / 0.6 + 0.4, 0.0, 1.0)
							data[i + 3] = minf(data[i + 3], lerpf(1.0, SHADOW_FLOOR, sh))
							break
				if d >= reach:
					continue
				data[i + 3] = minf(data[i + 3], clampf(0.25 + d / 0.9, 0.0, 1.0))
				var k := _falloff(d, reach) * e
				data[i] += c.r * k
				data[i + 1] += c.g * k
				data[i + 2] += c.b * k
	_img = Image.create_from_data(tw, th, false, Image.FORMAT_RGBAF, data.to_byte_array())
	_img.convert(Image.FORMAT_RGBAH)
	if texture == null:
		texture = ImageTexture.create_from_image(_img)
	else:
		texture.update(_img)

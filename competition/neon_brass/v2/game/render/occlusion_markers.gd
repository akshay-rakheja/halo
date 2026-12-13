class_name OcclusionMarkers
extends Control
## 2D markers for units the camera cannot see (#33): a unit standing behind a faction building
## (HQs are up to 4.8 tall) or behind a city block that was not faded (WorldView fades at most
## FADE_MAX blocks) gets a small team-coloured chevron at its screen position. Drawn on its own
## canvas layer just under the HUD, so it never covers panels.

const EVERY := 0.1          # seconds between occlusion checks (markers follow units every frame)
const LAYER := 4            # HUD is layer 5

var world: WorldView
var occluded: Dictionary = {}  # unit id -> true
var _t := 0.0

## One-line hook from WorldView.setup().
static func attach(w: WorldView) -> OcclusionMarkers:
	var layer := CanvasLayer.new()
	layer.layer = LAYER
	layer.name = "OcclusionMarkers"
	w.add_child(layer)
	var m := OcclusionMarkers.new()
	m.world = w
	layer.add_child(m)
	return m

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_preset(Control.PRESET_FULL_RECT)

func _process(delta: float) -> void:
	if world == null or world.cam == null:
		return
	_t += delta
	if _t >= EVERY:
		_t = 0.0
		var pt := Perf.t0()
		_recompute()
		Perf.add("occlusion_markers", pt)
	queue_redraw()

func _recompute() -> void:
	occluded.clear()
	var from := world.cam.camera.global_position
	var buildings: Array = []
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.kind == "building" and v.height > 0.8:
			var half := v.footprint * 0.45
			var p := v.global_position
			buildings.append([v, AABB(Vector3(p.x - half, 0.0, p.z - half), Vector3(half * 2.0, v.height * 0.85, half * 2.0))])
	var view: Rect2 = world._view_rect(0.5)
	for id in world.visuals:
		var u: EntityVisual = world.visuals[id]
		if u.kind != "unit" or u.last_known:
			continue
		if not view.has_point(Vector2(u.global_position.x, u.global_position.z)):
			continue
		if world.tower_hidden.has(id):
			occluded[id] = true
			continue
		var to := u.global_position + Vector3(0, 0.35, 0)
		for e in buildings:
			var b: EntityVisual = e[0]
			var box: AABB = e[1]
			# the camera looks north: only a building on the camera side (south) of the unit,
			# within a few tiles, can hide it
			var dz := box.end.z - to.z
			if dz < 0.0 or dz > b.footprint + b.height * 1.2 + 1.0:
				continue
			if to.x < box.position.x - 2.5 or to.x > box.end.x + 2.5:
				continue
			if box.intersects_segment(from, to) != null:
				occluded[id] = true
				break

func _draw() -> void:
	if world == null or world.cam == null or occluded.is_empty():
		return
	var zoom := clampf(22.0 / world.cam.dist, 0.6, 1.6)
	var s := 6.0 * zoom + 2.0
	for id in occluded:
		var v: EntityVisual = world.visuals.get(id)
		if v == null or not is_instance_valid(v):
			continue
		var sp = world.screen_pos(id, 0.15)
		if sp == null:
			continue
		var c := Art.team_color(v.owner_id).lightened(0.25)
		var pts := PackedVector2Array([sp + Vector2(-s, -s * 1.3), sp + Vector2(s, -s * 1.3), sp + Vector2(0, 0)])
		draw_colored_polygon(pts, Color(c, 0.85))
		pts.append(pts[0])
		draw_polyline(pts, Color(0, 0, 0, 0.8), 1.5, true)
		draw_arc(world.cam.camera.unproject_position(v.global_position + Vector3(0, 0.05, 0)), s * 0.9, 0.0, TAU, 16, Color(c, 0.7), 1.5, true)

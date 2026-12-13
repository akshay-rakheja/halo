class_name Director
extends Node
## Automatic camera for spectating and video capture.
##   mode "follow":   chase the action. Sim events (shots, hits, deaths, abilities,
##                    building/HQ losses) are heat points that decay over ~4 s of game time;
##                    the hottest cluster wins. With no fighting it frames the biggest army,
##                    else cuts between the two bases. Shots are held >= hold_sec before a
##                    cut so the video doesn't twitch; within a shot the camera drifts smoothly.
##   mode "overview": whole map.
##   mode "fixed":    a given tile + distance.
## Feed it events with on_events() and call update(delta) every frame (GameScreen does both).

const WEIGHTS := {"shot": 1.0, "hit": 0.4, "death": 4.0, "ability": 3.0, "build_done": 1.0,
	"hq_destroyed": 30.0, "build_start": 0.6,
	# ruleset v2 (events v1 never emits): a jam happens beside the jammed building, a sweep at
	# the swept spot, a capture at its mast. mast_victory (map centre) ends the match: no heat.
	"jam": 2.5, "sweep": 1.5, "mast_capture": 4.0}
const DECAY_TICKS := 80.0
const CLUSTER_R := 7.0

var world: WorldView
var mode := "follow"
var fixed_focus := Vector2(32, 32)
var fixed_dist := 30.0
var hold_sec := 2.5
## Screen-space centre of the area the HUD leaves free (pixels in the 1600x900 canvas).
var free_center := Vector2(590, 450)
## Screen area the "overview" shot must fit the whole map into (1600x900 canvas pixels).
var free_rect := Rect2(20, 50, 1150, 830)
## User wheel zoom while following: multiplies the director's framing distance.
var zoom_bias := 1.0
var _overview_dist := -1.0
var enabled := true

var _points: Array = []         # [pos: Vector2, w: float, tick: int]
var _target := Vector2(32, 32)
var _target_dist := 30.0
var _hold := 0.0
var _focus := Vector2(32, 32)
var _have_focus := false
var _base_t := 0.0
var _base_i := 0

func setup(p_world: WorldView, p_mode: String = "follow") -> void:
	world = p_world
	mode = p_mode
	_focus = world.cam.focus_tile()
	_target = _focus
	_target_dist = world.cam.dist

func on_events(evs: Array, tick: int) -> void:
	for ev in evs:
		var w := float(WEIGHTS.get(str(ev.get("type", "")), 0.0))
		if w <= 0.0:
			continue
		var ut := str(ev.get("unit_type", ""))
		if str(ev.type) == "death":
			if ut in ["hq", "barracks", "factory", "depot", "lab"]:
				w = 12.0
			elif ut == "turret":
				w = 8.0
			elif ut == "worker":
				w = 2.0
		_points.append([Vector2(float(ev.get("x", 0)), float(ev.get("y", 0))), w, int(ev.get("tick", tick))])
	if _points.size() > 600:
		_points = _points.slice(_points.size() - 600)

## Returns {pos, heat, spread} of the hottest event cluster (heat 0 when quiet).
func hotspot(tick: int) -> Dictionary:
	var live: Array = []
	for p in _points:
		var age := float(tick - int(p[2]))
		if age < DECAY_TICKS * 2.5:
			live.append([p[0], float(p[1]) * exp(-maxf(age, 0.0) / DECAY_TICKS)])
	_points = _points.filter(func(p): return float(tick - int(p[2])) < DECAY_TICKS * 2.5)
	var best := -1
	var best_h := 0.0
	for i in live.size():
		var h := 0.0
		for q in live:
			if (q[0] as Vector2).distance_to(live[i][0]) <= CLUSTER_R:
				h += q[1]
		if h > best_h:
			best_h = h
			best = i
	if best < 0:
		return {"pos": Vector2.ZERO, "heat": 0.0, "spread": 0.0}
	var c := Vector2.ZERO
	var sw := 0.0
	for q in live:
		if (q[0] as Vector2).distance_to(live[best][0]) <= CLUSTER_R:
			c += q[0] * q[1]
			sw += q[1]
	c /= sw
	var spread := 0.0
	for q in live:
		if (q[0] as Vector2).distance_to(live[best][0]) <= CLUSTER_R:
			spread = maxf(spread, (q[0] as Vector2).distance_to(c))
	return {"pos": c, "heat": best_h, "spread": spread}

## Centroid of the largest group of combat units (either side).
func biggest_army() -> Dictionary:
	var pts: Array = []
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.kind == "unit" and v.type != "worker":
			pts.append(Vector2(v.position.x, v.position.z))
	var best := -1
	var best_n := 0
	for i in pts.size():
		var n := 0
		for q in pts:
			if (q as Vector2).distance_to(pts[i]) <= 8.0:
				n += 1
		if n > best_n:
			best_n = n
			best = i
	if best < 0 or best_n < 3:
		return {}
	var c := Vector2.ZERO
	var k := 0
	for q in pts:
		if (q as Vector2).distance_to(pts[best]) <= 8.0:
			c += q
			k += 1
	return {"pos": c / k, "n": best_n}

func update(delta: float, tick: int) -> void:
	if not enabled or world == null:
		return
	match mode:
		"overview":
			_target = Vector2(world.W * 0.5, world.H * 0.5)
			if _overview_dist < 0.0:
				_overview_dist = _fit_whole_map()
			_target_dist = _overview_dist
		"fixed":
			_target = fixed_focus
			_target_dist = fixed_dist
		_:
			_follow(delta, tick)
	# smooth drift toward the framed point (offset so it lands in the HUD-free area)
	var k := 1.0 - exp(-delta * 2.2)
	_focus = _focus.lerp(_target, k) if _have_focus else _target
	_have_focus = true
	var want := clampf(_target_dist * zoom_bias, world.cam.min_dist, world.cam.max_dist)
	world.cam._target_dist = lerpf(world.cam._target_dist, want, 1.0 - exp(-delta * 1.4))
	world.cam.focus(_focus + _screen_offset())

func _follow(delta: float, tick: int) -> void:
	_hold += delta
	var hs := hotspot(tick)
	var cand: Variant = null
	var cand_dist := 26.0
	if float(hs.heat) >= 2.5:
		cand = hs.pos
		cand_dist = clampf(18.0 + float(hs.spread) * 1.6, 18.0, 34.0)
	else:
		var army := biggest_army()
		if not army.is_empty():
			cand = army.pos
			cand_dist = clampf(20.0 + float(army.n) * 0.35, 20.0, 32.0)
		else:
			_base_t += delta
			var starts: Array = world.map.get("starts", [])
			if _base_t > 6.0 or _hold > 6.0:
				_base_t = 0.0
				_base_i = (_base_i + 1) % maxi(1, starts.size())
			if _base_i < starts.size():
				cand = Vector2(float(starts[_base_i].x), float(starts[_base_i].y) + 2.0)
				cand_dist = 24.0
	if cand == null:
		return
	var far: bool = (cand as Vector2).distance_to(_target) > 10.0
	if not far:
		_target = cand   # same shot: drift with the action
		_target_dist = lerpf(_target_dist, cand_dist, 0.05)
	elif _hold >= hold_sec:
		_target = cand   # cut to new action (smoothed pan)
		_target_dist = cand_dist
		_hold = 0.0

## Distance that shows all four map corners inside free_rect (+4% margin).
func _fit_whole_map() -> float:
	var vp := world.get_viewport()
	var sz := vp.get_visible_rect().size if vp else Vector2(1600, 900)
	var k := sz / Vector2(1600, 900)
	var r := Rect2(free_rect.position * k, free_rect.size * k)
	# fit around the screen centre with the free rect's size; _screen_offset() then moves it into place
	var centred := Rect2(sz * 0.5 - r.size * 0.5, r.size)
	return world.cam.fit_dist(Vector2(world.W * 0.5, world.H * 0.5), centred) * 1.04

func _screen_offset() -> Vector2:
	var vp := world.get_viewport()
	if vp == null:
		return Vector2.ZERO
	var sz := vp.get_visible_rect().size
	var fc := free_center * (sz / Vector2(1600, 900))
	var a = world.cam.screen_to_tile(sz * 0.5)
	var b = world.cam.screen_to_tile(fc)
	if a == null or b == null:
		return Vector2.ZERO
	return (a as Vector2) - (b as Vector2)

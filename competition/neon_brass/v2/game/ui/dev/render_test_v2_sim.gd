extends SceneTree
## Dev (ruleset v2): render the REAL v2 sim. Every v2 type is placed with the sim's test-only
## debug_spawn on a v2 map (default district_two), both factions: units (worker, infantry,
## antiarmor, tank, siege, drone), buildings (depot, turret, lab, sensor, barracks, factory, a
## depot under construction), and the map's Neon Masts. Doctrines are researched in a pre-roll
## (Overclock unlocks jam, Drone Wing the drone), then the sim runs: the armies fight (every
## weapon fires), the Hacker tank jams the Suits turret, the Suits HQ sweeps, labs finish a
## research, squads capture three masts and win on masts (victory_ticks lowered by a rules
## override). Saves screenshots and checks that every v2 event type came out of the sim and
## that every entity type built visible geometry.
##   godot --path game -s res://ui/dev/render_test_v2_sim.gd -- --out=<dir> [--swap] [--map=district_two]
## Prints one JSON line {"render_test_v2_sim": "pass"|"fail", ...}.

const UNIT_ROW := ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]
const RUN_FRAME := 100          # the sim is frozen before this frame (static shots)

var sim: Sim
var world: WorldView
var minimap: Minimap
var overlay: WorldOverlay
var out_dir := "user://render_test_v2_sim"
var map_name := "district_two"
var swap := false
var factions := ["hackers", "suits"]
var frames := 0
var seen := 0
var origin := Vector2i(10, 10)
var shots := []                 # [frame, name, focus Vector2, dist]
var saved: Array = []
var problems: Array = []
var ev_count := {}              # event type -> count ("shot:<unit_type>" for shots)
var submits := {}               # name -> submit result
var ids := {}                   # "<p>:<type>" -> id
var masts_used: Array = []
var victory_frame := -1

func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			out_dir = a.substr(6)
		elif a == "--swap":
			swap = true
		elif a.begins_with("--map="):
			map_name = a.substr(6)
	if swap:
		factions = ["suits", "hackers"]
	DirAccess.make_dir_recursive_absolute(out_dir)
	sim = Sim.new({"ruleset": "v2", "map": map_name, "seed": 7,
		"players": [{"faction": factions[0]}, {"faction": factions[1]}],
		"rules": {"mast": {"victory_ticks": 600}}})
	GameData.set_ruleset(str(sim.ruleset))
	var map: Dictionary = sim._map_data
	origin = _open_area(map, 26, 16)
	_setup_scene()
	world = WorldView.new()
	root.add_child(world)
	world.setup(map, factions, -1, false)
	var layer := CanvasLayer.new()
	root.add_child(layer)
	overlay = WorldOverlay.new()
	overlay.world = world
	overlay.local_player = -1
	overlay.show_all_bars = true
	layer.add_child(overlay)
	minimap = Minimap.new()
	minimap.position = Vector2(12, 676)
	minimap.size = Vector2(212, 212)
	layer.add_child(minimap)
	minimap.setup(world)
	var o := Vector2(origin)
	var m0: Vector2 = masts_used[0] if not masts_used.is_empty() else o
	shots = [
		[40, "units", o + Vector2(7, 4.5), 13.0],
		[80, "buildings", o + Vector2(9, 10.5), 17.0],
		[RUN_FRAME + 22, "events", o + Vector2(9, 8.0), 22.0],
		[RUN_FRAME + 60, "fight", o + Vector2(8, 6.0), 18.0],
		[RUN_FRAME + 70, "mast", m0, 15.0],
	]
	# "victory" (overview) is taken 20 frames after the mast_victory event, see _process
	world.cam.dist = float(shots[0][3])
	world.cam._target_dist = float(shots[0][3])
	world.cam.focus(shots[0][2])

func _sub(name: String, p: int, cmd: Dictionary) -> void:
	var r: Dictionary = sim.submit(p, cmd)
	submits[name] = r
	if not bool(r.get("ok", false)):
		problems.append("submit %s rejected: %s %s" % [name, r.get("error", "?"), r.get("detail", "")])

func _spawn(p: int, type: String, x: float, y: float) -> int:
	if not GameData.faction_has(type, factions[p]):
		return -1
	var id := int(sim.debug_spawn(p, type, x, y))
	ids["%d:%s" % [p, type]] = id
	return id

func _setup_scene() -> void:
	var o := origin
	for p in 2:
		sim.debug_set_brass(p, 5000)
	# labs first; doctrines in a pre-roll so jam and drones are unlocked when the fight starts
	# a second lab each researches Deep Satchels (900 ticks), started so it finishes ~60 ticks
	# after the sim starts running: the research_done event plays during the run
	var labs := []
	var labs2 := []
	for p in 2:
		labs.append(_spawn(p, "lab", o.x + 8, o.y + 9 + p * 4))
		labs2.append(_spawn(p, "lab", o.x + 23, o.y + 9 + p * 4))
	for p in 2:
		_sub("doctrine_%d" % p, p, {"tool": "research", "building": labs[p], "tech": "overclock" if factions[p] == "hackers" else "drone_wing"})
	var pre := 1210
	var start2 := pre - int(GameData.tech("logistics").get("ticks", 900)) + 60
	for i in pre:
		if i == start2:
			for p in 2:
				_sub("research_%d" % p, p, {"tool": "research", "building": labs2[p], "tech": "logistics"})
		sim.step()
	for p in 2:
		var done: Array = sim.observe(p).get("tech", {}).get("done", [])
		if done.is_empty():
			problems.append("P%d doctrine not done after the pre-roll" % (p + 1))
	# units: P1 row and P2 row, facing each other
	for p in 2:
		var i := 0
		for t in UNIT_ROW:
			_spawn(p, t, o.x + 2.0 + i * 2.2, o.y + 2.5 + p * 3.5)
			i += 1
	# buildings: depot, turret, (lab above), sensor, then barracks / factory
	for p in 2:
		var by := o.y + 9 + p * 4
		_spawn(p, "depot", o.x + 1, by)
		_spawn(p, "turret", o.x + 5, by)
		_spawn(p, "sensor", o.x + 12, by)
		_spawn(p, "barracks" if p == 0 else "factory", o.x + 19, by)
	# a depot under construction: a P1 worker from the base builds it (the site appears at once)
	var w := -1
	for e in sim.view(0).entities:
		if e.kind == "unit" and e.type == "worker" and int(e.owner) == 0 and int(e.id) != int(ids.get("0:worker", -1)):
			w = int(e.id)
			break
	var site := Vector2i(-1, -1)
	for dy in range(0, 8):
		for dx in range(0, 6):
			if site.x < 0 and str(sim.placement_error(0, "depot", o.x + 15 + dx, o.y + 9 + dy)) == "":
				site = Vector2i(o.x + 15 + dx, o.y + 9 + dy)
	if w >= 0 and site.x >= 0:
		_sub("build_depot", 0, {"tool": "build", "unit": w, "building": "depot", "x": site.x, "y": site.y})
	else:
		problems.append("no depot site / builder")
	# masts: P1 squads on the three masts nearest the test area (majority of 4 = 3), P2 contests one
	var ms: Array = sim.view(-1).entities.filter(func(e): return e.kind == "mast")
	var c := Vector2(o) + Vector2(13, 8)
	ms.sort_custom(func(a, b): return Vector2(a.x, a.y).distance_to(c) < Vector2(b.x, b.y).distance_to(c))
	var need := int(floor(ms.size() / 2.0)) + 1
	for k in mini(need, ms.size()):
		var m: Dictionary = ms[k]
		masts_used.append(Vector2(float(m.x), float(m.y)))
		for off in [Vector2(1.3, 0), Vector2(-1.3, 0), Vector2(0, 1.3)]:
			sim.debug_spawn(0, "infantry", float(m.x) + off.x, float(m.y) + off.y)
	if ms.size() > need:   # a contested one: one squad each
		var m: Dictionary = ms[need]
		masts_used.append(Vector2(float(m.x), float(m.y)))
		sim.debug_spawn(0, "infantry", float(m.x) + 1.3, float(m.y))
		sim.debug_spawn(1, "infantry", float(m.x) - 1.3, float(m.y))
	seen = sim.tick

## The scripted v2 events, submitted when the sim starts running.
func _start_events() -> void:
	var h := factions.find("hackers")
	var s := 1 - h
	var tank := int(ids.get("%d:tank" % h, -1))
	var tur := int(ids.get("%d:turret" % s, -1))
	if tank >= 0 and tur >= 0:
		_sub("jam", h, {"tool": "use_ability", "unit": tank, "ability": "jam", "target": tur})
	var hq := -1
	for e in sim.view(s).entities:
		if e.kind == "building" and e.type == "hq" and int(e.owner) == s:
			hq = int(e.id)
	var spot := Vector2(origin) + Vector2(13, 5)
	if hq >= 0:
		_sub("sweep", s, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": snappedf(spot.x, 0.1), "y": snappedf(spot.y, 0.1)})

## Top-left of an all-street rect (w x h tiles) nearest the map centre.
func _open_area(map: Dictionary, w: int, h: int) -> Vector2i:
	var tiles: Array = map.get("tiles", [])
	var W := int(map.get("width", 64))
	var H := int(map.get("height", 64))
	var best := Vector2i(4, 4)
	var bd := 1e9
	for y in range(1, H - h - 1):
		for x in range(1, W - w - 1):
			var ok := true
			for yy in range(y, y + h, 2):
				var row: String = tiles[yy] if yy < tiles.size() else ""
				for xx in range(x, x + w, 2):
					if xx >= row.length() or row[xx] != ".":
						ok = false
						break
				if not ok:
					break
			if ok:
				var d := Vector2(x + w * 0.5 - W * 0.5, y + h * 0.5 - H * 0.5).length()
				if d < bd:
					bd = d
					best = Vector2i(x, y)
	return best

func _process(_delta: float) -> bool:
	frames += 1
	if frames == RUN_FRAME:
		_start_events()
	if frames >= RUN_FRAME and sim.winner() < 0:
		for i in (4 if frames < RUN_FRAME + 80 else 8):
			sim.step()
	world.sync(sim.view(-1))
	var evs: Array = sim.events_since(seen)
	seen = sim.tick
	for ev in evs:
		var k := str(ev.get("type", ""))
		if k == "shot":
			k = "shot:" + str(ev.get("unit_type", ""))
		ev_count[k] = int(ev_count.get(k, 0)) + 1
		if k == "mast_victory" and victory_frame < 0:
			victory_frame = frames
			world.cam.dist = 62.0
			world.cam._target_dist = 62.0
			world.cam.focus(Vector2(world.W, world.H) * 0.5)
	world.play_events(evs, 4.0 if frames >= RUN_FRAME else 1.0)
	world.alpha = 1.0
	for s in shots:
		if frames == int(s[0]) - 25:
			world.cam.dist = float(s[3])
			world.cam._target_dist = float(s[3])
			world.cam.focus(s[2])
		if frames == int(s[0]):
			_save(str(s[1]))
	if victory_frame > 0 and frames == victory_frame + 20:
		_save("victory")
	if frames == 30:
		_check_geometry()
	if (victory_frame > 0 and frames >= victory_frame + 25) or frames >= RUN_FRAME + 400:
		_finish()
		return true
	return false

func _finish() -> void:
	var want := ["jam", "sweep", "research_done", "mast_capture", "mast_victory",
		"shot:infantry", "shot:antiarmor", "shot:tank", "shot:siege", "shot:drone", "shot:turret"]
	for k in want:
		if int(ev_count.get(k, 0)) == 0:
			problems.append("no %s event" % k)
	if str(sim.win_reason()) != "mast":
		problems.append("win_reason %s (expected mast)" % str(sim.win_reason()))
	var ok := problems.is_empty() and saved.size() == shots.size() + 1
	print(JSON.stringify({"render_test_v2_sim": "pass" if ok else "fail", "map": map_name, "factions": factions,
		"tick": sim.tick, "winner": sim.winner(), "win_reason": sim.win_reason(), "events": ev_count,
		"visuals": world.visuals.size(), "saved": saved, "problems": problems}))
	quit(0 if ok else 1)

func _save(name: String) -> void:
	var img := root.get_viewport().get_texture().get_image()
	var path := "%s/v2sim_%s%s.png" % [out_dir, name, "_swap" if swap else ""]
	if img.save_png(path) == OK:
		saved.append(path)
	else:
		problems.append("could not save " + path)

## Every v2 entity type (and every map mast) must have built visible geometry with a sensible size.
func _check_geometry() -> void:
	var types := {}
	for e in sim.view(-1).entities:
		if e.kind == "resource":
			continue
		var v: EntityVisual = world.visuals.get(int(e.id))
		if v == null:
			problems.append("no visual for %s %s" % [e.kind, e.type])
			continue
		types["%s/%d" % [e.type, int(e.owner)]] = true
		var n := 0
		var box := AABB()
		for gi in v.find_children("*", "GeometryInstance3D", true, false):
			var g := gi as GeometryInstance3D
			if g.is_visible_in_tree():
				n += 1
				var b := g.global_transform * g.get_aabb()
				box = b if n == 1 else box.merge(b)
		if n == 0 or box.size.length() < 0.3:
			problems.append("%s %s (owner %d): %d meshes, size %s" % [e.kind, e.type, int(e.owner), n, str(box.size)])
	for p in 2:
		for t in UNIT_ROW + ["hq", "depot", "turret", "lab", "sensor"]:
			if GameData.faction_has(t, factions[p]) and not types.has("%s/%d" % [t, p]):
				problems.append("P%d %s missing" % [p + 1, t])
	if not types.has("mast/-1"):
		problems.append("no neutral mast visual")

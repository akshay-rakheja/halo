extends SceneTree
## Dev (ruleset v2): render every v2 entity type from view()-shaped dictionaries, without the
## sim, on a v2 map: both factions' units (worker, infantry, antiarmor, tank, siege, drone),
## buildings (hq, barracks, factory, depot, turret, lab, sensor; one depot under construction,
## one jammed turret, one researching lab) and Neon Masts (neutral capturing, P1, P2, contested).
## Plays the v2 events (siege / antiarmor / turret shots, sweep, jam, mast capture + victory,
## research done) and saves screenshots (units, buildings, masts + minimap, events, overview).
##   godot --path game -s res://ui/dev/render_test_v2.gd -- --out=<dir> [--swap] [--map=district_two]
## --swap gives P1 the Suits and P2 the Hackers, so every type shows in both team colours.
## Prints one JSON line {"render_test_v2": "pass"|"fail", ...}: fail when a type built no
## visible geometry or a screenshot could not be saved.

const UNIT_ROW := ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]

var world: WorldView
var minimap: Minimap
var overlay: WorldOverlay
var out_dir := "user://render_test_v2"
var map_name := "district_two"
var swap := false
var factions := ["hackers", "suits"]
var frames := 0
var tick := 100
var ents: Array = []
var origin := Vector2i(10, 10)
var shots := []          # [frame, name, focus Vector2, dist]
var saved: Array = []
var problems: Array = []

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
	GameData.set_ruleset("v2")
	var map: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/maps/%s.json" % map_name))
	origin = _open_area(map, 26, 16)
	world = WorldView.new()
	root.add_child(world)
	world.setup(map, factions, -1, false)
	_make_entities(map)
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
	shots = [
		[70, "units", o + Vector2(7, 4.5), 13.0],
		[110, "buildings", o + Vector2(9, 10.5), 17.0],
		[150, "masts", o + Vector2(18.5, 7.5), 15.0],
		[200, "events", o + Vector2(9, 6.5), 21.0],
		[240, "overview", Vector2(world.W, world.H) * 0.5, 62.0],
	]
	world.cam.dist = float(shots[0][3])
	world.cam._target_dist = float(shots[0][3])
	world.cam.focus(shots[0][2])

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

func _unit(id: int, owner: int, type: String, x: float, y: float, extra := {}) -> Dictionary:
	var e := {"id": id, "owner": owner, "kind": "unit", "type": type, "x": x, "y": y, "hp": 80, "max_hp": 100,
		"facing": 0.6, "state": "idle", "target": -1, "progress": 1.0, "carrying": 0, "faction": factions[owner],
		"radius": 0.4, "slowed": false, "order": "idle"}
	if type == "drone":
		e["flying"] = true
	e.merge(extra, true)
	return e

func _bld(id: int, owner: int, type: String, tx: int, ty: int, extra := {}) -> Dictionary:
	var fp := GameData.footprint(type)
	var e := {"id": id, "owner": owner, "kind": "building", "type": type, "x": tx + fp * 0.5, "y": ty + fp * 0.5,
		"hp": 300, "max_hp": 400, "facing": 0.0, "state": "idle", "target": -1, "progress": 1.0, "carrying": 0,
		"faction": factions[owner], "tx": tx, "ty": ty, "w": fp, "h": fp, "queue": [], "train_progress": 0.0}
	if type == "sensor":
		e["stealth"] = true
	e.merge(extra, true)
	return e

func _mast(id: int, owner: int, x: int, y: int, progress: float, capturer: int, contested := false) -> Dictionary:
	return {"id": id, "owner": owner, "kind": "mast", "type": "mast", "x": x + 0.5, "y": y + 0.5, "hp": 0, "max_hp": 0,
		"facing": 0.0, "state": "contested" if contested else "idle", "target": -1, "progress": progress,
		"capturer": capturer, "contested": contested, "carrying": 0, "faction": "", "tx": x, "ty": y, "w": 1, "h": 1}

func _make_entities(map: Dictionary) -> void:
	var o := origin
	var id := 5000
	# units: P1 row and P2 row (a faction's missing type, e.g. Hacker drones, is skipped)
	for p in 2:
		var i := 0
		for t in UNIT_ROW:
			if GameData.faction_has(t, factions[p]):
				ents.append(_unit(id, p, t, o.x + 2.0 + i * 2.2, o.y + 2.5 + p * 3.5))
				id += 1
			i += 1
	# buildings: P1 then P2: depot, turret (jammed for P2), lab (researching), sensor; P1 depot under construction
	for p in 2:
		var bx := o.x + 1
		var by := o.y + 9 + p * 4
		for t in ["depot", "turret", "lab", "sensor"]:
			if not GameData.faction_has(t, factions[p]):
				continue
			var extra := {}
			if t == "turret" and p == 1:
				extra = {"jammed": true}
			if t == "lab":
				extra = {"research": "weapons", "research_progress": 0.4}
			ents.append(_bld(id, p, t, bx, by, extra))
			id += 1
			bx += GameData.footprint(t) + 1
	ents.append(_bld(id, 0, "depot", o.x + 16, o.y + 9, {"progress": 0.45, "state": "constructing"}))
	id += 1
	# HQs / barracks / factory for context (v1 types under the v2 ruleset)
	ents.append(_bld(id, 0, "barracks", o.x + 20, o.y + 9))
	id += 1
	ents.append(_bld(id, 1, "factory", o.x + 20, o.y + 13))
	id += 1
	# masts: neutral being captured by P1, P1-held, P2-held with P1 capturing, contested neutral
	ents.append(_mast(id, -1, o.x + 15, o.y + 3, 0.4, 0))
	ents.append(_mast(id + 1, 0, o.x + 18, o.y + 6, 0.0, -1))
	ents.append(_mast(id + 2, 1, o.x + 21, o.y + 3, 0.7, 0))
	ents.append(_mast(id + 3, -1, o.x + 22, o.y + 7, 0.25, 1, true))
	id += 4
	# the map's own masts (neutral), as a v2 sim would list them; ones inside the test area
	# are left out so they don't overlap the test layout
	var mi := 0
	var area := Rect2i(o, Vector2i(26, 16))
	for m in map.get("masts", []):
		mi += 1
		if area.has_point(Vector2i(int(m.x), int(m.y))):
			continue
		ents.append(_mast(9000 + mi, -1, int(m.x), int(m.y), 0.0, -1))

func _view() -> Dictionary:
	return {"tick": tick, "entities": ents, "width": world.W, "height": world.H}

func _find(owner: int, type: String) -> Dictionary:
	for e in ents:
		if int(e.owner) == owner and str(e.type) == type:
			return e
	return {}

func _events() -> Array:
	var evs: Array = []
	var s0 := _find(0, "siege")
	var s1 := _find(1, "siege")
	var tank1 := _find(1, "tank")
	var tank0 := _find(0, "tank")
	var aa0 := _find(0, "antiarmor")
	var tur0 := _find(0, "turret")
	var tur1 := _find(1, "turret")
	var lab0 := _find(0, "lab")
	for pair in [[s0, tank1, 18], [s1, tank0, 20], [aa0, tank1, 3], [tur0, _find(1, "infantry"), 4]]:
		var a: Dictionary = pair[0]
		var b: Dictionary = pair[1]
		if a.is_empty() or b.is_empty():
			continue
		evs.append({"tick": tick, "type": "shot", "x": a.x, "y": a.y, "from": a.id, "to": b.id, "tx": b.x, "ty": b.y,
			"unit_type": a.type, "owner": a.owner, "travel_ticks": pair[2]})
	if not tank0.is_empty() and not tur1.is_empty():
		evs.append({"tick": tick, "type": "jam", "x": tank0.x, "y": tank0.y, "from": tank0.id, "to": tur1.id, "owner": 0,
			"unit_type": "jam", "tx": tur1.x, "ty": tur1.y, "until": tick + 200})
	var hq_owner := 0 if factions[0] == "suits" else 1
	evs.append({"tick": tick, "type": "sweep", "x": origin.x + 9.0, "y": origin.y + 6.0, "from": -1, "owner": hq_owner,
		"radius": 10.0, "until": tick + 160, "unit_type": "sweep"})
	var m := _find(0, "mast")
	if not m.is_empty():
		evs.append({"tick": tick, "type": "mast_capture", "x": m.x, "y": m.y, "to": m.id, "owner": 0, "prev_owner": -1, "unit_type": "mast"})
	if not lab0.is_empty():
		evs.append({"tick": tick, "type": "research_done", "x": lab0.x, "y": lab0.y, "from": lab0.id, "owner": 0, "tech": "armor", "unit_type": "lab"})
	return evs

func _process(_delta: float) -> bool:
	frames += 1
	tick += 2
	world.sync(_view())
	world.alpha = 1.0
	if frames == 150 + 10:
		world.play_events(_events(), 1.0)
	if frames == 196:
		world.play_events(_events(), 1.0)   # again, so the events shot catches projectiles in flight
	if frames == 236:
		world.play_events([{"tick": tick, "type": "mast_victory", "x": world.W * 0.5, "y": world.H * 0.5, "owner": 0, "masts": 2, "hold_ticks": 3600}], 1.0)
	for s in shots:
		if frames == int(s[0]) - 30:
			world.cam.dist = float(s[3])
			world.cam._target_dist = float(s[3])
			world.cam.focus(s[2])
		if frames == int(s[0]):
			_save(str(s[1]))
	if frames == 30:
		_check_geometry()
	if frames >= 250:
		var ok := problems.is_empty() and saved.size() == shots.size()
		print(JSON.stringify({"render_test_v2": "pass" if ok else "fail", "map": map_name, "factions": factions,
			"visuals": world.visuals.size(), "saved": saved, "problems": problems}))
		quit(0 if ok else 1)
		return true
	return false

func _save(name: String) -> void:
	var img := root.get_viewport().get_texture().get_image()
	var path := "%s/v2_%s%s.png" % [out_dir, name, "_swap" if swap else ""]
	if img.save_png(path) == OK:
		saved.append(path)
	else:
		problems.append("could not save " + path)

## Every entity must have built visible geometry with a sensible size (never "nothing").
func _check_geometry() -> void:
	for e in ents:
		var v: EntityVisual = world.visuals.get(int(e.id))
		if v == null:
			problems.append("no visual for %s %s" % [e.kind, e.type])
			continue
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

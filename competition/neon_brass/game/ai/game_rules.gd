class_name AiGameRules
extends RefCounted
## Static game knowledge the AI may use (costs, footprints, map terrain).
## This is *rules* knowledge, the same a human reads in the manual; it never
## exposes hidden state. Values come from game/data/*.json (SIM lane) when present,
## with defaults so the AI lane works before the sim data lands.

const DEFAULT_COSTS := {
	"hackers": {"worker": 50, "infantry": 50, "tank": 125, "barracks": 150, "factory": 200},
	"suits": {"worker": 50, "infantry": 75, "tank": 175, "barracks": 150, "factory": 200},
}
const DEFAULT_FOOTPRINT := {"hq": Vector2i(3, 3), "barracks": Vector2i(3, 3), "factory": Vector2i(3, 3)}
const DEFAULT_POP := {"worker": 1, "infantry": 1, "tank": 3}

static var _cache: Dictionary = {}


static func _load_json(path: String) -> Variant:
	if _cache.has(path):
		return _cache[path]
	var v: Variant = null
	if FileAccess.file_exists(path):
		var j := JSON.new()
		if j.parse(FileAccess.get_file_as_string(path)) == OK:
			v = j.data
	_cache[path] = v
	return v


## Finds the stats dict for `id` in a data file of unknown-but-reasonable shape:
## {id:{...}}, {"units":{id:{...}}}, [{"id":id,...}], with optional per-faction nesting.
static func _find_entry(data: Variant, id: String, faction: String) -> Dictionary:
	if typeof(data) == TYPE_DICTIONARY:
		var d: Dictionary = data
		if d.has(faction) and typeof(d[faction]) == TYPE_DICTIONARY:
			var f := _find_entry(d[faction], id, faction)
			if not f.is_empty():
				return f
		if d.has(id) and typeof(d[id]) == TYPE_DICTIONARY:
			var e: Dictionary = d[id]
			if e.has(faction) and typeof(e[faction]) == TYPE_DICTIONARY:
				var merged := e.duplicate()
				merged.merge(e[faction], true)
				return merged
			if e.has("factions") and typeof(e.factions) == TYPE_DICTIONARY and e.factions.has(faction):
				var merged2 := e.duplicate()
				merged2.merge(e.factions[faction], true)
				return merged2
			return e
		for k in ["units", "buildings", "entities", "types"]:
			if d.has(k):
				var r := _find_entry(d[k], id, faction)
				if not r.is_empty():
					return r
	elif typeof(data) == TYPE_ARRAY:
		for e in data:
			if typeof(e) == TYPE_DICTIONARY and String(e.get("id", e.get("type", ""))) == id:
				var f2 := String(e.get("faction", faction))
				if f2 == faction or f2 == "" or f2 == "any":
					return e
	return {}


static func _entry(id: String, faction: String) -> Dictionary:
	for p in ["res://data/units.json", "res://data/buildings.json"]:
		var e := _find_entry(_load_json(p), id, faction)
		if not e.is_empty():
			return e
	return {}


static func cost(id: String, faction: String) -> int:
	var e := _entry(id, faction)
	var c: Variant = e.get("cost", e.get("brass", null))
	if typeof(c) == TYPE_DICTIONARY:
		c = c.get("brass", null)
	if typeof(c) in [TYPE_INT, TYPE_FLOAT]:
		return int(c)
	return int(DEFAULT_COSTS.get(faction, DEFAULT_COSTS.hackers).get(id, 100))


static func pop(id: String, faction: String) -> int:
	var e := _entry(id, faction)
	var p: Variant = e.get("pop", e.get("supply", null))
	if typeof(p) in [TYPE_INT, TYPE_FLOAT]:
		return int(p)
	return int(DEFAULT_POP.get(id, 1))


## A numeric stat from units/buildings data (per faction), or `default`.
static func stat(id: String, faction: String, key: String, default: float = 0.0) -> float:
	var v: Variant = _entry(id, faction).get(key, null)
	return float(v) if typeof(v) in [TYPE_INT, TYPE_FLOAT] else default


## False only when the data says the unit deals no damage (e.g. workers with "dmg": 0).
static func can_attack(id: String, faction: String) -> bool:
	var e := _entry(id, faction)
	for k in ["dmg", "damage", "attack"]:
		var v: Variant = e.get(k, null)
		if typeof(v) in [TYPE_INT, TYPE_FLOAT]:
			return float(v) > 0.0
	return true


static func footprint(id: String, faction: String = "hackers") -> Vector2i:
	var e := _entry(id, faction)
	if e.has("w") and e.has("h"):
		return Vector2i(int(e.w), int(e.h))
	for k in ["footprint", "size"]:
		var f: Variant = e.get(k, null)
		if typeof(f) == TYPE_ARRAY and f.size() >= 2:
			return Vector2i(int(f[0]), int(f[1]))
		if typeof(f) in [TYPE_INT, TYPE_FLOAT]:
			return Vector2i(int(f), int(f))
		if typeof(f) == TYPE_DICTIONARY:
			return Vector2i(int(f.get("w", f.get("x", 3))), int(f.get("h", f.get("y", 3))))
	return DEFAULT_FOOTPRINT.get(id, Vector2i(3, 3))


## Map terrain (public knowledge). Returns {"w","h","tiles":PackedStringArray} or {}.
static func map_terrain(map_name: String) -> Dictionary:
	if map_name == "":
		return {}
	var path := map_name if map_name.begins_with("res://") else "res://data/maps/%s.json" % map_name
	var m: Variant = _load_json(path)
	if typeof(m) != TYPE_DICTIONARY or not m.has("tiles"):
		return {}
	return {"w": int(m.get("width", 64)), "h": int(m.get("height", 64)),
		"tiles": PackedStringArray(m.tiles), "starts": m.get("starts", [])}


static func tile_blocked(terrain: Dictionary, x: int, y: int) -> bool:
	if terrain.is_empty():
		return x < 0 or y < 0 or x > 63 or y > 63
	if x < 0 or y < 0 or x >= terrain.w or y >= terrain.h:
		return true
	var rows: PackedStringArray = terrain.tiles
	if y >= rows.size() or x >= rows[y].length():
		return true
	return rows[y][x] == "#"


## Short rules text for LLM prompts.
static func rules_text(faction: String) -> String:
	var f := faction if faction in ["hackers", "suits"] else "hackers"
	return ("Costs (brass): worker %d, infantry %d, tank %d, barracks %d, factory %d (factory needs a finished barracks). "
		+ "Population: worker %d, infantry %d, tank %d.") % [
		cost("worker", f), cost("infantry", f), cost("tank", f), cost("barracks", f), cost("factory", f),
		pop("worker", f), pop("infantry", f), pop("tank", f)]


static func _tiles(milli: float) -> String:
	var t := milli / 1000.0
	return ("%d" % int(t)) if is_equal_approx(t, roundf(t)) else ("%.1f" % t)


static func _secs(ticks: float) -> String:
	var s := ticks / 20.0
	return ("%d" % int(s)) if is_equal_approx(s, roundf(s)) else ("%.1f" % s)


## Full rules reference for the rules-only prompt: every unit and building of both factions, from
## units.json / buildings.json / rules.json. Facts only (what things cost and do), no advice.
static func rules_reference() -> PackedStringArray:
	var L := PackedStringArray()
	var rules: Variant = _load_json("res://data/rules.json")
	var rd: Dictionary = rules if typeof(rules) == TYPE_DICTIONARY else {}
	L.append("ECONOMY")
	L.append("- One resource: brass. Each side starts with %d brass, %d workers and an hq. Population cap %d." % [
		int(rd.get("start_brass", 500)), int(rd.get("start_workers", 4)), int(rd.get("pop_cap", 40))])
	L.append("- Workers gather from brass nodes (each holds a finite amount; the state shows what is left) and carry each load back to the hq automatically.")
	L.append("- Brass is paid when a unit is queued or a building is placed; cancel refunds a queued unit.")
	L.append("- The hq trains workers, a barracks trains infantry, a factory trains tanks. A factory can only be placed once you have a finished barracks. Each building queues up to %d units." % int(rd.get("max_queue", 5)))
	L.append("- A worker builds a barracks or factory with its top-left corner on a listed valid spot; construction only progresses while a worker is next to it building.")
	L.append("")
	L.append("UNITS (hp, armour, damage per hit, seconds between hits, range in tiles, speed in tiles/s, vision in tiles, population, cost, train time in s)")
	for f in ["hackers", "suits"]:
		L.append("%s:" % f.capitalize())
		for id in ["worker", "infantry", "tank"]:
			var e := _entry(id, f)
			var s := "- %s (%s): hp %d, armour %d" % [id, String(e.get("name", id)), int(e.get("hp", 0)), int(e.get("armor", 0))]
			if float(e.get("dmg", 0)) > 0:
				s += ", damage %d every %s s, range %s" % [int(e.dmg), _secs(float(e.get("cooldown", 20))), _tiles(float(e.get("range", 0)))]
			else:
				s += ", cannot attack"
			s += ", speed %s, vision %s, pop %d, cost %d, train %s s" % [
				_tiles(float(e.get("speed", 0)) * 20.0), _tiles(float(e.get("vision", 0))), int(e.get("pop", 1)),
				int(e.get("cost", 0)), _secs(float(e.get("train_ticks", 0)))]
			if e.has("carry"):
				s += "; carries %d brass per trip, %s s to fill at a node" % [int(e.carry), _secs(float(e.get("gather_ticks", 120)))]
			if float(e.get("splash", 0)) > 0:
				s += "; each hit also deals %d%% damage to others within %s tiles; %d%% damage against buildings" % [
					int(e.get("splash_pct", 0)), _tiles(float(e.splash)), int(e.get("building_pct", 100))]
			if float(e.get("slow_pct", 0)) > 0:
				s += "; hits slow the target by %d%% for %s s" % [int(e.slow_pct), _secs(float(e.get("slow_ticks", 0)))]
			if String(e.get("ability", "")) == "hijack":
				s += "; ability hijack (use_ability): turns one visible enemy worker within %s tiles into your worker. Each Cutout can hijack once per %s s, and after any hijack none of your Cutouts can hijack for %s s" % [
					_tiles(float(e.get("ability_range", 5000))), _secs(float(e.get("ability_cooldown", 1200))), _secs(float(e.get("ability_player_cooldown", 900)))]
			L.append(s + ".")
	L.append("")
	L.append("BUILDINGS (hp, armour, cost, build time in s, footprint)")
	for f in ["hackers", "suits"]:
		var parts := PackedStringArray()
		for id in ["hq", "barracks", "factory"]:
			var e := _entry(id, f)
			var fp := footprint(id, f)
			var s := "%s (%s): hp %d, armour %d" % [id, String(e.get("name", id)), int(e.get("hp", 0)), int(e.get("armor", 0))]
			if id != "hq":
				s += ", cost %d, build %s s" % [int(e.get("cost", 0)), _secs(float(e.get("build_ticks", 0)))]
			s += ", %dx%d" % [fp.x, fp.y]
			if float(e.get("dmg", 0)) > 0:
				s += ", shoots enemy units within %s tiles of its centre for %d damage every %s s" % [
					_tiles(float(e.get("range", 0))), int(e.dmg), _secs(float(e.get("cooldown", 20)))]
			parts.append(s)
		L.append("%s: %s." % [f.capitalize(), "; ".join(parts)])
	L.append("")
	L.append("COMBAT")
	L.append("- Damage per hit = damage minus the target's armour (at least 1), varied randomly by up to %d%%." % int(rd.get("damage_jitter_pct", 25)))
	L.append("- move: go to a point and ignore enemies on the way (units on a move order do not shoot).")
	L.append("- attack_move: go to a point and fight any enemy seen on the way. attack: chase and fight one enemy.")
	L.append("- Armed units with no order shoot enemies that come within their range plus 1.5 tiles.")
	return L

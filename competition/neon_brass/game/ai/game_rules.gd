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

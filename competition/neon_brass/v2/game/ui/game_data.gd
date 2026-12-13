class_name GameData
extends RefCounted
## UI-side view of unit/building content: display names, costs, footprints, what
## trains what. Reads SIM lane's res://data/units.json + buildings.json when they
## exist (tolerant of key names), else falls back to the spec §3 defaults.
## Ruleset v2 (docs/spec-v2.md): set_ruleset("v2") switches every lookup to
## res://data/v2/{units,buildings,tech,rules}.json; v1 answers are unchanged.

const NAMES := {
	"hackers": {"hq": "Signal Den", "barracks": "Rig Shop", "factory": "Boiler Garage",
		"worker": "Tinker", "infantry": "Cutout", "tank": "Rattletrap"},
	"suits": {"hq": "Corporate Tower", "barracks": "Security Lobby", "factory": "Armour Works",
		"worker": "Clerk-Unit", "infantry": "Enforcer", "tank": "Brassback"},
}
const FALLBACK_UNITS := {
	"worker": {"cost": 50, "pop": 1, "time": 200},
	"infantry": {"cost": 90, "pop": 1, "time": 280},
	"tank": {"cost": 260, "pop": 3, "time": 520},
}
const FALLBACK_BUILDINGS := {
	"hq": {"cost": 400, "size": 3, "trains": ["worker"]},
	"barracks": {"cost": 150, "size": 3, "trains": ["infantry"]},
	"factory": {"cost": 250, "size": 3, "trains": ["tank"], "requires": "barracks"},
}
const BLURB := {
	"worker": "Gathers brass, builds structures.",
	"infantry": "Ranged trooper. Hackers' Cutouts can HIJACK enemy workers.",
	"tank": "Heavy steam-armour with splash damage.",
	"hq": "Command hub. Trains workers, accepts brass. Lose it, lose the match.",
	"barracks": "Trains infantry.",
	"factory": "Trains tanks. Requires a barracks.",
	"brass_node": "Brass deposit. Right-click with workers to gather.",
}

static var _units: Dictionary = {}
static var _buildings: Dictionary = {}
static var _loaded := false
## "v1" | "v2". Static: every match start sets it (GameScreen._begin), so a v1 match after a
## v2 one reads v1 data again.
static var ruleset := "v1"
static var _tech: Dictionary = {}
static var _rules: Dictionary = {}

static func set_ruleset(r: String) -> void:
	var want := "v2" if r == "v2" else "v1"
	if want == ruleset and _loaded:
		return
	ruleset = want
	_loaded = false
	_units = {}
	_buildings = {}
	_tech = {}
	_rules = {}

static func is_v2() -> bool:
	return ruleset == "v2"

static func _load() -> void:
	if _loaded:
		return
	_loaded = true
	if ruleset == "v2":
		_units = _read("res://data/v2/units.json")
		_buildings = _read("res://data/v2/buildings.json")
		_tech = _read("res://data/v2/tech.json")
		_rules = _read("res://data/v2/rules.json")
		return
	_units = _read("res://data/units.json")
	_buildings = _read("res://data/buildings.json")

static func _read(p: String) -> Dictionary:
	if not FileAccess.file_exists(p):
		return {}
	var d = JSON.parse_string(FileAccess.get_file_as_string(p))
	if d is Dictionary:
		# accept {"units": {...}} or {"worker": {...}} or [{id:..}]
		for k in ["units", "buildings", "types"]:
			if d.has(k):
				d = d[k]
				break
		if d is Array:
			var out := {}
			for e in d:
				if e is Dictionary and e.has("id"):
					out[str(e.id)] = e
			return out
		return d
	return {}

static func _faction_val(entry: Dictionary, key: String, faction: String, fallback: Variant) -> Variant:
	if entry.has(faction) and entry[faction] is Dictionary and entry[faction].has(key):
		return entry[faction][key]
	for fk in ["factions", "by_faction"]:
		if entry.has(fk) and entry[fk] is Dictionary and entry[fk].has(faction) and entry[fk][faction].has(key):
			return entry[fk][faction][key]
	return entry.get(key, fallback)

static func display_name(type: String, faction: String) -> String:
	if ruleset == "v2":
		return _v2_name(type, faction)
	return NAMES.get(faction, NAMES.hackers).get(type, type.capitalize().replace("_", " "))

## v2: the data's per-faction `name` (spec-v2 §2 display names); a type the faction can't
## field (drone for Hackers, sensor for Suits) uses the other faction's name.
static func _v2_name(type: String, faction: String) -> String:
	if type == "mast":
		return "Neon Mast"
	_load()
	var e: Dictionary = _units.get(type, _buildings.get(type, {}))
	for f in [faction, "hackers", "suits"]:
		if e.get(f) is Dictionary and e[f].has("name"):
			return str(e[f].name)
	return NAMES.get(faction, NAMES.hackers).get(type, type.capitalize().replace("_", " "))

static func cost(type: String, faction: String) -> int:
	_load()
	if _units.has(type):
		return int(_cost_of(_faction_val(_units[type], "cost", faction, FALLBACK_UNITS.get(type, {}).get("cost", 0))))
	if _buildings.has(type):
		return int(_cost_of(_faction_val(_buildings[type], "cost", faction, FALLBACK_BUILDINGS.get(type, {}).get("cost", 0))))
	if FALLBACK_UNITS.has(type):
		return FALLBACK_UNITS[type].cost
	return FALLBACK_BUILDINGS.get(type, {}).get("cost", 0)

static func _cost_of(v: Variant) -> int:
	if v is Dictionary:
		return int(v.get("brass", 0))
	return int(v)

static func footprint(type: String) -> int:
	_load()
	if _buildings.has(type):
		var b: Dictionary = _buildings[type]
		for k in ["size", "footprint", "w", "width"]:
			if b.has(k):
				var v = b[k]
				if v is Array:
					return int(v[0])
				if v is Dictionary:
					return int(v.get("w", v.get("x", 3)))
				return int(v)
	return int(FALLBACK_BUILDINGS.get(type, {}).get("size", 3))

## `faction`: v2 lets a building's faction entry override the type-level list (the lab
## trains drones for Suits only); v1 data has no such override.
static func trains(btype: String, faction: String = "") -> Array:
	_load()
	if _buildings.has(btype):
		var t = _buildings[btype].get("trains", null)
		if faction != "" and _buildings[btype].get(faction) is Dictionary and _buildings[btype][faction].has("trains"):
			t = _buildings[btype][faction].trains
		if t is Array:
			return t
		if t is String:
			return [t]
	return FALLBACK_BUILDINGS.get(btype, {}).get("trains", [])

static func requires(btype: String) -> String:
	_load()
	if _buildings.has(btype):
		var r = _buildings[btype].get("requires", "")
		if r is Array:
			return str(r[0]) if r.size() > 0 else ""
		return str(r) if r != null else ""
	return str(FALLBACK_BUILDINGS.get(btype, {}).get("requires", ""))

static func blurb(type: String) -> String:
	if ruleset == "v2":
		return BLURB_V2.get(type, BLURB.get(type, ""))
	return BLURB.get(type, "")

# ------------------------------------------------------------------ ruleset v2
const BLURB_V2 := {
	"worker": "Gathers brass, builds structures. One miner per brass node at a time.",
	"infantry": "Ranged trooper, good against light units. Hackers' Cutouts can HIJACK enemy workers.",
	"antiarmor": "Anti-armour infantry: strong against tanks and buildings, weak against light units.",
	"tank": "Heavy steam-armour with splash damage. Overclocked Hacker tanks can JAM turrets.",
	"siege": "Long-range artillery: outranges turrets, fragile, can't hit targets up close. Needs spotters.",
	"drone": "Fast flying scout and raider. Flies over walls; every weapon can hit it.",
	"hq": "Command hub. Trains workers, accepts brass, +15 population. Lose it, lose the match.",
	"barracks": "Trains infantry and anti-armour.",
	"factory": "Trains tanks and siege. Requires a barracks.",
	"depot": "Accepts brass (expansion) and adds +10 population (max 60).",
	"turret": "Static defence. Must stand within 8 tiles of your HQ or a depot. Requires a barracks.",
	"lab": "Researches upgrades and one doctrine per game. Requires a barracks.",
	"sensor": "Hidden listening post: vision; enemies only see it up close. Max 4.",
	"mast": "Neon Mast: army units beside it capture it (workers don't count). Hold most masts to win.",
	"brass_node": "Brass deposit. Right-click with workers to gather.",
}
## Build menu order (v2): the worker's buildable types, filtered per faction.
const V2_BUILD_ORDER := ["barracks", "factory", "depot", "turret", "lab", "sensor"]

static func _entry(type: String) -> Dictionary:
	_load()
	return _units.get(type, _buildings.get(type, {}))

## True when `faction` can field `type` (data has a faction entry for it).
static func faction_has(type: String, faction: String) -> bool:
	var e := _entry(type)
	return e.is_empty() or e.get(faction) is Dictionary

## Per-faction stat with the type-level value as fallback.
static func stat(type: String, faction: String, key: String, fallback: Variant = null) -> Variant:
	var e := _entry(type)
	if e.is_empty():
		return fallback
	return _faction_val(e, key, faction, fallback)

## Buildable building types for a faction, in menu order (v2) / v1 barracks + factory.
static func buildable(faction: String) -> Array:
	if ruleset != "v2":
		return ["barracks", "factory"]
	_load()
	var out: Array = []
	for t in V2_BUILD_ORDER:
		var b: Dictionary = _buildings.get(t, {})
		if bool(b.get("buildable", false)) and b.get(faction) is Dictionary:
			out.append(t)
	return out

static func pop(type: String, faction: String) -> int:
	return int(stat(type, faction, "pop", FALLBACK_UNITS.get(type, {}).get("pop", 1)))

static func train_ticks(type: String, faction: String) -> int:
	return int(stat(type, faction, "train_ticks", FALLBACK_UNITS.get(type, {}).get("time", 300)))

## Tech a unit needs before it can be trained ("" if none), e.g. drone -> drone_wing.
static func unit_requires_tech(type: String, faction: String) -> String:
	return str(stat(type, faction, "requires_tech", ""))

static func max_count(type: String) -> int:
	return int(_entry(type).get("max_count", 0))

## Turret anchor: radius in tiles (0 = no anchor rule) and the anchor building types.
static func anchor_radius(type: String) -> float:
	return float(_entry(type).get("anchor_radius", 0)) / 1000.0

static func anchor_types(type: String) -> Array:
	var a = _entry(type).get("anchor_types", [])
	return a if a is Array else []

static func researches(btype: String, faction: String) -> Array:
	var r = stat(btype, faction, "researches", [])
	return r if r is Array else []

static func tech(id: String) -> Dictionary:
	_load()
	var t = _tech.get(id, {})
	return t if t is Dictionary else {}

static func tech_name(id: String) -> String:
	return str(tech(id).get("name", id.capitalize().replace("_", " ")))

static func doctrines(faction: String) -> Array:
	_load()
	var out: Array = []
	for id in _tech:
		var t = _tech[id]
		if t is Dictionary and bool(t.get("doctrine", false)) and str(t.get("faction", faction)) == faction:
			out.append(str(id))
	return out

## One-line plain-language summary of a tech's effects (tooltips).
static func tech_summary(id: String, faction: String) -> String:
	var t := tech(id)
	var words := {"dmg_pct": "+%s%% damage", "armor_add": "+%s armour", "speed_pct": "+%s%% speed",
		"carry_add": "+%s brass per trip", "train_pct": "-%s%% train time", "hp_pct": "+%s%% hp",
		"range_add": "+%s tiles range", "slow_ticks_pct": "+%s%% slow duration", "ability_range_add": "+%s tiles ability range"}
	var parts: PackedStringArray = []
	for ef in t.get("effects", []):
		if not (ef is Dictionary):
			continue
		var k := str(ef.get("key", ""))
		var v := int(ef.get("value", 0))
		var num := str(v)
		if k.ends_with("range_add"):
			num = str(snappedf(v / 1000.0, 0.1))
		var txt: String = str(words.get(k, k + " %s")) % num
		var ty = ef.get("types", [])
		var who := str(ty)
		if str(ty) == "army":
			who = "army"
		elif ty is Array:
			var names: PackedStringArray = []
			for x in ty:
				names.append(display_name(str(x), faction))
			who = ", ".join(names)
		parts.append("%s (%s)" % [txt, who])
	if id == "drone_wing":
		parts.append("unlocks the Gyro Drone at the R&D Floor")
	elif id == "overclock":
		parts.append("unlocks JAM on tanks")
	return "; ".join(parts)

static func rules() -> Dictionary:
	_load()
	return _rules

## Mast rules (v2 rules.mast): capture_radius / vision in tiles, victory/capture in ticks.
static func mast_rules() -> Dictionary:
	var m = rules().get("mast", {})
	return m if m is Dictionary else {}

## Map pool for v2 match setup ("pool" picks rules.map_pool[seed % n]).
static func v2_map_pool() -> Array:
	var d = JSON.parse_string(FileAccess.get_file_as_string("res://data/v2/rules.json")) if FileAccess.file_exists("res://data/v2/rules.json") else null
	if d is Dictionary and d.get("map_pool") is Array:
		return d.map_pool
	return ["district_two", "canal_cross", "long_haul"]

static func v2_default_map() -> String:
	var d = JSON.parse_string(FileAccess.get_file_as_string("res://data/v2/rules.json")) if FileAccess.file_exists("res://data/v2/rules.json") else null
	return str(d.get("default_map", "district_two")) if d is Dictionary else "district_two"

## Unit and building type ids of the current ruleset (data key order), for pre-warming.
static func unit_types() -> Array:
	_load()
	return _units.keys().filter(func(k): return not str(k).begins_with("_"))

static func building_types() -> Array:
	_load()
	return _buildings.keys().filter(func(k): return not str(k).begins_with("_"))

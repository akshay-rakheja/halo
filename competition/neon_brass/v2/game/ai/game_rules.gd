class_name AiGameRules
extends RefCounted
## Static game knowledge the AI may use (costs, footprints, map terrain).
## This is *rules* knowledge, the same a human reads in the manual; it never
## exposes hidden state. Values come from game/data/*.json (SIM lane) when present,
## with defaults so the AI lane works before the sim data lands.
##
## Rulesets (docs/spec-v2.md §1): every lookup takes an optional `ruleset` ("v1" default, or "v2"). v1 reads
## res://data/{units,buildings,rules}.json, v2 reads res://data/v2/{units,buildings,rules,tech}.json. v1 callers
## pass nothing and get exactly the old values and text.

const DEFAULT_COSTS := {
	"hackers": {"worker": 50, "infantry": 50, "tank": 125, "barracks": 150, "factory": 200},
	"suits": {"worker": 50, "infantry": 75, "tank": 175, "barracks": 150, "factory": 200},
}
const DEFAULT_FOOTPRINT := {"hq": Vector2i(3, 3), "barracks": Vector2i(3, 3), "factory": Vector2i(3, 3)}
const DEFAULT_POP := {"worker": 1, "infantry": 1, "tank": 3}

const RULESETS := ["v1", "v2"]

static var _cache: Dictionary = {}


## The ruleset of an observation (spec-v2 §1: v1 observations have no "ruleset" key), else `fallback`.
## Unknown values read as v1.
static func ruleset_of(obs: Variant, fallback: String = "v1") -> String:
	var r: String = fallback
	if typeof(obs) == TYPE_DICTIONARY and obs.has("ruleset"):
		r = String(obs.ruleset)
	return r if r in RULESETS else "v1"


## res://data/<file> (v1) or res://data/v2/<file> (v2).
static func data_path(file: String, ruleset: String = "v1") -> String:
	return ("res://data/v2/" if ruleset == "v2" else "res://data/") + file


## rules.json of a ruleset as a Dictionary ({} if missing).
static func rules(ruleset: String = "v1") -> Dictionary:
	var r: Variant = _load_json(data_path("rules.json", ruleset))
	return r if typeof(r) == TYPE_DICTIONARY else {}


## tech.json (v2 only): {tech_id: {...}} without the "_doc" key; {} for v1.
static func techs(ruleset: String = "v2") -> Dictionary:
	if ruleset != "v2":
		return {}
	var t: Variant = _load_json(data_path("tech.json", ruleset))
	var out := {}
	if typeof(t) == TYPE_DICTIONARY:
		for k in t:
			if not String(k).begins_with("_") and typeof(t[k]) == TYPE_DICTIONARY:
				out[k] = t[k]
	return out


static func tech(id: String, ruleset: String = "v2") -> Dictionary:
	return techs(ruleset).get(id, {})


## Type ids defined in units.json / buildings.json of a ruleset, in file order ("_doc" skipped).
static func type_ids(file: String, ruleset: String = "v1") -> Array:
	var d: Variant = _load_json(data_path(file, ruleset))
	var out: Array = []
	if typeof(d) == TYPE_DICTIONARY:
		for k in d:
			if not String(k).begins_with("_") and typeof(d[k]) == TYPE_DICTIONARY:
				out.append(String(k))
	return out


## True when the faction has an entry for this type (v2: e.g. sensor is Hackers only, drone Suits only).
static func has_type(id: String, faction: String, ruleset: String = "v1") -> bool:
	for f in ["units.json", "buildings.json"]:
		var d: Variant = _load_json(data_path(f, ruleset))
		if typeof(d) == TYPE_DICTIONARY and typeof(d.get(id)) == TYPE_DICTIONARY:
			var e: Dictionary = d[id]
			return not (e.has("hackers") or e.has("suits")) or e.has(faction)
	return false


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


static func _entry(id: String, faction: String, ruleset: String = "v1") -> Dictionary:
	for p in [data_path("units.json", ruleset), data_path("buildings.json", ruleset)]:
		var e := _find_entry(_load_json(p), id, faction)
		if not e.is_empty():
			return e
	return {}


## The merged stats dict (type level + faction entry) for a unit or building.
static func entry(id: String, faction: String, ruleset: String = "v1") -> Dictionary:
	return _entry(id, faction, ruleset)


static func cost(id: String, faction: String, ruleset: String = "v1") -> int:
	var e := _entry(id, faction, ruleset)
	var c: Variant = e.get("cost", e.get("brass", null))
	if typeof(c) == TYPE_DICTIONARY:
		c = c.get("brass", null)
	if typeof(c) in [TYPE_INT, TYPE_FLOAT]:
		return int(c)
	return int(DEFAULT_COSTS.get(faction, DEFAULT_COSTS.hackers).get(id, 100))


static func pop(id: String, faction: String, ruleset: String = "v1") -> int:
	var e := _entry(id, faction, ruleset)
	var p: Variant = e.get("pop", e.get("supply", null))
	if typeof(p) in [TYPE_INT, TYPE_FLOAT]:
		return int(p)
	return int(DEFAULT_POP.get(id, 1))


## A numeric stat from units/buildings data (per faction), or `default`.
static func stat(id: String, faction: String, key: String, default: float = 0.0, ruleset: String = "v1") -> float:
	var v: Variant = _entry(id, faction, ruleset).get(key, null)
	return float(v) if typeof(v) in [TYPE_INT, TYPE_FLOAT] else default


## False only when the data says the unit deals no damage (e.g. workers with "dmg": 0).
static func can_attack(id: String, faction: String, ruleset: String = "v1") -> bool:
	var e := _entry(id, faction, ruleset)
	for k in ["dmg", "damage", "attack"]:
		var v: Variant = e.get(k, null)
		if typeof(v) in [TYPE_INT, TYPE_FLOAT]:
			return float(v) > 0.0
	return true


static func footprint(id: String, faction: String = "hackers", ruleset: String = "v1") -> Vector2i:
	var e := _entry(id, faction, ruleset)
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


## The raw map file (public map layout: tiles, starts, resources, and in v2 masts and expansion sites), or {}.
static func map_data(map_name: String) -> Dictionary:
	if map_name == "":
		return {}
	var path := map_name if map_name.begins_with("res://") else "res://data/maps/%s.json" % map_name
	var m: Variant = _load_json(path)
	return m if typeof(m) == TYPE_DICTIONARY else {}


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
static func rules_text(faction: String, ruleset: String = "v1") -> String:
	var f := faction if faction in ["hackers", "suits"] else "hackers"
	if ruleset == "v2":
		return _rules_text_v2(f)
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
static func rules_reference(ruleset: String = "v1") -> PackedStringArray:
	if ruleset == "v2":
		return _reference_v2()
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


## v2 one-line costs and population (full / JSON prompt).
static func _rules_text_v2(f: String) -> String:
	var parts := PackedStringArray()
	for id in ["worker", "infantry", "antiarmor", "tank", "siege", "drone", "barracks", "factory", "depot", "turret", "lab", "sensor"]:
		if has_type(id, f, "v2"):
			parts.append("%s %d" % [id, cost(id, f, "v2")])
	var pops := PackedStringArray()
	for id in ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]:
		if has_type(id, f, "v2"):
			pops.append("%s %d" % [id, pop(id, f, "v2")])
	return ("Costs (brass): %s (factory, turret and lab need a finished barracks). Population: %s; "
		+ "your cap is %d per finished hq plus %d per finished depot, at most %d.") % [", ".join(parts), ", ".join(pops),
		int(stat("hq", f, "pop_provided", 15, "v2")), int(stat("depot", f, "pop_provided", 10, "v2")), int(rules("v2").get("pop_max", 60))]


# ---------------------------------------------------------------------------
# Ruleset v2 rules reference (docs/spec-v2.md). Every number comes from game/data/v2/*.json; the words state rules
# only (what things cost and do), never advice.
# ---------------------------------------------------------------------------

const V2_UNITS := ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]
const V2_BUILDINGS := ["hq", "barracks", "factory", "depot", "turret", "lab", "sensor"]
const V2_UPGRADES := ["weapons", "armor", "logistics", "mobility"]
const V2_DOCTRINES := {"hackers": ["swarm", "overclock"], "suits": ["fortress", "drone_wing"]}


static func _pct(v: float) -> String:
	return "%d%%" % int(v)


## "army units" / "infantry and antiarmor" for an effect's `types`.
static func _types_text(types: Variant) -> String:
	if typeof(types) == TYPE_STRING:
		return "army units" if String(types) == "army" else String(types)
	var parts := PackedStringArray()
	for t in types:
		parts.append(String(t) + ("s" if String(t) in ["tank", "turret", "worker", "drone", "depot"] else ""))
	return " and ".join(parts)


## One tech's effects in words, from tech.json (vocabulary: docs/spec-v2.md §C2), plus what it unlocks.
static func effects_text(tid: String) -> String:
	var t := tech(tid, "v2")
	var parts := PackedStringArray()
	for e in t.get("effects", []):
		var v := float(e.get("value", 0))
		var who := _types_text(e.get("types", "army"))
		match String(e.get("key", "")):
			"dmg_pct": parts.append("%s +%s damage" % [who, _pct(v)])
			"armor_add": parts.append("%s +%d armour" % [who, int(v)])
			"speed_pct": parts.append("%s +%s speed" % [who, _pct(v)])
			"carry_add": parts.append("%s carry +%d brass" % [who, int(v)])
			"train_pct": parts.append("%s train %s faster" % [who, _pct(v)])
			"hp_pct": parts.append("%s +%s hp" % [who, _pct(v)])
			"range_add": parts.append("%s +%s range" % [who, _tiles(v)])
			"slow_ticks_pct": parts.append("%s slow lasts +%s" % [who, _pct(v)])
			"ability_range_add": parts.append("%s ability range +%s" % [who, _tiles(v)])
	# Unlocks are data on the gated thing (spec-v2 §C2): a unit's requires_tech, an ability's ability_requires_tech.
	for f in ["hackers", "suits"]:
		for id in V2_UNITS:
			if not has_type(id, f, "v2"):
				continue
			var u := entry(id, f, "v2")
			if String(u.get("requires_tech", "")) == tid:
				var at := ""
				for b in V2_BUILDINGS:
					if has_type(b, f, "v2") and Array(entry(b, f, "v2").get("trains", [])).has(id):
						at = b
				parts.append("unlocks %ss%s" % [id, (" at the " + at) if at != "" else ""])
			if String(u.get("ability_requires_tech", "")) == tid:
				parts.append("%ss gain %s" % [id, String(u.get("ability", ""))])
	return ", ".join(parts)


static func _weapon_text(e: Dictionary) -> String:
	return "%s %d every %s s, range %s" % [String(e.get("weapon", "?")), int(e.get("dmg", 0)),
		_secs(float(e.get("cooldown", 20))), _tiles(float(e.get("range", 0)))]


static func _unit_line_v2(id: String, f: String) -> String:
	var e := entry(id, f, "v2")
	var s := "- %s (%s): %s, hp %d, armour %d" % [id, String(e.get("name", id)), String(e.get("armor_class", "light")),
		int(e.get("hp", 0)), int(e.get("armor", 0))]
	if bool(e.get("flying", false)):
		s += ", flying"
	if float(e.get("dmg", 0)) > 0:
		s += ", " + _weapon_text(e)
		if float(e.get("min_range", 0)) > 0:
			s += " (min %s)" % _tiles(float(e.min_range))
	else:
		s += ", cannot attack"
	s += ", speed %s, vision %s, pop %d, cost %d, train %s s" % [_tiles(float(e.get("speed", 0)) * 20.0),
		_tiles(float(e.get("vision", 0))), int(e.get("pop", 1)), int(e.get("cost", 0)), _secs(float(e.get("train_ticks", 0)))]
	if e.has("carry"):
		s += "; carries %d brass per trip, %s s to fill at a node" % [int(e.carry), _secs(float(e.get("gather_ticks", 120)))]
	if float(e.get("splash", 0)) > 0:
		s += "; splash %d%% within %s tiles" % [int(e.get("splash_pct", 0)), _tiles(float(e.splash))]
	if float(e.get("slow_pct", 0)) > 0:
		s += "; hits slow the target by %d%% for %s s" % [int(e.slow_pct), _secs(float(e.get("slow_ticks", 0)))]
	if float(e.get("projectile_ticks", 0)) >= 10:
		s += "; shells land %s s after firing" % _secs(float(e.projectile_ticks))
	if String(e.get("ability", "")) != "":
		s += "; ability %s" % String(e.ability)
		if String(e.get("ability_requires_tech", "")) != "":
			s += " (needs %s)" % String(e.ability_requires_tech)
	if String(e.get("requires_tech", "")) != "":
		s += "; needs %s" % String(e.requires_tech)
	return s + "."


static func _building_part_v2(id: String, f: String) -> String:
	var e := entry(id, f, "v2")
	var fp := footprint(id, f, "v2")
	var s := "%s (%s): hp %d, armour %d" % [id, String(e.get("name", id)), int(e.get("hp", 0)), int(e.get("armor", 0))]
	if id != "hq":
		s += ", cost %d, build %s s" % [int(e.get("cost", 0)), _secs(float(e.get("build_ticks", 0)))]
	s += ", %dx%d, vision %s" % [fp.x, fp.y, _tiles(float(e.get("vision", 0)))]
	if String(e.get("requires", "")) != "":
		s += ", needs %s" % String(e.requires)
	if bool(e.get("dropoff", false)):
		s += ", drop-off"
	if int(e.get("pop_provided", 0)) > 0:
		s += ", +%d pop" % int(e.pop_provided)
	var tr: Array = e.get("trains", [])
	if not tr.is_empty():
		s += ", trains %s" % ", ".join(PackedStringArray(tr))
	if not Array(e.get("researches", [])).is_empty():
		s += ", researches"
	if float(e.get("dmg", 0)) > 0:
		s += ", shoots units: " + _weapon_text(e)
	if String(e.get("ability", "")) != "":
		s += ", ability %s" % String(e.ability)
	return s


static func _reference_v2() -> PackedStringArray:
	var rd := rules("v2")
	var L := PackedStringArray()
	var hq_pop := int(stat("hq", "hackers", "pop_provided", 15, "v2"))
	var depot_pop := int(stat("depot", "hackers", "pop_provided", 10, "v2"))
	L.append("ECONOMY")
	L.append("- One resource: brass. Each side starts with %d brass, %d workers and an hq." % [
		int(rd.get("start_brass", 500)), int(rd.get("start_workers", 4))])
	L.append("- Workers gather from brass nodes (each holds a finite amount; the state shows what is left) and carry each load to the nearest finished drop-off (hq or depot) automatically.")
	L.append("- Only %d worker at a time can mine a node. Another worker that arrives waits next to it (\"waiting\"); after %s s of waiting it moves to the nearest explored node with a free slot within %d tiles, if there is one." % [
		int(rd.get("node_miners", 1)), _secs(float(rd.get("miner_wait_switch_ticks", 20))), int(rd.get("node_search_tiles", 16))])
	L.append("- Population cap: %d per finished hq plus %d per finished depot, at most %d." % [hq_pop, depot_pop, int(rd.get("pop_max", 60))])
	L.append("- Brass is paid when a unit is queued, a building is placed or a research starts; cancel refunds a queued unit or a research.")
	L.append("- Each building queues up to %d units. A worker builds a structure with its top-left corner at tile x,y; construction only progresses while a worker is next to it building." % int(rd.get("max_queue", 5)))
	L.append("- A building's whole footprint must be inside the map, on tiles you have explored, with no terrain, building or brass node on them. The state lists some build spots that fit now, and expansion sites for depots; any other tiles that meet this rule work too.")
	L.append("- An unfinished building keeps its progress when its builder dies or leaves (its builder is then null). Build the same type at its x,y with another worker to resume it at no cost; one worker builds a site at a time.")
	var anchor := entry("turret", "hackers", "v2")
	L.append("- A turret's centre must be within %s tiles (centre to centre) of your finished %s." % [
		_tiles(float(anchor.get("anchor_radius", 8000))), " or ".join(PackedStringArray(anchor.get("anchor_types", ["hq", "depot"])))])
	var sen := entry("sensor", "hackers", "v2")
	L.append("- Sensors (Hackers only) go on any explored open tile; at most %d alive or being built. Enemies see a sensor only while one of their units or buildings is within %s tiles of it." % [
		int(sen.get("max_count", 4)), _tiles(float(sen.get("stealth_radius", 1500)))])
	L.append("")
	L.append("UNITS (armour class, hp, armour, weapon damage per hit every N s, range in tiles, speed in tiles/s, vision in tiles, population, cost, train time)")
	for f in ["hackers", "suits"]:
		L.append("%s:" % f.capitalize())
		for id in V2_UNITS:
			if has_type(id, f, "v2"):
				L.append(_unit_line_v2(id, f))
	L.append("")
	L.append("BUILDINGS (all armour class structure; hp, armour, cost, build time, footprint)")
	for f in ["hackers", "suits"]:
		var parts := PackedStringArray()
		for id in V2_BUILDINGS:
			if has_type(id, f, "v2"):
				parts.append(_building_part_v2(id, f))
		L.append("%s: %s." % [f.capitalize(), "; ".join(parts)])
	L.append("")
	L.append("DAMAGE")
	var dt: Dictionary = rd.get("damage_table", {})
	var wp := PackedStringArray()
	for w in dt:
		if String(w).begins_with("_"):
			continue
		wp.append("%s %d/%d/%d" % [w, int(dt[w].get("light", 100)), int(dt[w].get("armoured", 100)), int(dt[w].get("structure", 100))])
	L.append("- Percent of a weapon's damage dealt to light/armoured/structure targets: %s." % ", ".join(wp))
	L.append("- Damage per hit = damage x percent - the target's armour (at least 1), varied randomly by up to %d%%. Splash hits others within the radius for that share of the damage, by each one's own class and armour." % int(rd.get("damage_jitter_pct", 25)))
	L.append("")
	L.append("RESEARCH (research tool at a finished lab; one research at a time per lab; each tech once; effects apply to existing and new units; army = every unit but workers)")
	var up := PackedStringArray()
	for tid in V2_UPGRADES:
		var t := tech(tid, "v2")
		up.append("%s (%s, %d brass, %s s): %s" % [tid, String(t.get("name", tid)), int(t.get("cost", 0)), _secs(float(t.get("ticks", 0))), effects_text(tid)])
	L.append("- Upgrades: " + "; ".join(up) + ".")
	var d0 := tech("swarm", "v2")
	L.append("- Doctrines (%d brass, %s s): one per player per game. While one is in progress or done, the others are refused; cancelling one in progress frees the choice. Enemies who see your lab see its doctrine from the moment it starts." % [
		int(d0.get("cost", 200)), _secs(float(d0.get("ticks", 1200)))])
	for f in ["hackers", "suits"]:
		var dp := PackedStringArray()
		for tid in V2_DOCTRINES[f]:
			dp.append("%s: %s" % [tid, effects_text(tid)])
		L.append("- %s doctrines: %s." % [f.capitalize(), "; ".join(dp)])
	L.append("")
	L.append("ABILITIES (use_ability; the state shows when each is ready)")
	var inf := entry("infantry", "hackers", "v2")
	L.append("- hijack (Hackers infantry): turns one visible enemy worker within %s tiles into your worker. Each Cutout can hijack once per %s s, and after any hijack none of your Cutouts can hijack for %s s." % [
		_tiles(float(inf.get("ability_range", 5000))), _secs(float(inf.get("ability_cooldown", 1200))), _secs(float(inf.get("ability_player_cooldown", 900)))])
	var tk := entry("tank", "hackers", "v2")
	L.append("- jam (Hackers tank, needs %s): target a visible enemy building that shoots, within %s tiles; it cannot fire for %s s. Once per %s s per tank; a tank out of range walks there first." % [
		String(tk.get("ability_requires_tech", "overclock")), _tiles(float(tk.get("ability_range", 7000))), _secs(float(tk.get("jam_ticks", 200))), _secs(float(tk.get("ability_cooldown", 900)))])
	var sh := entry("hq", "suits", "v2")
	L.append("- sweep (Suits hq; give x,y anywhere on the map): you see a %s-tile circle there for %s s. Costs %d brass; once per %s s." % [
		_tiles(float(sh.get("sweep_radius", 10000))), _secs(float(sh.get("sweep_ticks", 160))), int(sh.get("ability_cost", 50)), _secs(float(sh.get("ability_cooldown", 900)))])
	L.append("")
	var m: Dictionary = rd.get("mast", {})
	L.append("NEON MASTS")
	L.append("- Neutral masts stand on the map (the state lists them). They cannot be attacked and block their tile.")
	L.append("- Units (not workers) within %s tiles of a mast are present. If only one player is present and does not own it, its capture rises; after %s s it becomes theirs, even from the enemy. If the other player starts capturing, progress restarts. With nobody present it falls back; with both present it is contested and holds." % [
		_tiles(float(m.get("capture_radius", 3000))), _secs(float(m.get("capture_ticks", 300)))])
	L.append("- An owned mast pays its owner %d brass every %s s and gives vision %s tiles around it." % [
		int(m.get("income", 5)), _secs(float(m.get("income_ticks", 100))), _tiles(float(m.get("vision", 6000)))])
	L.append("")
	L.append("COMBAT")
	L.append("- move: go to a point and ignore enemies on the way (units on a move order do not shoot).")
	L.append("- attack_move: go to a point and fight any enemy seen on the way. attack: chase and fight one enemy.")
	L.append("- Armed units with no order shoot enemies that come within their range plus 1.5 tiles. Hqs and turrets shoot units only, measuring range from their centre.")
	L.append("- A unit can fire at any enemy you can see, including enemies only your other units, buildings or masts see.")
	L.append("- Siege cannot fire at a target nearer than its minimum range (edge to edge); ordered to attack one, it holds position without firing.")
	L.append("- Flying units move straight over terrain and units, and every weapon can hit them.")
	return L

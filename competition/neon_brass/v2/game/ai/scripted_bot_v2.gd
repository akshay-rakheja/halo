extends "res://ai/controller.gd"
## Scripted bot for ruleset v2 (docs/spec-v2.md §10; knobs in docs/ai.md). ScriptedBot hands every
## observation with obs.ruleset == "v2" to this class, so v1 never reaches it.
##
## Fairness, as in v1: it reads only the fog-filtered observation, the public rules and the public map
## file (terrain and expansion sites), and it emits ordinary commands. Deterministic: no RNG, lists are
## processed in id order, and its memory is built only from past observations and its own orders.
##
## Plan: one miner per node, so income comes from more nodes rather than more workers: saturate the
## nodes, add depots for population and expansions, barracks, factory, lab, research and one doctrine,
## turrets at bases, and an army mixed by `comp` and bent toward counters of what the scouts saw. Siege
## shells turrets from outside their range while the army spots; squads take masts and raid workers;
## scouting is by unit, drone, sweep (Suits) or sensor (Hackers). `adaptive` reads the enemy's plan and
## switches its own. Levels set the defaults, presets overlay a style, `tune` overrides single knobs.

const _Rules = preload("res://ai/game_rules.gd")
const _Tools = preload("res://ai/tools.gd")
const _LlmPrompt = preload("res://ai/llm_controller.gd")
const _PromptLib = preload("res://ai/prompt.gd")
const _V1 = preload("res://ai/scripted_bot.gd")

const RS := "v2"
const ARMY := ["infantry", "antiarmor", "tank", "siege", "drone"]
const PROD := {"barracks": ["infantry", "antiarmor"], "factory": ["tank", "siege"], "lab": ["drone"]}
const DOCTRINES := {"hackers": ["swarm", "overclock"], "suits": ["fortress", "drone_wing"]}
## A doctrine asked of the wrong faction becomes the other faction's doctrine of the same style.
const DOCTRINE_SWAP := {"swarm": "drone_wing", "drone_wing": "swarm", "overclock": "fortress", "fortress": "overclock"}
const SITE_ORDER := {"natural": 0, "third": 1, "centre": 2, "home": 3}
const BUILD_TIMEOUT := 200   # ticks for a build order to show its construction site
const STALL_TICKS := 900     # an unfinished site whose progress has not moved for this long is abandoned
const LOST_TICKS := 40       # ... or this long with nobody building it: resumed by a free worker, or written off
const MAX_RESUMES := 3       # resume orders per construction site at most
const EXP_WALK_TICKS := 1500 # a worker sent to explore an expansion site gets this long
const EXP_SEE := 2.5         # ... and the depot is ordered once a unit is within its vision minus this of the site
const MAST_COOL := 1500      # a mast where the squad lost a unit or fell back is left alone this long
const ESCORT := 2            # army units that guard an expansion while it is scouted and built
const FLOAT_TICKS := 300     # brass floating this long with all production busy buys extra production
const FOCUS_RADIUS := 7.5    # focus fire: armed enemies this close to the army's body are targets
const FOCUS_TARGETS := 3     # focus fire: at most this many targets at once
const FOCUS_EVERY := 40      # focus fire: re-issue at least this often while the targets live
const CELL := 4              # explored-memory cell size in tiles
const CROWD_R := 13          # a crowded base: tiles this far from each base centre are searched for a spot
const CROWD_RETRY := 150     # ... and when none passes, the search waits this long before running again
const HOLD_R := 9.0          # hold_home: an outmatching attack is met beside the hq until it comes this close
const ENEMY_CLEAR := 8.0     # no building is started this close to a visible enemy army unit
const TEACHER_PROMPT := {"native_tools": true, "plan": true, "max_commands": 12}

## Command priorities: when a decision has more than 11 commands, the highest numbers are dropped.
const PR_DEFEND := 0
const PR_ABILITY := 1
const PR_ARMY := 2
const PR_GATHER := 3
const PR_BUILD := 4
const PR_RESEARCH := 5
const PR_TRAIN := 6
const PR_SQUAD := 7
const PR_SCOUT := 8
const PR_RALLY := 9

## Every knob with its normal value. Levels and presets overlay this; docs/ai.md describes each one.
const DEFAULTS := {
	"every": 20, "reissue": 100, "queue_depth": 2,
	# economy
	"workers": 22, "workers_per_node": 2, "depot_slack": 4, "expand_at": 3000, "expand_sat": 0.8, "max_bases": 2,
	"safe_expand": false,
	# production
	"barracks_at": 7, "max_barracks": 2, "factory_at": 3600, "max_factory": 1,
	"comp": {"infantry": 3, "antiarmor": 1, "tank": 2, "siege": 0.5, "drone": 0},
	"counter": 0.3,
	# defence
	"turrets": 1, "turret_at": 4800, "defend_radius": 14.0, "home_guard": 0, "hold_home": true,
	# tech
	"lab_at": 4800, "upgrades": ["weapons", "armor"], "doctrine": "auto", "doctrine_at": 6000, "jam": true,
	# map
	"mast_squad": 2, "mast_at": 4800,
	# information
	"scout_at": 2400, "rescout": 4800, "sweeps": true, "sensors": 1,
	"adaptive": false,
	# army (the v1 knobs)
	"attack_after": 4800, "first_wave": 14, "wave_growth": 3, "advantage": 1.3, "retreat_frac": 0.3,
	"target": "hq", "harass": 0, "harass_at": 2400, "regroup": true, "focus_hq": true, "stage_fwd": 7.0,
	"all_in": false, "hijack": true, "value_compare": true, "counter_attack": false,
	# micro
	"focus_fire": false,
}

const LEVELS := {
	"easy": {"every": 40, "reissue": 200, "queue_depth": 1, "workers": 12, "depot_slack": 2, "expand_at": -1, "max_bases": 1,
		"barracks_at": 8, "max_barracks": 1, "factory_at": 7200, "max_factory": 1,
		"comp": {"infantry": 3, "antiarmor": 1, "tank": 1, "siege": 0, "drone": 0}, "counter": 0.0,
		"turrets": 0, "defend_radius": 10.0, "lab_at": -1, "upgrades": [], "doctrine": "none", "jam": false,
		"mast_squad": 0, "scout_at": -1, "rescout": 0, "sweeps": false, "sensors": 0,
		"attack_after": 7200, "first_wave": 8, "wave_growth": 2, "advantage": 0.0, "retreat_frac": 0.0,
		"regroup": false, "focus_hq": false, "hijack": false, "value_compare": false, "hold_home": false},
	"normal": {},
	# Measured against normal (docs/ai.md): pop is capped at 60, so more workers shrink the maxed army, but
	# a node takes one miner at a time, so the same workers over three bases mine more; early tech delays the
	# army, and deciding every 10 ticks lost to every 20. Hard wins by expanding sooner and to a third base
	# (once its army is worth the enemy army it knows of), spending on army rather than turrets, teching later,
	# taking masts sooner, scouting and countering more, re-issuing faster, attacking at a smaller edge and
	# hitting back when an attack breaks on its defence. As Hackers it scouts later with infantry instead of a
	# worker, so the scout can hijack the enemy's expansion builder; as Suits it may build a third barracks.
	# (Adaptive and turrets lost games against normal once normal held at home.)
	"hard": {"reissue": 60, "expand_at": 2400, "max_bases": 3, "safe_expand": true, "turrets": 0, "lab_at": 7200,
		"doctrine_at": 8400, "counter": 0.6, "advantage": 1.1, "mast_squad": 3, "mast_at": 3000, "scout_at": 1200,
		"rescout": 2400, "counter_attack": true, "hackers": {"scout_at": 2400}, "suits": {"max_barracks": 3}},
}

## Style overlays on a level: {"level": "hard", "preset": "turtle"}. Each one leans on one mechanic.
const PRESETS := {
	"rush": {"workers": 12, "barracks_at": 5, "max_barracks": 3, "factory_at": -1, "max_factory": 0, "expand_at": -1,
		"max_bases": 1, "lab_at": -1, "upgrades": [], "doctrine": "none", "turrets": 0, "mast_squad": 0, "sensors": 0,
		"comp": {"infantry": 4, "antiarmor": 1, "tank": 0, "siege": 0, "drone": 0}, "first_wave": 6, "wave_growth": 2,
		"attack_after": 1800, "advantage": 0.0, "retreat_frac": 0.0, "target": "economy", "depot_slack": 3},
	"timing": {"expand_at": 7200, "max_bases": 2, "factory_at": 1800, "max_factory": 2, "lab_at": 2400,
		"upgrades": ["weapons", "armor"], "doctrine_at": 3600, "turrets": 0, "mast_squad": 0,
		"comp": {"infantry": 2, "antiarmor": 1, "tank": 3, "siege": 1, "drone": 0},
		"first_wave": 16, "attack_after": 6000, "wave_growth": 4, "advantage": 0.0},
	"boom": {"workers": 44, "expand_at": 1500, "expand_sat": 0.6, "max_bases": 4, "depot_slack": 6, "turrets": 1,
		"turret_at": 2400, "home_guard": 2, "upgrades": ["logistics", "weapons", "armor", "mobility"], "lab_at": 3600,
		"max_barracks": 3, "max_factory": 2, "factory_at": 3600, "attack_after": 9000, "first_wave": 22, "advantage": 1.3},
	"turtle": {"turrets": 3, "turret_at": 2000, "expand_at": 3600, "max_bases": 2, "doctrine": "fortress",
		"lab_at": 2400, "doctrine_at": 3000, "upgrades": ["armor", "weapons"], "defend_radius": 18.0, "mast_squad": 0,
		"barracks_at": 5, "hold_home": false, "comp": {"infantry": 2, "antiarmor": 2, "tank": 2, "siege": 2, "drone": 0},
		"attack_after": 9000, "first_wave": 20, "advantage": 1.3},
	"swarm": {"doctrine": "swarm", "lab_at": 2000, "doctrine_at": 2400, "upgrades": ["weapons", "mobility"],
		"max_barracks": 4, "max_factory": 1, "hijack": true,
		"comp": {"infantry": 4, "antiarmor": 2, "tank": 0.5, "siege": 0, "drone": 1}, "first_wave": 16, "attack_after": 4800},
	"overclock": {"doctrine": "overclock", "lab_at": 2400, "doctrine_at": 3000, "upgrades": ["weapons", "armor"],
		"factory_at": 1800, "max_factory": 3, "max_barracks": 1, "jam": true,
		"comp": {"infantry": 2, "antiarmor": 1, "tank": 4, "siege": 0.5, "drone": 0}, "first_wave": 10},
	"fortress": {"doctrine": "fortress", "lab_at": 2400, "doctrine_at": 3000, "turrets": 2, "turret_at": 2400,
		"hold_home": false, "upgrades": ["armor", "weapons"], "comp": {"infantry": 4, "antiarmor": 1, "tank": 1, "siege": 2, "drone": 0},
		"first_wave": 16, "attack_after": 7200},
	"drone_wing": {"doctrine": "drone_wing", "lab_at": 3600, "doctrine_at": 4200, "upgrades": ["mobility", "weapons"],
		"comp": {"infantry": 3, "antiarmor": 1, "tank": 1, "siege": 0, "drone": 3}, "harass": 4, "harass_at": 6000,
		"target": "economy"},
	"mast": {"mast_squad": 6, "mast_at": 1800, "target": "masts", "upgrades": ["mobility", "weapons"], "expand_at": 4800,
		"comp": {"infantry": 4, "antiarmor": 1, "tank": 1, "siege": 0, "drone": 1}, "attack_after": 9000},
	"harass": {"harass": 6, "harass_at": 2400, "target": "economy", "upgrades": ["mobility", "weapons"],
		"comp": {"infantry": 4, "antiarmor": 1, "tank": 1, "siege": 0, "drone": 2}},
	"adaptive": {"adaptive": true, "counter": 0.7, "scout_at": 1200, "rescout": 1800, "sweeps": true, "sensors": 2},
}

var level: String = "normal"
var preset: String = ""
var P: Dictionary = {}
var _cfg: Dictionary = {}
var _base_P: Dictionary = {}   # P after faction overrides, before adaptive overlays
var _tuned := false
var _doctrine := ""            # the doctrine this bot will research ("" = none)

var _teacher: Dictionary = {}
var _teacher_notes = _PromptLib.Notes.new()

# --- per decision -----------------------------------------------------------
var _o: Dictionary = {}
var _t := 0
var _mw := 64
var _mh := 64
var _map_name := ""
var _brass := 0
var _reserve := 0
var _pop := 0
var _cap := 15
var _pop_max := 60
var _home := Vector2.ZERO
var _center := Vector2.ZERO
var _estart := Vector2.ZERO
var _staging := Vector2.ZERO
var _units: Array = []
var _workers: Array = []
var _army_all: Array = []
var _bld: Array = []
var _hq: Dictionary = {}
var _enemies: Array = []
var _nodes: Array = []
var _bases: Array = []         # finished own drop-offs: {"id","type","pos","nodes":[...],"miners","waiting"}
var _node_load: Dictionary = {}
var _cmds: Array = []          # [{"p": priority, "i": order, "c": command}]
var _why := PackedStringArray()
var _claimed: Dictionary = {}
var _grouped := false
var _defending := false
var _builders: Array = []
var _builds_issued := 0        # build orders this decision (both _build passes)
var _float_since := -1         # tick since which brass has floated with all production busy (-1: not floating)
var _focus_state: Dictionary = {} # focus fire: "army" / "defend" -> [target ids, tick issued]
var _e_turrets: Array = []     # known enemy turrets (dicts with x, y)

# --- memory -----------------------------------------------------------------
var _last_tick := 0
var _pending: Array = []       # [{"type", "tl": Vector2i, "until", "worker"}]
var _bad_spots: Dictionary = {}
var _site_seen: Dictionary = {}
var _abandoned: Dictionary = {}
var _rally_key: Dictionary = {}
var _cost_floor: Dictionary = {}
var _no_try: Dictionary = {}   # tech / unit / ability -> tick until which we stop trying it
var _sensor_off := false
var _enemy_hq: Dictionary = {}
var _e_seen: Dictionary = {}   # enemy unit id -> [type, last tick seen]
var _e_val_est := 0.0
var _e_doctrine := ""
var _e_first: Dictionary = {}  # "expand" / "turret" / "lab" / "rush" / "army" -> first tick seen
var _plan := ""
var _plan_t := -100000
var _attack_active := false
var _wave_size := 0
var _waves_sent := 0
var _last_attack_order := -100000
var _regroup_until := -1
var _targets_cleared: Array = []
var _eco_done := false
var _target_kind := "hq"
var _last_stage_order := -100000
var _mast_ids: Array = []
var _mast_target := -1
var _last_mast_order := -100000
var _mast_hot: Dictionary = {}   # mast id -> tick until which the squad leaves it alone (it lost units there)
var _def_peak := 0.0       # value of the largest enemy attack in the defence going on (0 = none)
var _def_start_val := 0.0  # our defenders' value when that defence started
var _harass_ids: Array = []
var _harass_refill := 0
var _last_harass_order := -100000
var _guard_ids: Array = []
var _last_guard_order := -100000
var _escort_ids: Array = []      # units guarding an expansion until its depot is up
var _exp_site_pt := Vector2(-1, -1)
var _scout_id := -1
var _scout_wps: Array = []
var _scout_wp_until := 0
var _scouts_sent := 0
var _last_scout := -100000
var _drone_scout := -1
var _drone_wp := 0
var _last_drone_order := -100000
var _last_sweep := -100000
var _sweep_i := 0
var _exp_worker := -1
var _exp_until := 0
var _last_rebalance := -100000
var _last_rally_set := -100000
var _jam_until: Dictionary = {}
var _last_orders: Dictionary = {} # order key -> [tick, target, ids hash] (see _fresh)
var _hijack_tries := 0
var _terrain: Dictionary = {}
var _map_sites: Array = []
var _map_nodes: Array = []       # node tiles from the public map data (Vector2i)
var _site_builder: Dictionary = {} # construction site id -> the worker we sent to build it
var _site_resumes: Dictionary = {} # construction site id -> resume orders sent for it
var _crowd_retry: Dictionary = {} # building type -> tick before which the crowded-base search does not run again
var _crowd_offs: Array = []      # tile offsets within CROWD_R, nearest first (built once)
var _map_loaded := false
var _explored := PackedByteArray()
var _cw := 0
var _ch := 0


func _init(p_player: int = 0, p_config: Dictionary = {}, p_faction: String = "") -> void:
	super(p_player, p_config, p_faction)
	level = String(p_config.get("level", "normal"))
	if not LEVELS.has(level):
		level = "normal"
	_cfg = p_config
	P = config_for(level, p_config, faction)
	preset = String(P.get("_preset", ""))
	P.erase("_preset")
	_wave_size = int(P.first_wave)
	var rp: Variant = p_config.get("record_prompt", false)
	if typeof(rp) == TYPE_DICTIONARY or (typeof(rp) == TYPE_BOOL and rp):
		_teacher = TEACHER_PROMPT.duplicate()
		if typeof(rp) == TYPE_DICTIONARY:
			_teacher.merge(rp, true)


## The knob dict for a level and controller config: DEFAULTS, then the level, then the preset
## (config "preset", or "preset" inside "tune"), then "tune". "_preset" carries the preset name.
## Any layer may hold per-faction overrides under "hackers" / "suits". With `fac` given, each layer's
## override for that faction applies right after the layer itself (so a later layer beats an earlier
## override); without it the overrides of all layers are merged key by key and kept under the faction
## keys, for the bot to apply once it learns its faction.
static func config_for(lvl: String, cfg: Dictionary, fac: String = "") -> Dictionary:
	var tune: Dictionary = {}
	if typeof(cfg.get("tune")) == TYPE_DICTIONARY:
		tune = cfg.tune
	var pr := String(cfg.get("preset", tune.get("preset", "")))
	var layers: Array = [DEFAULTS, LEVELS.get(lvl, {})]
	if PRESETS.has(pr):
		layers.append(PRESETS[pr])
	else:
		pr = ""
	if not tune.is_empty():
		layers.append(tune)
	var p: Dictionary = {}
	for layer in layers:
		var top: Dictionary = layer.duplicate(true)
		top.erase("hackers")
		top.erase("suits")
		p.merge(top, true)
		for f in ["hackers", "suits"]:
			if typeof(layer.get(f)) != TYPE_DICTIONARY:
				continue
			if fac == "":
				var d: Dictionary = p.get(f, {}) if typeof(p.get(f)) == TYPE_DICTIONARY else {}
				d.merge(layer[f].duplicate(true), true)
				p[f] = d
			elif f == fac:
				p.merge(layer[f].duplicate(true), true)
	p.erase("preset")
	p["_preset"] = pr
	return p


func describe() -> String:
	return "scripted:" + level + ((":" + preset) if preset != "" else "")


func prompt_meta() -> Dictionary:
	return {"model": "scripted:" + level, "backend": "scripted", "system_hash": "", "ruleset": RS, "preset": preset}


# ---------------------------------------------------------------------------
# Observation helpers
# ---------------------------------------------------------------------------

static func _v(d: Dictionary) -> Vector2:
	if d.has("center") and typeof(d.center) == TYPE_ARRAY and d.center.size() >= 2:
		return Vector2(float(d.center[0]), float(d.center[1]))
	return Vector2(float(d.get("x", 0)), float(d.get("y", 0)))


## Own units, one row per id. A grouped entry ({type,count,ids,center,states}) gives each id the
## group centre and an empty state.
static func flat_units(obs: Dictionary) -> Array:
	var out: Array = []
	for u in obs.get("own", {}).get("units", []):
		if u.has("ids"):
			var c := _v(u)
			for id in u.ids:
				out.append({"id": int(id), "type": String(u.get("type", "")), "x": c.x, "y": c.y, "state": "", "grouped": true})
		else:
			var d: Dictionary = u.duplicate()
			d["id"] = int(u.get("id", -1))
			d["type"] = String(u.get("type", ""))
			out.append(d)
	out.sort_custom(func(a, b): return int(a.id) < int(b.id))
	return out


static func own_buildings(obs: Dictionary) -> Array:
	return _V1.own_buildings(obs)


## str() that reads null (JSON null, e.g. a mast nobody is capturing) as "".
static func _s(v: Variant) -> String:
	return "" if v == null else str(v)


static func _queue_len(b: Dictionary) -> int:
	var q: Variant = b.get("queue", [])
	return q.size() if typeof(q) == TYPE_ARRAY else 0


static func _queued_of(b: Dictionary, unit_type: String) -> int:
	var n := 0
	for e in b.get("queue", []):
		var t: String = e if typeof(e) == TYPE_STRING else String(e.get("unit", ""))
		if t == unit_type:
			n += 1
	return n


static func _ids(list: Array) -> Array:
	var out: Array = []
	for u in list:
		out.append(int(u.id))
	return out


static func _centroid(list: Array) -> Vector2:
	if list.is_empty():
		return Vector2.ZERO
	var s := Vector2.ZERO
	for u in list:
		s += _v(u)
	return s / list.size()


## The centre of the largest cluster: the unit with the most others within 6 tiles (first in list order
## on ties), then the centroid of those. Units stuck far away do not drag it, unlike _centroid.
static func _body_center(list: Array) -> Vector2:
	if list.size() <= 2:
		return _centroid(list)
	var best := 0
	var bn := -1
	for i in list.size():
		var p := _v(list[i])
		var n := 0
		for u in list:
			if _v(u).distance_to(p) <= 6.0:
				n += 1
		if n > bn:
			bn = n
			best = i
	var c := _v(list[best])
	return _centroid(list.filter(func(u): return _v(u).distance_to(c) <= 6.0))


static func _dist_to_segment(p: Vector2, a: Vector2, b: Vector2) -> float:
	var ab := b - a
	var l2 := ab.length_squared()
	if l2 < 0.0001:
		return p.distance_to(a)
	var t := clampf((p - a).dot(ab) / l2, 0.0, 1.0)
	return p.distance_to(a + ab * t)


func _efac() -> String:
	return "hackers" if faction == "suits" else "suits"


func _cost(id: String) -> int:
	return maxi(_Rules.cost(id, faction, RS), int(_cost_floor.get(id, 0)))


func _ecost(id: String) -> float:
	return float(_Rules.cost(id, _efac(), RS))


func _upop(id: String) -> int:
	return _Rules.pop(id, faction, RS)


func _tech_cost(id: String) -> int:
	return int(_Rules.tech(id, RS).get("cost", 150))


func _fp(btype: String) -> Vector2i:
	return _Rules.footprint(btype, faction, RS)


## Top-left tile of an own building (observe gives "tile"; fixtures may only have the centre).
func _tile_of(b: Dictionary) -> Vector2i:
	var t: Variant = b.get("tile", null)
	if typeof(t) == TYPE_ARRAY and t.size() >= 2:
		return Vector2i(int(t[0]), int(t[1]))
	var fp := _fp(String(b.get("type", "")))
	var c := _v(b)
	return Vector2i(roundi(c.x - fp.x / 2.0), roundi(c.y - fp.y / 2.0))


## Round to 0.1 tile from this player's side of the map, so mirrored positions stay mirrored (as v1).
func _snap(v: float, size: int) -> float:
	if player == 1:
		return float(size) - snappedf(float(size) - v + 0.0001, 0.1)
	return snappedf(v + 0.0001, 0.1)


func _sp(p: Vector2) -> Dictionary:
	var q := Vector2(clampf(p.x, 1.0, _mw - 2.0), clampf(p.y, 1.0, _mh - 2.0))
	return {"x": _snap(q.x, _mw), "y": _snap(q.y, _mh)}


func _value(list: Array, fac: String) -> float:
	var v := 0.0
	for e in list:
		var t := String(e.get("type", ""))
		if ARMY.has(t) and String(e.get("kind", "unit")) != "building":
			v += float(_Rules.cost(t, fac, RS)) * (e.ids.size() if e.has("ids") else 1)
	return v


func _strength(list: Array, fac: String) -> float:
	if bool(P.get("value_compare", true)):
		return _value(list, fac)
	return float(list.filter(func(e): return ARMY.has(String(e.get("type", ""))) and String(e.get("kind", "unit")) != "building").size())


## Enemy static defence worth counting in a fight at p (brass of army it is worth): the hq (about 300,
## scaled by its hp) and turrets (1.5x their cost, more with fortress) seen or remembered within r tiles.
func _static_def(p: Vector2, r: float) -> float:
	var v := 0.0
	var seen := {}
	var fort := 1.4 if _e_doctrine == "fortress" else 1.0
	var lists: Array = [_enemies, _o.get("known_enemy_buildings", [])]
	for lst in lists:
		for b in lst:
			var bt := String(b.get("type", ""))
			if bt != "hq" and bt != "turret":
				continue
			var id := int(b.get("id", -1))
			if seen.has(id) or _v(b).distance_to(p) > r:
				continue
			seen[id] = true
			var frac := 1.0
			if b.has("hp") and float(b.get("max_hp", 0)) > 0.0:
				frac = clampf(float(b.hp) / float(b.max_hp), 0.1, 1.0)
			if bt == "hq":
				v += 300.0 * frac
			else:
				v += 1.5 * _ecost("turret") * fort * frac
	return v


func _knob_bool(k: String) -> bool:
	var v: Variant = P.get(k, false)
	if typeof(v) == TYPE_BOOL:
		return v
	return float(v) > 0.0


func _counter_k() -> float:
	var v: Variant = P.get("counter", 0.0)
	if typeof(v) == TYPE_BOOL:
		return 0.5 if v else 0.0
	return clampf(float(v), 0.0, 1.0)


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

func _add(prio: int, cmd: Dictionary, why_text: String = "") -> void:
	_cmds.append({"p": prio, "i": _cmds.size(), "c": cmd, "w": why_text})
	if why_text != "":
		_why.append(why_text)


## A unit order for the ids not yet ordered this decision (one order per unit per decision).
## Returns the ids it used.
func _order(prio: int, tool: String, ids: Array, args: Dictionary, why_text: String = "") -> Array:
	var free: Array = []
	for id in ids:
		if not _claimed.has(int(id)):
			free.append(int(id))
			_claimed[int(id)] = true
	if free.is_empty():
		return []
	var c := {"tool": tool, "units": free}
	c.merge(args)
	_add(prio, c, why_text)
	return free


func _claim(id: int) -> void:
	_claimed[id] = true


func _free(list: Array) -> Array:
	return list.filter(func(u): return not _claimed.has(int(u.id)))


# ---------------------------------------------------------------------------
# Decision
# ---------------------------------------------------------------------------

func decide(obs: Dictionary, ctx: Dictionary) -> Dictionary:
	_begin(obs, ctx)
	_learn(ctx.get("last_results", null))
	_update_sites()
	_update_intel()
	if _knob_bool("adaptive"):
		_adapt()
	_roles()
	_defend()
	_mast_alarm()
	_abilities()
	_mast_squad()
	_harass()
	_home_guard()
	_escort()
	_drones()
	_scout()
	_army()
	# spending order: essential builds and commitments, workers, the army, then extras from what is left
	_build(true)
	_gather()
	_rebalance()
	_research(false)
	_train_workers()
	_produce()
	_build(false)
	_research(true)
	_rallies()
	return _finish(obs, ctx)


func _begin(obs: Dictionary, ctx: Dictionary) -> void:
	_o = obs
	if faction == "":
		faction = String(obs.get("faction", "hackers"))
	if not _tuned:
		_tuned = true
		if P.has("hackers") or P.has("suits"):
			# the faction was not known at creation: layer the per-faction overrides properly now
			P = config_for(level, _cfg, faction)
			P.erase("_preset")
		P.erase("hackers")
		P.erase("suits")
		_doctrine = _doctrine_for(String(P.get("doctrine", "none")))
		_wave_size = int(P.first_wave)
		_base_P = P.duplicate(true)
	_t = int(obs.get("tick", ctx.get("tick", 0)))
	var res: Dictionary = obs.get("resources", {})
	_brass = int(res.get("brass", 0))
	_pop = int(res.get("pop", 0))
	_cap = int(res.get("pop_cap", 15))
	_pop_max = int(res.get("pop_max", 60))
	_reserve = 0
	var map: Dictionary = obs.get("map", {})
	_mw = int(map.get("w", 64))
	_mh = int(map.get("h", 64))
	_map_name = String(map.get("name", ""))
	if not _map_loaded:
		_load_map()
	_cmds = []
	_why = PackedStringArray()
	_claimed = {}
	_defending = false
	_units = flat_units(obs)
	_grouped = _units.any(func(u): return u.has("grouped"))
	_bld = own_buildings(obs)
	_hq = {}
	for b in _bld:
		if String(b.type) == "hq":
			_hq = b
	_workers = _units.filter(func(u): return String(u.type) == "worker")
	_army_all = _units.filter(func(u): return ARMY.has(String(u.type)))
	_enemies = obs.get("visible_enemies", [])
	_nodes = obs.get("visible_resources", []).filter(func(r): return int(r.get("amount", 1)) > 0)
	_center = Vector2(_mw / 2.0, _mh / 2.0)
	var ys: Variant = map.get("your_start", null)
	if not _hq.is_empty():
		_home = _v(_hq)
	elif typeof(ys) == TYPE_ARRAY and ys.size() >= 2:
		_home = Vector2(float(ys[0]), float(ys[1]))
	elif not _bld.is_empty():
		_home = _v(_bld[0])
	else:
		_home = _center
	var es: Variant = map.get("enemy_start", null)
	if typeof(es) == TYPE_ARRAY and es.size() >= 2:
		_estart = Vector2(float(es[0]), float(es[1]))
	else:
		_estart = Vector2(_mw - _home.x, _mh - _home.y)
	_builders = []
	for p in _pending:
		_builders.append(int(p.worker))
	if _exp_worker >= 0:
		_builders.append(_exp_worker)
	_mark_explored()
	_compute_bases()
	_compute_staging()


func _load_map() -> void:
	_map_loaded = true
	_terrain = _Rules.map_terrain(_map_name)
	_map_sites = []
	var md := _Rules.map_data(_map_name)
	for s in md.get("sites", []):
		if typeof(s) == TYPE_DICTIONARY:
			_map_sites.append({"x": int(s.get("x", 0)), "y": int(s.get("y", 0)), "kind": String(s.get("kind", ""))})
	_map_nodes = []
	for r in md.get("resources", []):
		if typeof(r) == TYPE_DICTIONARY:
			_map_nodes.append(Vector2i(int(r.get("x", 0)), int(r.get("y", 0))))
	_cw = ceili(_mw / float(CELL))
	_ch = ceili(_mh / float(CELL))
	_explored = PackedByteArray()
	_explored.resize(_cw * _ch)


## Explored memory at CELL-tile resolution: a cell counts as seen when all of it lies within SEEN tiles of an
## own unit or building (every vision radius in v2 is at least 6). Used where the observation has no explored grid.
const SEEN := 5.5

func _mark_explored() -> void:
	for e in _units:
		_mark_cells(_v(e))
	for e in _bld:
		_mark_cells(_v(e))


func _mark_cells(p: Vector2) -> void:
	var cx := int(p.x) / CELL
	var cy := int(p.y) / CELL
	for gy in range(maxi(0, cy - 1), mini(_ch, cy + 2)):
		for gx in range(maxi(0, cx - 1), mini(_cw, cx + 2)):
			if _explored[gy * _cw + gx] != 0:
				continue
			# farthest corner of the cell from p
			var fx := maxf(absf(p.x - gx * CELL), absf(p.x - (gx + 1) * CELL))
			var fy := maxf(absf(p.y - gy * CELL), absf(p.y - (gy + 1) * CELL))
			if fx * fx + fy * fy <= SEEN * SEEN:
				_explored[gy * _cw + gx] = 1


func _is_explored(x: int, y: int) -> bool:
	if x < 0 or y < 0 or x >= _mw or y >= _mh:
		return false
	return _explored[(y / CELL) * _cw + x / CELL] != 0


## Finished own drop-offs and the nodes each one serves (each node goes to its nearest drop-off within
## 10 tiles, so a supply depot beside the hq does not double-count the home nodes).
func _compute_bases() -> void:
	_bases = []
	for b in _bld:
		var bt := String(b.type)
		if (bt == "hq" or bt == "depot") and bool(b.get("done", true)):
			_bases.append({"id": int(b.id), "type": bt, "pos": _v(b), "nodes": [], "miners": 0, "waiting": 0})
	for ob in _o.get("bases", []):
		for B in _bases:
			if int(B.id) == int(ob.get("id", -1)):
				B.miners = int(ob.get("miners", 0))
				B.waiting = int(ob.get("waiting", 0))
	for n in _nodes:
		var bi := -1
		var bd := 10.0001
		for i in _bases.size():
			var d := _v(n).distance_to(_bases[i].pos)
			if d < bd - 0.0001:
				bd = d
				bi = i
		if bi >= 0:
			_bases[bi].nodes.append(n)
	_node_load = {}
	if _grouped:
		# no per-worker targets: spread each base's miners + waiting evenly over its nodes
		for B in _bases:
			var k: int = B.nodes.size()
			if k == 0:
				continue
			var tot: int = int(B.miners) + int(B.waiting)
			for i in k:
				_node_load[int(B.nodes[i].id)] = tot / k + (1 if i < tot % k else 0)
	else:
		for w in _workers:
			if String(w.get("orders", "")) == "gather" and w.has("target"):
				var tid := int(w.target)
				_node_load[tid] = int(_node_load.get(tid, 0)) + 1


## The army gathers in front of whichever base is closest to the enemy.
func _compute_staging() -> void:
	var front := _home
	for B in _bases:
		if Vector2(B.pos).distance_to(_estart) < front.distance_to(_estart) - 0.01:
			front = B.pos
	var d := _estart - front
	var dir := d.normalized() if d.length() > 0.5 else Vector2(1, 1).normalized()
	var s := front + dir * float(P.get("stage_fwd", 7.0))
	_staging = Vector2(clampf(s.x, 1.0, _mw - 2.0), clampf(s.y, 1.0, _mh - 2.0))


## Results of our previous decision (ctx.last_results): forget failed placements, learn costs and gates.
func _learn(results: Variant) -> void:
	if typeof(results) != TYPE_ARRAY:
		return
	var re := RegEx.create_from_string("costs (\\d+)")
	for r in results:
		if typeof(r) != TYPE_DICTIONARY:
			continue
		var c: Dictionary = r.get("cmd", {})
		var res: Dictionary = r.get("result", {})
		if res.get("ok", true) or String(res.get("error", "")) == "pending":
			continue
		var err := String(res.get("error", ""))
		var tool := String(c.get("tool", ""))
		match tool:
			"build":
				var bt := String(c.get("building", ""))
				var tl := Vector2i(int(c.get("x", -1)), int(c.get("y", -1)))
				if err != "cant_afford":
					_bad_spots[_spot_key(bt, tl)] = true
				_pending = _pending.filter(func(p): return not (String(p.type) == bt and p.tl == tl))
				if bt == "sensor" and err == "limit_reached":
					_sensor_off = true
				if err == "cant_afford":
					var m := re.search(String(res.get("detail", "")))
					if m:
						_cost_floor[bt] = maxi(int(_cost_floor.get(bt, 0)), int(m.get_string(1)))
			"train":
				var ut := String(c.get("unit", ""))
				if err == "cant_afford":
					var m2 := re.search(String(res.get("detail", "")))
					if m2:
						_cost_floor[ut] = maxi(int(_cost_floor.get(ut, 0)), int(m2.get_string(1)) / maxi(1, int(c.get("count", 1))))
				elif err == "requires_tech" or err == "bad_args":
					_no_try[ut] = _t + 1200
			"research":
				var tid := String(c.get("tech", ""))
				_no_try[tid] = (1 << 40) if err == "limit_reached" else _t + 600
			"use_ability":
				var ab := String(c.get("ability", ""))
				_no_try["ab:" + ab] = _t + (3000 if err == "no_ability" else 300)


# ---------------------------------------------------------------------------
# Intel and adaptation
# ---------------------------------------------------------------------------

func _update_intel() -> void:
	var dt := maxi(0, _t - _last_tick)
	_last_tick = _t
	var vis_val := 0.0
	for e in _enemies:
		var et := String(e.get("type", ""))
		if String(e.get("kind", "unit")) == "building":
			if et == "hq":
				_enemy_hq = e
			if et == "lab" and _s(e.get("doctrine", "")) != "":
				_e_doctrine = _s(e.doctrine)
			continue
		if ARMY.has(et):
			_e_seen[int(e.id)] = [et, _t]
			vis_val += _ecost(et)
	var recent := 0.0
	for id in _e_seen.keys():
		if _t - int(_e_seen[id][1]) > 3000:
			_e_seen.erase(id)
		elif _t - int(_e_seen[id][1]) <= 600:
			recent += _ecost(String(_e_seen[id][0]))
	# an army we stop seeing has not gone away: the estimate fades slowly (half in about a minute)
	_e_val_est = maxf(maxf(vis_val, recent), _e_val_est * pow(0.95, dt / 100.0))
	if _e_val_est >= 3.0 * _ecost("infantry") and not _e_first.has("army"):
		_e_first["army"] = _t
	_e_turrets = []
	for kb in _o.get("known_enemy_buildings", []):
		var kt := String(kb.get("type", ""))
		var kp := _v(kb)
		match kt:
			"hq":
				if _enemy_hq.is_empty() or int(_enemy_hq.get("id", -1)) != int(kb.get("id", -2)):
					_enemy_hq = kb
			"turret":
				_e_turrets.append(kb)
				if not _e_first.has("turret"):
					_e_first["turret"] = _t
			"lab":
				if not _e_first.has("lab"):
					_e_first["lab"] = _t
				if _s(kb.get("doctrine", "")) != "":
					_e_doctrine = _s(kb.doctrine)
			"depot":
				if kp.distance_to(_estart) > 12.0 and not _e_first.has("expand"):
					_e_first["expand"] = _t
	# early pressure: enemy army near our buildings before 6000
	if _t < 6000 and not _e_first.has("rush"):
		var near := 0.0
		for e in _enemies:
			if String(e.get("kind", "unit")) != "building" and ARMY.has(String(e.get("type", ""))):
				for b in _bld:
					if _v(e).distance_to(_v(b)) < 14.0:
						near += _ecost(String(e.type))
						break
		if near >= 3.0 * _ecost("infantry"):
			_e_first["rush"] = _t


## Value share of each army type the enemy has shown in the last 2400 ticks.
func _enemy_shares() -> Dictionary:
	var s := {}
	var tot := 0.0
	for t in ARMY:
		s[t] = 0.0
	for id in _e_seen:
		if _t - int(_e_seen[id][1]) <= 2400:
			var t: String = _e_seen[id][0]
			s[t] = float(s[t]) + _ecost(t)
			tot += _ecost(t)
	if tot > 0.0:
		for t in ARMY:
			s[t] = float(s[t]) / tot
	s["_value"] = tot
	return s


func _mast_hold() -> Dictionary:
	var mh: Variant = _o.get("mast_hold", {})
	return mh if typeof(mh) == TYPE_DICTIONARY else {}


func _masts() -> Array:
	var m: Variant = _o.get("masts", [])
	return m if typeof(m) == TYPE_ARRAY else []


## What the enemy seems to be doing, from what we have seen (adaptive only).
func _infer_plan() -> Array:
	var mh := _mast_hold()
	var mine := 0
	var theirs := 0
	for m in _masts():
		if String(m.get("owner", "none")) == "you":
			mine += 1
		elif String(m.get("owner", "none")) == "enemy":
			theirs += 1
	if int(mh.get("enemy", 0)) > 0 or (theirs >= 2 and theirs > mine + 1):
		return ["masts", "enemy holds %d masts to my %d" % [theirs, mine]]
	if _e_first.has("rush") and _t < 7200:
		return ["rush", "enemy army reached my base at %ds" % (int(_e_first.rush) / 20)]
	if _e_turrets.size() >= 2 or _e_doctrine == "fortress":
		return ["turtle", "enemy has %d turrets%s" % [_e_turrets.size(), " and fortress" if _e_doctrine == "fortress" else ""]]
	if _e_first.has("expand") and int(_e_first.expand) < 6000 and _e_val_est < 6.0 * _ecost("infantry"):
		return ["fast_expand", "enemy expanded early with a small army"]
	if _e_doctrine != "":
		return ["doc_" + _e_doctrine, "enemy lab researches " + _e_doctrine]
	return ["", ""]


func _adapt() -> void:
	if _t - _plan_t < 300:
		return
	_plan_t = _t
	var r := _infer_plan()
	var plan: String = r[0]
	if plan == _plan:
		return
	_plan = plan
	P = _base_P.duplicate(true)
	var c: Dictionary = P.comp.duplicate()
	var resp := ""
	match plan:
		"masts":
			P.mast_squad = maxi(int(P.mast_squad), 5) + 2
			P.mast_at = 0
			P.target = "masts"
			resp = "mast squad of %d, army contests masts" % int(P.mast_squad)
		"rush":
			P.turrets = maxi(int(P.turrets), 2)
			P.turret_at = 0
			P.expand_at = maxi(int(P.expand_at), _t + 2400) if int(P.expand_at) >= 0 else -1
			P.advantage = maxf(float(P.advantage), 1.3)
			P.counter = maxf(_counter_k(), 0.8)
			resp = "turrets and counters at home, counter-attack when ahead"
		"turtle":
			c.siege = float(c.get("siege", 0)) + 3.0
			P.expand_at = mini(int(P.expand_at), _t) if int(P.expand_at) >= 0 else _t
			P.max_bases = int(P.max_bases) + 1
			P.counter = maxf(_counter_k(), 0.7)
			resp = "siege and expand"
		"fast_expand":
			P.attack_after = mini(int(P.attack_after), _t + 300)
			P.first_wave = maxi(6, int(P.first_wave) - 4)
			_wave_size = mini(_wave_size, int(P.first_wave))
			P.target = "economy"
			P.advantage = minf(float(P.advantage), 0.8)
			resp = "timing attack on the expansion"
		"doc_fortress":
			c.siege = float(c.get("siege", 0)) + 3.0
			resp = "siege"
		"doc_drone_wing":
			c.infantry = float(c.get("infantry", 0)) + 2.0
			P.home_guard = maxi(int(P.home_guard), 4)
			P.turrets = maxi(int(P.turrets), 2)
			P.turret_at = mini(int(P.turret_at), _t)
			resp = "rifle infantry guard the workers, turrets"
		"doc_overclock":
			c.antiarmor = float(c.get("antiarmor", 0)) + 3.0
			resp = "antiarmor"
		"doc_swarm":
			c.tank = float(c.get("tank", 0)) + 2.0
			c.siege = float(c.get("siege", 0)) + 1.0
			resp = "tanks and splash"
		_:
			resp = "back to the base plan"
	P.comp = c
	var chosen: Variant = _o.get("tech", {}).get("doctrine", null)
	if chosen == null:
		var d := _counter_doctrine(plan)
		if d != "":
			_doctrine = d
	_why.append("adapt: %s -> %s" % [r[1] if String(r[1]) != "" else "no clear enemy plan", resp])


## Our doctrine answer to an enemy plan (adaptive), or "" to keep the configured one.
func _counter_doctrine(plan: String) -> String:
	var h := faction == "hackers"
	match plan:
		"turtle", "doc_fortress":
			return "overclock" if h else "drone_wing"
		"doc_drone_wing":
			return "swarm" if h else "fortress"
		"rush", "doc_swarm":
			return "overclock" if h else "fortress"
		"doc_overclock":
			return "swarm" if h else "drone_wing"
		"fast_expand":
			return "swarm" if h else "drone_wing"
	return ""


func _doctrine_for(want: String) -> String:
	var ok: Array = DOCTRINES.get(faction, [])
	if want == "none" or want == "":
		return ""
	if want == "auto":
		var c: Dictionary = P.comp
		if faction == "hackers":
			return "overclock" if float(c.get("tank", 0)) >= float(c.get("infantry", 0)) * 0.6 else "swarm"
		return "drone_wing" if float(c.get("drone", 0)) > 0.0 and int(P.turrets) < 2 else "fortress"
	if ok.has(want):
		return want
	var s := String(DOCTRINE_SWAP.get(want, ""))
	return s if ok.has(s) else ""


# ---------------------------------------------------------------------------
# Roles: squads are kept apart from the main army
# ---------------------------------------------------------------------------

func _roles() -> void:
	var alive := {}
	for u in _units:
		alive[int(u.id)] = true
	if _mast_target >= 0 and _mast_ids.any(func(id): return not alive.has(int(id))):
		_mast_hot[_mast_target] = _t + MAST_COOL   # do not feed the mast one squad at a time
	_mast_ids = _mast_ids.filter(func(id): return alive.has(int(id)))
	_harass_ids = _harass_ids.filter(func(id): return alive.has(int(id)))
	_guard_ids = _guard_ids.filter(func(id): return alive.has(int(id)))
	_escort_ids = _escort_ids.filter(func(id): return alive.has(int(id)))
	if _scout_id >= 0 and not alive.has(_scout_id):
		_scout_id = -1
		_scout_wps = []
	if _drone_scout >= 0 and not alive.has(_drone_scout):
		_drone_scout = -1
	if _exp_worker >= 0 and (not alive.has(_exp_worker) or _t > _exp_until):
		_exp_worker = -1


func _in_squad(id: int) -> bool:
	return _mast_ids.has(id) or _harass_ids.has(id) or _guard_ids.has(id) or _escort_ids.has(id) or id == _scout_id \
			or id == _drone_scout


## Army units not in a squad and not yet ordered this decision.
func _main_army() -> Array:
	return _army_all.filter(func(u): return not _in_squad(int(u.id)) and not _claimed.has(int(u.id)))


# ---------------------------------------------------------------------------
# Defence
# ---------------------------------------------------------------------------

func _defend() -> void:
	var threats: Array = []
	for e in _enemies:
		if String(e.get("kind", "unit")) == "building":
			continue
		var ep := _v(e)
		for b in _bld:
			var bt := String(b.type)
			if bt == "sensor":
				continue
			var r := float(P.defend_radius) if bt in ["hq", "depot"] else float(P.defend_radius) * 0.75
			if ep.distance_to(_v(b)) <= r:
				threats.append(e)
				break
	if threats.is_empty():
		return
	threats.sort_custom(func(a, b): return _v(a).distance_to(_home) < _v(b).distance_to(_home))
	var tval := 0.0
	for e in threats:
		var et := String(e.get("type", ""))
		tval += _ecost(et) if ARMY.has(et) else 20.0
	var tp := _v(threats[0])
	var pool: Array = _army_all.filter(func(u): return not _mast_ids.has(int(u.id)) and int(u.id) != _scout_id \
			and int(u.id) != _drone_scout and not _harass_ids.has(int(u.id)))
	if pool.is_empty():
		return
	if _attack_active:
		var wave_val := _value(pool, faction)
		var near_hq := not _hq.is_empty() and tp.distance_to(_home) <= 12.0
		if tval < 0.35 * wave_val and not near_hq:
			return   # a small raid: turrets, the hq and the guard handle it while the wave goes on
		_attack_active = false
		_why.append("defend: recall the wave")
	# a small raid gets the nearest units worth twice its value; a real attack gets everyone
	pool.sort_custom(func(a, b): return _v(a).distance_to(tp) < _v(b).distance_to(tp))
	var picked: Array = []
	var pv := 0.0
	var all_in := tval >= 0.5 * _value(pool, faction)
	if all_in:
		# a real attack: remember its size and our army at its start (counter_attack)
		if _def_peak <= 0.0:
			_def_start_val = _value(pool, faction)
		_def_peak = maxf(_def_peak, tval)
	for u in pool:
		if not all_in and pv >= 2.0 * tval and picked.size() >= 2:
			break
		picked.append(u)
		pv += _Rules.cost(String(u.type), faction, RS)
	# hold_home: a real attack worth more than our army that has not reached the hq yet is met beside the hq,
	# where the hq (and the turrets around it) fight too, instead of in the open at an outer building. The attack
	# is valued at its largest seen in this defence (_def_peak, set above) or at the enemy army we know of, if
	# larger, so the army does not go out to the vanguard in sight, nor units arriving one at a time to a part of it.
	var att_val := maxf(_def_peak, _e_val_est)
	if all_in and _knob_bool("hold_home") and not _hq.is_empty() and att_val > _value(pool, faction) \
			and tp.distance_to(_home) > HOLD_R:
		var hold := _home + (tp - _home).normalized() * 3.0
		var hwhy := "defend: %d enemies (their army %.0f) outmatch the army (%.0f) -> hold at the hq (%d,%d)" % [threats.size(),
			att_val, _value(pool, faction), hold.x, hold.y]
		_defending = true
		if not _fresh("hold", hold, _ids(picked), maxi(40, int(P.reissue) / 2)):
			for u in picked:
				_claim(int(u.id))
			_why.append(hwhy)
			return
		_order(PR_DEFEND, "move", _ids(picked), _sp(hold), hwhy)
		return
	var why := "defend: %d enemies near base -> army to (%d,%d)" % [threats.size(), tp.x, tp.y]
	if _focus_fire(picked, _body_center(picked), PR_DEFEND):
		_why.append(why)
		_defending = true
		return
	if not _fresh("defend", tp, _ids(picked), maxi(40, int(P.reissue) / 2)):
		# the same units already go there: a new order would only restart their paths
		for u in picked:
			_claim(int(u.id))
		_why.append(why)
		_defending = true
		return
	var used := _order(PR_DEFEND, "attack_move", _ids(picked), _sp(tp), why)
	_defending = not used.is_empty()


## The enemy holds a mast majority: its victory clock runs, so the army retakes an enemy mast.
func _mast_alarm() -> void:
	var mh := _mast_hold()
	var held := int(mh.get("enemy", 0))
	if held <= 0:
		return
	var need := maxi(1, int(mh.get("need", 3600)))
	var army := _main_army()
	if army.is_empty():
		return
	var ac := _centroid(army)
	if _attack_active and not _enemy_hq.is_empty() and ac.distance_to(_v(_enemy_hq)) < 14.0 and held < need / 2:
		return   # the wave is at their hq and their clock is young: finish the hq
	var best: Dictionary = {}
	var bd := INF
	for m in _masts():
		if String(m.get("owner", "")) == "enemy":
			var d := _v(m).distance_to(ac)
			if d < bd - 0.001:
				bd = d
				best = m
	if best.is_empty():
		return
	_attack_active = false
	var mp := _mast_point(best)
	var why := "mast: contest enemy majority (%d/%d) at mast %d (%d,%d)" % [held, need, int(best.id), mp.x, mp.y]
	if not _fresh("mast_alarm", mp, _ids(army), int(P.reissue)):
		for u in army:
			_claim(int(u.id))
		_why.append(why)
		return
	_order(PR_DEFEND, "attack_move", _ids(army), _sp(mp), why)


## False when the same units got an order to (about) the same point less than `every` ticks ago, so a
## repeat would only reset their paths. Records the order when it returns true.
func _fresh(key: String, tgt: Vector2, ids: Array, every: int, tol: float = 3.0) -> bool:
	var s := ids.duplicate()
	s.sort()
	var h := hash(s)
	var prev: Variant = _last_orders.get(key, null)
	if prev != null and _t - int(prev[0]) < every and Vector2(prev[1]).distance_to(tgt) < tol and int(prev[2]) == h:
		return false
	_last_orders[key] = [_t, tgt, h]
	return true


## Where units stand to capture a mast: 1.5 tiles from it on our side (the mast tile itself is blocked).
func _mast_point(m: Dictionary) -> Vector2:
	var mp := _v(m)
	var d := _home - mp
	return mp + (d.normalized() * 1.5 if d.length() > 0.5 else Vector2(1, 0))


# ---------------------------------------------------------------------------
# Abilities: hijack, jam, sweep
# ---------------------------------------------------------------------------

func _abilities() -> void:
	if _grouped:
		pass   # per-unit readiness is not reported for grouped units; only the hq sweep remains
	else:
		_hijack()
		_jam()
	_sweep()


func _hijack() -> void:
	if not _knob_bool("hijack") or faction != "hackers" or _t < int(_no_try.get("ab:hijack", 0)):
		return
	var rng := _Rules.stat("infantry", faction, "ability_range", 5000.0, RS) / 1000.0
	if _o.get("tech", {}).get("done", []).has("swarm"):
		rng += 2.0
	for u in _army_all:
		if String(u.type) != "infantry" or String(u.get("ability", "")) != "hijack" or int(u.get("ability_ready_in", 1)) > 0:
			continue
		if _claimed.has(int(u.id)):
			continue
		for e in _enemies:
			if String(e.get("type", "")) == "worker" and _v(e).distance_to(_v(u)) <= rng - 0.5:
				_claim(int(u.id))
				_add(PR_ABILITY, {"tool": "use_ability", "unit": int(u.id), "ability": "hijack", "target": int(e.id)},
					"hijack worker %d" % int(e.id))
				_hijack_tries += 1
				return   # the player cooldown allows one at a time


func _jam() -> void:
	if not _knob_bool("jam") or faction != "hackers" or _t < int(_no_try.get("ab:jam", 0)):
		return
	var shooters: Array = _enemies.filter(func(e): return String(e.get("kind", "")) == "building" \
			and String(e.get("type", "")) in ["turret", "hq"] and _t >= int(_jam_until.get(int(e.id), 0)))
	if shooters.is_empty():
		return
	var n := 0
	for s in shooters:
		var sp := _v(s)
		# only when our units are engaging nearby
		var engaged := _army_all.filter(func(u): return _v(u).distance_to(sp) < 10.0).size()
		if engaged < 3:
			continue
		var best: Dictionary = {}
		var bd := 9.0
		for u in _army_all:
			if String(u.type) != "tank" or String(u.get("ability", "")) != "jam" or int(u.get("ability_ready_in", 1)) > 0:
				continue
			if _claimed.has(int(u.id)):
				continue
			var d := _v(u).distance_to(sp)
			if d < bd - 0.001:
				bd = d
				best = u
		if best.is_empty():
			continue
		_claim(int(best.id))
		_add(PR_ABILITY, {"tool": "use_ability", "unit": int(best.id), "ability": "jam", "target": int(s.id)},
			"jam %s %d with tank %d" % [String(s.type), int(s.id), int(best.id)])
		_jam_until[int(s.id)] = _t + int(_Rules.stat("tank", faction, "jam_ticks", 200.0, RS))
		n += 1
		if n >= 2:
			return


## Suits: the hq sweeps hidden defences in front of a wave, else the enemy base and expansions on the
## rescout clock.
func _sweep() -> void:
	if faction != "suits" or not _knob_bool("sweeps") or _hq.is_empty() or _t < int(_no_try.get("ab:sweep", 0)):
		return
	if String(_hq.get("ability", "sweep")) != "sweep":
		return
	# readiness from the observation; our own cooldown memory if it is not reported
	var cd := int(_Rules.stat("hq", faction, "ability_cooldown", 900.0, RS))
	if int(_hq.get("ability_ready_in", maxi(0, _last_sweep + cd - _t))) > 0:
		return
	var cost := int(_Rules.stat("hq", faction, "ability_cost", 50.0, RS))
	if _brass - _reserve < cost:
		return
	var tgt := Vector2(-1, -1)
	var why := ""
	if _attack_active and not _e_turrets.is_empty():
		var ac := _centroid(_main_army())
		for tr in _e_turrets:
			var tp := _v(tr)
			if tp.distance_to(ac) < 16.0 and not _enemies.any(func(e): return int(e.get("id", -1)) == int(tr.get("id", -2))):
				tgt = tp
				why = "sweep (%d,%d) to spot the turret for the push" % [tp.x, tp.y]
				break
	var scout_at := int(P.scout_at)
	var gap := int(P.rescout) if int(P.rescout) > 0 else 4800
	if tgt.x < 0 and scout_at >= 0 and _t >= scout_at and _t - _last_sweep >= gap:
		var pts := _enemy_spots()
		if not pts.is_empty():
			tgt = pts[_sweep_i % pts.size()]
			_sweep_i += 1
			why = "sweep (%d,%d) to look at the enemy" % [tgt.x, tgt.y]
	if tgt.x < 0:
		return
	_add(PR_ABILITY, {"tool": "use_ability", "unit": int(_hq.id), "ability": "sweep", "x": _snap(tgt.x, _mw), "y": _snap(tgt.y, _mh)}, why)
	_brass -= cost
	_last_sweep = _t


## Places worth looking at on the enemy side: their start, then their sites nearest first.
func _enemy_spots() -> Array:
	var out: Array = [_estart]
	var sites: Array = []
	for s in _map_sites:
		var c := Vector2(s.x + 1.5, s.y + 1.5)
		if String(s.kind) != "home" and c.distance_to(_estart) < c.distance_to(_home) - 1.0:
			sites.append(c)
	sites.sort_custom(func(a, b): return a.distance_to(_estart) < b.distance_to(_estart))
	out.append_array(sites)
	return out


# ---------------------------------------------------------------------------
# Squads: masts, harass, home guard, drones, scout
# ---------------------------------------------------------------------------

func _mast_squad() -> void:
	var n := int(P.mast_squad)
	var masts := _masts()
	if n <= 0 or _t < int(P.mast_at) or masts.is_empty():
		_mast_ids = []
		return
	var pool := _main_army()
	var squad: Array = _army_all.filter(func(u): return _mast_ids.has(int(u.id)))
	var sc := _centroid(squad) if not squad.is_empty() else _staging
	var target := _pick_mast(masts, sc, true)
	if target.is_empty():
		_mast_ids = []   # nothing worth taking now: the squad rejoins the army
		return
	var mp := _mast_point(target)
	var mast_first := String(P.target) == "masts"
	if squad.size() < n and not _defending and (pool.size() >= n - squad.size() + 2 or mast_first):
		# fast units first, nearest to the mast
		pool.sort_custom(func(a, b): return _speed_rank(a) < _speed_rank(b) if _speed_rank(a) != _speed_rank(b) \
				else _v(a).distance_to(mp) < _v(b).distance_to(mp))
		for u in pool.slice(0, n - squad.size()):
			_mast_ids.append(int(u.id))
		squad = _army_all.filter(func(u): return _mast_ids.has(int(u.id)))
		sc = _centroid(squad)
	if squad.is_empty():
		return
	var foes: Array = _enemies.filter(func(e): return ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(sc) < 8.0)
	if _value(foes, _efac()) > 1.5 * _value(squad, faction) + 1.0:
		_mast_hot[int(target.id)] = _t + MAST_COOL
		if _t - _last_mast_order >= int(P.reissue):
			_order(PR_SQUAD, "move", _ids(squad), _sp(_staging), "mast squad falls back from %d enemies" % foes.size())
			_last_mast_order = _t
		return
	if int(target.id) != _mast_target or _t - _last_mast_order >= int(P.reissue) * 2:
		_mast_target = int(target.id)
		_last_mast_order = _t
		_order(PR_SQUAD, "attack_move", _ids(squad), _sp(mp),
			"mast: %d units -> mast %d at (%d,%d)" % [squad.size(), int(target.id), mp.x, mp.y])


static func _speed_rank(u: Dictionary) -> int:
	return {"drone": 0, "infantry": 1, "antiarmor": 2, "tank": 3, "siege": 4}.get(String(u.type), 5)


## The mast to go for: one of ours the enemy is capturing, else the nearest one we do not own on our
## half (both halves for the mast preset), else hold the owned mast nearest the centre. With `skip_hot`
## (the mast squad) masts where the squad lost units in the last MAST_COOL ticks are left out.
func _pick_mast(masts: Array, from: Vector2, skip_hot := false) -> Dictionary:
	if skip_hot:
		masts = masts.filter(func(m): return int(_mast_hot.get(int(m.id), -1)) <= _t)
	var best: Dictionary = {}
	var bd := INF
	for m in masts:
		if String(m.get("owner", "")) == "you" and _s(m.get("capturing", "")) == "enemy":
			var d := _v(m).distance_to(from)
			if d < bd - 0.001:
				bd = d
				best = m
	if not best.is_empty():
		return best
	var deep := String(P.target) == "masts" or _plan == "masts"
	for m in masts:
		if String(m.get("owner", "")) == "you":
			continue
		var mp := _v(m)
		if not deep and mp.distance_to(_estart) < mp.distance_to(_home) - 2.0:
			continue
		var d := mp.distance_to(from) + (4.0 if String(m.get("owner", "")) == "enemy" else 0.0)
		if d < bd - 0.001:
			bd = d
			best = m
	if not best.is_empty():
		return best
	for m in masts:
		if String(m.get("owner", "")) == "you":
			var d := _v(m).distance_to(_center)
			if d < bd - 0.001:
				bd = d
				best = m
	return best


## The harass squad raids enemy workers: a known enemy expansion first, else their main mining area.
func _harass() -> void:
	var hz := int(P.harass)
	if hz <= 0 or _t < int(P.harass_at):
		return
	var army := _main_army()
	if _harass_ids.size() < maxi(1, hz / 2) and army.size() >= hz + 2 and _t >= _harass_refill and not _defending:
		var pool: Array = army.filter(func(u): return String(u.type) == "drone")
		pool.append_array(army.filter(func(u): return String(u.type) == "infantry"))
		if pool.size() < hz:
			pool = army
		for u in pool.slice(0, hz):
			if not _harass_ids.has(int(u.id)):
				_harass_ids.append(int(u.id))
		_harass_refill = _t + 1200
	if _harass_ids.is_empty() or _t - _last_harass_order < int(P.reissue):
		return
	var squad: Array = _army_all.filter(func(u): return _harass_ids.has(int(u.id)))
	var sc := _centroid(squad)
	var foes: Array = _enemies.filter(func(e): return ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(sc) < 8.0)
	_last_harass_order = _t
	if _value(foes, _efac()) > _value(squad, faction):
		_order(PR_SQUAD, "move", _ids(squad), _sp(_staging), "harass squad falls back from %d enemies" % foes.size())
		return
	var tgt := _eco_target()
	_order(PR_SQUAD, "attack_move", _ids(squad), {"x": tgt.x, "y": tgt.y}, "harass: %d units -> (%d,%d)" % [squad.size(), tgt.x, tgt.y])


## home_guard N: rifle infantry stay with the home workers (against drones and raids).
func _home_guard() -> void:
	var n := int(P.home_guard)
	if n <= 0:
		_guard_ids = []
		return
	if _guard_ids.size() < n:
		var pool: Array = _main_army().filter(func(u): return String(u.type) == "infantry")
		for u in pool.slice(0, n - _guard_ids.size()):
			_guard_ids.append(int(u.id))
	if _guard_ids.is_empty() or _t - _last_guard_order < int(P.reissue) * 3:
		return
	var spot := _home
	if not _bases.is_empty() and not _bases[0].nodes.is_empty():
		spot = (_home + _centroid(_bases[0].nodes)) / 2.0
	_last_guard_order = _t
	_order(PR_SQUAD, "attack_move", _guard_ids, _sp(spot), "guard: %d infantry with the workers" % _guard_ids.size())


## A lone expansion builder is easy prey (Hackers infantry hijack it, and a resume needs another worker to
## walk out), so a few army units guard the expansion from the scouting walk until its depot is up.
func _escort() -> void:
	var pt := _escort_point()
	if pt.x < 0 or level == "easy":
		_escort_ids = []
		return
	if _escort_ids.size() < ESCORT:
		var pool: Array = _main_army().filter(func(u): return String(u.type) != "siege")
		pool.sort_custom(func(a, b): return _speed_rank(a) < _speed_rank(b) if _speed_rank(a) != _speed_rank(b) \
				else _v(a).distance_to(pt) < _v(b).distance_to(pt))
		for u in pool.slice(0, ESCORT - _escort_ids.size()):
			_escort_ids.append(int(u.id))
	var es: Array = _army_all.filter(func(u): return _escort_ids.has(int(u.id)) and not _claimed.has(int(u.id)))
	if es.is_empty():
		return
	# stand off the depot footprint, on the side the enemy comes from
	var gp := pt + (_center - pt).normalized() * 4.0 if pt.distance_to(_center) > 6.0 else pt
	if _fresh("escort", gp, _ids(es), int(P.reissue) * 3):
		_order(PR_SQUAD, "attack_move", _ids(es), _sp(gp), "escort: %d units guard the expansion at (%d,%d)" % [es.size(), pt.x, pt.y])


## Where an expansion is being scouted, ordered or built, else (-1, -1).
func _escort_point() -> Vector2:
	for p in _pending:
		if bool(p.get("exp", false)):
			return Vector2(p.tl.x + 1.5, p.tl.y + 1.5)
	for b in _bld:
		if String(b.type) == "depot" and not bool(b.get("done", true)) and not _abandoned.has(int(b.id)) \
				and _v(b).distance_to(_home) >= 8.0 and _nodes.filter(func(n): return _v(n).distance_to(_v(b)) <= 10.0).size() >= 2:
			return _v(b)
	if _exp_worker >= 0:
		return _exp_site_pt
	return Vector2(-1, -1)


## Suits drones: one patrols the enemy side (start, sites, masts) as a scout.
func _drones() -> void:
	var drones: Array = _army_all.filter(func(u): return String(u.type) == "drone")
	if drones.is_empty():
		return
	if _drone_scout < 0:
		for d in drones:
			if not _claimed.has(int(d.id)) and not _harass_ids.has(int(d.id)) and not _mast_ids.has(int(d.id)):
				_drone_scout = int(d.id)
				break
	if _drone_scout < 0:
		return
	var me: Array = drones.filter(func(u): return int(u.id) == _drone_scout)
	if me.is_empty() or _claimed.has(_drone_scout):
		return
	var wps := _enemy_spots()
	for m in _masts():
		wps.append(_v(m))
	var wp: Vector2 = wps[_drone_wp % wps.size()]
	var arrived := not _grouped and _v(me[0]).distance_to(wp) < 3.0
	if arrived or _t - _last_drone_order >= 600:
		if arrived:
			_drone_wp += 1
			wp = wps[_drone_wp % wps.size()]
		_last_drone_order = _t
		_order(PR_SCOUT, "move", [_drone_scout], _sp(wp), "drone scout -> (%d,%d)" % [wp.x, wp.y])
	else:
		_claim(_drone_scout)


## A scout (fast army unit, or a worker when there is no army) visits the enemy natural, then their start.
## Rescouts on the `rescout` clock (Suits with sweeps let the hq look instead).
func _scout() -> void:
	var at := int(P.scout_at)
	if at < 0 or _t < at:
		return
	if _scout_id >= 0:
		var su: Array = _units.filter(func(u): return int(u.id) == _scout_id)
		if su.is_empty() or _scout_wps.is_empty():
			_scout_id = -1
			return
		var wp: Vector2 = _scout_wps[0]
		if (not _grouped and _v(su[0]).distance_to(wp) < 4.0) or _t > _scout_wp_until:
			_scout_wps.pop_front()
			if _scout_wps.is_empty():
				var back := _staging if String(su[0].type) != "worker" else _home
				_order(PR_SCOUT, "move", [_scout_id], _sp(back), "scout %d done, back to (%d,%d)" % [_scout_id, back.x, back.y])
				_scout_id = -1
				return
			wp = _scout_wps[0]
			_scout_wp_until = _t + 900
			_order(PR_SCOUT, "move", [_scout_id], _sp(wp), "scout %d -> (%d,%d)" % [_scout_id, wp.x, wp.y])
		else:
			_claim(_scout_id)
		return
	var gap := int(P.rescout)
	if _scouts_sent > 0 and (gap <= 0 or _t - _last_scout < gap):
		return
	if _scouts_sent > 0 and faction == "suits" and _knob_bool("sweeps"):
		return   # the hq sweeps instead
	var pick := -1
	var army: Array = _main_army().filter(func(u): return String(u.type) in ["infantry", "antiarmor", "drone"] and not _claimed.has(int(u.id)))
	if not army.is_empty() and not _defending:
		pick = int(army[0].id)
	elif _scouts_sent == 0 and level != "easy" and _workers.size() >= 6 and _t < 3600:
		pick = _pick_builder(_free(_workers), _home)   # opening only: later a worker is worth more mining
	if pick < 0:
		return
	var spots := _enemy_spots()
	_scout_wps = []
	if spots.size() > 1:
		_scout_wps.append(spots[1])
	_scout_wps.append(spots[0])
	_scout_id = pick
	_scouts_sent += 1
	_last_scout = _t
	_scout_wp_until = _t + 900
	var wp0: Vector2 = _scout_wps[0]
	_order(PR_SCOUT, "move", [pick], _sp(wp0), "scout %d -> (%d,%d)" % [pick, wp0.x, wp0.y])


# ---------------------------------------------------------------------------
# Main army: waves, siege pushes, retreat
# ---------------------------------------------------------------------------

func _army() -> void:
	var army := _main_army()
	_siege_kite(army)
	army = _free(army)
	var my_val := _strength(army, faction)
	var e_val := _e_val_est if bool(P.get("value_compare", true)) else float(_e_seen.size())
	var field_pop := _workers.size()
	for u in _army_all:
		field_pop += _upop(String(u.type))
	var maxed := field_pop >= mini(_cap, _pop_max) - 4 and _cap >= _pop_max - 10 and army.size() >= 4
	var strong := my_val >= e_val * float(P.advantage)
	if bool(P.get("value_compare", true)) and not _attack_active:
		# the wave also meets the hq and turrets at its target, and an enemy army we have not seen
		# lately is assumed to be at least 40% of ours
		var prior := 0.4 * my_val if _t >= 3600 else 0.0
		var def := _static_def(_wave_target(_body_center(army)), 10.0)
		strong = my_val >= (maxf(e_val, prior) + def) * float(P.advantage)
	# counter_attack: a real enemy attack just broke on our defence and we kept most of our army, so their
	# army is spent and ours goes now, whatever its size; not when what they have left (an attack that pulled
	# back rather than died) is still worth more than our army
	var counter := false
	if not _defending and _def_peak > 0.0:
		if _knob_bool("counter_attack") and not _attack_active and _def_peak >= 3.0 * _ecost("infantry") \
				and army.size() >= 4 and my_val >= 0.6 * _def_start_val and my_val >= e_val:
			counter = true
			_why.append("counter-attack: their attack (%.0f) broke, we kept %.0f of %.0f" % [_def_peak, my_val, _def_start_val])
		_def_peak = 0.0
	if not _attack_active and not _defending and _t >= int(P.attack_after) and ((army.size() >= _wave_size and strong) or maxed or counter):
		_attack_active = true
		_eco_done = false
		_waves_sent += 1
		_last_attack_order = -100000
		_regroup_until = _t + 400 if bool(P.regroup) else -1
		var by_cap: bool = maxed and not (army.size() >= _wave_size and strong)
		_why.append("wave %d: attacking with %d units (enemy est %.0f)%s" % [_waves_sent, army.size(),
			_e_val_est / maxf(1.0, _ecost("infantry")), (" pop maxed %d/%d" % [_pop, _cap]) if by_cap else ""])
	if not _attack_active:
		if not _defending:
			_hold_staging(army)
			_why.append("army %d/%d gathering at staging (pop %d/%d)" % [army.size(), _wave_size, _pop, _cap])
		return
	if army.is_empty():
		_attack_active = false
		_wave_size += int(P.wave_growth)
		return
	var ac := _body_center(army)
	var fwd_rally := _staging + (_estart - _staging).normalized() * 7.0
	if _t < _regroup_until:
		var near_rally := army.filter(func(u): return _v(u).distance_to(fwd_rally) < 5.0).size()
		if near_rally >= int(ceil(army.size() * 0.8)):
			_regroup_until = -1
		else:
			if _t - _last_attack_order >= int(P.reissue):
				_order(PR_ARMY, "move", _ids(army), _sp(fwd_rally),
					"regroup %d/%d at (%d,%d)" % [near_rally, army.size(), fwd_rally.x, fwd_rally.y])
				_last_attack_order = _t
			return
	var near_enemies: Array = _enemies.filter(func(e): return _v(e).distance_to(ac) < 9.0 and String(e.get("kind", "unit")) != "building")
	var near_val := _strength(near_enemies, _efac())
	if bool(P.get("value_compare", true)):
		near_val += _static_def(ac, 8.0)
	var outnumbered := near_val >= 4.0 * _ecost("infantry") and near_val > my_val * 1.5
	var losing_small := near_val > my_val
	if not bool(P.get("value_compare", true)):
		outnumbered = level == "hard" and near_enemies.size() >= 4 and near_enemies.size() > army.size() * 1.5
	if outnumbered or (army.size() < maxi(2, int(ceil(_wave_size * float(P.retreat_frac)))) and losing_small):
		_attack_active = false
		_wave_size += int(P.wave_growth)
		_order(PR_ARMY, "move", _ids(army), _sp(_staging), "retreat: army %d vs %d" % [army.size(), near_enemies.size()])
		return
	if _focus_fire(army, ac):
		return
	if _siege_push(army, ac):
		return
	var target := _wave_target(ac)
	var ehq: Dictionary = {}
	for e in _enemies:
		if String(e.get("type", "")) == "hq":
			ehq = e
	if not ehq.is_empty() and bool(P.focus_hq) and near_enemies.size() <= army.size() / 3 and _v(ehq).distance_to(ac) < 12.0:
		if _t - _last_attack_order >= int(P.reissue) / 2:
			# siege keep their distance; the rest hit the hq
			_order(PR_ARMY, "attack", _ids(army), {"target": int(ehq.id)}, "focus enemy HQ %d" % int(ehq.id))
			_last_attack_order = _t
		return
	if _t - _last_attack_order < int(P.reissue):
		return
	if ac.distance_to(target) < 5.0 and near_enemies.is_empty() and ehq.is_empty():
		if _target_kind == "economy" and not _eco_done:
			_eco_done = true
		else:
			_targets_cleared.append(target)
			if not _enemy_hq.is_empty() and _v(_enemy_hq).distance_to(target) < 6.0:
				_enemy_hq = {}
		target = _wave_target(ac)
	if _target_kind == "economy":
		_why.append("raid economy at (%d,%d)" % [target.x, target.y])
	elif _target_kind == "army":
		_why.append("hunt army at (%d,%d)" % [target.x, target.y])
	elif _target_kind == "masts":
		_why.append("take masts at (%d,%d)" % [target.x, target.y])
	_last_attack_order = _t
	if bool(P.regroup) and ac.distance_to(target) > 12.0:
		var step_p: Vector2 = ac + (target - ac).normalized() * 8.0
		var front: Array = army.filter(func(u): return _v(u).distance_to(ac) <= 6.0)
		var lag: Array = army.filter(func(u): return _v(u).distance_to(ac) > 6.0)
		if not front.is_empty():
			_order(PR_ARMY, "attack_move", _ids(front), _sp(step_p))
		if not lag.is_empty():
			_order(PR_ARMY, "attack_move", _ids(lag), _sp(ac))
		_why.append("advance %d units (+%d stragglers) -> (%d,%d) toward (%d,%d)" % [front.size(), lag.size(), step_p.x, step_p.y, target.x, target.y])
	else:
		_order(PR_ARMY, "attack_move", _ids(army), _sp(target), "attack-move %d units -> (%d,%d)" % [army.size(), target.x, target.y])


## Focus fire (knob focus_fire). The sim has each unit shoot its nearest armed enemy until that one dies,
## which spreads damage. In a fight (armed enemies within FOCUS_RADIUS of the body of `units`) the units
## shoot the weakest of them instead: up to FOCUS_TARGETS targets, shooters split in proportion to each
## target's hp, nearest shooters first when positions are known. Re-issued when the target set changes or
## every FOCUS_EVERY ticks; a unit whose target dies falls back to the sim's auto-targeting. Siege is left
## to its own targeting (min range). True when it took charge of the units this decision.
func _focus_fire(units: Array, ac: Vector2, prio: int = PR_ARMY) -> bool:
	if not _knob_bool("focus_fire") or units.is_empty():
		return false
	var cands: Array = _enemies.filter(func(e): return String(e.get("kind", "unit")) != "building" \
			and ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(ac) <= FOCUS_RADIUS)
	if cands.is_empty():
		return false
	cands.sort_custom(func(a, b):
		var ha := int(a.get("hp", 0))
		var hb := int(b.get("hp", 0))
		if ha != hb:
			return ha < hb
		return int(a.id) < int(b.id))
	var tgts: Array = cands.slice(0, FOCUS_TARGETS)
	var shooters: Array = units.filter(func(u): return String(u.type) != "siege")
	if shooters.is_empty():
		return false
	var key := "defend" if prio == PR_DEFEND else "army"
	var tids: Array = tgts.map(func(e): return int(e.id))
	var st: Variant = _focus_state.get(key, null)
	if st != null and st[0] == tids and _t - int(st[1]) < FOCUS_EVERY:
		for u in shooters:
			_claim(int(u.id))
		return true
	_focus_state[key] = [tids, _t]
	var tot := 0.0
	for e in tgts:
		tot += maxf(1.0, float(e.get("hp", 1)))
	var n := shooters.size()
	var left: Array = shooters.duplicate()
	for i in tgts.size():
		if left.is_empty():
			break
		var e: Dictionary = tgts[i]
		var hp := maxf(1.0, float(e.get("hp", 1)))
		var k := left.size() if i == tgts.size() - 1 else clampi(roundi(n * hp / tot), 1, left.size())
		var ep := _v(e)
		if not _grouped:
			left.sort_custom(func(a, b):
				var da := _v(a).distance_to(ep)
				var db := _v(b).distance_to(ep)
				if absf(da - db) > 0.0001:
					return da < db
				return int(a.id) < int(b.id))
		var chunk: Array = left.slice(0, k)
		left = left.slice(k)
		_order(prio, "attack", _ids(chunk), {"target": int(e.id)},
			"focus fire: %d units on %s %d (hp %d)" % [chunk.size(), String(e.get("type", "")), int(e.id), int(hp)])
	return true


## Between waves the army waits at the staging point; stragglers far from it are pulled in now and then.
func _hold_staging(army: Array) -> void:
	if _t - _last_stage_order < 600:
		return
	var far: Array = army.filter(func(u): return _v(u).distance_to(_staging) > 10.0 and String(u.get("state", "")) in ["idle", ""])
	if far.is_empty():
		return
	_last_stage_order = _t
	_order(PR_ARMY, "attack_move", _ids(far), _sp(_staging), "regroup %d idle units at staging" % far.size())


## Siege cannot fire inside min_range: a siege unit with an enemy unit that close steps back.
func _siege_kite(army: Array) -> void:
	if _grouped:
		return
	var minr := _Rules.stat("siege", faction, "min_range", 2500.0, RS) / 1000.0
	for u in army:
		if String(u.type) != "siege":
			continue
		var up := _v(u)
		for e in _enemies:
			if String(e.get("kind", "unit")) == "building" or String(e.get("type", "")) == "worker":
				continue
			var ep := _v(e)
			if ep.distance_to(up) < minr + 0.7:
				var away := (up - ep).normalized() if up.distance_to(ep) > 0.1 else (_staging - up).normalized()
				var dst := up + away * 4.0
				_order(PR_ARMY, "move", [int(u.id)], _sp(dst), "siege %d steps back from %d" % [int(u.id), int(e.id)])
				break


## Known enemy turrets between the army and its target: siege shell the nearest one from range while
## the rest of the army holds just outside the turret's reach as spotters. True if it issued orders.
func _siege_push(army: Array, ac: Vector2) -> bool:
	var siege: Array = army.filter(func(u): return String(u.type) == "siege")
	if siege.is_empty() or _e_turrets.is_empty():
		return false
	var target := _wave_target(ac)
	var best: Dictionary = {}
	var bd := INF
	for tr in _e_turrets:
		var tp := _v(tr)
		var d := tp.distance_to(ac)
		if d > 16.0 or _dist_to_segment(tp, ac, target) > 9.0:
			continue
		if d < bd - 0.001:
			bd = d
			best = tr
	if best.is_empty():
		return false
	if _t - _last_attack_order < int(P.reissue) / 2:
		for u in army:
			_claim(int(u.id))
		return true
	_last_attack_order = _t
	var tp := _v(best)
	var trange := _Rules.stat("turret", _efac(), "range", 6000.0, RS) / 1000.0 + (2.0 if _e_doctrine == "fortress" else 0.0)
	var dir := (ac - tp).normalized() if ac.distance_to(tp) > 0.5 else (_home - tp).normalized()
	var hold := tp + dir * (trange + 1.0)
	var others: Array = army.filter(func(u): return String(u.type) != "siege")
	var visible := _enemies.any(func(e): return int(e.get("id", -1)) == int(best.get("id", -2)))
	if not others.is_empty():
		_order(PR_ARMY, "attack_move", _ids(others), _sp(hold))
	if visible:
		_order(PR_ARMY, "attack", _ids(siege), {"target": int(best.id)})
	else:
		_order(PR_ARMY, "attack_move", _ids(siege), _sp(hold + dir * 1.5))
	_why.append("siege: %d siege shell turret %d at (%d,%d), %d units hold at (%d,%d)" % [siege.size(), int(best.id), tp.x, tp.y,
		others.size(), hold.x, hold.y])
	return true


## Where a wave goes (P.target): the enemy hq (default), their economy (a known expansion first),
## their army, or the masts. Sets _target_kind for the reasons.
func _wave_target(ac: Vector2) -> Vector2:
	var mode := String(P.target)
	if mode == "army":
		var foes: Array = _enemies.filter(func(e): return ARMY.has(String(e.get("type", ""))) \
				and _v(e).distance_to(_home) > float(P.defend_radius))
		if not foes.is_empty():
			foes.sort_custom(func(a, b): return _v(a).distance_to(ac) < _v(b).distance_to(ac))
			_target_kind = "army"
			return _v(foes[0])
	elif mode == "economy" and not _eco_done:
		_target_kind = "economy"
		var t := _eco_target()
		return Vector2(t.x, t.y)
	elif mode == "masts":
		var m := _pick_mast(_masts(), ac)
		if not m.is_empty() and String(m.get("owner", "")) != "you":
			_target_kind = "masts"
			return _mast_point(m)
	_target_kind = "hq"
	return _enemy_target()


## The enemy mining to raid: the known enemy depot nearest us, else the mirror of our own main mining
## spot around their hq.
func _eco_target() -> Vector2i:
	var best := Vector2(-1, -1)
	var bd := INF
	for kb in _o.get("known_enemy_buildings", []):
		if String(kb.get("type", "")) == "depot":
			var p := _v(kb)
			var cleared := _targets_cleared.any(func(c): return Vector2(c).distance_to(p) < 6.0)
			if not cleared and p.distance_to(_home) < bd - 0.001:
				bd = p.distance_to(_home)
				best = p
	if best.x < 0:
		var base := _estart if _enemy_hq.is_empty() else _v(_enemy_hq)
		var off := Vector2(3, 3)
		if not _bases.is_empty() and not _bases[0].nodes.is_empty():
			off = _centroid(_bases[0].nodes) - _home
		best = base - off
	return Vector2i(clampi(int(best.x), 1, _mw - 2), clampi(int(best.y), 1, _mh - 2))


func _enemy_target() -> Vector2:
	if not _enemy_hq.is_empty():
		return _v(_enemy_hq)
	var guesses: Array = [_estart]
	for s in _enemy_spots():
		guesses.append(s)
	guesses.append(_center)
	for g in guesses:
		if not _targets_cleared.any(func(c): return Vector2(c).distance_to(g) < 6.0):
			return g
	_targets_cleared.clear()
	return _estart


# ---------------------------------------------------------------------------
# Economy: gather, rebalance, workers, rallies
# ---------------------------------------------------------------------------

func _base_nodes() -> Array:
	var out: Array = []
	for B in _bases:
		out.append_array(B.nodes)
	return out


func _base_of_node(nid: int) -> Dictionary:
	for B in _bases:
		for n in B.nodes:
			if int(n.id) == nid:
				return B
	return {}


func _gather() -> void:
	var idle: Array = []
	var sm: Dictionary = _o.get("summary", {})
	if sm.has("idle_workers"):
		for id in sm.idle_workers:
			idle.append(int(id))
	else:
		for w in _workers:
			if String(w.get("state", "")) == "idle":
				idle.append(int(w.id))
	var wids := {}
	for w in _workers:
		wids[int(w.id)] = w
	idle = idle.filter(func(id): return wids.has(id) and not _claimed.has(id) and not _builders.has(id))
	if idle.is_empty():
		return
	var nodes := _base_nodes()
	if nodes.is_empty():
		nodes = _nodes   # every base is mined out: long trips beat idling
	if nodes.is_empty():
		return
	var by_node := {}
	for id in idle:
		var best := _pick_node(nodes, _v(wids[id]))
		if best < 0:
			break
		_node_load[best] = int(_node_load.get(best, 0)) + 1
		if not by_node.has(best):
			by_node[best] = []
		by_node[best].append(id)
	var n := 0
	for nid in by_node:
		var used := _order(PR_GATHER, "gather", by_node[nid], {"node": nid})
		n += used.size()
	if n > 0:
		_why.append("eco: %d idle workers -> gather" % n)


## Least-loaded node first (one miner per node, so a node past workers_per_node only makes queues),
## then the shortest trip.
func _pick_node(nodes: Array, from: Vector2) -> int:
	var best := -1
	var best_s := INF
	for n in nodes:
		var id := int(n.id)
		var np := _v(n)
		var B := _base_of_node(id)
		var trip: float = np.distance_to(B.pos) if not B.is_empty() else np.distance_to(_home) + 10.0
		var s := 6.0 * float(_node_load.get(id, 0)) + trip + 0.25 * np.distance_to(from)
		if s < best_s - 0.0001:
			best_s = s
			best = id
	return best


## Move workers from an over-full base to one with free nodes (the sim only switches within 16 tiles).
func _rebalance() -> void:
	if _grouped or _bases.size() < 2 or _t - _last_rebalance < 200:
		return
	var wpn := float(P.workers_per_node)
	var over: Dictionary = {}
	var under: Dictionary = {}
	var ratio := INF
	var hi := -INF
	for B in _bases:
		if B.nodes.is_empty():
			continue
		var ld := 0
		for n in B.nodes:
			ld += int(_node_load.get(int(n.id), 0))
		var r: float = float(ld) / float(B.nodes.size())
		if r > hi + 0.001:
			hi = r
			over = B
		if r < ratio - 0.001:
			ratio = r
			under = B
	if over.is_empty() or under.is_empty() or int(over.id) == int(under.id) or hi < wpn + 0.5 or ratio > wpn - 0.75:
		return
	var free_slots := int(ceil((wpn - ratio) * under.nodes.size()))
	var extra := int(floor((hi - wpn) * over.nodes.size()))
	var k := mini(4, mini(free_slots, extra))
	if k <= 0:
		return
	var over_nodes := {}
	for n in over.nodes:
		over_nodes[int(n.id)] = true
	var movers: Array = _free(_workers).filter(func(w): return over_nodes.has(int(w.get("target", -1))) \
			and String(w.get("orders", "")) == "gather" and not _builders.has(int(w.id)))
	movers.sort_custom(func(a, b):
		var wa := 0 if a.get("waiting", false) else 1
		var wb := 0 if b.get("waiting", false) else 1
		return wa < wb if wa != wb else int(a.id) < int(b.id))
	movers = movers.slice(0, k)
	if movers.is_empty():
		return
	var tgt := _pick_node(under.nodes, under.pos)
	if tgt < 0:
		return
	_last_rebalance = _t
	_order(PR_RALLY, "gather", _ids(movers), {"node": tgt},
		"rebalance %d workers from base %d to base %d" % [movers.size(), int(over.id), int(under.id)])


func _worker_target() -> int:
	var slots := 0
	for B in _bases:
		slots += B.nodes.size()
	# nodes at a depot still being built count already, so the workers are ready when it finishes
	for b in _bld:
		if String(b.type) == "depot" and not bool(b.get("done", true)) and not _abandoned.has(int(b.id)):
			for n in _nodes:
				if _v(n).distance_to(_v(b)) <= 10.0 and _base_of_node(int(n.id)).is_empty():
					slots += 1
	var want := int(ceil(slots * float(P.workers_per_node))) + 2
	return clampi(want, mini(6, int(P.workers)), int(P.workers))


func _train_workers() -> void:
	if _hq.is_empty():
		return
	if bool(P.all_in) and _waves_sent >= 1:
		return
	var want := _worker_target()
	var queued := _queued_of(_hq, "worker")
	var c := _cost("worker")
	if _workers.size() + queued < want and _queue_len(_hq) < clampi(int(P.queue_depth), 1, 2) \
			and _pop + _upop("worker") <= _cap and _brass - _reserve >= c:
		_add(PR_TRAIN, {"tool": "train", "building": int(_hq.id), "unit": "worker", "count": 1},
			"train worker (%d/%d)" % [_workers.size() + queued + 1, want])
		_brass -= c
		_pop += _upop("worker")


func _rallies() -> void:
	# hq: new workers walk to the least-loaded node
	if not _hq.is_empty() and _t - _last_rally_set >= 300:
		var nodes := _base_nodes()
		if not nodes.is_empty():
			var nid := _pick_node(nodes, _home)
			var key := "n%d" % nid
			if String(_rally_key.get(int(_hq.id), "")) != key:
				var np: Vector2 = Vector2.ZERO
				for n in nodes:
					if int(n.id) == nid:
						np = _v(n)
				var args := _sp(np)
				args["node"] = nid
				_add(PR_RALLY, {"tool": "set_rally", "building": int(_hq.id), "x": args.x, "y": args.y, "node": nid})
				_rally_key[int(_hq.id)] = key
				_last_rally_set = _t
	# production: the staging point
	var sp := _sp(_staging)
	for b in _bld:
		if not bool(b.get("done", true)) or not PROD.has(String(b.type)):
			continue
		if String(b.type) == "lab" and faction != "suits":
			continue
		var prev: String = _rally_key.get(int(b.id), "")
		var cur := "%.1f,%.1f" % [sp.x, sp.y]
		if prev != "":
			var pp := prev.split(",")
			if Vector2(float(pp[0]), float(pp[1])).distance_to(Vector2(sp.x, sp.y)) < 4.0:
				continue
		_add(PR_RALLY, {"tool": "set_rally", "building": int(b.id), "x": sp.x, "y": sp.y})
		_rally_key[int(b.id)] = cur


# ---------------------------------------------------------------------------
# Buildings
# ---------------------------------------------------------------------------

func _spot_key(btype: String, tl: Vector2i) -> String:
	return "%s@%d,%d" % [btype, tl.x, tl.y]


## Construction sites that appeared, build orders that never did, and sites nobody is building.
func _update_sites() -> void:
	var keep: Array = []
	for p in _pending:
		var placed := false
		for b in _bld:
			if String(b.type) == String(p.type) and _tile_of(b) == p.tl:
				placed = true
				_site_builder[int(b.id)] = int(p.worker)
				break
		if placed:
			continue
		if _t > int(p.until):
			_bad_spots[_spot_key(p.type, p.tl)] = true
			continue
		keep.append(p)
	_pending = keep
	var resumed: Array = []
	for b in _bld:
		if bool(b.get("done", true)):
			continue
		var id := int(b.id)
		var pr := int(b.get("progress", 0))
		# the sim names the worker building (or ordered to build) a site, null when nobody is
		var unattended := false
		if b.has("builder"):
			if b.builder != null:
				_site_builder[id] = int(b.builder)
			unattended = b.builder == null
		else:
			unattended = _builder_lost(id)
		if not _site_seen.has(id) or int(_site_seen[id][0]) != pr:
			_site_seen[id] = [pr, _t]
			_abandoned.erase(id)
		elif _t - int(_site_seen[id][1]) >= LOST_TICKS and unattended:
			# nobody builds it (its builder died, was hijacked or was taken for something else): a free worker
			# resumes it (build of the same type at its top-left, free) unless enemy army stands at it or no
			# worker is free; else it is written off at once (stop counting it, its supply above all) and
			# resumed later when that changes, at most MAX_RESUMES times per site
			var lost := int(_site_builder.get(id, -1))
			var w := _resume_worker(b) if int(_site_resumes.get(id, 0)) < MAX_RESUMES else -1
			if w >= 0:
				var tl := _tile_of(b)
				_claim(w)
				resumed.append(w)
				_add(PR_BUILD, {"tool": "build", "unit": w, "building": String(b.type), "x": tl.x, "y": tl.y},
					"site %d (%s) lost its builder %d -> worker %d resumes it" % [id, String(b.type), lost, w])
				_site_builder[id] = w
				_site_seen[id] = [pr, _t]
				_site_resumes[id] = int(_site_resumes.get(id, 0)) + 1
				_abandoned.erase(id)
			elif not _abandoned.has(id):
				_abandoned[id] = true
				_why.append("site %d (%s) lost its builder %d -> written off" % [id, String(b.type), lost])
		elif _t - int(_site_seen[id][1]) > STALL_TICKS:
			_abandoned[id] = true
	_builders = []
	for p in _pending:
		_builders.append(int(p.worker))
	if _exp_worker >= 0:
		_builders.append(_exp_worker)
	_builders.append_array(resumed)
	# workers walking to or building a site
	for w in _workers:
		if String(w.get("orders", "")) == "build" or String(w.get("state", "")) in ["building", "constructing"]:
			_builders.append(int(w.id))


## A free worker to resume site b, or -1 when none is free or enemy army stands within 8 tiles of it.
func _resume_worker(b: Dictionary) -> int:
	var sc := _v(b)
	if _enemies.any(func(e): return ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(sc) < 8.0):
		return -1
	return _pick_builder(_free(_workers), sc)


## True when the worker that started site `id` is no longer among our units. Unknown while our units are
## grouped (no ids), so then only the STALL_TICKS clock writes a site off.
func _builder_lost(id: int) -> bool:
	if _grouped or not _site_builder.has(id):
		return false
	var w := int(_site_builder[id])
	return not _workers.any(func(u): return int(u.get("id", -1)) == w)


func _counts() -> Array:
	var cnt := {}
	var done := {}
	for b in _bld:
		var bt := String(b.type)
		if _abandoned.has(int(b.id)):
			continue
		cnt[bt] = int(cnt.get(bt, 0)) + 1
		if bool(b.get("done", true)):
			done[bt] = int(done.get(bt, 0)) + 1
	for p in _pending:
		cnt[p.type] = int(cnt.get(p.type, 0)) + 1
	return [cnt, done]


func _future_cap() -> int:
	var hq_pop := int(_Rules.entry("hq", faction, RS).get("pop_provided", 15))
	var dep_pop := int(_Rules.entry("depot", faction, RS).get("pop_provided", 10))
	var cap := 0
	for b in _bld:
		if _abandoned.has(int(b.id)):
			continue
		if String(b.type) == "hq":
			cap += hq_pop
		elif String(b.type) == "depot":
			cap += dep_pop
	for p in _pending:
		if String(p.type) == "depot":
			cap += dep_pop
	return mini(cap, _pop_max)


## Bases we have or are building: drop-offs with brass nodes around them, 8+ tiles apart.
func _base_count() -> int:
	var pts: Array = []
	for b in _bld:
		var bt := String(b.type)
		if (bt == "hq" or bt == "depot") and not _abandoned.has(int(b.id)):
			var bp := _v(b)
			var nn := _nodes.filter(func(n): return _v(n).distance_to(bp) <= 10.0).size()
			if (bt == "hq" or nn >= 2) and not pts.any(func(q): return Vector2(q).distance_to(bp) < 8.0):
				pts.append(bp)
	for p in _pending:
		if String(p.type) == "depot" and bool(p.get("exp", false)):
			pts.append(Vector2(p.tl.x + 1.5, p.tl.y + 1.5))
	return pts.size()


## The next expansion site: our side of the map, not taken, natural, then thirds, then the centre.
## Explored sites come from available.expansions; the rest from the map file (a worker must look first).
func _pick_site() -> Dictionary:
	var cands: Array = []
	var seen := {}
	var exps: Variant = _o.get("available", {}).get("expansions", [])
	if typeof(exps) == TYPE_ARRAY:
		for e in exps:
			var key := "%d,%d" % [int(e.x), int(e.y)]
			seen[key] = true
			if e.get("taken", null) != null or int(e.get("brass_left", 1000)) < 1000:
				continue
			cands.append({"x": int(e.x), "y": int(e.y), "kind": String(e.get("kind", "third")), "explored": true})
	for s in _map_sites:
		var key2 := "%d,%d" % [int(s.x), int(s.y)]
		if seen.has(key2):
			continue
		cands.append({"x": int(s.x), "y": int(s.y), "kind": String(s.kind), "explored": false})
	var out: Array = []
	for c in cands:
		var kind := String(c.kind)
		if kind == "home" or not SITE_ORDER.has(kind):
			continue
		var cp := Vector2(c.x + 1.5, c.y + 1.5)
		var slack := 1.0 if kind == "centre" else -1.0
		if cp.distance_to(_home) > cp.distance_to(_estart) + slack:
			continue
		if _exp_tl(c).x < 0:
			continue
		if _bld.any(func(b): return String(b.type) == "depot" and _v(b).distance_to(cp) < 6.0):
			continue
		if _o.get("known_enemy_buildings", []).any(func(k): return _v(k).distance_to(cp) < 8.0):
			continue
		if _enemies.any(func(e): return ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(cp) < 8.0):
			continue
		out.append(c)
	if out.is_empty():
		return {}
	out.sort_custom(func(a, b):
		var ka := int(SITE_ORDER[a.kind])
		var kb := int(SITE_ORDER[b.kind])
		if ka != kb:
			return ka < kb
		return Vector2(a.x, a.y).distance_to(_home) < Vector2(b.x, b.y).distance_to(_home))
	return out[0]


func _expansion_due() -> bool:
	var at := int(P.expand_at)
	if at < 0 or _t < at:
		return false
	var nb := _base_count()
	if nb >= int(P.max_bases):
		return false
	if _pending.any(func(p): return bool(p.get("exp", false))):
		return false
	if _bld.any(func(b): return String(b.type) == "depot" and not bool(b.get("done", true)) and not _abandoned.has(int(b.id)) \
			and _v(b).distance_to(_home) >= 8.0 and _nodes.filter(func(n): return _v(n).distance_to(_v(b)) <= 10.0).size() >= 2):
		return false   # one expansion at a time (a supply depot at home does not count)
	if nb <= 1:
		return true
	if _knob_bool("safe_expand") and _value(_army_all, faction) < _e_val_est:
		return false   # a third base (or more) waits until our army is worth the enemy army we know of
	var slots := 0
	var left := 0
	for B in _bases:
		slots += B.nodes.size()
		for n in B.nodes:
			left += int(n.get("amount", 0))
	var sat := float(_workers.size()) / maxf(1.0, slots * float(P.workers_per_node))
	return sat >= float(P.expand_sat) or left < 1500 * maxi(1, _bases.size())


## Two passes per decision: essential builds (supply, expansions, the first barracks and factory, the
## lab when a doctrine or logistics is planned, turrets when defence calls for them) before workers and
## army, then optional ones (other turrets, sensors, extra production) from what is left over.
func _build(essential: bool) -> void:
	if _hq.is_empty() or _workers.is_empty():
		return
	if essential:
		_builds_issued = 0
	var cd := _counts()
	var cnt: Dictionary = cd[0]
	var done: Dictionary = cd[1]
	var avail: Variant = _o.get("available", {}).get("build", null)
	var can_build := func(bt: String) -> bool:
		if typeof(avail) == TYPE_ARRAY and not avail.is_empty():
			return avail.has(bt)
		var req := String(_Rules.entry(bt, faction, RS).get("requires", ""))
		return req == "" or int(done.get(req, 0)) > 0
	var max_builds := 1 if level == "easy" else 2
	var plan: Array = _build_plan(cnt, done).filter(func(it): return bool(it[4]) == essential)
	for item in plan:
		if _builds_issued >= max_builds:
			break
		var bt: String = item[0]
		if not can_build.call(bt):
			continue
		var c := _cost(bt)
		if _brass - _reserve < c:
			if bool(item[2]):
				_reserve += c
				_why.append("saving for %s (%d/%d)" % [bt, _brass, c])
				break
			continue
		var ok: bool = false
		var supply: bool = bt == "depot" and typeof(item[3]) == TYPE_DICTIONARY and bool(item[3].get("supply", false))
		if String(item[1]) == "expand":
			ok = _expand()
			if not ok and supply:
				# supply never waits for an expansion: while its site is still being looked at (or has no
				# builder) the depot goes up at home
				ok = _place(bt, "home", {})
		else:
			ok = _place(bt, String(item[1]), item[3])
		if ok:
			_builds_issued += 1
		elif supply or (bool(item[4]) and String(item[1]) != "expand"):
			_why.append("no spot or builder for %s" % ("a supply depot" if supply else bt))


## Ordered wish list: [type, where ("home"|"expand"|"turret"|"sensor"), reserve brass?, extra, essential?].
func _build_plan(cnt: Dictionary, done: Dictionary) -> Array:
	var plan: Array = []
	var nprod := int(done.get("barracks", 0)) + int(done.get("factory", 0))
	var slack := int(P.depot_slack) + 2 * maxi(0, nprod - 1)
	var fcap := _future_cap()
	var exp_due := _expansion_due()
	if fcap < _pop_max and fcap - _pop <= slack:
		if exp_due and not _pick_site().is_empty():
			plan.append(["depot", "expand", true, {"supply": true}, true])
		else:
			plan.append(["depot", "home", true, {"supply": true}, true])
	elif exp_due:
		plan.append(["depot", "expand", true, {}, true])
	if int(cnt.get("barracks", 0)) == 0 and (_workers.size() >= int(P.barracks_at) or _t >= 2400):
		plan.append(["barracks", "home", true, {}, true])
	var fat := int(P.factory_at)
	if int(P.max_factory) > 0 and fat >= 0 and int(cnt.get("factory", 0)) == 0 and _t >= fat:
		plan.append(["factory", "home", true, {}, true])
	var lat := int(P.lab_at)
	if lat >= 0 and int(cnt.get("lab", 0)) == 0 and _t >= lat:
		var lab_ess := _doctrine != "" or Array(P.upgrades).has("logistics")
		plan.append(["lab", "home", lab_ess, {}, lab_ess])
	if int(P.turrets) > 0 and _t >= int(P.turret_at) and not _pending.any(func(p): return String(p.type) == "turret"):
		# a turtle plan, or an enemy that has already come at us, makes turrets essential
		var tur_ess := int(P.turrets) >= 2 or _e_first.has("rush") or _defending
		for B in _bases:
			if B.type != "hq" and B.nodes.size() < 2:
				continue   # a supply depot, not a base
			var have := 0
			for b in _bld:
				if String(b.type) == "turret" and not _abandoned.has(int(b.id)) and _v(b).distance_to(B.pos) <= 8.5:
					have += 1
			if have < int(P.turrets):
				plan.append(["turret", "turret", tur_ess, B, tur_ess])
				break
	# extra production when brass has been left over after the army for FLOAT_TICKS while every production
	# building is busy (a duration, not one decision, so the decision rate does not change how much is built)
	var busy := true
	for b in _bld:
		if PROD.has(String(b.type)) and String(b.type) != "lab" and bool(b.get("done", true)) and _queue_len(b) == 0:
			busy = false
	var floating := busy and int(done.get("barracks", 0)) >= 1 and _brass - _reserve >= _cost("barracks") + 40 \
			and _workers.size() >= _worker_target() - 3
	if not floating:
		_float_since = -1
	elif _float_since < 0:
		_float_since = _t
	if floating and _t - _float_since >= FLOAT_TICKS:
		var c: Dictionary = P.comp
		var wb := float(c.get("infantry", 0)) + float(c.get("antiarmor", 0))
		var wf := float(c.get("tank", 0)) + float(c.get("siege", 0))
		var nb := int(cnt.get("barracks", 0))
		var nf := int(cnt.get("factory", 0))
		var want_f := nf < int(P.max_factory) and fat >= 0 and nf >= 1 and (nb >= 2 or wf >= wb) and wf / maxf(1.0, nf) >= wb / maxf(1.0, nb)
		if want_f:
			plan.append(["factory", "home", false, {}, false])
		elif nb < int(P.max_barracks):
			plan.append(["barracks", "home", false, {}, false])
		elif nf < int(P.max_factory) and fat >= 0 and nf >= 1:
			plan.append(["factory", "home", false, {}, false])
	var ns := int(P.sensors)
	if faction == "hackers" and ns > 0 and not _sensor_off and _t >= maxi(int(P.scout_at), 1200) \
			and int(cnt.get("sensor", 0)) < mini(ns, 4) and not _pending.any(func(p): return String(p.type) == "sensor"):
		plan.append(["sensor", "sensor", false, {}, false])
	return plan


## The depot spot for an expansion site: the site itself (the map's own depot spot) unless a placement there
## failed, else the open spot within two tiles with the shortest total walk to the site's nodes. Player 1
## scans mirrored offsets so ties resolve the same way for both sides on point-symmetric maps. (-1, -1)
## when there is none.
func _exp_tl(site: Dictionary) -> Vector2i:
	var tl0 := Vector2i(int(site.x), int(site.y))
	var fp := _fp("depot")
	if not _bad_spots.has(_spot_key("depot", tl0)):
		return tl0
	var cp := Vector2(tl0.x + fp.x / 2.0, tl0.y + fp.y / 2.0)
	var near: Array = _map_nodes.filter(func(n): return Vector2(n.x + 0.5, n.y + 0.5).distance_to(cp) < 7.5)
	var sgn := -1 if player == 1 else 1
	var best := Vector2i(-1, -1)
	var best_c := INF
	for dy in range(-2, 3):
		for dx in range(-2, 3):
			var tl := tl0 + Vector2i(dx * sgn, dy * sgn)
			if _bad_spots.has(_spot_key("depot", tl)) or not _drop_spot_ok(tl, fp):
				continue
			var c := 0.01 * (absi(dx) + absi(dy))
			for n: Vector2i in near:
				c += _rect_d(n.x + 0.5, n.y + 0.5, tl.x, tl.y, tl.x + fp.x, tl.y + fp.y)
			if c < best_c - 0.0001:
				best_c = c
				best = tl
	return best


## A 3x3 footprint centred on c has been seen whole: one of our units or buildings stands within its vision
## radius minus EXP_SEE of c (the sim stamps vision per tile, so this leaves room for tile rounding).
func _sees_footprint(c: Vector2) -> bool:
	for e in _units + _bld:
		var vis := _Rules.stat(String(e.type), faction, "vision", 6000.0, RS) / 1000.0
		if _v(e).distance_to(c) <= vis - EXP_SEE:
			return true
	return false


## A drop-off footprint near an expansion site: on the map, on open ground, not touching a node and clear
## of buildings. (No explored check: the site itself is explored, our cell memory is coarser than the
## sim's, and a rejected spot is marked bad so the next one is tried.)
func _drop_spot_ok(tl: Vector2i, fp: Vector2i) -> bool:
	if tl.x < 1 or tl.y < 1 or tl.x + fp.x > _mw - 1 or tl.y + fp.y > _mh - 1:
		return false
	for n: Vector2i in _map_nodes:
		if n.x >= tl.x - 1 and n.x <= tl.x + fp.x and n.y >= tl.y - 1 and n.y <= tl.y + fp.y:
			return false
	var c := Vector2(tl.x + fp.x / 2.0, tl.y + fp.y / 2.0)
	for b in _bld:
		if c.distance_to(_v(b)) < (fp.x + _fp(String(b.type)).x) / 2.0 + 1.5:
			return false
	for k in _o.get("known_enemy_buildings", []):
		if c.distance_to(_v(k)) < fp.x / 2.0 + 3.0:
			return false
	for yy in range(tl.y, tl.y + fp.y):
		for xx in range(tl.x, tl.x + fp.x):
			if not _terrain.is_empty() and _Rules.tile_blocked(_terrain, xx, yy):
				return false
	return true


## A depot at the chosen expansion site, or a worker sent to look at it first.
func _expand() -> bool:
	var site := _pick_site()
	if site.is_empty():
		return false
	var tl := Vector2i(int(site.x), int(site.y))
	var cp := Vector2(tl.x + 1.5, tl.y + 1.5)
	if bool(site.explored):
		tl = _exp_tl(site)
		if tl.x < 0:
			_bad_spots[_spot_key("depot", Vector2i(int(site.x), int(site.y)))] = true
			_why.append("expand: no open depot spot at the %s site (%d,%d)" % [site.kind, int(site.x), int(site.y)])
			return false
		cp = Vector2(tl.x + 1.5, tl.y + 1.5)
		# a site is listed once its centre tile is explored, but the sim wants every footprint tile explored:
		# build once something of ours stands close enough to have seen all of it (else a worker walks there)
		if _sees_footprint(cp):
			# the worker that went to look builds it; else the nearest free one
			var w := _exp_worker if _exp_worker >= 0 and not _claimed.has(_exp_worker) else -1
			_exp_worker = -1
			_builders.erase(w)
			if w < 0:
				w = _pick_builder(_free(_workers), cp)
			if w < 0:
				return false
			_issue_build(w, "depot", tl, true)
			_why.append("expand: depot at (%d,%d) %s with worker %d" % [tl.x, tl.y, site.kind, w])
			return true
	if _exp_worker >= 0:
		_claim(_exp_worker)
		return false   # still walking there
	var w2 := _pick_builder(_free(_workers), cp)
	if w2 < 0:
		return false
	_exp_worker = w2
	_exp_until = _t + EXP_WALK_TICKS
	_exp_site_pt = cp
	_order(PR_BUILD, "move", [w2], _sp(cp), "expand: worker %d looks at the %s site (%d,%d)" % [w2, site.kind, tl.x, tl.y])
	_builders.append(w2)
	return false


func _issue_build(worker: int, bt: String, tl: Vector2i, exp: bool = false) -> void:
	_claim(worker)
	_builders.append(worker)
	_add(PR_BUILD, {"tool": "build", "unit": worker, "building": bt, "x": tl.x, "y": tl.y})
	_pending.append({"type": bt, "tl": tl, "until": _t + BUILD_TIMEOUT, "worker": worker, "exp": exp})
	_brass -= _cost(bt)


func _place(bt: String, where: String, extra: Variant) -> bool:
	var tl := Vector2i(-1, -1)
	match where:
		"turret":
			tl = _turret_spot(extra)
		"sensor":
			tl = _sensor_spot()
		_:
			tl = _home_spot(bt)
	if tl.x < 0:
		return false
	var fp := _fp(bt)
	var cp := Vector2(tl.x + fp.x / 2.0, tl.y + fp.y / 2.0)
	var w := _pick_builder(_free(_workers), cp)
	if w < 0:
		return false
	_issue_build(w, bt, tl)
	var what := bt
	if bt == "depot":
		what = "depot for supply"
	_why.append("build %s at (%d,%d) with worker %d" % [what, tl.x, tl.y, w])
	return true


## Nearest free worker to a spot, preferring ones not carrying brass (grouped: idle ones, then lowest id).
func _pick_builder(workers: Array, near: Vector2) -> int:
	var idle := {}
	for id in _o.get("summary", {}).get("idle_workers", []):
		idle[int(id)] = true
	var best := -1
	var best_s := INF
	for w in workers:
		var id := int(w.id)
		if _builders.has(id) or _claimed.has(id) or id == _scout_id:
			continue
		if String(w.get("state", "")) in ["building", "constructing"] or String(w.get("orders", "")) == "build":
			continue
		var s := _v(w).distance_to(near) + 0.5 * float(w.get("carrying", 0)) - (5.0 if idle.has(id) else 0.0)
		if s < best_s - 0.0001:
			best_s = s
			best = id
	return best


static func _rect_d(px: float, py: float, x0: float, y0: float, x1: float, y1: float) -> float:
	return Vector2(clampf(px, x0, x1) - px, clampf(py, y0, y1) - py).length()


func _spot_ok(tl: Vector2i, fp: Vector2i, gap: float, lanes: bool) -> bool:
	if tl.x < 1 or tl.y < 1 or tl.x + fp.x > _mw - 1 or tl.y + fp.y > _mh - 1:
		return false
	var c := Vector2(tl.x + fp.x / 2.0, tl.y + fp.y / 2.0)
	for b in _bld:
		var bfp := _fp(String(b.type))
		if c.distance_to(_v(b)) < (fp.x + bfp.x) / 2.0 + gap:
			return false
	# not next to an enemy army: a site started there is lost with its builder
	for e in _enemies:
		if ARMY.has(String(e.get("type", ""))) and _v(e).distance_to(c) < ENEMY_CLEAR:
			return false
	for p in _pending:
		var pfp := _fp(String(p.type))
		if c.distance_to(Vector2(p.tl.x + pfp.x / 2.0, p.tl.y + pfp.y / 2.0)) < (fp.x + pfp.x) / 2.0 + gap:
			return false
	for n in _nodes:
		if c.distance_to(_v(n)) < fp.x / 2.0 + 2.0:
			return false
	for m in _masts():
		if c.distance_to(_v(m)) < fp.x / 2.0 + 1.5:
			return false
	for k in _o.get("known_enemy_buildings", []):
		if c.distance_to(_v(k)) < fp.x / 2.0 + 3.0:
			return false
	for s in _map_sites:
		if String(s.kind) != "home" and c.distance_to(Vector2(s.x + 1.5, s.y + 1.5)) < fp.x / 2.0 + 2.5:
			return false
	if lanes:
		for B in _bases:
			if Vector2(B.pos).distance_to(c) > 12.0:
				continue
			for n in B.nodes:
				if _dist_to_segment(c, B.pos, _v(n)) < fp.x / 2.0 + 0.8:
					return false
	for yy in range(tl.y, tl.y + fp.y):
		for xx in range(tl.x, tl.x + fp.x):
			if not _terrain.is_empty() and _Rules.tile_blocked(_terrain, xx, yy):
				return false
	return true


## A 3x3 spot at home: the sim's suggestions when they keep the mining lanes clear, else a ring search
## fanning out from the direction of the enemy, else (a crowded base) _crowded_spot.
func _home_spot(bt: String) -> Vector2i:
	var fp := _fp(bt)
	# Gaps of 1.5+ tiles between footprints: two aligned buildings then leave a corridor at least 2
	# tiles wide. Units jam in 1-tile corridors (seen on canal_cross: an army stuck behind the hq).
	var sim_spots: Variant = _o.get("available", {}).get("build_spots", {}).get("%dx%d" % [fp.x, fp.y], [])
	var fallback := Vector2i(-1, -1)
	if typeof(sim_spots) == TYPE_ARRAY:
		for s in sim_spots:
			if typeof(s) != TYPE_ARRAY or s.size() < 2:
				continue
			var tl := Vector2i(int(s[0]), int(s[1]))
			if _bad_spots.has(_spot_key(bt, tl)) or _pending.any(func(p): return p.tl == tl):
				continue
			if _spot_ok(tl, fp, 1.5, true):
				return tl
			if fallback.x < 0 and _spot_ok(tl, fp, 1.0, false):
				fallback = tl
	var d := _estart - _home
	var base_ang := d.angle() if d.length() > 0.5 else 0.785
	var angles := [0.0, 0.5, -0.5, 1.0, -1.0, 1.5, -1.5, 2.1, -2.1, 2.7, -2.7, 3.14]
	for r in [5.0, 6.5, 8.0, 9.0, 10.5, 12.0]:
		for a in angles:
			var p: Vector2 = _home + Vector2.from_angle(base_ang + float(a)) * float(r)
			var tl2 := Vector2i(roundi(p.x - fp.x / 2.0), roundi(p.y - fp.y / 2.0))
			if _bad_spots.has(_spot_key(bt, tl2)):
				continue
			# beyond the hq's own sight radius only where our memory says we have seen every tile
			if r > 9.0 and not (_is_explored(tl2.x, tl2.y) and _is_explored(tl2.x + fp.x - 1, tl2.y + fp.y - 1)):
				continue
			if _spot_ok(tl2, fp, 2.0 if r <= 9.0 else 1.5, true):
				return tl2
	return _crowded_spot(bt, fallback)


## A crowded base, where the fixed ring of candidates above is used up (hq, two or three depots, barracks,
## factory and lab fill it): every tile within CROWD_R of home, then of each expansion, nearest first, in
## falling quality: a 1.5-tile gap with the mining lanes clear, a 1-tile gap with the lanes clear, the
## sim's own suggestion (`sim_fallback`), a 1-tile gap anywhere. Tiles must be seen (placement needs
## explored tiles): by our cell memory or inside the vision of one of our buildings. When nothing passes,
## the search rests for CROWD_RETRY ticks. Player 1 scans mirrored offsets (symmetric maps, same choices).
func _crowded_spot(bt: String, sim_fallback: Vector2i) -> Vector2i:
	if _t < int(_crowd_retry.get(bt, -1)):
		return sim_fallback
	if _crowd_offs.is_empty():
		for dy in range(-CROWD_R, CROWD_R + 1):
			for dx in range(-CROWD_R, CROWD_R + 1):
				if dx * dx + dy * dy <= CROWD_R * CROWD_R:
					_crowd_offs.append(Vector2i(dx, dy))
		_crowd_offs.sort_custom(func(a: Vector2i, b: Vector2i):
			var la := a.length_squared()
			var lb := b.length_squared()
			if la != lb:
				return la < lb
			return a.y < b.y or (a.y == b.y and a.x < b.x))
	var fp := _fp(bt)
	var centres: Array = [_home]
	for B in _bases:
		if B.type != "hq" and B.nodes.size() >= 2 and Vector2(B.pos).distance_to(_home) > 8.0:
			centres.append(B.pos)
	var eyes: Array = []
	for b in _bld:
		if bool(b.get("done", true)):
			var vis := _Rules.stat(String(b.type), faction, "vision", 0.0, RS) / 1000.0
			if vis > 1.0:
				eyes.append([_v(b), vis - 0.75])
	var sgn := -1 if player == 1 else 1
	var second := Vector2i(-1, -1)
	var last := Vector2i(-1, -1)
	for cp in centres:
		var base_tl := Vector2i(roundi(cp.x - fp.x / 2.0), roundi(cp.y - fp.y / 2.0))
		for off: Vector2i in _crowd_offs:
			var tl := base_tl + off * sgn
			if _bad_spots.has(_spot_key(bt, tl)) or _pending.any(func(p): return p.tl == tl):
				continue
			if not (_seen_tile(tl.x, tl.y, eyes) and _seen_tile(tl.x + fp.x - 1, tl.y, eyes) \
					and _seen_tile(tl.x, tl.y + fp.y - 1, eyes) and _seen_tile(tl.x + fp.x - 1, tl.y + fp.y - 1, eyes)):
				continue
			if _spot_ok(tl, fp, 1.5, true):
				return tl
			if second.x < 0 and _spot_ok(tl, fp, 1.0, true):
				second = tl
			elif last.x < 0 and second.x < 0 and _spot_ok(tl, fp, 1.0, false):
				last = tl
	if second.x >= 0:
		return second
	if sim_fallback.x >= 0:
		return sim_fallback
	if last.x < 0:
		_crowd_retry[bt] = _t + CROWD_RETRY
	return last


## Tile (x, y) seen: by our explored-cell memory or within the vision of one of our buildings ([pos, r]).
func _seen_tile(x: int, y: int, eyes: Array) -> bool:
	if _is_explored(x, y):
		return true
	var c := Vector2(x + 0.5, y + 0.5)
	for e in eyes:
		if c.distance_to(e[0]) <= float(e[1]):
			return true
	return false


## A turret spot within the anchor radius of base B, toward the enemy.
func _turret_spot(B: Variant) -> Vector2i:
	if typeof(B) != TYPE_DICTIONARY or B.is_empty():
		return Vector2i(-1, -1)
	var fp := _fp("turret")
	var bp: Vector2 = B.pos
	var anchor := _Rules.stat("turret", faction, "anchor_radius", 8000.0, RS) / 1000.0
	var d := _estart - bp
	var base_ang := d.angle() if d.length() > 0.5 else 0.785
	for r in [4.0, 5.0, 6.0, 7.0]:
		for a in [0.0, 0.45, -0.45, 0.9, -0.9, 1.4, -1.4, 2.0, -2.0]:
			var p: Vector2 = bp + Vector2.from_angle(base_ang + float(a)) * float(r)
			var tl := Vector2i(roundi(p.x - fp.x / 2.0), roundi(p.y - fp.y / 2.0))
			var c := Vector2(tl.x + fp.x / 2.0, tl.y + fp.y / 2.0)
			if c.distance_to(bp) > anchor - 0.5 or _bad_spots.has(_spot_key("turret", tl)):
				continue
			if _spot_ok(tl, fp, 1.5, true):
				return tl
	var sim_spots: Variant = _o.get("available", {}).get("build_spots", {}).get("2x2", [])
	if typeof(sim_spots) == TYPE_ARRAY:
		for s in sim_spots:
			if typeof(s) != TYPE_ARRAY or s.size() < 2:
				continue
			var tl2 := Vector2i(int(s[0]), int(s[1]))
			var c2 := Vector2(tl2.x + fp.x / 2.0, tl2.y + fp.y / 2.0)
			if c2.distance_to(bp) <= anchor - 0.5 and not _bad_spots.has(_spot_key("turret", tl2)) and _spot_ok(tl2, fp, 1.5, false):
				return tl2
	# a crowded base: a narrower gap, any direction, rather than no turret
	for r in [4.0, 5.0, 6.0, 7.0]:
		for a in [0.0, 0.45, -0.45, 0.9, -0.9, 1.4, -1.4, 2.0, -2.0, 2.6, -2.6, 3.14]:
			var p3: Vector2 = bp + Vector2.from_angle(base_ang + float(a)) * float(r)
			var tl3 := Vector2i(roundi(p3.x - fp.x / 2.0), roundi(p3.y - fp.y / 2.0))
			var c3 := Vector2(tl3.x + fp.x / 2.0, tl3.y + fp.y / 2.0)
			if c3.distance_to(bp) <= anchor - 0.5 and not _bad_spots.has(_spot_key("turret", tl3)) and _spot_ok(tl3, fp, 1.0, true):
				return tl3
	return Vector2i(-1, -1)


## Sensor spots, in order: ahead of the staging point, the main approach, the centre on our side, the enemy's
## approach, a flank. Only tiles we have seen (placement needs explored tiles) and away from anything that blocks.
func _sensor_spot() -> Vector2i:
	var d := _estart - _home
	var pts: Array = [_staging + (_estart - _staging).normalized() * 6.0, _home + d * 0.35, _center - d.normalized() * 4.0,
		_home + d * 0.6, _home + d * 0.5 + d.orthogonal().normalized() * 8.0]
	for p in pts:
		if _bld.any(func(b): return String(b.type) == "sensor" and _v(b).distance_to(p) < 6.0):
			continue
		for r in range(0, 4):
			for oy in range(-r, r + 1):
				for ox in range(-r, r + 1):
					if maxi(absi(ox), absi(oy)) != r:
						continue
					var tl := Vector2i(int(p.x) + ox, int(p.y) + oy)
					if not _is_explored(tl.x, tl.y) or _bad_spots.has(_spot_key("sensor", tl)):
						continue
					if _spot_ok(tl, Vector2i(1, 1), 1.5, false):
						return tl
	return Vector2i(-1, -1)


# ---------------------------------------------------------------------------
# Research and production
# ---------------------------------------------------------------------------

## Two passes. Commitments (combat == false, before army production): the doctrine from doctrine_at and
## logistics (an income upgrade), saving brass for them. Combat upgrades (combat == true, after army
## production): the rest of `upgrades`, only from brass left over; they never save.
func _research(combat: bool) -> void:
	var tech: Dictionary = _o.get("tech", {})
	var done: Array = tech.get("done", [])
	var busy: Array = []
	for r in tech.get("researching", []):
		busy.append(String(r.get("tech", "")))
	var chosen: Variant = tech.get("doctrine", null)
	var labs: Array = _bld.filter(func(b): return String(b.type) == "lab" and bool(b.get("done", true)) \
			and typeof(b.get("researching", null)) != TYPE_DICTIONARY)
	if labs.is_empty():
		return
	var avail_r: Variant = _o.get("available", {}).get("research", null)
	var queue: Array = []
	var doc_wanted := _doctrine != "" and chosen == null and _t >= int(_no_try.get(_doctrine, 0))
	var hold := doc_wanted and int(P.doctrine_at) - _t <= 900   # keep the lab free for the doctrine
	if not combat:
		if doc_wanted and _t >= int(P.doctrine_at):
			queue.append(_doctrine)
		if Array(P.upgrades).has("logistics") and not hold:
			queue.append("logistics")
	elif not hold:
		for u in P.upgrades:
			if String(u) != "logistics":
				queue.append(String(u))
	for lab in labs:
		for tid in queue:
			if done.has(tid) or busy.has(tid) or _t < int(_no_try.get(tid, 0)):
				continue
			if typeof(avail_r) == TYPE_DICTIONARY and not Array(avail_r.get(str(int(lab.id)), [])).has(tid):
				continue
			var c := _tech_cost(tid)
			if _brass - _reserve < c:
				if not combat:
					_reserve += c
					_why.append("saving for research %s (%d/%d)" % [tid, _brass, c])
				return
			var is_doc := bool(_Rules.tech(tid, RS).get("doctrine", false))
			_add(PR_RESEARCH, {"tool": "research", "building": int(lab.id), "tech": tid},
				("doctrine %s at lab %d" if is_doc else "research %s at lab %d") % [tid, int(lab.id)])
			_brass -= c
			busy.append(tid)
			break


## Target share of each army type: `comp`, blended toward counters of what the enemy has shown.
func _comp_weights() -> Dictionary:
	var c: Dictionary = P.comp
	var w := {}
	var tot := 0.0
	# drones need the Suits lab and drone_wing: a weight this bot can never train is dropped
	var drones_ok := faction == "suits" and (_doctrine == "drone_wing" \
			or _s(_o.get("tech", {}).get("doctrine", null)) == "drone_wing")
	for t in ARMY:
		w[t] = maxf(0.0, float(c.get(t, 0.0))) if (t != "drone" or drones_ok) else 0.0
		tot += float(w[t])
	if tot <= 0.0:
		w["infantry"] = 1.0
		tot = 1.0
	for t in ARMY:
		w[t] = float(w[t]) / tot
	var k := _counter_k()
	var s := _enemy_shares()
	if k <= 0.0 or (float(s["_value"]) < 2.0 * _ecost("infantry") and _e_turrets.is_empty()):
		return w
	var tur := minf(4.0, float(_e_turrets.size())) * 0.25
	var cw := {
		"infantry": 1.5 * s.antiarmor + 1.0 * s.drone + 0.8 * s.siege + 0.3 * s.infantry,
		"antiarmor": 2.0 * s.tank + 0.2 * tur,
		"tank": 1.5 * s.infantry + 0.3 * s.drone,
		"siege": 0.6 * s.infantry + tur,
		"drone": 0.0,
	}
	var ct := 0.0
	for t in ARMY:
		ct += float(cw[t])
	if ct <= 0.0:
		return w
	# counters never bring in a type the plan leaves out entirely, except siege against turrets and
	# antiarmor against tanks
	var sum := 0.0
	for t in ARMY:
		if float(w[t]) > 0.0 or (t == "siege" and tur > 0.0) or (t == "antiarmor" and float(s.tank) > 0.3):
			w[t] = (1.0 - k) * float(w[t]) + k * float(cw[t]) / ct
		sum += float(w[t])
	if sum > 0.0:
		for t in ARMY:
			w[t] = float(w[t]) / sum
	return w


func _produce() -> void:
	var w := _comp_weights()
	var have := {}
	for t in ARMY:
		have[t] = 0.0
	for u in _army_all:
		have[u.type] = float(have[u.type]) + _cost(String(u.type))
	for b in _bld:
		for q in b.get("queue", []):
			var qt: String = q if typeof(q) == TYPE_STRING else String(q.get("unit", ""))
			if ARMY.has(qt):
				have[qt] = float(have[qt]) + _cost(qt)
	var total := 0.0
	for t in ARMY:
		total += float(have[t])
	var avail_train: Variant = _o.get("available", {}).get("train", null)
	var depth := mini(int(P.queue_depth) + (2 if _brass >= 600 and level != "easy" else 0), 5)
	var open: Array = []   # [building, trainable army types]
	for b in _bld:
		var bt := String(b.type)
		if not bool(b.get("done", true)) or not PROD.has(bt) or _queue_len(b) >= depth:
			continue
		if bt == "lab" and faction != "suits":
			continue
		var can: Array = PROD[bt]
		if typeof(avail_train) == TYPE_DICTIONARY:
			can = Array(avail_train.get(str(int(b.id)), []))
		can = can.filter(func(t): return ARMY.has(t) and float(w.get(t, 0.0)) > 0.0 and _t >= int(_no_try.get(t, 0)))
		if not can.is_empty():
			open.append([b, can])
	# Fill the largest value deficit first; if that one is short of brass, save for it (so cheap
	# barracks units cannot starve the factory) and let the others spend only what is left over.
	var saving := false
	while not open.is_empty():
		var bi := -1
		var best := ""
		var bd := -INF
		for i in open.size():
			for t in open[i][1]:
				if _pop + _upop(t) > _cap:
					continue
				var d := float(w[t]) * (total + _cost(t)) - float(have[t])
				if d > bd + 0.001:
					bd = d
					best = t
					bi = i
		if bi < 0:
			break
		var b: Dictionary = open[bi][0]
		open.remove_at(bi)
		var c := _cost(best)
		if _brass - _reserve < c:
			if not saving:
				saving = true
				_reserve += c
			continue
		_add(PR_TRAIN, {"tool": "train", "building": int(b.id), "unit": best, "count": 1})
		_brass -= c
		_pop += _upop(best)
		have[best] = float(have[best]) + c
		total += c


# ---------------------------------------------------------------------------
# Finish
# ---------------------------------------------------------------------------

func _finish(obs: Dictionary, ctx: Dictionary) -> Dictionary:
	_cmds.sort_custom(func(a, b): return a.p < b.p or (a.p == b.p and a.i < b.i))
	var room := _Tools.MAX_COMMANDS - 1
	var raw: Array = []
	var overflow := 0
	var cut_why: Array = []      # reasons of commands cut by the batch cap: the PLAN line must not claim them
	for i in _cmds.size():
		var c: Dictionary = _cmds[i].c
		if i < room:
			raw.append(c)
			continue
		overflow += 1
		if String(_cmds[i].get("w", "")) != "":
			cut_why.append(String(_cmds[i].w))
		if String(c.tool) == "build":
			var tl := Vector2i(int(c.x), int(c.y))
			var bt := String(c.building)
			_pending = _pending.filter(func(p): return not (String(p.type) == bt and p.tl == tl))
	raw.append({"tool": "wait", "ticks": int(P.every)})
	var batch := _Tools.validate_batch(raw, _mw, _mh, _Tools.MAX_COMMANDS, RS)
	var out: Array = batch.commands
	var base_n := 0
	for B in _bases:
		if B.type == "hq" or B.nodes.size() >= 2:
			base_n += 1
	var thinking := "[%s bot t=%d] %sbrass %d, pop %d/%d, workers %d, army %d, bases %d. %s" % [level, _t,
		("preset %s, " % preset) if preset != "" else "", int(obs.get("resources", {}).get("brass", 0)),
		int(obs.get("resources", {}).get("pop", 0)), _cap, _workers.size(), _army_all.size(), base_n, "; ".join(_why)]
	var d := make_decision(out, thinking, 0, {}, {"level": level, "preset": preset, "ruleset": RS,
		"rejected": batch.rejected, "dropped": batch.dropped + overflow})
	d["prompt_meta"] = prompt_meta()
	if not _teacher.is_empty():
		var opts := _teacher.duplicate()
		opts["ruleset"] = RS
		var lm := _LlmPrompt.lite_messages(obs, ctx, faction, _teacher_notes.get_all(), opts)
		d.prompt_meta.merge({"teacher": true, "prompt_style": "rules", "system_prompt": lm.system,
			"user_prompt": lm.user, "system_hash": str(String(lm.system).hash()), "prompt_opts": opts}, true)
		var plan := ""
		if bool(_teacher.get("plan", true)):
			var plan_why: Array = Array(_why)
			for w in cut_why:
				plan_why.erase(w)
			plan = plan_text(plan_why, out)
			d.raw["plan"] = plan
		var noted: Array = out.filter(func(c): return String(c.get("tool", "")) != "wait")
		_teacher_notes.push(_t, _PromptLib.summarize(("PLAN: " + plan) if plan != "" else "", noted))
	decision_made.emit(player, d)
	return d


## v2 reason patterns -> [kind, template], checked before the v1 ones (ScriptedBot._PLAN_RULES).
## Each says only what the student can see in its own observation.
const PLAN_RULES_V2 := [
	["^mast: contest enemy majority \\((\\d+)/(\\d+)\\) at mast (\\d+) \\((\\d+),(\\d+)\\)", "m", "the enemy holds most masts, so the army retakes the mast at ($4,$5)"],
	["^mast: (\\d+) units -> mast (\\d+) at \\((\\d+),(\\d+)\\)", "m", "send $1 units to take the mast at ($3,$4)"],
	["^mast squad falls back", "m", "pull the mast squad back"],
	["^siege: (\\d+) siege shell turret (\\d+) at \\((\\d+),(\\d+)\\), (\\d+) units hold at \\((\\d+),(\\d+)\\)", "m", "siege shells the turret at ($3,$4) from range while $5 units hold at ($6,$7)"],
	["^siege (\\d+) steps back", "m", "pull siege back from enemies too close to hit"],
	["^focus fire: \\d+ units on ", "m", "focus fire on nearby enemy units"],
	["^escort: (\\d+) units guard the expansion at \\((\\d+),(\\d+)\\)", "m", "send $1 units to guard the expansion at ($2,$3)"],
	["^jam (\\w+) (\\d+)", "m", "jam the enemy $1 so it cannot fire"],
	["^sweep \\((\\d+),(\\d+)\\)", "m", "sweep ($1,$2) to see what is there"],
	["^take masts at \\((\\d+),(\\d+)\\)", "m", "take the masts around ($1,$2)"],
	["^guard: (\\d+) infantry", "m", "keep $1 infantry with the workers"],
	["^drone scout -> \\((\\d+),(\\d+)\\)", "m", "fly a drone to ($1,$2) to look"],
	["^scout (\\d+) done", "m", "bring the scout home"],
	["^regroup (\\d+) idle units at staging", "m", "gather idle units at the staging point"],
	["^defend: recall the wave", "m", "bring the army home to defend"],
	["^defend: (\\d+) enemies \\(their army \\d+\\) outmatch the army \\(\\d+\\) -> hold at the hq \\((\\d+),(\\d+)\\)", "m",
		"$1 enemy units outmatch my army, so it waits beside the hq at ($2,$3) where the hq fights too"],
	["^expand: depot at \\((\\d+),(\\d+)\\) (\\w+)", "e", "expand with a depot at ($1,$2)"],
	["^expand: worker (\\d+) looks at the (\\w+) site \\((\\d+),(\\d+)\\)", "e", "send a worker to the expansion site at ($3,$4)"],
	["^build depot for supply at \\((\\d+),(\\d+)\\)", "e", "build a depot at ($1,$2) for population"],
	["^doctrine (\\w+)", "e", "research the $1 doctrine"],
	["^research (\\w+)", "e", "research $1"],
	["^saving for research (\\w+) \\((\\d+)/(\\d+)\\)", "e", "save brass to research $1 ($2 of $3)"],
	["^rebalance (\\d+) workers", "e", "move $1 workers to a base with free brass nodes"],
	["^site \\d+ \\((\\w+)\\) lost its builder \\d+ -> worker \\d+ resumes it", "e", "send a worker to finish the $1"],
	["^adapt: (.+) -> (.+)", "m", "$1, so $2"],
	["^counter-attack: their attack", "m", "their attack broke on my defence, so the army hits back now"],
]

## Order of the military parts of a PLAN line (first match of a substring, else squads): defence and retreat, the main
## army's attack, squads (masts, raids, scouts, abilities), then gathering. At most PLAN_MIL parts are kept.
const PLAN_MIL_RANK := [
	["defend", 0], ["retreat", 0], ["outmatch", 0], ["bring the army home", 0],
	["attack now", 1], ["population is maxed", 1], ["hits back", 1], ["focus fire", 1], ["push ", 1], ["attack-move", 1],
	["regroup the army", 1], ["go after the enemy army", 1], ["hit the enemy mining area", 1], ["take the masts around", 1],
	["siege shells", 1], ["retakes the mast", 1],
	["gather the army at the staging point", 3],
]
const PLAN_MIL := 3


static func _plan_rank(text: String) -> int:
	for r in PLAN_MIL_RANK:
		if text.contains(String(r[0])):
			return int(r[1])
	return 2


## The bot's reasons as a PLAN line (as ScriptedBot.plan_text, with the v2 patterns first). Military parts are ordered
## by PLAN_MIL_RANK (the main army before squads) and at most PLAN_MIL are kept; gathering an empty army says nothing;
## "1 units" reads "1 unit".
static func plan_text(why: Array, cmds: Array) -> String:
	var mil := PackedStringArray()
	var eco := PackedStringArray()
	var rules: Array = PLAN_RULES_V2.duplicate()
	rules.append_array(_V1._PLAN_RULES)
	for w in why:
		var t := String(w)
		for rule in rules:
			var m := RegEx.create_from_string(rule[0]).search(t)
			if m == null:
				continue
			var text := String(rule[2])
			for g in range(m.get_group_count(), 0, -1):
				text = text.replace("$%d" % g, m.get_string(g))
			if rule[1] == "m":
				if not text in mil and not text.begins_with("gather the army at the staging point (0 units"):
					mil.append(text)
			elif not text in eco:
				eco.append(text)
			break
	for c in cmds:
		if String(c.get("tool", "")) == "train" and ARMY.has(String(c.get("unit", ""))):
			eco.append("keep production running")
			break
	var ranked := PackedStringArray()
	for r in 4:
		for text in mil:
			if _plan_rank(text) == r:
				ranked.append(text)
	var parts := PackedStringArray()
	if not ranked.is_empty():
		parts.append(", then ".join(ranked.slice(0, PLAN_MIL)))
	if not eco.is_empty():
		parts.append(", ".join(eco.slice(0, 3)))
	if parts.is_empty():
		return "Nothing needs new orders right now, so I wait for production."
	var out := PackedStringArray()
	for p in parts:
		out.append(p.substr(0, 1).to_upper() + p.substr(1) + ".")
	# "1 units" -> "1 unit" (also "1 enemy units", "1 idle workers", "1 workers")
	var one := RegEx.create_from_string("((?<![\\d.])1 )((?:enemy |idle )?(?:unit|worker))s\\b")
	return one.sub(" ".join(out), "$1$2", true)

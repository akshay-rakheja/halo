class_name Sim
extends RefCounted
## Neon Brass deterministic simulation core (docs/spec.md §1-§5, §9; details in docs/sim.md).
##
## Rules of the road inside this file:
##  * integer math only for state (positions in milli-tiles, 1 tile = 1000);
##  * entities are processed in ascending id order; ids are never reused;
##  * the only randomness is `rng`, advanced only inside step();
##  * no Node / SceneTree dependencies.

const Pathfinder := preload("res://sim/pathfinder.gd")

const TICK_MS := 50
const TICKS_PER_SEC := 20
const MT := 1000

const K_UNIT := 0
const K_BUILDING := 1
const K_RESOURCE := 2
const KIND_NAMES := ["unit", "building", "resource"]

# unit orders
const O_IDLE := 0
const O_MOVE := 1
const O_ATTACK := 2
const O_AMOVE := 3
const O_GATHER := 4
const O_BUILD := 5
const O_ABILITY := 6
const ORDER_NAMES := ["idle", "move", "attack", "attack_move", "gather", "build", "ability"]

# visible state (view/observe "state")
const S_IDLE := 0
const S_MOVING := 1
const S_ATTACKING := 2
const S_GATHERING := 3
const S_BUILDING := 4
const S_CONSTRUCTING := 5
const S_TRAINING := 6
const STATE_NAMES := ["idle", "moving", "attacking", "gathering", "building", "constructing", "training"]

# gather phases
const G_TO_NODE := 0
const G_MINING := 1
const G_TO_DROP := 2

const TYPE_CODES := {"worker": 1, "infantry": 2, "tank": 3, "antiarmor": 4, "siege": 5, "drone": 6,
	"hq": 10, "barracks": 11, "factory": 12, "depot": 13, "turret": 14, "lab": 15, "sensor": 16,
	"brass_node": 20, "mast": 21}
const UNIT_TYPES := ["worker", "infantry", "tank"]
const BUILD_TYPES := ["barracks", "factory"]
const TOOLS := ["move", "attack", "attack_move", "stop", "gather", "build", "train", "cancel", "set_rally", "use_ability", "group", "wait", "note"]
# ruleset v2 (docs/spec-v2.md); v1 keeps the lists above
const UNIT_TYPES_V2 := ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]
const BUILD_TYPES_V2 := ["barracks", "factory", "depot", "turret", "lab", "sensor"]
const TOOLS_V2 := ["move", "attack", "attack_move", "stop", "gather", "build", "train", "cancel", "set_rally", "use_ability", "group", "wait", "note", "research"]
const ARMOR_CODES := {"light": 0, "armoured": 1, "structure": 2}
const MAST_INTERVAL := 10          # mast capture / victory check cadence (ticks)
const EXPANSION_TAKEN_MT := 6000   # observe().available.expansions: a drop-off this close marks a site taken

const DATA_DIR := "res://data/"
const PATH_BUDGET_PER_TICK := 4    # A* searches per player per tick (per player, so id order gives no side an edge)
const NOPATH_WAIT := 20            # v2: ticks a unit waits before searching again after A* found no step


class Ent:
	var id := 0
	var owner := -1
	var kind := 0
	var type := ""
	var tcode := 0
	var faction := ""
	var alive := true
	var killer := -1
	var x := 0
	var y := 0
	var hp := 0
	var max_hp := 0
	var armor := 0
	var vision := 0
	var cost := 0
	var pop := 0
	# --- unit
	var speed := 0
	var radius := 0
	var dmg := 0
	var rng := 0
	var cd_max := 0
	var cd := 0
	var proj_ticks := 0
	var splash := 0
	var splash_pct := 0
	var bld_pct := 100
	var slow_pct := 0
	var slow_ticks := 0
	var slowed_until := 0
	var slowed_pct := 0
	var carry_cap := 0
	var gather_ticks := 0
	var carrying := 0
	var order := 0
	var target := -1
	var ox := 0                # position at the start of the tick: what other entities read this tick
	var oy := 0
	var seq := 0               # per-owner spawn index: mirror twins share it (used for staggering)
	var gx := 0
	var gy := 0
	var ogx := 0          # move / attack_move order goal (gx/gy get overwritten while chasing)
	var ogy := 0
	var rx0 := 0
	var ry0 := 0
	var rx1 := 0
	var ry1 := 0
	var path := PackedInt32Array()
	var path_i := 0
	var need_path := false
	var repath_tick := 0
	var chase_tile := -1
	var gphase := 0
	var gnode := -1
	var mine_t := 0
	var site := -1
	var drop := -1
	var ability := ""
	var ab_range := 0
	var ab_cd := 0
	var ab_ready := 0
	var ab_pcd := 0       # player-wide (shared) cooldown applied when this unit's ability fires
	var fx := 0
	var fy := 1000
	var state := 0
	var last_x := 0
	var last_y := 0
	var stuck := 0
	# --- building
	var tx := 0
	var ty := 0
	var w := 1
	var h := 1
	var done := true
	var bprog := 0
	var btotal := 0
	var queue: Array[String] = []
	var qprog := 0
	var trains: Array = []
	var rally_set := false
	var rally_x := 0
	var rally_y := 0
	var rally_node := -1
	# --- resource
	var amount := 0
	# --- ruleset v2 (unused in v1)
	var acls := 0              # armour class code (ARMOR_CODES)
	var wpn := ""              # weapon id (rules.damage_table row)
	var min_rng := 0           # siege: cannot fire at targets closer than this (edge distance)
	var flying := false        # drone: straight-line flight, no A*, no blocking, no separation
	var waiting := false       # worker queued at an occupied node (node saturation)
	var wait_t := 0            # ticks spent waiting for a mining slot
	var dpath := -1            # drop-off the worker's current return path leads to
	var yld := 100             # resource: yield_pct
	var miners: Array = []     # resource: ids of workers holding a mining slot
	var dropoff := false       # building accepts brass
	var pop_prov := 0          # building: pop provided when finished
	var researches: Array = [] # building: tech ids this faction can research here
	var rtech := ""            # building: tech in research ("" = none)
	var rprog := 0
	var rtotal := 0
	var doctrine := ""         # lab: doctrine researched or in research here (visible to the enemy)
	var jammed_until := 0      # building cannot fire while tick < jammed_until
	var jam_ticks := 0
	var ab_cost := 0           # ability brass cost (sweep)
	var ab_req := ""           # tech that unlocks the ability ("" = always)
	var sweep_r := 0
	var sweep_t := 0
	var stealth := 0           # sensor: enemies see it only from within this centre distance
	var det := 0               # sensor: bit p set = currently detected by player p (fog cadence)
	var nopath_until := 0      # unit: no new A* search before this tick (the last one found no step)


class Mast:
	var id := 0
	var tx := 0
	var ty := 0
	var x := 0
	var y := 0
	var owner := -1
	var capturer := -1
	var progress := 0          # capture progress in ticks, 0..rules.mast.capture_ticks
	var contested := false


class Player:
	var idx := 0
	var faction := ""
	var brass := 0
	var visible := PackedByteArray()
	var explored := PackedByteArray()
	var known := {}            # enemy building id -> [type, tx, ty, w, h, last_seen_tick, x, y]
	var groups := {}           # slot -> Array[int]
	var last_decision := {"cost_ticks": 0, "cost_ms": 0, "thinking_tokens": 0}
	var notes: Array = []      # [tick, String] human-readable recent happenings for observe()
	var last_alert := -100000
	var spawned := 0         # entities created for this player (Ent.seq source)
	var ability_ready := 0   # player-wide ability cooldown (e.g. hijack is shared by all Cutouts)
	var start_x := 0
	var start_y := 0
	var hq_alive := 0
	# stats
	var resources_gathered := 0
	var units_built := 0
	var units_lost := 0
	var kills := 0
	var buildings_built := 0
	var buildings_lost := 0
	var value_destroyed := 0
	var value_lost := 0
	var brass_spent := 0
	# ruleset v2
	var tech_done: Array = []  # tech ids in completion order
	var tech_mask := 0         # bit i = tech_ids[i] done
	var fx := {}               # type -> {effect key -> summed value} over done techs
	var reveals: Array = []    # active sweeps: [x, y, radius_mt, until_tick]
	var mast_income := 0
	var mast_hold := 0         # ticks holding a mast majority


class Proj:
	var impact := 0
	var owner := 0
	var src := 0
	var target := -1
	var x := 0
	var y := 0
	var dmg := 0
	var splash := 0
	var splash_pct := 0
	var bld_pct := 100
	var slow_pct := 0
	var slow_ticks := 0
	var utype := ""
	var wpn := ""


# ---------------------------------------------------------------- state
var tick: int = 0
var rng := RandomNumberGenerator.new()
var config: Dictionary = {}
var seed_value := 0
var max_ticks := 72000
var map_name := ""
var W := 64
var H := 64
var block := PackedByteArray()   # 0 open, 1 terrain, 2 building, 3 resource
var deco := PackedByteArray()
var ents := {}                    # id -> Ent (alive + pending removal)
var _order: Array = []            # Ent, ascending id
var next_id := 1
var players: Array = []           # Player
var _queue: Array = []            # pending [apply_tick, seq, player, cmd]
var _seq := 0
var _log: Array = []
var _events: Array = []
var _projs: Array = []
var _dead: Array = []
var _winner := -1
var pf: Pathfinder
var _budget := PackedInt32Array([0, 0])
var rules := {}
var udata := {}
var bdata := {}
var _cells: Array = []
var _cw := 1
var _ch := 1
var _circles := {}
var _all_visible := PackedByteArray()
var _map_data := {}
# ruleset v2 (docs/spec-v2.md). Every v2 behaviour is gated on `v2` or on v2-only data fields.
var ruleset := "v1"
var v2 := false
var tdata := {}                   # tech.json
var tech_ids: Array = []          # tech ids in file order (bit index of Player.tech_mask)
var unit_types: Array = UNIT_TYPES
var build_types: Array = BUILD_TYPES
var tools: Array = TOOLS
var dmg_table := {}               # weapon -> [light%, armoured%, structure%]
var army_types: Array = []        # every unit type except worker ("army" effect target)
var node_miners := 0              # 0 = unlimited sharing (v1)
var masts: Array = []             # Mast, ascending id; NOT in ents/_order
var _mast_ids := {}               # mast id -> Mast
var sites: Array = []             # map sites [{x, y, kind}]
var _win_reason := ""
var _omni_p := -1                 # observe_full: the player whose observation ignores fog
var obs_group_over := 30          # observe(): above this many own units, own.units become per-type groups (v2: pop_max)

static var _json_cache := {}


# ================================================================ API

func _init(cfg: Dictionary = {}) -> void:
	config = cfg
	var rs = cfg.get("ruleset", "v1")
	if rs is String and rs == "v2":
		ruleset = "v2"
		v2 = true
	elif rs != null and not (rs is String and (rs == "v1" or rs == "")):
		push_warning("Sim: unknown ruleset '%s', using v1" % str(rs))
	if v2:
		_init_v2_data(cfg)
	else:
		rules = _load_json(DATA_DIR + "rules.json")
		if cfg.get("rules") is Dictionary:
			# per-match overrides (tests / experiments), e.g. {"damage_jitter_pct": 0}
			rules = rules.duplicate()
			rules.merge(cfg["rules"], true)
		udata = _load_json(DATA_DIR + "units.json")
		bdata = _load_json(DATA_DIR + "buildings.json")
	seed_value = int(cfg.get("seed", 0))
	rng.seed = seed_value
	max_ticks = int(cfg.get("max_ticks", rules.get("max_ticks", 72000)))
	var m = cfg.get("map", "res://data/maps/district_one.json")
	if v2:
		m = _v2_map_choice(cfg)
	if m is Dictionary:
		_map_data = m
	else:
		var path := String(m)
		if not path.begins_with("res://") and not path.begins_with("user://") and not path.begins_with("/"):
			path = DATA_DIR + "maps/" + path + ("" if path.ends_with(".json") else ".json")
		_map_data = _load_json(path)
	_load_map(_map_data)
	var pcfg: Array = cfg.get("players", [])
	var default_f := ["hackers", "suits"]
	for i in 2:
		var p := Player.new()
		p.idx = i
		p.faction = default_f[i]
		if i < pcfg.size() and pcfg[i] is Dictionary and pcfg[i].has("faction"):
			p.faction = String(pcfg[i]["faction"])
		if p.faction != "hackers" and p.faction != "suits":
			push_warning("Sim: unknown faction '%s', using %s" % [p.faction, default_f[i]])
			p.faction = default_f[i]
		p.brass = int(rules.get("start_brass", 500))
		p.visible.resize(W * H)
		p.visible.fill(0)
		p.explored.resize(W * H)
		p.explored.fill(0)
		players.append(p)
	_setup_start()
	_update_fog()


## Advance exactly one tick: apply commands due now, then simulate.
func step() -> void:
	if _winner != -1:
		return
	var t := tick
	# Start-of-tick snapshot. Every read of ANOTHER entity's position during the update loop uses
	# (ox, oy), so an entity processed earlier in id order (mostly player 0's) cannot be seen at its
	# already-moved position by one processed later (sequential-update bias).
	for e: Ent in _order:
		e.ox = e.x
		e.oy = e.y
	_apply_due(t)
	_build_cells()
	_budget[0] = PATH_BUDGET_PER_TICK
	_budget[1] = PATH_BUDGET_PER_TICK
	var n := _order.size()
	for i in n:
		var e: Ent = _order[i]
		if not e.alive:
			continue
		if e.kind == K_UNIT:
			_update_unit(e)
		elif e.kind == K_BUILDING:
			_update_building(e)
	if not _projs.is_empty():
		_update_projectiles()
	if not _dead.is_empty():
		_cleanup()
	if (t & 1) == 0:
		_separate()
	for e: Ent in _order:
		e.ox = e.x
		e.oy = e.y
	if t % int(rules.get("fog_interval", 5)) == 0:
		_update_fog()
	if _winner == -1 and t % 100 == 99:
		_check_elimination()
	if v2 and _winner == -1 and not masts.is_empty():
		_update_masts(t)
	if _winner == -1 and t + 1 >= max_ticks:
		_decide_by_hp()
		_win_reason = "tick_cap"
	if t % 100 == 0:
		_prune_events()
	tick = t + 1


## Validate + queue a command. apply_tick -1 = next step. Returns {"ok":bool, "error":String?}.
func submit(player: int, cmd: Dictionary, apply_tick: int = -1) -> Dictionary:
	if player != 0 and player != 1:
		return _err("bad_args", "player must be 0 or 1")
	var tool = cmd.get("tool", cmd.get("name", ""))
	if not (tool is String) or not tools.has(tool):
		return _err("bad_tool", "unknown tool '%s'" % str(tool))
	if tool == "wait" or tool == "note":
		return {"ok": true}
	var norm = _normalize(String(tool), cmd)
	if norm is String:
		return _err("bad_args", norm)
	var r := _check(player, norm, false)
	if not r["ok"]:
		return r
	if tool == "group":
		return _do_group(player, norm)
	var at := tick if apply_tick < 0 else maxi(apply_tick, tick)
	_seq += 1
	_queue.append([at, _seq, player, norm])
	if r.has("skipped"):
		return {"ok": true, "apply_tick": at, "skipped": r["skipped"]}
	return {"ok": true, "apply_tick": at}


func observe(player: int) -> Dictionary:
	return _observe(player)


## The same observation as observe(p) with fog ignored: every enemy visible, every node and site
## listed, known_enemy_buildings = all enemy buildings now (spec-v2 §10 "omniscient" controllers;
## never for training data). Placement suggestions still use the player's real explored map.
func observe_full(player: int) -> Dictionary:
	_omni_p = player
	var o := _observe(player)
	_omni_p = -1
	return o


## Why the match ended: "hq" | "elimination" | "mast" | "tick_cap", or "" while running.
func win_reason() -> String:
	return _win_reason


func view(player: int) -> Dictionary:
	return _view(player)


## Events with e.tick >= since (event tick = index of the step that produced it; after that
## step sim.tick == e.tick + 1, so a renderer can do: evs = events_since(seen); seen = sim.tick).
func events_since(since: int) -> Array:
	var i := _events.size()
	while i > 0 and int(_events[i - 1]["tick"]) >= since:
		i -= 1
	return _events.slice(i)


func winner() -> int:
	return _winner


func state_hash() -> int:
	var hsh := 2166136261
	hsh = _mix(hsh, tick)
	hsh = _mix(hsh, next_id)
	hsh = _mix(hsh, rng.state)
	hsh = _mix(hsh, rng.state >> 32)
	for e: Ent in _order:
		if not e.alive:
			continue
		hsh = _mix(hsh, e.id)
		hsh = _mix(hsh, e.owner)
		hsh = _mix(hsh, e.tcode)
		hsh = _mix(hsh, e.x)
		hsh = _mix(hsh, e.y)
		hsh = _mix(hsh, e.hp)
		if e.kind == K_UNIT:
			hsh = _mix(hsh, e.order)
			hsh = _mix(hsh, e.target)
			hsh = _mix(hsh, e.carrying)
			hsh = _mix(hsh, e.cd)
			hsh = _mix(hsh, e.gphase)
			hsh = _mix(hsh, e.path_i)
			hsh = _mix(hsh, e.ab_ready)
		elif e.kind == K_BUILDING:
			hsh = _mix(hsh, e.bprog)
			hsh = _mix(hsh, e.qprog)
			hsh = _mix(hsh, e.queue.size())
		else:
			hsh = _mix(hsh, e.amount)
		if v2:
			hsh = _hash_ent_v2(hsh, e)
	for p: Player in players:
		hsh = _mix(hsh, p.brass)
		hsh = _mix(hsh, p.resources_gathered)
		hsh = _mix(hsh, p.kills)
		hsh = _mix(hsh, p.known.size())
		hsh = _mix(hsh, p.ability_ready)
		if v2:
			hsh = _mix(hsh, p.tech_mask)
			hsh = _mix(hsh, p.mast_income)
			hsh = _mix(hsh, p.mast_hold)
			hsh = _mix(hsh, p.reveals.size())
			for rv in p.reveals:
				for k in 4:
					hsh = _mix(hsh, int(rv[k]))
	hsh = _mix(hsh, _projs.size())
	for pr: Proj in _projs:
		hsh = _mix(hsh, pr.impact)
		hsh = _mix(hsh, pr.target)
		hsh = _mix(hsh, pr.dmg)
	hsh = _mix(hsh, _queue.size())
	if v2:
		hsh = _mix(hsh, masts.size())
		for m: Mast in masts:
			hsh = _mix(hsh, m.id)
			hsh = _mix(hsh, m.owner)
			hsh = _mix(hsh, m.capturer)
			hsh = _mix(hsh, m.progress)
			hsh = _mix(hsh, 1 if m.contested else 0)
	return hsh


## v2 per-entity state: saturation (waiting, slots), research slot, doctrine, jam, stealth
## detection, building ability cooldown, current tech-derived stats and the slow timer.
func _hash_ent_v2(hsh: int, e: Ent) -> int:
	if e.kind == K_UNIT:
		hsh = _mix(hsh, e.wait_t)
		hsh = _mix(hsh, 1 if e.waiting else 0)
		hsh = _mix(hsh, e.dpath)
		hsh = _mix(hsh, e.gnode)
		hsh = _mix(hsh, e.slowed_until)
		hsh = _mix(hsh, e.max_hp)
		hsh = _mix(hsh, e.dmg)
		hsh = _mix(hsh, e.speed)
		hsh = _mix(hsh, e.nopath_until)
	elif e.kind == K_BUILDING:
		hsh = _mix(hsh, tech_ids.find(e.rtech) + 1)
		hsh = _mix(hsh, e.rprog)
		hsh = _mix(hsh, tech_ids.find(e.doctrine) + 1)
		hsh = _mix(hsh, e.jammed_until)
		hsh = _mix(hsh, e.ab_ready)
		hsh = _mix(hsh, e.det)
		hsh = _mix(hsh, e.max_hp)
	else:
		hsh = _mix(hsh, e.miners.size())
		for id in e.miners:
			hsh = _mix(hsh, int(id))
	return hsh


## Commands actually applied, in order: [{tick, player, cmd}]. Treat as read-only.
func action_log() -> Array:
	return _log


## Per-player stats, keyed by player index (0, 1).
func stats() -> Dictionary:
	var out := {}
	for p: Player in players:
		out[p.idx] = {
			"faction": p.faction,
			"brass": p.brass,
			"resources_gathered": p.resources_gathered,
			"units_built": p.units_built,
			"units_lost": p.units_lost,
			"kills": p.kills,
			"buildings_built": p.buildings_built,
			"buildings_lost": p.buildings_lost,
			"value_destroyed": p.value_destroyed,
			"value_lost": p.value_lost,
			"brass_spent": p.brass_spent,
			"hq_hp": _hq_hp(p.idx),
			"hq_max_hp": _hq_max_hp(p.idx),
			"pop": _pop_used(p.idx),
		}
		if v2:
			out[p.idx]["mast_income"] = p.mast_income
			out[p.idx]["techs"] = p.tech_done.duplicate()
	return out


# ---------------------------------------------------------------- extras (not in spec §2)

## Runner hook: the decision-cost summary shown in observe()["last_decision"].
func set_last_decision(player: int, d: Dictionary) -> void:
	players[player].last_decision = d


## Rebuild a match from a config + action log and return the final hash (replays / tests).
static func replay_hash(cfg: Dictionary, actions: Array, ticks: int) -> int:
	var s := Sim.new(cfg)
	s.run_actions(actions, ticks)
	return s.state_hash()


## Step until `ticks` (or a winner), submitting each logged action right before its tick.
func run_actions(actions: Array, ticks: int) -> void:
	var ai := 0
	while tick < ticks and _winner == -1:
		while ai < actions.size() and int(actions[ai]["tick"]) <= tick:
			var a: Dictionary = actions[ai]
			submit(int(a["player"]), a["cmd"], tick)
			ai += 1
		step()


func faction_of(player: int) -> String:
	return players[player].faction


func map_size() -> Vector2i:
	return Vector2i(W, H)


func is_blocked(tx: int, ty: int) -> bool:
	if tx < 0 or ty < 0 or tx >= W or ty >= H:
		return true
	return block[ty * W + tx] != 0


func terrain_tiles() -> Array:
	return _map_data.get("tiles", [])


func display_name(faction: String, type: String) -> String:
	if udata.has(type):
		return String(udata[type].get(faction, {}).get("name", type))
	if bdata.has(type):
		return String(bdata[type].get(faction, {}).get("name", type))
	if v2 and tdata.has(type):
		return String(tdata[type].get("name", type))
	if type == "mast":
		return "Neon Mast"
	return type


## TEST ONLY: spawn an entity outside the command path (breaks replay equivalence).
func debug_spawn(owner: int, type: String, tile_x: float, tile_y: float) -> int:
	if bdata.has(type):
		var b := _spawn_building(owner, type, int(tile_x), int(tile_y), true)
		_update_fog()
		return b.id
	var px := int(tile_x * MT)
	var py := int(tile_y * MT)
	if is_blocked(px / MT, py / MT):
		var np := _nearest_open(px / MT, py / MT)
		px = np.x * MT + MT / 2
		py = np.y * MT + MT / 2
	var u := _spawn_unit(owner, type, px, py)
	_update_fog()
	return u.id


## TEST ONLY.
func debug_set_brass(player: int, v: int) -> void:
	players[player].brass = v


## TEST ONLY: direct entity access.
func debug_ent(id: int) -> Ent:
	return ents.get(id)


# ================================================================ setup

static func _load_json(path: String) -> Dictionary:
	if _json_cache.has(path):
		return _json_cache[path]
	var txt := FileAccess.get_file_as_string(path)
	if txt == "":
		push_error("Sim: cannot read %s" % path)
		return {}
	var d = JSON.parse_string(txt)
	if not (d is Dictionary):
		push_error("Sim: bad json %s" % path)
		return {}
	_json_cache[path] = d
	return d


## Ruleset v2 data: res://data/v2/{rules,units,buildings,tech}.json plus derived lookup tables.
## Per-match `rules` overrides merge one level deep, so {"mast": {"victory_ticks": 0}} keeps the
## other mast keys.
func _init_v2_data(cfg: Dictionary) -> void:
	var dd := DATA_DIR + "v2/"
	rules = _load_json(dd + "rules.json")
	if cfg.get("rules") is Dictionary:
		rules = rules.duplicate()
		var ov: Dictionary = cfg["rules"]
		for k in ov:
			if rules.get(k) is Dictionary and ov[k] is Dictionary:
				var sub: Dictionary = rules[k].duplicate()
				sub.merge(ov[k], true)
				rules[k] = sub
			else:
				rules[k] = ov[k]
	udata = _load_json(dd + "units.json")
	bdata = _load_json(dd + "buildings.json")
	tdata = _load_json(dd + "tech.json")
	unit_types = UNIT_TYPES_V2
	build_types = BUILD_TYPES_V2
	tools = TOOLS_V2
	tech_ids = []
	for k in tdata:
		if not String(k).begins_with("_"):
			tech_ids.append(String(k))
	army_types = []
	for k in udata:
		if not String(k).begins_with("_") and k != "worker":
			army_types.append(String(k))
	dmg_table = {}
	var dt = rules.get("damage_table", {})
	if dt is Dictionary:
		for wk in dt:
			if String(wk).begins_with("_") or not (dt[wk] is Dictionary):
				continue
			var row: Dictionary = dt[wk]
			dmg_table[String(wk)] = [int(row.get("light", 100)), int(row.get("armoured", 100)), int(row.get("structure", 100))]
	node_miners = int(rules.get("node_miners", 0))
	# per-unit own.units up to the population ceiling: every unit a player can have fits (#50)
	obs_group_over = maxi(30, int(rules.get("pop_max", 60)))


## v2 map: no `map` -> rules.default_map; "pool" -> rules.map_pool[seed % len(pool)].
func _v2_map_choice(cfg: Dictionary) -> Variant:
	var m = cfg.get("map", null)
	if m == null or (m is String and m == ""):
		m = String(rules.get("default_map", "district_two"))
	if m is String and m == "pool":
		var pool = rules.get("map_pool", [])
		if pool is Array and not pool.is_empty():
			m = String(pool[posmod(seed_value, pool.size())])
		else:
			m = String(rules.get("default_map", "district_two"))
	return m


func _load_map(m: Dictionary) -> void:
	map_name = String(m.get("name", "map"))
	W = int(m.get("width", 64))
	H = int(m.get("height", 64))
	block.resize(W * H)
	block.fill(0)
	deco.resize(W * H)
	deco.fill(0)
	var rows: Array = m.get("tiles", [])
	for y in mini(H, rows.size()):
		var row := String(rows[y])
		for x in mini(W, row.length()):
			var c := row[x]
			if c == "#":
				block[y * W + x] = 1
			elif c == "~":
				deco[y * W + x] = 1
	pf = Pathfinder.new()
	pf.setup(W, H)
	_cw = (W + 7) / 8
	_ch = (H + 7) / 8
	_cells.clear()
	for i in _cw * _ch:
		_cells.append([])
	_all_visible.resize(W * H)
	_all_visible.fill(1)


func _setup_start() -> void:
	var starts: Array = _map_data.get("starts", [{"x": 8, "y": 8}, {"x": W - 8, "y": H - 8}])
	var hw := int(bdata["hq"]["w"])
	var hh := int(bdata["hq"]["h"])
	var hqs := []
	for i in 2:
		var s: Dictionary = starts[i]
		var p: Player = players[i]
		p.start_x = int(s["x"])
		p.start_y = int(s["y"])
		var b := _spawn_building(i, "hq", p.start_x - hw / 2, p.start_y - hh / 2, true)
		hqs.append(b)
	var nw := int(rules.get("start_workers", 4))
	for i in 2:
		var b: Ent = hqs[i]
		var cx := W * MT / 2
		var cy := H * MT / 2
		for k in nw:
			var pt := _spawn_point(b, cx, cy, k)
			_spawn_unit(i, "worker", pt.x, pt.y)
	for r in _map_data.get("resources", []):
		var e := Ent.new()
		e.id = next_id
		next_id += 1
		e.kind = K_RESOURCE
		e.type = String(r.get("type", "brass_node"))
		e.tcode = TYPE_CODES.get(e.type, 20)
		e.owner = -1
		e.tx = int(r["x"])
		e.ty = int(r["y"])
		e.w = 1
		e.h = 1
		e.x = e.tx * MT + MT / 2
		e.y = e.ty * MT + MT / 2
		e.amount = int(r.get("amount", 3000))
		e.hp = e.amount
		e.max_hp = e.amount
		e.yld = int(r.get("yield_pct", 100))
		block[e.ty * W + e.tx] = 3
		_add_ent(e)
	if v2:
		_setup_masts_and_sites()


## v2: masts are neutral map objects kept outside ents/_order (unit code never sees them). Their
## ids come from next_id after the resources; each blocks its 1x1 tile with block code 4.
func _setup_masts_and_sites() -> void:
	for mv in _map_data.get("masts", []):
		if not (mv is Dictionary):
			continue
		var m := Mast.new()
		m.id = next_id
		next_id += 1
		m.tx = clampi(int(mv.get("x", 0)), 0, W - 1)
		m.ty = clampi(int(mv.get("y", 0)), 0, H - 1)
		m.x = m.tx * MT + MT / 2
		m.y = m.ty * MT + MT / 2
		block[m.ty * W + m.tx] = 4
		masts.append(m)
		_mast_ids[m.id] = m
	sites = []
	for sv in _map_data.get("sites", []):
		if sv is Dictionary:
			sites.append({"x": int(sv.get("x", 0)), "y": int(sv.get("y", 0)), "kind": String(sv.get("kind", ""))})


func _add_ent(e: Ent) -> void:
	e.ox = e.x
	e.oy = e.y
	if e.owner >= 0:
		e.seq = players[e.owner].spawned
		players[e.owner].spawned += 1
	ents[e.id] = e
	_order.append(e)


func _stats_for(owner: int, type: String) -> Dictionary:
	var f: String = players[owner].faction if owner >= 0 else "hackers"
	if udata.has(type):
		return udata[type][f]
	return bdata[type][f]


func _spawn_unit(owner: int, type: String, x: int, y: int, faction: String = "") -> Ent:
	var f := faction if faction != "" else String(players[owner].faction)
	var st: Dictionary = udata[type][f]
	var u := Ent.new()
	u.id = next_id
	next_id += 1
	u.owner = owner
	u.kind = K_UNIT
	u.type = type
	u.tcode = TYPE_CODES[type]
	u.faction = f
	u.x = x
	u.y = y
	u.hp = int(st["hp"])
	u.max_hp = u.hp
	u.armor = int(st.get("armor", 0))
	u.vision = int(st.get("vision", 6000))
	u.cost = int(st.get("cost", 0))
	u.pop = int(st.get("pop", 1))
	u.speed = int(st.get("speed", 100))
	u.radius = int(st.get("radius", 300))
	u.dmg = int(st.get("dmg", 0))
	u.rng = int(st.get("range", 0))
	u.cd_max = int(st.get("cooldown", 0))
	u.proj_ticks = int(st.get("projectile_ticks", 0))
	u.splash = int(st.get("splash", 0))
	u.splash_pct = int(st.get("splash_pct", 0))
	u.bld_pct = int(st.get("building_pct", 100))
	u.slow_pct = int(st.get("slow_pct", 0))
	u.slow_ticks = int(st.get("slow_ticks", 0))
	u.carry_cap = int(st.get("carry", 0))
	u.gather_ticks = int(st.get("gather_ticks", 40))
	u.ability = String(st.get("ability", ""))
	u.ab_range = int(st.get("ability_range", 0))
	u.ab_cd = int(st.get("ability_cooldown", 0))
	u.ab_pcd = int(st.get("ability_player_cooldown", 0))
	u.last_x = x
	u.last_y = y
	# face toward map centre initially
	u.fx = W * MT / 2 - x
	u.fy = H * MT / 2 - y
	if v2:
		u.acls = int(ARMOR_CODES.get(String(udata[type].get("armor_class", "light")), 0))
		u.wpn = String(st.get("weapon", ""))
		u.min_rng = int(st.get("min_range", 0))
		u.flying = bool(st.get("flying", false))
		u.jam_ticks = int(st.get("jam_ticks", 0))
		u.ab_cost = int(st.get("ability_cost", 0))
		u.ab_req = String(st.get("ability_requires_tech", ""))
		if owner >= 0 and not players[owner].fx.is_empty():
			_recompute(u, false)
			u.hp = u.max_hp
	_add_ent(u)
	return u


func _spawn_building(owner: int, type: String, tx: int, ty: int, complete: bool) -> Ent:
	var f: String = players[owner].faction
	var st: Dictionary = bdata[type][f]
	var b := Ent.new()
	b.id = next_id
	next_id += 1
	b.owner = owner
	b.kind = K_BUILDING
	b.type = type
	b.tcode = TYPE_CODES[type]
	b.faction = f
	b.tx = tx
	b.ty = ty
	b.w = int(bdata[type]["w"])
	b.h = int(bdata[type]["h"])
	b.x = tx * MT + b.w * MT / 2
	b.y = ty * MT + b.h * MT / 2
	b.max_hp = int(st["hp"])
	b.armor = int(st.get("armor", 0))
	b.vision = int(st.get("vision", 6000))
	b.cost = int(st.get("cost", 0))
	b.btotal = maxi(1, int(st.get("build_ticks", 1)))
	b.trains = bdata[type].get("trains", [])
	b.dmg = int(st.get("dmg", 0))
	b.rng = int(st.get("range", 0))
	b.cd_max = int(st.get("cooldown", 0))
	b.proj_ticks = int(st.get("projectile_ticks", 0))
	b.done = complete
	if complete:
		b.hp = b.max_hp
		b.bprog = b.btotal
	else:
		b.hp = maxi(1, b.max_hp / 10)
		b.bprog = 0
	if v2:
		_init_building_v2(b, st)
	for yy in range(ty, ty + b.h):
		for xx in range(tx, tx + b.w):
			block[yy * W + xx] = 2
	if type == "hq":
		players[owner].hq_alive += 1
	_add_ent(b)
	_evict_units(b)
	if v2 and complete and b.dropoff:
		_invalidate_drops(owner)
	return b


## v2 building fields: per-faction `trains` override, research list, drop-off / pop, ability,
## stealth, weapon and armour class; then done-tech effects (Fortress turret hp/range).
func _init_building_v2(b: Ent, st: Dictionary) -> void:
	var bt: Dictionary = bdata[b.type]
	b.acls = int(ARMOR_CODES.get(String(bt.get("armor_class", "structure")), 2))
	b.wpn = String(st.get("weapon", ""))
	b.trains = st.get("trains", bt.get("trains", []))
	b.researches = st.get("researches", [])
	b.dropoff = bool(bt.get("dropoff", false))
	b.pop_prov = int(bt.get("pop_provided", 0))
	b.stealth = int(bt.get("stealth_radius", 0))
	b.ability = String(st.get("ability", ""))
	b.ab_cd = int(st.get("ability_cooldown", 0))
	b.ab_cost = int(st.get("ability_cost", 0))
	b.ab_req = String(st.get("ability_requires_tech", ""))
	b.ab_range = int(st.get("ability_range", 0))
	b.sweep_r = int(st.get("sweep_radius", 0))
	b.sweep_t = int(st.get("sweep_ticks", 0))
	if b.owner >= 0 and not players[b.owner].fx.is_empty():
		_recompute(b, false)
		b.hp = b.max_hp if b.done else maxi(1, b.max_hp / 10)


## Pick an open tile on the ring around building b, closest to (px,py); k spreads multiple spawns.
func _spawn_point(b: Ent, px: int, py: int, k: int = 0) -> Vector2i:
	var cands: Array = []
	for yy in range(b.ty - 1, b.ty + b.h + 1):
		for xx in range(b.tx - 1, b.tx + b.w + 1):
			if xx >= b.tx and xx < b.tx + b.w and yy >= b.ty and yy < b.ty + b.h:
				continue
			if is_blocked(xx, yy):
				continue
			var cx := xx * MT + MT / 2
			var cy := yy * MT + MT / 2
			var d := (cx - px) * (cx - px) + (cy - py) * (cy - py)
			cands.append([d, _midx(b.owner, yy * W + xx)])
	if cands.is_empty():
		return Vector2i(b.x, b.y + b.h * MT / 2 + MT / 2)
	cands.sort()
	var pick: Array = cands[k % cands.size()]
	var idx: int = _midx(b.owner, pick[1])
	return Vector2i((idx % W) * MT + MT / 2, (idx / W) * MT + MT / 2)


## Move units out of a freshly blocked footprint to the nearest open tile.
func _evict_units(b: Ent) -> void:
	for e: Ent in _order:
		if not e.alive or e.kind != K_UNIT or e.flying:
			continue
		var t := _tile_of_p(e.x, e.y, e.owner)
		if block[t] == 0:
			continue
		var np := _nearest_open(t % W, t / W, -1, -1, e.owner)
		if np.x >= 0:
			e.x = np.x * MT + MT / 2
			e.y = np.y * MT + MT / 2
			e.ox = e.x
			e.oy = e.y
			if e.order != O_IDLE:
				e.need_path = true


## Nearest open tile to (tx,ty) (tile coords; measured from that tile's centre).
func _nearest_open(tx: int, ty: int, rx: int = -1, ry: int = -1, owner: int = 0) -> Vector2i:
	return _nearest_open_pt(tx * MT + MT / 2, ty * MT + MT / 2, rx, ry, owner)


## Player-relative tile index for tie-breaking: player 1 sees the map rotated 180 degrees, so on a
## point-symmetric map both players resolve every tie the same way (no built-in side advantage).
func _midx(owner: int, idx: int) -> int:
	return W * H - 1 - idx if owner == 1 else idx


## Nearest open tile to the exact point (px,py) in milli-tiles, by continuous distance from the
## point; ties go to the tile closest to the reference point (rx,ry) (e.g. the approaching group).
## Using the exact point (not its floored tile) keeps the choice mirror-symmetric for both players.
func _nearest_open_pt(px: int, py: int, rx: int = -1, ry: int = -1, owner: int = 0) -> Vector2i:
	if rx < 0:
		rx = px
		ry = py
	var tx := clampi(px / MT, 0, W - 1)
	var ty := clampi(py / MT, 0, H - 1)
	var best := Vector2i(-1, -1)
	var bd := 1 << 62
	var bi := 1 << 30
	var found_r := -1
	for r in range(0, 14):
		if found_r >= 0 and r > found_r + 1:
			break
		for yy in range(ty - r, ty + r + 1):
			for xx in range(tx - r, tx + r + 1):
				if absi(xx - tx) != r and absi(yy - ty) != r:
					continue
				if is_blocked(xx, yy):
					continue
				var cx := xx * MT + MT / 2
				var cy := yy * MT + MT / 2
				var d := ((cx - px) * (cx - px) + (cy - py) * (cy - py)) / 1000 * 100000000 + ((cx - rx) * (cx - rx) + (cy - ry) * (cy - ry)) / 1000
				var mi := _midx(owner, yy * W + xx)
				if d < bd or (d == bd and mi < bi):
					bd = d
					bi = mi
					best = Vector2i(xx, yy)
					if found_r < 0:
						found_r = r
	return best


# ================================================================ math helpers

static func isqrt(n: int) -> int:
	if n <= 0:
		return 0
	# float sqrt is only a seed; the integer correction below makes the result exactly floor(sqrt(n)).
	var r := int(sqrt(float(n)))
	while r * r > n:
		r -= 1
	while (r + 1) * (r + 1) <= n:
		r += 1
	return r


static func _mix(hsh: int, v: int) -> int:
	return ((hsh ^ (v & 0xFFFFFFFF)) * 16777619) & 0xFFFFFFFF


## Player-relative tile of a point: identical to _tile_of except exactly on a tile edge, where
## player 1 takes the lower tile (the mirror image of player 0's floor). Used wherever a point is
## mapped to a tile on a player's behalf, so both sides resolve edge cases identically.
func _tile_of_p(x: int, y: int, owner: int) -> int:
	var tx := clampi(x / MT, 0, W - 1)
	var ty := clampi(y / MT, 0, H - 1)
	if owner == 1:
		if x % MT == 0 and tx > 0:
			tx -= 1
		if y % MT == 0 and ty > 0:
			ty -= 1
	return ty * W + tx


func _tile_of(x: int, y: int) -> int:
	var tx := clampi(x / MT, 0, W - 1)
	var ty := clampi(y / MT, 0, H - 1)
	return ty * W + tx


## Distance from unit u's centre to entity e (edge distance for buildings/resources, minus radius for units).
func _dist_to(u: Ent, e: Ent) -> int:
	if e.kind == K_UNIT:
		var dx := e.ox - u.x
		var dy := e.oy - u.y
		return maxi(0, isqrt(dx * dx + dy * dy) - e.radius)
	var x0 := e.tx * MT
	var y0 := e.ty * MT
	var cx := clampi(u.x, x0, x0 + e.w * MT)
	var cy := clampi(u.y, y0, y0 + e.h * MT)
	var ddx := cx - u.x
	var ddy := cy - u.y
	return isqrt(ddx * ddx + ddy * ddy)


static func _f1(v: int) -> float:
	# milli-tiles -> tiles rounded to 0.1, ties to even. Round-half-up would turn x.x5 into x.x+0.1 for
	# both players, i.e. opposite directions on a 180-degree mirrored map; half-to-even is symmetric
	# (v -> W*1000 - v) because every map width in tenths of a tile is even.
	var s := 1 if v >= 0 else -1
	var a := absi(v)
	var q := a / 100
	var r := a % 100
	if r > 50 or (r == 50 and (q & 1) == 1):
		q += 1
	return float(s * q) / 10.0


func _err(code: String, detail: String = "") -> Dictionary:
	if detail == "":
		return {"ok": false, "error": code}
	return {"ok": false, "error": code, "detail": detail}


func _event(type: String, x: int, y: int, extra: Dictionary = {}) -> void:
	var ev := {"tick": tick, "type": type, "x": float(x) / MT, "y": float(y) / MT}
	ev.merge(extra)
	_events.append(ev)


func _note(p: int, text: String) -> void:
	if p < 0:
		return
	var pl: Player = players[p]
	pl.notes.append([tick, text])
	if pl.notes.size() > 40:
		pl.notes = pl.notes.slice(pl.notes.size() - 30)


func _prune_events() -> void:
	var keep := int(rules.get("event_keep_ticks", 600))
	var cut := tick - keep
	var i := 0
	while i < _events.size() and int(_events[i]["tick"]) < cut:
		i += 1
	if i > 0:
		_events = _events.slice(i)


# ================================================================ commands

func _num(v) -> Variant:
	if v is int or v is float:
		return float(v)
	if v is String and (v.is_valid_float() or v.is_valid_int()):
		return float(v)
	return null


func _idv(v) -> int:
	if v is int:
		return v
	if v is float and v == floor(v):
		return int(v)
	if v is String and v.is_valid_int():
		return int(v)
	return -1


func _ids(v) -> Variant:
	if not (v is Array):
		var one := _idv(v)
		return [one] if one >= 0 else null
	var out: Array = []
	for item in v:
		var i := _idv(item)
		if i < 0:
			return null
		if not out.has(i):
			out.append(i)
	if out.is_empty():
		return null
	out.sort()
	return out


## Normalise a raw command into the canonical (logged) form. Returns Dictionary or an error String.
func _normalize(tool: String, c: Dictionary) -> Variant:
	var n := {"tool": tool}
	match tool:
		"move", "attack_move", "attack", "stop", "gather":
			var u = _ids(c.get("units", c.get("unit", null)))
			if u == null:
				return "units must be a non-empty list of ids"
			n["units"] = u
			if tool == "move" or tool == "attack_move":
				var x = _num(c.get("x"))
				var y = _num(c.get("y"))
				if x == null or y == null:
					return "x and y (tile coords) required"
				if x < 0 or y < 0 or x >= W or y >= H:
					return "x,y outside map 0..%d" % (W - 1)
				n["x"] = float(roundi(x * MT)) / MT
				n["y"] = float(roundi(y * MT)) / MT
			elif tool == "attack":
				var t := _idv(c.get("target"))
				if t < 0:
					return "target id required"
				n["target"] = t
			elif tool == "gather":
				var nd := _idv(c.get("node", c.get("target")))
				if nd < 0:
					return "node id required"
				n["node"] = nd
		"build":
			var uu = c.get("unit", null)
			if uu == null and c.get("units") is Array and not c["units"].is_empty():
				uu = c["units"][0]
			var ui := _idv(uu)
			if ui < 0:
				return "unit (worker id) required"
			n["unit"] = ui
			var b = c.get("building", "")
			if not (b is String) or not build_types.has(b):
				return "building must be one of %s" % [build_types]
			n["building"] = b
			var x = _num(c.get("x"))
			var y = _num(c.get("y"))
			if x == null or y == null:
				return "x and y (top-left tile ints) required"
			n["x"] = int(floor(x))
			n["y"] = int(floor(y))
		"train":
			var bi := _idv(c.get("building"))
			if bi < 0:
				return "building id required"
			n["building"] = bi
			var ut = c.get("unit", "")
			if not (ut is String) or not unit_types.has(ut):
				return "unit must be one of %s" % [unit_types]
			n["unit"] = ut
			var cnt = _num(c.get("count", 1))
			if cnt == null or cnt < 1 or cnt > 5:
				return "count must be 1..5"
			n["count"] = int(cnt)
		"cancel":
			var bi := _idv(c.get("building"))
			if bi < 0:
				return "building id required"
			n["building"] = bi
			var ix = _num(c.get("index", 0))
			if ix == null or ix < 0:
				return "index must be >= 0"
			n["index"] = int(ix)
		"set_rally":
			var bi := _idv(c.get("building"))
			if bi < 0:
				return "building id required"
			n["building"] = bi
			if c.get("node") != null:
				var nd := _idv(c.get("node"))
				if nd < 0:
					return "bad node id"
				n["node"] = nd
			else:
				var x = _num(c.get("x"))
				var y = _num(c.get("y"))
				if x == null or y == null:
					return "x,y or node required"
				if x < 0 or y < 0 or x >= W or y >= H:
					return "x,y outside map"
				n["x"] = float(roundi(x * MT)) / MT
				n["y"] = float(roundi(y * MT)) / MT
		"use_ability":
			var ui := _idv(c.get("unit", c.get("units", [null])[0] if c.get("units") is Array and not c["units"].is_empty() else null))
			if ui < 0:
				return "unit id required"
			n["unit"] = ui
			var ab = c.get("ability", "")
			if not (ab is String) or ab == "":
				return "ability name required"
			n["ability"] = ab
			if c.get("target") != null:
				var t := _idv(c.get("target"))
				if t < 0:
					return "bad target id"
				n["target"] = t
			var x = _num(c.get("x"))
			var y = _num(c.get("y"))
			if x != null and y != null:
				n["x"] = float(roundi(x * MT)) / MT
				n["y"] = float(roundi(y * MT)) / MT
		"group":
			var op = c.get("op", "")
			if op != "set" and op != "recall":
				return "op must be set|recall"
			n["op"] = op
			var sl = _num(c.get("slot"))
			if sl == null or sl < 0 or sl > 9:
				return "slot must be 0..9"
			n["slot"] = int(sl)
			if op == "set":
				var u = _ids(c.get("units", null))
				if u == null:
					return "units required for set"
				n["units"] = u
		"research":
			var bi := _idv(c.get("building"))
			if bi < 0:
				return "building id required (your lab)"
			n["building"] = bi
			var tc = c.get("tech", "")
			if not (tc is String) or not tech_ids.has(tc):
				return "tech must be one of %s" % [tech_ids]
			n["tech"] = tc
	return n


func _ent_err(id: int) -> String:
	if ents.has(id) and ents[id].alive:
		return ""
	if _mast_ids.has(id):
		return "bad_args"    # a mast id is live but not an entity any command can act on
	if id > 0 and id < next_id:
		return "dead"
	return "no_such_entity"


## Validates a unit list. Dead or unknown ids are skipped (a controller's ids go stale between
## observing and the command being applied); the command fails with that error only when no
## listed unit is left. Live ids that are not own units still reject the whole command.
## ok result: {"ok": true, "units": live ids in order, "skipped": skipped ids}.
func _check_units(p: int, ids: Array) -> Dictionary:
	var live: Array = []
	var skipped: Array = []
	var first_err := ""
	var first_id := -1
	for id in ids:
		var e := _ent_err(id)
		if e == "bad_args":
			return _err("bad_args", "%d is a mast, not a unit" % id)
		if e != "":
			if first_err == "":
				first_err = e
				first_id = id
			skipped.append(id)
			continue
		var u: Ent = ents[id]
		if u.kind != K_UNIT:
			return _err("bad_args", "%d is not a unit" % id)
		if u.owner != p:
			return _err("not_owner", "unit %d" % id)
		live.append(id)
	if live.is_empty():
		if first_err == "":
			return _err("bad_args", "no units listed")
		return _err(first_err, "unit %d" % first_id)
	return {"ok": true, "units": live, "skipped": skipped}


## Public result for a command checked with _check_units: drops the internal unit list and
## reports skipped ids only when there were some.
func _units_ok(r: Dictionary) -> Dictionary:
	var sk: Array = r.get("skipped", [])
	if sk.is_empty():
		return {"ok": true}
	return {"ok": true, "skipped": sk}


func _check_own_building(p: int, id: int) -> Dictionary:
	var e := _ent_err(id)
	if e != "":
		return _err(e, "building %d" % id)
	var b: Ent = ents[id]
	if b.kind != K_BUILDING:
		return _err("bad_args", "%d is not a building" % id)
	if b.owner != p:
		return _err("not_owner", "building %d" % id)
	return {"ok": true}


func _has_done(p: int, type: String) -> bool:
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.type == type and e.done:
			return true
	return false


func _pop_used(p: int) -> int:
	var n := 0
	for e: Ent in _order:
		if not e.alive or e.owner != p:
			continue
		if e.kind == K_UNIT:
			n += e.pop
		elif e.kind == K_BUILDING:
			for q in e.queue:
				n += int(udata[q][e.faction]["pop"])
	return n


func pop_cap(_p: int) -> int:
	if v2:
		return _pop_cap_v2(_p)
	return int(rules.get("pop_cap", 40))


## v2: pop cap = min(rules.pop_max, sum of pop_provided over finished own buildings).
func _pop_cap_v2(p: int) -> int:
	var n := 0
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.done:
			n += e.pop_prov
	return mini(int(rules.get("pop_max", 60)), n)


## Placement error code ("" = ok) for building `type` with top-left (tx,ty) for player p.
func placement_error(p: int, type: String, tx: int, ty: int) -> String:
	if not bdata.has(type):
		return "bad_args"
	if v2 and not bdata[type].has(players[p].faction):
		return "bad_args"
	var bw := int(bdata[type]["w"])
	var bh := int(bdata[type]["h"])
	if tx < 0 or ty < 0 or tx + bw > W or ty + bh > H:
		return "bad_placement"
	var ex: PackedByteArray = players[p].explored
	for yy in range(ty, ty + bh):
		for xx in range(tx, tx + bw):
			var k := yy * W + xx
			if block[k] != 0 or ex[k] == 0:
				return "bad_placement"
	if v2 and not _anchored(p, type, tx, ty):
		return "bad_placement"
	return ""


## v2 anchor rule (turret): the footprint centre must be within bdata[type].anchor_radius (centre
## to centre) of a finished own building whose type is in anchor_types. True when type has no rule.
func _anchored(p: int, type: String, tx: int, ty: int) -> bool:
	var bd: Dictionary = bdata[type]
	var ar := int(bd.get("anchor_radius", 0))
	if ar <= 0:
		return true
	var at: Array = bd.get("anchor_types", ["hq"])
	var cx := tx * MT + int(bd["w"]) * MT / 2
	var cy := ty * MT + int(bd["h"]) * MT / 2
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.done and at.has(e.type):
			var dx := e.x - cx
			var dy := e.y - cy
			if dx * dx + dy * dy <= ar * ar:
				return true
	return false


## Shared validation (+ execution when ex == true). Never mutates state when ex == false.
func _check(p: int, c: Dictionary, ex: bool) -> Dictionary:
	var tool: String = c["tool"]
	var pl: Player = players[p]
	match tool:
		"move", "attack_move", "stop":
			var r := _check_units(p, c["units"])
			if not r["ok"]:
				return r
			var us: Array = r["units"]
			if ex:
				if tool == "stop":
					for id in us:
						_set_idle(ents[id])
				else:
					_group_move(us, roundi(float(c["x"]) * MT), roundi(float(c["y"]) * MT), O_MOVE if tool == "move" else O_AMOVE)
			return _units_ok(r)
		"attack":
			var r := _check_units(p, c["units"])
			if not r["ok"]:
				return r
			var tid: int = c["target"]
			if _mast_ids.has(tid):
				return _err("bad_args", "mast %d cannot be attacked: keep army units within %d tiles of it to capture it" % [tid, _mast_rule("capture_radius", 3000) / MT])
			var e := _ent_err(tid)
			if e != "":
				return _err(e, "target %d" % tid)
			var t: Ent = ents[tid]
			if t.kind == K_RESOURCE or t.owner == p:
				return _err("bad_args", "target must be an enemy unit or building")
			if not _vis(p, t):
				return _err("not_visible", "target %d" % tid)
			var us: Array = r["units"]
			var armed := false
			for id in us:
				if ents[id].dmg > 0:
					armed = true
			if not armed:
				return _err("bad_args", "no unit in the list can attack")
			if ex:
				for id in us:
					var u: Ent = ents[id]
					if u.dmg > 0:
						_clear_orders(u)
						u.order = O_ATTACK
						u.target = tid
						u.chase_tile = -1
			return _units_ok(r)
		"gather":
			var r := _check_units(p, c["units"])
			if not r["ok"]:
				return r
			var us: Array = r["units"]
			for id in us:
				if ents[id].carry_cap <= 0:
					return _err("bad_args", "unit %d cannot gather" % id)
			var nid: int = c["node"]
			var e := _ent_err(nid)
			if e != "":
				return _err(e, "node %d" % nid)
			var nd: Ent = ents[nid]
			if nd.kind != K_RESOURCE:
				return _err("bad_args", "%d is not a resource node" % nid)
			if pl.explored[nd.ty * W + nd.tx] == 0:
				return _err("not_visible", "node %d" % nid)
			if ex:
				for id in us:
					_start_gather(ents[id], nid)
			return _units_ok(r)
		"build":
			if v2:
				return _check_build_v2(p, c, ex)
			var uid: int = c["unit"]
			var r := _check_units(p, [uid])
			if not r["ok"]:
				return r
			r = {"ok": true}
			var u: Ent = ents[uid]
			if u.type != "worker":
				return _err("bad_args", "only workers build")
			var bt: String = c["building"]
			var req := String(bdata[bt].get("requires", ""))
			if req != "" and not _has_done(p, req):
				return _err("requires_building", "%s requires a finished %s" % [bt, req])
			var cost := int(bdata[bt][pl.faction]["cost"])
			var pend := {} if ex else _pending(p)
			var avail: int = pl.brass - int(pend.get("cost", 0))
			if avail < cost:
				return _err("cant_afford", "%s costs %d, have %d" % [bt, cost, avail])
			var pe := placement_error(p, bt, c["x"], c["y"])
			if pe == "":
				var bw := int(bdata[bt]["w"])
				var bh := int(bdata[bt]["h"])
				for rc in pend.get("rects", []):
					if c["x"] < rc[0] + rc[2] and rc[0] < c["x"] + bw and c["y"] < rc[1] + rc[3] and rc[1] < c["y"] + bh:
						pe = "bad_placement"
			if pe != "":
				return _err(pe, "footprint %dx%d at (%d,%d) is blocked, unexplored or off-map" % [bdata[bt]["w"], bdata[bt]["h"], c["x"], c["y"]])
			if ex:
				pl.brass -= cost
				pl.brass_spent += cost
				var b := _spawn_building(p, bt, c["x"], c["y"], false)
				_clear_orders(u)
				u.order = O_BUILD
				u.site = b.id
				_set_dest(u, b.x, b.y, b.tx - 1, b.ty - 1, b.tx + b.w, b.ty + b.h)
				_event("build_start", b.x, b.y, {"to": b.id, "from": u.id, "unit_type": bt, "owner": p})
			return r
		"train":
			if v2:
				return _check_train_v2(p, c, ex)
			var r := _check_own_building(p, c["building"])
			if not r["ok"]:
				return r
			var b: Ent = ents[c["building"]]
			var ut: String = c["unit"]
			if not b.done:
				return _err("requires_building", "building %d is still under construction" % b.id)
			if not b.trains.has(ut):
				return _err("bad_args", "%s cannot train %s (trains %s)" % [b.type, ut, b.trains])
			var cnt: int = c["count"]
			# at submit time, commands already queued for later ticks count as reservations
			var pend := {} if ex else _pending(p)
			var qn: int = b.queue.size() + int(pend.get("q", {}).get(b.id, 0))
			if qn + cnt > int(rules.get("max_queue", 5)):
				return _err("queue_full", "queue %d/%d" % [qn, int(rules.get("max_queue", 5))])
			var st: Dictionary = udata[ut][b.faction]
			var cost := int(st["cost"]) * cnt
			var avail: int = pl.brass - int(pend.get("cost", 0))
			if avail < cost:
				return _err("cant_afford", "%d x %s costs %d, have %d" % [cnt, ut, cost, avail])
			var popn: int = _pop_used(p) + int(pend.get("pop", 0))
			if popn + int(st["pop"]) * cnt > pop_cap(p):
				return _err("pop_cap", "pop %d/%d" % [popn, pop_cap(p)])
			if ex:
				pl.brass -= cost
				pl.brass_spent += cost
				for i in cnt:
					b.queue.append(ut)
			return r
		"cancel":
			var r := _check_own_building(p, c["building"])
			if not r["ok"]:
				return r
			var b: Ent = ents[c["building"]]
			var ix: int = c["index"]
			if v2 and b.rtech != "" and ix == 0:
				if ex:
					_cancel_research(b)
				return r
			if ix >= b.queue.size():
				return _err("bad_args", "queue has %d entries" % b.queue.size())
			if ex:
				var ut: String = b.queue[ix]
				var refund := int(udata[ut][b.faction]["cost"])
				pl.brass += refund
				pl.brass_spent -= refund
				b.queue.remove_at(ix)
				if ix == 0:
					b.qprog = 0
			return r
		"set_rally":
			var r := _check_own_building(p, c["building"])
			if not r["ok"]:
				return r
			var b: Ent = ents[c["building"]]
			if c.has("node"):
				var nid: int = c["node"]
				var e := _ent_err(nid)
				if e != "":
					return _err(e, "node %d" % nid)
				var nd: Ent = ents[nid]
				if nd.kind != K_RESOURCE:
					return _err("bad_args", "%d is not a resource node" % nid)
				if ex:
					b.rally_set = true
					b.rally_node = nid
					b.rally_x = nd.x
					b.rally_y = nd.y
			elif ex:
				b.rally_set = true
				b.rally_node = -1
				b.rally_x = roundi(float(c["x"]) * MT)
				b.rally_y = roundi(float(c["y"]) * MT)
			return r
		"use_ability":
			if v2:
				return _check_ability_v2(p, c, ex)
			var uid: int = c["unit"]
			var r := _check_units(p, [uid])
			if not r["ok"]:
				return r
			r = {"ok": true}
			var u: Ent = ents[uid]
			if u.ability == "" or u.ability != String(c["ability"]):
				return _err("no_ability", "%s %s has no ability '%s'" % [u.faction, u.type, c["ability"]])
			var ready_at := maxi(u.ab_ready, pl.ability_ready)
			if tick < ready_at:
				return _err("on_cooldown", "ready in %d ticks" % (ready_at - tick))
			if not c.has("target"):
				return _err("bad_args", "hijack needs target (enemy worker id)")
			var tid: int = c["target"]
			var e := _ent_err(tid)
			if e != "":
				return _err(e, "target %d" % tid)
			var t: Ent = ents[tid]
			if t.kind != K_UNIT or t.type != "worker" or t.owner == p:
				return _err("bad_args", "hijack target must be an enemy worker")
			if not _vis(p, t):
				return _err("not_visible", "target %d" % tid)
			if ex:
				_clear_orders(u)
				u.order = O_ABILITY
				u.target = tid
				u.chase_tile = -1
			return r
		"group":
			if c["op"] == "set":
				var r := _check_units(p, c["units"])
				return r if not r["ok"] else _units_ok(r)
			return {"ok": true}
		"research":
			if v2:
				return _check_research(p, c, ex)
	return _err("bad_tool")


## Reservations of this player's queued-but-not-yet-applied commands (submit-time validation only).
func _pending(p: int) -> Dictionary:
	var cost := 0
	var pop := 0
	var q := {}
	var rects: Array = []
	var fac: String = players[p].faction
	var bcount := {}      # v2: pending builds per building type (max_count)
	var techs := {}       # v2: techs with a pending research command
	var rbusy := {}       # v2: buildings with a pending research command
	var doctrine := ""    # v2: doctrine with a pending research command
	var sweeps := {}      # v2: buildings with a pending sweep
	var resumes := {}     # v2: site id -> worker of a pending resume (free, no footprint)
	for it in _queue:
		if it[2] != p:
			continue
		var c: Dictionary = it[3]
		if c["tool"] == "train":
			var st: Dictionary = udata[c["unit"]][fac]
			cost += int(st["cost"]) * int(c["count"])
			pop += int(st["pop"]) * int(c["count"])
			q[c["building"]] = int(q.get(c["building"], 0)) + int(c["count"])
		elif v2 and c["tool"] == "build" and _resumable(p, c) != null:
			var rb := _resumable(p, c)
			if not resumes.has(rb.id):
				resumes[rb.id] = int(c["unit"])
		elif c["tool"] == "build":
			cost += int(bdata[c["building"]][fac]["cost"])
			rects.append([c["x"], c["y"], int(bdata[c["building"]]["w"]), int(bdata[c["building"]]["h"])])
			bcount[c["building"]] = int(bcount.get(c["building"], 0)) + 1
		elif c["tool"] == "research":
			var td: Dictionary = tdata[c["tech"]]
			cost += int(td.get("cost", 0))
			techs[c["tech"]] = true
			rbusy[c["building"]] = true
			if bool(td.get("doctrine", false)):
				doctrine = c["tech"]
		elif v2 and c["tool"] == "use_ability" and String(c["ability"]) == "sweep":
			var cb: Ent = ents.get(c["unit"])
			if cb != null and cb.alive:
				cost += cb.ab_cost
			sweeps[c["unit"]] = true
	return {"cost": cost, "pop": pop, "q": q, "rects": rects, "bcount": bcount, "techs": techs, "rbusy": rbusy,
		"doctrine": doctrine, "sweeps": sweeps, "resumes": resumes}


# ---------------------------------------------------------------- v2 commands

func _tech_done(p: int, tech: String) -> bool:
	return players[p].tech_done.has(tech)


## An entity's ability exists only once its ability_requires_tech is done (v1: always).
func _has_ability(e: Ent) -> bool:
	return e.ability != "" and (e.ab_req == "" or _tech_done(e.owner, e.ab_req))


func _count_own(p: int, type: String) -> int:
	var n := 0
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.type == type:
			n += 1
	return n


func _factions_of(d: Dictionary) -> String:
	var fs: Array = []
	for f in ["hackers", "suits"]:
		if d.has(f):
			fs.append(f)
	return "/".join(fs)


func _check_build_v2(p: int, c: Dictionary, ex: bool) -> Dictionary:
	var pl: Player = players[p]
	var uid: int = c["unit"]
	var r := _check_units(p, [uid])
	if not r["ok"]:
		return r
	r = {"ok": true}
	var u: Ent = ents[uid]
	if u.type != "worker":
		return _err("bad_args", "only workers build (unit %d is a %s)" % [uid, u.type])
	var bt: String = c["building"]
	var bd: Dictionary = bdata[bt]
	if not bd.has(pl.faction):
		return _err("bad_args", "%s cannot build a %s (%s only)" % [pl.faction, bt, _factions_of(bd)])
	var site := _resumable(p, c)
	if site != null:
		return _resume_site(p, u, site, ex)
	var req := String(bd.get("requires", ""))
	if req != "" and not _has_done(p, req):
		return _err("requires_building", "%s requires a finished %s: build a %s first" % [bt, req, req])
	var pend := {} if ex else _pending(p)
	var mc := int(bd.get("max_count", 0))
	if mc > 0:
		var n := _count_own(p, bt) + int(pend.get("bcount", {}).get(bt, 0))
		if n >= mc:
			return _err("limit_reached", "%s limit reached: %d/%d alive, under construction or queued" % [bt, n, mc])
	var cost := int(bd[pl.faction]["cost"])
	var avail: int = pl.brass - int(pend.get("cost", 0))
	if avail < cost:
		return _err("cant_afford", "%s costs %d, have %d" % [bt, cost, avail])
	var pe := placement_error(p, bt, c["x"], c["y"])
	var overlap := false
	if pe == "":
		var bw := int(bd["w"])
		var bh := int(bd["h"])
		for rc in pend.get("rects", []):
			if c["x"] < rc[0] + rc[2] and rc[0] < c["x"] + bw and c["y"] < rc[1] + rc[3] and rc[1] < c["y"] + bh:
				pe = "bad_placement"
				overlap = true
	if pe != "":
		return _err(pe, _placement_detail(p, bt, c["x"], c["y"], overlap))
	if ex:
		pl.brass -= cost
		pl.brass_spent += cost
		var b := _spawn_building(p, bt, c["x"], c["y"], false)
		_clear_orders(u)
		u.order = O_BUILD
		u.site = b.id
		_set_dest(u, b.x, b.y, b.tx - 1, b.ty - 1, b.tx + b.w, b.ty + b.h)
		_event("build_start", b.x, b.y, {"to": b.id, "from": u.id, "unit_type": bt, "owner": p})
	return r


## v2 site resume: the own unfinished building of command c's type whose top-left is c's x,y, or null.
func _resumable(p: int, c: Dictionary) -> Ent:
	var b := _building_at(int(c["x"]), int(c["y"]))
	if b != null and b.owner == p and not b.done and b.type == String(c["building"]):
		return b
	return null


## The alive building whose top-left tile is (tx, ty), or null.
func _building_at(tx: int, ty: int) -> Ent:
	for e: Ent in _order:
		if e.alive and e.kind == K_BUILDING and e.tx == tx and e.ty == ty:
			return e
	return null


## Id of the own worker building site b (order build on b), or -1. One builder per site.
func _site_builder(b: Ent) -> int:
	for e: Ent in _order:
		if e.alive and e.kind == K_UNIT and e.owner == b.owner and e.order == O_BUILD and e.site == b.id:
			return e.id
	return -1


## v2: `build` of the same type at the same top-left as an own unfinished site sends the worker to
## finish it. No cost, no placement, requirement or limit check (the site already passed them when
## placed). One builder per site: rejected while another worker builds it or is ordered to.
func _resume_site(p: int, u: Ent, b: Ent, ex: bool) -> Dictionary:
	var bu := _site_builder(b)
	if bu == -1 and not ex:
		bu = int(_pending(p)["resumes"].get(b.id, -1))
	if bu != -1 and bu != u.id:
		return _err("bad_placement", "your %s site %d at (%d,%d) already has a builder (worker %d); one builder per site" % [b.type, b.id, b.tx, b.ty, bu])
	if ex:
		_clear_orders(u)
		u.order = O_BUILD
		u.site = b.id
		_set_dest(u, b.x, b.y, b.tx - 1, b.ty - 1, b.tx + b.w, b.ty + b.h)
		_event("build_start", b.x, b.y, {"to": b.id, "from": u.id, "unit_type": b.type, "owner": p, "resume": true})
		_note(p, "worker %d resumes %s %d (%d%% built)" % [u.id, b.type, b.id, b.bprog * 100 / b.btotal])
	return {"ok": true}


func _placement_detail(p: int, bt: String, tx: int, ty: int, overlap: bool) -> String:
	var bd: Dictionary = bdata[bt]
	var bw := int(bd["w"])
	var bh := int(bd["h"])
	if overlap:
		return "footprint %dx%d at (%d,%d) overlaps another build you already queued" % [bw, bh, tx, ty]
	var occ := _building_at(tx, ty)
	if occ != null and occ.owner == p:
		if occ.done:
			return "your %s %d already stands at (%d,%d) (finished)" % [occ.type, occ.id, tx, ty]
		return "your unfinished %s %d is at (%d,%d): build %s there to resume it" % [occ.type, occ.id, tx, ty, occ.type]
	if occ != null and _vis(p, occ):
		return "an enemy %s stands at (%d,%d)" % [occ.type, tx, ty]
	var foot_ok := tx >= 0 and ty >= 0 and tx + bw <= W and ty + bh <= H
	if foot_ok:
		var ex: PackedByteArray = players[p].explored
		for yy in range(ty, ty + bh):
			for xx in range(tx, tx + bw):
				if block[yy * W + xx] != 0 or ex[yy * W + xx] == 0:
					foot_ok = false
	var spots := "available.build_spots[\"%dx%d\"]" % [bw, bh]
	if not foot_ok:
		return "footprint %dx%d at (%d,%d) is blocked, unexplored or off-map: try a spot from %s" % [bw, bh, tx, ty, spots]
	var at: Array = bd.get("anchor_types", ["hq"])
	return "%s must be within %d tiles of your %s (centre to centre): try a spot from %s" % [bt, int(bd.get("anchor_radius", 0)) / MT, " or a ".join(at), spots]


func _check_train_v2(p: int, c: Dictionary, ex: bool) -> Dictionary:
	var pl: Player = players[p]
	var r := _check_own_building(p, c["building"])
	if not r["ok"]:
		return r
	var b: Ent = ents[c["building"]]
	var ut: String = c["unit"]
	if not b.done:
		return _err("requires_building", "%s %d is still under construction" % [b.type, b.id])
	if not b.trains.has(ut):
		return _err("bad_args", "%s cannot train %s (trains %s)" % [b.type, ut, b.trains])
	var st: Dictionary = udata[ut][b.faction]
	var rt := String(st.get("requires_tech", ""))
	if rt != "" and not _tech_done(p, rt):
		return _err("requires_tech", "%s needs %s: research %s at your lab first" % [ut, rt, rt])
	var cnt: int = c["count"]
	var pend := {} if ex else _pending(p)
	var qn: int = b.queue.size() + int(pend.get("q", {}).get(b.id, 0))
	var mq := int(rules.get("max_queue", 5))
	if qn + cnt > mq:
		return _err("queue_full", "queue %d/%d: wait for it to drain or use another building" % [qn, mq])
	var cost := int(st["cost"]) * cnt
	var avail: int = pl.brass - int(pend.get("cost", 0))
	if avail < cost:
		return _err("cant_afford", "%d x %s costs %d, have %d" % [cnt, ut, cost, avail])
	var popn: int = _pop_used(p) + int(pend.get("pop", 0))
	var need := int(st["pop"]) * cnt
	var cap := pop_cap(p)
	if popn + need > cap:
		return _err("pop_cap", _pop_detail(popn, cap, ut, need))
	if ex:
		pl.brass -= cost
		pl.brass_spent += cost
		for i in cnt:
			b.queue.append(ut)
	return r


## "pop 15/15: finish a depot (+10, max 60)" (spec-v2 §8).
func _pop_detail(popn: int, cap: int, ut: String, need: int) -> String:
	var pmax := int(rules.get("pop_max", 60))
	var s := "pop %d/%d" % [popn, cap]
	if popn < cap:
		s += " (%s needs %d)" % [ut, need]
	if cap < pmax:
		var dp := int(bdata.get("depot", {}).get("pop_provided", 10))
		return s + ": finish a depot (+%d, max %d)" % [dp, pmax]
	return s + ": at the population max %d; spend units before training more" % pmax


func _check_research(p: int, c: Dictionary, ex: bool) -> Dictionary:
	var pl: Player = players[p]
	var r := _check_own_building(p, c["building"])
	if not r["ok"]:
		return r
	var b: Ent = ents[c["building"]]
	var tech: String = c["tech"]
	var pend := {} if ex else _pending(p)
	var e := _research_error(p, b, tech, pend, true)
	if not e.is_empty():
		return e
	if ex:
		var td: Dictionary = tdata[tech]
		var cost := int(td.get("cost", 0))
		pl.brass -= cost
		pl.brass_spent += cost
		b.rtech = tech
		b.rprog = 0
		b.rtotal = maxi(1, int(td.get("ticks", 1)))
		if bool(td.get("doctrine", false)):
			b.doctrine = tech
		_note(p, "research %s started at %s %d (%d ticks)" % [tech, b.type, b.id, b.rtotal])
	return r


## {} when building b can start `tech` for player p now; else the rejection. check_cost = false is
## used by observe().available.research (techs startable now, ignoring brass).
func _research_error(p: int, b: Ent, tech: String, pend: Dictionary, check_cost: bool) -> Dictionary:
	var pl: Player = players[p]
	var td: Dictionary = tdata[tech]
	if not b.done:
		return _err("requires_building", "%s %d is still under construction" % [b.type, b.id])
	var tf := String(td.get("faction", ""))
	if tf != "" and tf != pl.faction:
		return _err("bad_args", "%s is a %s-only tech; your lab researches %s" % [tech, tf, b.researches if not b.researches.is_empty() else _faction_techs(pl.faction)])
	if not b.researches.has(tech):
		if b.researches.is_empty():
			return _err("bad_args", "%s %d cannot research: use your lab" % [b.type, b.id])
		return _err("bad_args", "%s %d cannot research %s (researches %s)" % [b.type, b.id, tech, b.researches])
	if pl.tech_done.has(tech):
		return _err("bad_args", "%s is already researched" % tech)
	var at := _researching_at(p, tech)
	if at != -1:
		return _err("bad_args", "%s is already being researched at building %d" % [tech, at])
	if pend.get("techs", {}).has(tech):
		return _err("bad_args", "%s is already queued for research" % tech)
	if b.rtech != "":
		return _err("queue_full", "%s %d is busy researching %s (%d ticks left): wait, or cancel it (cancel index 0)" % [b.type, b.id, b.rtech, b.rtotal - b.rprog])
	if pend.get("rbusy", {}).has(b.id):
		return _err("queue_full", "%s %d already has a research queued" % [b.type, b.id])
	if bool(td.get("doctrine", false)):
		var d := _doctrine_of(p)
		if d == "":
			d = String(pend.get("doctrine", ""))
		if d != "":
			var how := ""
			var dat := _researching_at(p, d)
			if dat != -1:
				how = " (in research at building %d; cancel it to choose another)" % dat
			return _err("limit_reached", "doctrine already chosen: %s%s" % [d, how])
	var req := String(td.get("requires", ""))
	if req != "" and not _has_done(p, req):
		return _err("requires_building", "%s requires a finished %s" % [tech, req])
	if check_cost:
		var cost := int(td.get("cost", 0))
		var avail: int = pl.brass - int(pend.get("cost", 0))
		if avail < cost:
			return _err("cant_afford", "%s costs %d, have %d" % [tech, cost, avail])
	return {}


func _faction_techs(f: String) -> Array:
	var out: Array = []
	for t in tech_ids:
		var tf := String(tdata[t].get("faction", ""))
		if tf == "" or tf == f:
			out.append(t)
	return out


## Building id researching `tech` for player p, or -1.
func _researching_at(p: int, tech: String) -> int:
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.rtech == tech:
			return e.id
	return -1


## The player's doctrine: the one done, else the one in research on a living building, else "".
func _doctrine_of(p: int) -> String:
	for t in players[p].tech_done:
		if bool(tdata[t].get("doctrine", false)):
			return t
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.rtech != "" and bool(tdata[e.rtech].get("doctrine", false)):
			return e.rtech
	return ""


func _cancel_research(b: Ent) -> void:
	var tech := b.rtech
	var cost := int(tdata[tech].get("cost", 0))
	var pl: Player = players[b.owner]
	pl.brass += cost
	pl.brass_spent -= cost
	if b.doctrine == tech:
		b.doctrine = ""
	b.rtech = ""
	b.rprog = 0
	b.rtotal = 0
	_note(b.owner, "research %s cancelled at %s %d (refunded %d)" % [tech, b.type, b.id, cost])


func _check_ability_v2(p: int, c: Dictionary, ex: bool) -> Dictionary:
	var pl: Player = players[p]
	var uid: int = c["unit"]
	var ee := _ent_err(uid)
	if ee == "bad_args":
		return _err("bad_args", "%d is a mast, not a unit or building" % uid)
	if ee != "":
		return _err(ee, "unit %d" % uid)
	var u: Ent = ents[uid]
	if u.kind == K_RESOURCE:
		return _err("bad_args", "%d is not a unit or building" % uid)
	if u.owner != p:
		return _err("not_owner", "unit %d" % uid)
	var ab := String(c["ability"])
	if u.ability != ab or not _has_ability(u):
		if u.ability == ab:
			return _err("no_ability", "%s %s gets '%s' only after %s is researched at your lab" % [u.faction, u.type, ab, u.ab_req])
		var has := (" (it has '%s')" % u.ability) if _has_ability(u) else ""
		return _err("no_ability", "%s %s has no ability '%s'%s" % [u.faction, u.type, ab, has])
	if u.kind == K_BUILDING and not u.done:
		return _err("requires_building", "%s %d is still under construction" % [u.type, u.id])
	var ready_at := u.ab_ready
	if u.ab_pcd > 0:
		ready_at = maxi(ready_at, pl.ability_ready)
	if tick < ready_at:
		return _err("on_cooldown", "ready in %d ticks" % (ready_at - tick))
	var pend := {} if ex else _pending(p)
	if ab == "sweep":
		if pend.get("sweeps", {}).has(uid):
			return _err("on_cooldown", "a sweep from building %d is already queued" % uid)
		if not c.has("x") or not c.has("y"):
			return _err("bad_args", "sweep needs x,y (tile coords of the circle centre)")
		var sx := roundi(float(c["x"]) * MT)
		var sy := roundi(float(c["y"]) * MT)
		if sx < 0 or sy < 0 or sx >= W * MT or sy >= H * MT:
			return _err("bad_args", "x,y outside map 0..%d" % (W - 1))
		var avail: int = pl.brass - int(pend.get("cost", 0))
		if avail < u.ab_cost:
			return _err("cant_afford", "sweep costs %d, have %d" % [u.ab_cost, avail])
		if ex:
			_do_sweep(u, sx, sy)
		return {"ok": true}
	if u.kind != K_UNIT:
		return _err("no_ability", "%s %s has no targeted ability" % [u.faction, u.type])
	if not c.has("target"):
		return _err("bad_args", "hijack needs target (enemy worker id)" if ab == "hijack" else "%s needs target (enemy building id)" % ab)
	var tid: int = c["target"]
	if _mast_ids.has(tid):
		return _err("bad_args", "mast %d cannot be targeted" % tid)
	var e := _ent_err(tid)
	if e != "":
		return _err(e, "target %d" % tid)
	var t: Ent = ents[tid]
	if ab == "jam":
		if t.kind != K_BUILDING or t.owner == p or t.dmg <= 0:
			return _err("bad_args", "jam target must be an enemy building that fires (hq or turret)")
	elif t.kind != K_UNIT or t.type != "worker" or t.owner == p:
		return _err("bad_args", "hijack target must be an enemy worker")
	if not _vis(p, t):
		return _err("not_visible", "target %d" % tid)
	if ex:
		_clear_orders(u)
		u.order = O_ABILITY
		u.target = tid
		u.chase_tile = -1
	return {"ok": true}


## Suits HQ sweep: pay, start the cooldown, and reveal the circle now and at every fog update
## until it expires.
func _do_sweep(b: Ent, sx: int, sy: int) -> void:
	var pl: Player = players[b.owner]
	pl.brass -= b.ab_cost
	pl.brass_spent += b.ab_cost
	b.ab_ready = tick + b.ab_cd
	var until := tick + b.sweep_t
	pl.reveals.append([sx, sy, b.sweep_r, until])
	var vis := pl.visible.duplicate()
	_stamp(vis, pl.explored, _tile_of_p(sx, sy, b.owner), b.sweep_r / MT)
	pl.visible = vis
	_event("sweep", sx, sy, {"from": b.id, "owner": b.owner, "radius": float(b.sweep_r) / MT, "until": until, "unit_type": "sweep"})
	_note(b.owner, "sweep at (%d,%d): %d-tile circle revealed until tick %d" % [sx / MT, sy / MT, b.sweep_r / MT, until])


func _do_group(p: int, c: Dictionary) -> Dictionary:
	var pl: Player = players[p]
	var slot: int = c["slot"]
	if c["op"] == "set":
		pl.groups[slot] = c["units"].duplicate()
		_log.append({"tick": tick, "player": p, "cmd": c})
		return {"ok": true}
	var alive: Array = []
	for id in pl.groups.get(slot, []):
		if ents.has(id) and ents[id].alive and ents[id].owner == p:
			alive.append(id)
	return {"ok": true, "units": alive}


func _apply_due(t: int) -> void:
	if _queue.is_empty():
		return
	var due: Array = []
	var rest: Array = []
	for q in _queue:
		if q[0] <= t:
			due.append(q)
		else:
			rest.append(q)
	if due.is_empty():
		return
	_queue = rest
	due.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
	for q in due:
		var p: int = q[2]
		var c: Dictionary = q[3]
		var r := _check(p, c, true)
		if r["ok"]:
			_log.append({"tick": t, "player": p, "cmd": c})
			if r.has("skipped"):
				_note(p, "%s applied without %d dead/unknown unit id(s) %s" % [c["tool"], r["skipped"].size(), r["skipped"]])
		else:
			_note(p, "%s rejected at apply: %s" % [c["tool"], r["error"]])


# ================================================================ orders / movement

func _clear_orders(u: Ent) -> void:
	u.order = O_IDLE
	u.target = -1
	u.path = PackedInt32Array()
	u.path_i = 0
	u.need_path = false
	u.site = -1
	u.chase_tile = -1
	u.waiting = false    # v2 saturation state (never set in v1)
	u.wait_t = 0
	u.nopath_until = 0   # v2: a new order may search at once (never set in v1)


func _set_idle(u: Ent) -> void:
	_clear_orders(u)
	u.gnode = -1


func _set_dest(u: Ent, gx: int, gy: int, x0: int, y0: int, x1: int, y1: int) -> void:
	u.gx = gx
	u.gy = gy
	u.rx0 = x0
	u.ry0 = y0
	u.rx1 = x1
	u.ry1 = y1
	u.path = PackedInt32Array()
	u.path_i = 0
	u.need_path = true


func _set_dest_point(u: Ent, gx: int, gy: int) -> void:
	var gt := _tile_of_p(gx, gy, u.owner)
	var tx := gt % W
	var ty := gt / W
	if u.flying:
		# flyers go to the exact point, blocked or not
		_set_dest(u, gx, gy, tx, ty, tx, ty)
		return
	if block[ty * W + tx] != 0:
		var np := _nearest_open_pt(gx, gy, u.x, u.y, u.owner)
		if np.x >= 0:
			tx = np.x
			ty = np.y
			gx = tx * MT + MT / 2
			gy = ty * MT + MT / 2
	_set_dest(u, gx, gy, tx, ty, tx, ty)


## Group move: a single unit goes to the exact point. A group takes the open tiles nearest to the
## exact point, ordered by (distance to the point, distance to the group's centroid, player-relative
## tile index) and handed out in id order. Everything is measured from the exact point and the
## centroid is computed as an offset from the map centre (integer truncation is odd-symmetric there),
## so both players get mirror-identical formations on point-symmetric maps.
func _group_move(ids: Array, gx: int, gy: int, ord: int) -> void:
	var n := ids.size()
	var sx := 0
	var sy := 0
	for id in ids:
		sx += ents[id].x
		sy += ents[id].y
	var mx := W * MT / 2
	var my := H * MT / 2
	var cx: int = mx + (sx - n * mx) / n
	var cy: int = my + (sy - n * my) / n
	var owner: int = ents[ids[0]].owner
	# v2: a group of only flyers ignores blocked tiles (goal and slots); any ground unit in the
	# group keeps the ground rules for everyone. v1 has no flyers, so this is always false there.
	var all_fly := v2
	if all_fly:
		for id in ids:
			if not ents[id].flying:
				all_fly = false
				break
	var gt0 := _tile_of_p(gx, gy, owner)
	var gtx := gt0 % W
	var gty := gt0 / W
	if not all_fly and block[gty * W + gtx] != 0:
		var np := _nearest_open_pt(gx, gy, cx, cy, owner)
		if np.x >= 0:
			gtx = np.x
			gty = np.y
			gx = gtx * MT + MT / 2
			gy = gty * MT + MT / 2
	var slots := PackedInt64Array()
	if n > 1:
		var rad := 1
		while (2 * rad + 1) * (2 * rad + 1) < n * 2 and rad < 6:
			rad += 1
		rad += 1
		for yy in range(gty - rad, gty + rad + 1):
			for xx in range(gtx - rad, gtx + rad + 1):
				if is_blocked(xx, yy) and (not all_fly or xx < 0 or yy < 0 or xx >= W or yy >= H):
					continue
				var ddx := xx * MT + MT / 2 - cx
				var ddy := yy * MT + MT / 2 - cy
				var gdx := xx * MT + MT / 2 - gx
				var gdy := yy * MT + MT / 2 - gy
				var dg := mini((gdx * gdx + gdy * gdy) / 1000, (1 << 20) - 1)
				var dr := mini((ddx * ddx + ddy * ddy) / 1000, (1 << 23) - 1)
				slots.append((dg << 39) | (dr << 16) | _midx(owner, yy * W + xx))
		slots.sort()
	var k := 0
	for id in ids:
		var u: Ent = ents[id]
		_clear_orders(u)
		u.gnode = -1
		u.order = ord
		if n == 1 or k >= slots.size():
			_set_dest_point(u, gx, gy)
		else:
			var t := _midx(owner, int(slots[k] & 0xFFFF))
			_set_dest_point(u, (t % W) * MT + MT / 2, (t / W) * MT + MT / 2)
		u.ogx = u.gx
		u.ogy = u.gy
		k += 1


## True if every tile the segment touches is open (exact integer supercover walk; a segment running
## along a tile edge or through a corner must have the tiles on both sides open).
func _los(x0: int, y0: int, x1: int, y1: int) -> bool:
	var dx := x1 - x0
	var dy := y1 - y0
	var sx := 1 if dx > 0 else (-1 if dx < 0 else 0)
	var sy := 1 if dy > 0 else (-1 if dy < 0 else 0)
	var adx := absi(dx)
	var ady := absi(dy)
	var tx := clampi(x0 / MT, 0, W - 1)
	var ty := clampi(y0 / MT, 0, H - 1)
	var ex := clampi(x1 / MT, 0, W - 1)
	var ey := clampi(y1 / MT, 0, H - 1)
	# start exactly on a vertical/horizontal tile edge -> also check the neighbour on the other side
	if x0 % MT == 0 and tx > 0 and block[ty * W + tx - 1] != 0:
		return false
	if y0 % MT == 0 and ty > 0 and block[(ty - 1) * W + tx] != 0:
		return false
	if block[ty * W + tx] != 0:
		return false
	# distance (scaled by the other axis' delta) to the next x / y boundary
	var nbx := ((tx + 1) * MT - x0) if sx > 0 else (x0 - tx * MT)
	var nby := ((ty + 1) * MT - y0) if sy > 0 else (y0 - ty * MT)
	var guard := 0
	while (tx != ex or ty != ey) and guard < 4 * (W + H):
		guard += 1
		# compare nbx/adx vs nby/ady without division
		var cx := nbx * ady if sx != 0 else 1 << 60
		var cy := nby * adx if sy != 0 else 1 << 60
		if cx < cy:
			tx += sx
			nbx += MT
		elif cy < cx:
			ty += sy
			nby += MT
		else:
			# passes exactly through a corner: both side tiles must be open
			if tx + sx < 0 or tx + sx >= W or ty + sy < 0 or ty + sy >= H:
				return false
			if block[ty * W + tx + sx] != 0 or block[(ty + sy) * W + tx] != 0:
				return false
			tx += sx
			ty += sy
			nbx += MT
			nby += MT
		if tx < 0 or ty < 0 or tx >= W or ty >= H or block[ty * W + tx] != 0:
			return false
	return true


func _compute_path(u: Ent) -> void:
	u.need_path = false
	var st := _tile_of_p(u.x, u.y, u.owner)
	if u.rx0 == u.rx1 and u.ry0 == u.ry1 and absi(u.gx - u.x) + absi(u.gy - u.y) <= 12 * MT and _los(u.x, u.y, u.gx, u.gy):
		u.path = PackedInt32Array([u.gx, u.gy])
		u.path_i = 0
		return
	var tiles := pf.find(block, st % W, st / W, u.rx0, u.ry0, u.rx1, u.ry1, 5000, u.owner == 1)
	var wp := PackedInt32Array()
	var n := tiles.size()
	var no_step := false
	if v2 and n == 0 and not _start_in_goal(u):
		# v2: the search found no step (the goal is unreachable and this tile is the closest to it).
		# The unit has arrived as far as it can; searching again next tick would find the same
		# nothing, so the next search waits NOPATH_WAIT ticks (_advance). v1 walks straight at a
		# point goal instead, clips the wall and searches again every tick.
		u.nopath_until = tick + NOPATH_WAIT
		no_step = true
	var pdx := 0
	var pdy := 0
	var prev := st
	for i in n:
		var t := tiles[i]
		var dx := (t % W) - (prev % W)
		var dy := (t / W) - (prev / W)
		if i > 0 and (dx != pdx or dy != pdy):
			wp.append((prev % W) * MT + MT / 2)
			wp.append((prev / W) * MT + MT / 2)
		pdx = dx
		pdy = dy
		prev = t
	var point_goal := u.rx0 == u.rx1 and u.ry0 == u.ry1
	if n > 0:
		var last := tiles[n - 1]
		if point_goal and last == u.ry0 * W + u.rx0:
			wp.append(u.gx)
			wp.append(u.gy)
		else:
			wp.append((last % W) * MT + MT / 2)
			wp.append((last / W) * MT + MT / 2)
	elif point_goal and not no_step:
		wp.append(u.gx)
		wp.append(u.gy)
	u.path = wp
	u.path_i = 0


## True when the unit's tile lies inside its goal rect (pf.find would return an empty path).
func _start_in_goal(u: Ent) -> bool:
	var st := _tile_of_p(u.x, u.y, u.owner)
	var sx := st % W
	var sy := st / W
	return sx >= u.rx0 and sx <= u.rx1 and sy >= u.ry0 and sy <= u.ry1


## v2 chase rings: tiles of slack k around a footprint (goal rect = footprint grown by 1 + k) such
## that the centre of every rect tile is within edge distance r: the largest k with
## (k + 0.5) * sqrt(2) * MT <= r. (v1 uses r / MT - 1, whose corner tiles can be out of range.)
func _ring_slack(r: int) -> int:
	var k := 0
	while (2 * k + 3) * (2 * k + 3) * MT * MT <= 2 * r * r:
		k += 1
	return k


## Follow the current path. Returns true when the destination has been reached (or no path).
func _advance(u: Ent) -> bool:
	if u.flying:
		return _advance_fly(u)
	if u.need_path:
		if v2 and (u.rx0 != u.rx1 or u.ry0 != u.ry1) and _start_in_goal(u):
			# v2 ring trap: already on a tile of the goal ring but out of range (callers only advance
			# while out of range). A* would return an empty path and the caller would ask again every
			# tick, forever. Walk to the centre of this tile instead: every rect goal is sized so that
			# each of its tile centres is in range (one-tile rings: <= 0.71 tiles; chase rings:
			# _ring_slack). No search, no path budget. (Point goals keep _compute_path: it walks to
			# the exact point.)
			var st := _tile_of_p(u.x, u.y, u.owner)
			u.need_path = false
			u.path = PackedInt32Array([(st % W) * MT + MT / 2, (st / W) * MT + MT / 2])
			u.path_i = 0
		if u.need_path:
			if v2 and u.nopath_until > tick:
				u.state = S_MOVING
				return false
			if _budget[u.owner] <= 0:
				u.state = S_MOVING
				return false
			_budget[u.owner] -= 1
			_compute_path(u)
	if u.path_i >= u.path.size():
		return true
	u.state = S_MOVING
	var spd := u.speed
	if u.slowed_until > tick:
		spd = spd * (100 - u.slowed_pct) / 100
	var rem := spd
	var guard := 0
	while rem > 0 and u.path_i < u.path.size() and guard < 4:
		guard += 1
		var wx := u.path[u.path_i]
		var wy := u.path[u.path_i + 1]
		var dx := wx - u.x
		var dy := wy - u.y
		var d := isqrt(dx * dx + dy * dy)
		if d == 0:
			u.path_i += 2
			continue
		u.fx = dx
		u.fy = dy
		var nx: int
		var ny: int
		if d <= rem:
			nx = wx
			ny = wy
		else:
			nx = u.x + dx * rem / d
			ny = u.y + dy * rem / d
		var nt := _tile_of_p(nx, ny, u.owner)
		if block[nt] != 0:
			# clipped a blocked corner: slide back to the centre of the current tile, then retry
			var ct := _tile_of_p(u.x, u.y, u.owner)
			var cx := (ct % W) * MT + MT / 2
			var cy := (ct / W) * MT + MT / 2
			var ddx := cx - u.x
			var ddy := cy - u.y
			var dd := isqrt(ddx * ddx + ddy * ddy)
			if dd <= rem:
				u.x = cx
				u.y = cy
			else:
				u.x += ddx * rem / dd
				u.y += ddy * rem / dd
			# re-path from here (A* paths from the current position never clip corners)
			u.stuck += 1
			u.need_path = true
			return false
		if d <= rem:
			u.x = wx
			u.y = wy
			rem -= d
			u.path_i += 2
		else:
			u.x = nx
			u.y = ny
			rem = 0
	return u.path_i >= u.path.size()


## v2 flying units: a straight line to the goal point (no A*, no path budget, no blocked-tile
## checks), position clamped to the map.
func _advance_fly(u: Ent) -> bool:
	if u.need_path:
		u.need_path = false
		u.path = PackedInt32Array([clampi(u.gx, 0, W * MT - 1), clampi(u.gy, 0, H * MT - 1)])
		u.path_i = 0
	if u.path_i >= u.path.size():
		return true
	u.state = S_MOVING
	var spd := u.speed
	if u.slowed_until > tick:
		spd = spd * (100 - u.slowed_pct) / 100
	var wx := u.path[u.path_i]
	var wy := u.path[u.path_i + 1]
	var dx := wx - u.x
	var dy := wy - u.y
	var d := isqrt(dx * dx + dy * dy)
	if d > 0:
		u.fx = dx
		u.fy = dy
	if d <= spd:
		u.x = wx
		u.y = wy
		u.path_i += 2
	else:
		u.x = clampi(u.x + dx * spd / d, 0, W * MT - 1)
		u.y = clampi(u.y + dy * spd / d, 0, H * MT - 1)
	return u.path_i >= u.path.size()


# ================================================================ unit logic

func _update_unit(u: Ent) -> void:
	if u.cd > 0:
		u.cd -= 1
	u.state = S_IDLE
	# --- current combat target
	if u.target != -1 and u.order != O_ABILITY:
		var t: Ent = ents.get(u.target)
		var lost: bool = t == null or not t.alive or t.owner == u.owner or t.owner < 0 or not _vis(u.owner, t) \
				or (u.order == O_IDLE and _dist_to(u, t) > (maxi(u.vision, u.rng + 1500) if v2 else u.vision))
		if not lost and u.min_rng > 0 and u.order != O_ATTACK and _dist_to(u, t) < u.min_rng:
			lost = true    # v2 siege: an auto-acquired target inside min_range is dropped
		if lost:
			u.target = -1
			u.chase_tile = -1
			if u.order == O_ATTACK:
				_clear_orders(u)
			elif u.order == O_AMOVE:
				_set_dest_point(u, u.ogx, u.ogy)
			else:
				u.path = PackedInt32Array()
				u.path_i = 0
		else:
			_engage(u, t)
			return
	# --- auto-acquire
	if u.dmg > 0 and (u.order == O_IDLE or u.order == O_AMOVE) and (tick + u.seq) % int(rules.get("scan_interval", 5)) == 0:
		var radius := u.vision if u.order == O_AMOVE else u.rng + 1500
		var t := _acquire(u, radius)
		if t != null:
			u.target = t.id
			u.chase_tile = -1
			_engage(u, t)
			return
	match u.order:
		O_MOVE, O_AMOVE:
			if _advance(u):
				_clear_orders(u)
		O_GATHER:
			_gather(u)
		O_BUILD:
			_construct(u)
		O_ABILITY:
			_ability(u)


## Defensive fire for buildings with dmg > 0 (HQ security turret). Range is from the building centre.
func _turret(b: Ent) -> void:
	if b.cd > 0:
		b.cd -= 1
	var t: Ent = null
	if b.target != -1:
		t = ents.get(b.target)
		if t == null or not t.alive or t.owner == b.owner or t.owner < 0 or not _vis(b.owner, t) or _center_dist(b, t) > b.rng:
			t = null
			b.target = -1
	if t == null and (tick + b.seq) % int(rules.get("scan_interval", 5)) == 0:
		t = _acquire(b, b.rng, true)
		if t != null:
			b.target = t.id
	if t != null and b.cd <= 0:
		_fire(b, t)


func _center_dist(a: Ent, b: Ent) -> int:
	var dx := b.ox - a.x
	var dy := b.oy - a.y
	return maxi(0, isqrt(dx * dx + dy * dy) - b.radius)


func _engage(u: Ent, t: Ent) -> void:
	var d := _dist_to(u, t)
	u.fx = t.ox - u.x
	u.fy = t.oy - u.y
	if d <= u.rng:
		u.path = PackedInt32Array()
		u.path_i = 0
		u.need_path = false
		if d < u.min_rng:
			# v2 siege: too close to fire; hold position (an explicit attack order keeps waiting)
			u.state = S_IDLE
			return
		u.state = S_ATTACKING
		if u.cd <= 0:
			_fire(u, t)
		return
	# chase
	var tt := _tile_of_p(t.ox, t.oy, u.owner)
	if (u.chase_tile < 0 or _tile_far(u.chase_tile, tt, 1)) and tick >= u.repath_tick or (u.path_i >= u.path.size() and not u.need_path):
		u.chase_tile = tt
		u.repath_tick = tick + 20
		if t.kind == K_UNIT:
			_set_dest(u, t.ox, t.oy, tt % W, tt / W, tt % W, tt / W)
		else:
			var rt := _ring_slack(u.rng) if v2 else maxi(0, u.rng / MT - 1)
			_set_dest(u, t.x, t.y, t.tx - 1 - rt, t.ty - 1 - rt, t.tx + t.w + rt, t.ty + t.h + rt)
	_advance(u)
	u.state = S_MOVING


func _tile_far(a: int, b: int, lim: int) -> bool:
	return absi(a % W - b % W) > lim or absi(a / W - b / W) > lim


func _acquire(u: Ent, radius: int, units_only: bool = false) -> Ent:
	var best: Ent = null
	var best_score := 1 << 62
	var pad := radius + 3000
	var cx0 := clampi((u.x - pad) / 8000, 0, _cw - 1)
	var cx1 := clampi((u.x + pad) / 8000, 0, _cw - 1)
	var cy0 := clampi((u.y - pad) / 8000, 0, _ch - 1)
	var cy1 := clampi((u.y + pad) / 8000, 0, _ch - 1)
	var vis: PackedByteArray = players[u.owner].visible
	for cy in range(cy0, cy1 + 1):
		for cx in range(cx0, cx1 + 1):
			for e: Ent in _cells[cy * _cw + cx]:
				if e.owner == u.owner or not e.alive:
					continue
				if units_only and e.kind != K_UNIT:
					continue
				if vis[_tile_of_p(e.ox, e.oy, u.owner)] == 0:
					continue
				if e.stealth > 0 and ((e.det >> u.owner) & 1) == 0:
					continue    # v2 sensor not detected by this player
				var d := _center_dist(u, e) if units_only else _dist_to(u, e)
				if d > radius or d < u.min_rng:
					continue
				var prio := 2
				if e.kind == K_UNIT:
					prio = 0 if e.dmg > 0 else 1
				var score := prio * 1000000000 + d * 4096 + (e.id & 4095)
				if score < best_score:
					best_score = score
					best = e
	return best


func _fire(u: Ent, t: Ent) -> void:
	u.cd = u.cd_max
	var jit := int(rules.get("damage_jitter_pct", 10))
	var dmg := u.dmg
	if jit > 0:
		dmg = u.dmg * (100 - jit + rng.randi_range(0, 2 * jit)) / 100
	if dmg < 1:
		dmg = 1
	_event("shot", u.x, u.y, {"from": u.id, "to": t.id, "tx": float(t.ox) / MT, "ty": float(t.oy) / MT,
		"unit_type": u.type, "owner": u.owner, "travel_ticks": u.proj_ticks})
	var pr := Proj.new()
	pr.impact = tick + u.proj_ticks
	pr.owner = u.owner
	pr.src = u.id
	pr.target = t.id
	pr.x = t.ox
	pr.y = t.oy
	pr.dmg = dmg
	pr.splash = u.splash
	pr.splash_pct = u.splash_pct
	pr.bld_pct = u.bld_pct
	pr.slow_pct = u.slow_pct
	pr.slow_ticks = u.slow_ticks
	pr.utype = u.type
	pr.wpn = u.wpn
	# even instant hits are resolved after every entity has acted this tick (simultaneous fire:
	# a unit killed this tick still gets its shot off, so id order gives no first-shot advantage)
	_projs.append(pr)


func _update_projectiles() -> void:
	var keep: Array = []
	for pr: Proj in _projs:
		if pr.impact <= tick:
			_impact(pr)
		else:
			keep.append(pr)
	_projs = keep


func _impact(pr: Proj) -> void:
	var t: Ent = ents.get(pr.target)
	var ix := pr.x
	var iy := pr.y
	var total := 0
	if t != null and t.alive:
		ix = t.x
		iy = t.y
		var dm := pr.dmg
		if v2:
			dm = dm * _dmg_pct(pr.wpn, t.acls) / 100
		elif t.kind == K_BUILDING:
			dm = dm * pr.bld_pct / 100
		total += _damage(t, dm, pr.owner, pr.src)
		if pr.slow_pct > 0 and t.kind == K_UNIT:
			t.slowed_until = tick + pr.slow_ticks
			t.slowed_pct = pr.slow_pct
	if pr.splash > 0:
		var sd := pr.dmg * pr.splash_pct / 100
		var r := pr.splash
		var cx0 := clampi((ix - r - 3000) / 8000, 0, _cw - 1)
		var cx1 := clampi((ix + r + 3000) / 8000, 0, _cw - 1)
		var cy0 := clampi((iy - r - 3000) / 8000, 0, _ch - 1)
		var cy1 := clampi((iy + r + 3000) / 8000, 0, _ch - 1)
		for cy in range(cy0, cy1 + 1):
			for cx in range(cx0, cx1 + 1):
				for e: Ent in _cells[cy * _cw + cx]:
					if e.kind != K_UNIT or not e.alive or e.owner == pr.owner or e.id == pr.target:
						continue
					var dx := e.x - ix
					var dy := e.y - iy
					var rr := r + e.radius
					if dx * dx + dy * dy <= rr * rr:
						total += _damage(e, sd * _dmg_pct(pr.wpn, e.acls) / 100 if v2 else sd, pr.owner, pr.src)
	_event("hit", ix, iy, {"from": pr.src, "to": pr.target, "unit_type": pr.utype, "owner": pr.owner, "damage": total, "splash": float(pr.splash) / MT})


## v2: rules.damage_table[weapon][armour class] percent (100 when the weapon is unknown).
func _dmg_pct(wpn: String, acls: int) -> int:
	var row = dmg_table.get(wpn)
	if row == null:
		return 100
	return int(row[acls])


func _damage(e: Ent, raw: int, by_owner: int, by_id: int) -> int:
	if not e.alive:
		return 0
	var d := raw - e.armor
	if d < 1:
		d = 1
	e.hp -= d
	if e.owner >= 0 and tick - players[e.owner].last_alert > 200:
		players[e.owner].last_alert = tick
		_event("alert", e.x, e.y, {"owner": e.owner, "to": e.id})
		_note(e.owner, "%s %d under attack at (%d,%d)" % [e.type, e.id, e.x / MT, e.y / MT])
	if e.hp <= 0:
		e.hp = 0
		e.alive = false
		e.killer = by_owner
		_dead.append(e)
	elif e.kind == K_UNIT and e.dmg > 0 and e.order == O_IDLE and e.target == -1:
		var a: Ent = ents.get(by_id)
		if a != null and a.alive:
			e.target = by_id
			e.chase_tile = -1
	return d


func _cleanup() -> void:
	for e: Ent in _dead:
		_event("death", e.x, e.y, {"to": e.id, "unit_type": e.type, "owner": e.owner, "kind": KIND_NAMES[e.kind]})
		if e.kind == K_RESOURCE:
			block[e.ty * W + e.tx] = 0
		elif e.kind == K_BUILDING:
			for yy in range(e.ty, e.ty + e.h):
				for xx in range(e.tx, e.tx + e.w):
					block[yy * W + xx] = 0
			var pl: Player = players[e.owner]
			pl.buildings_lost += 1
			pl.value_lost += e.cost
			if e.killer >= 0 and e.killer != e.owner:
				players[e.killer].value_destroyed += e.cost
			_note(e.owner, "%s %d destroyed at (%d,%d)" % [e.type, e.id, e.x / MT, e.y / MT])
			if e.killer >= 0 and e.killer != e.owner:
				_note(e.killer, "destroyed enemy %s %d" % [e.type, e.id])
			if e.type == "hq":
				pl.hq_alive -= 1
				_event("hq_destroyed", e.x, e.y, {"to": e.id, "owner": e.owner})
		else:
			var pl: Player = players[e.owner]
			pl.units_lost += 1
			pl.value_lost += e.cost
			if e.killer >= 0 and e.killer != e.owner:
				players[e.killer].kills += 1
				players[e.killer].value_destroyed += e.cost
				_note(e.killer, "killed enemy %s %d" % [e.type, e.id])
			_note(e.owner, "lost %s %d at (%d,%d)" % [e.type, e.id, e.x / MT, e.y / MT])
		ents.erase(e.id)
	_dead.clear()
	_order = _order.filter(func(x): return x.alive)
	_check_hq_win()


func _check_hq_win() -> void:
	var before := _winner
	var a0: bool = players[0].hq_alive > 0
	var a1: bool = players[1].hq_alive > 0
	if not a0 and not a1:
		_winner = 2
	elif not a0:
		_winner = 1
	elif not a1:
		_winner = 0
	if _winner != before:
		_win_reason = "hq"


func _hq_hp(p: int) -> int:
	var s := 0
	for e: Ent in _order:
		if e.alive and e.owner == p and e.type == "hq":
			s += e.hp
	return s


func _hq_max_hp(p: int) -> int:
	return int(bdata["hq"][players[p].faction]["hp"])


## A player who has no units, nothing in production and cannot afford the cheapest unit can never
## act again: they are eliminated (both at once -> decided by HQ hp %, like the tick cap).
func _check_elimination() -> void:
	var stuck := [true, true]
	for e: Ent in _order:
		if e.alive and e.owner >= 0 and stuck[e.owner]:
			if e.kind == K_UNIT or (e.kind == K_BUILDING and not e.queue.is_empty()):
				stuck[e.owner] = false
	for p in 2:
		if stuck[p]:
			var cheapest := 1 << 30
			for e: Ent in _order:
				if e.alive and e.owner == p and e.kind == K_BUILDING and e.done:
					for ut in e.trains:
						if v2 and not _tech_ok(p, String(udata[ut][e.faction].get("requires_tech", ""))):
							continue
						cheapest = mini(cheapest, int(udata[ut][e.faction]["cost"]))
			if players[p].brass >= cheapest:
				stuck[p] = false
	if stuck[0] and stuck[1]:
		_decide_by_hp()
	elif stuck[0]:
		_winner = 1
	elif stuck[1]:
		_winner = 0
	if _winner != -1:
		_win_reason = "elimination"
		_event("alert", 0, 0, {"owner": -1, "reason": "elimination"})


func _tech_ok(p: int, tech: String) -> bool:
	return tech == "" or _tech_done(p, tech)


## rules.mast[key] (v2 mast rules).
func _mast_rule(key: String, def: int) -> int:
	var mr = rules.get("mast", {})
	if mr is Dictionary:
		return int(mr.get(key, def))
	return def


## v2 masts (spec-v2 §6). Every MAST_INTERVAL ticks: capture / decay / contest, then mast victory
## (after the HQ and elimination checks of this tick). Income every mast.income_ticks.
func _update_masts(t: int) -> void:
	var it := maxi(1, _mast_rule("income_ticks", 100))
	if t % it == 0:
		var inc := _mast_rule("income", 5)
		for m: Mast in masts:
			if m.owner >= 0:
				var pl: Player = players[m.owner]
				pl.brass += inc
				pl.resources_gathered += inc
				pl.mast_income += inc
	if t % MAST_INTERVAL != 0:
		return
	var cr := _mast_rule("capture_radius", 3000)
	var cap_t := maxi(1, _mast_rule("capture_ticks", 300))
	var r2 := cr * cr
	for m: Mast in masts:
		var here := [0, 0]
		for e: Ent in _order:
			if e.alive and e.kind == K_UNIT and e.owner >= 0 and e.type != "worker":
				var dx := e.x - m.x
				var dy := e.y - m.y
				if dx * dx + dy * dy <= r2:
					here[e.owner] += 1
		m.contested = here[0] > 0 and here[1] > 0
		if m.contested:
			continue
		var who := 0 if here[0] > 0 else (1 if here[1] > 0 else -1)
		if who == -1 or who == m.owner:
			# nobody (or only the owner) present: progress decays
			m.progress = maxi(0, m.progress - MAST_INTERVAL)
			if m.progress == 0:
				m.capturer = -1
			continue
		if m.capturer != who:
			m.capturer = who
			m.progress = 0
		m.progress += MAST_INTERVAL
		if m.progress >= cap_t:
			var prev := m.owner
			m.owner = who
			m.capturer = -1
			m.progress = 0
			_event("mast_capture", m.x, m.y, {"to": m.id, "owner": who, "prev_owner": prev, "unit_type": "mast"})
			_note(who, "captured mast %d at (%d,%d)" % [m.id, m.tx, m.ty])
			_note(1 - who, "enemy captured mast %d at (%d,%d)" % [m.id, m.tx, m.ty])
	# mast victory: hold a majority for victory_ticks
	var vt := _mast_rule("victory_ticks", 0)
	if vt <= 0:
		return
	var need := masts.size() / 2 + 1
	var owned := [0, 0]
	for m: Mast in masts:
		if m.owner >= 0:
			owned[m.owner] += 1
	for p in 2:
		var pl: Player = players[p]
		if owned[p] >= need:
			pl.mast_hold += MAST_INTERVAL
		else:
			pl.mast_hold = 0
	for p in 2:
		if players[p].mast_hold >= vt and _winner == -1:
			_winner = p
			_win_reason = "mast"
			_event("mast_victory", W * MT / 2, H * MT / 2, {"owner": p, "masts": owned[p], "hold_ticks": players[p].mast_hold})
			_note(p, "mast victory: held %d of %d masts for %d ticks" % [owned[p], masts.size(), players[p].mast_hold])
			_note(1 - p, "defeat: the enemy held %d of %d masts for %d ticks" % [owned[p], masts.size(), players[p].mast_hold])


func _decide_by_hp() -> void:
	var a := _hq_hp(0) * 1000 / maxi(1, _hq_max_hp(0))
	var b := _hq_hp(1) * 1000 / maxi(1, _hq_max_hp(1))
	if a > b:
		_winner = 0
	elif b > a:
		_winner = 1
	else:
		_winner = 2


# ---------------------------------------------------------------- economy

func _start_gather(u: Ent, nid: int) -> void:
	_clear_orders(u)
	u.order = O_GATHER
	u.gnode = nid
	if u.carrying >= u.carry_cap:
		u.gphase = G_TO_DROP
		var hq := _nearest_drop(u)
		if hq != null:
			_set_dest(u, hq.x, hq.y, hq.tx - 1, hq.ty - 1, hq.tx + hq.w, hq.ty + hq.h)
			u.dpath = hq.id
	else:
		u.gphase = G_TO_NODE
		var nd: Ent = ents[nid]
		_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)


func _nearest_drop(u: Ent) -> Ent:
	if v2:
		return _nearest_drop_v2(u)
	if u.drop != -1:
		var d: Ent = ents.get(u.drop)
		if d != null and d.alive and d.owner == u.owner:
			return d
	var best: Ent = null
	var bd := 1 << 62
	for e: Ent in _order:
		if e.alive and e.owner == u.owner and e.type == "hq" and e.done:
			var d := _dist_to(u, e)
			if d < bd:
				bd = d
				best = e
	u.drop = best.id if best != null else -1
	return best


func _nearest_node(u: Ent, from_x: int, from_y: int) -> Ent:
	var best: Ent = null
	var bd := 1 << 62
	var lim := int(rules.get("node_search_tiles", 16)) * MT
	var ex: PackedByteArray = players[u.owner].explored
	for e: Ent in _order:
		if e.alive and e.kind == K_RESOURCE and e.amount > 0 and ex[e.ty * W + e.tx] != 0:
			var dx := e.x - from_x
			var dy := e.y - from_y
			var d := dx * dx + dy * dy
			if d < bd and d <= lim * lim:
				bd = d
				best = e
	return best


## v2: nearest finished own drop-off (hq or depot), cached per worker. The cache is dropped when its
## drop-off dies (checked here) or when a new drop-off finishes (_invalidate_drops).
func _nearest_drop_v2(u: Ent) -> Ent:
	if u.drop != -1:
		var d: Ent = ents.get(u.drop)
		if d != null and d.alive and d.owner == u.owner and d.done and d.dropoff:
			return d
	var best: Ent = null
	var bd := 1 << 62
	for e: Ent in _order:
		if e.alive and e.owner == u.owner and e.kind == K_BUILDING and e.dropoff and e.done:
			var d := _dist_to(u, e)
			if d < bd:
				bd = d
				best = e
	u.drop = best.id if best != null else -1
	return best


func _invalidate_drops(p: int) -> void:
	for e: Ent in _order:
		if e.owner == p and e.kind == K_UNIT:
			e.drop = -1


## v2 saturation: valid holders of a node's mining slots are workers in the mining phase on it.
func _slot_holder(nd: Ent, id: int) -> bool:
	var m: Ent = ents.get(id)
	return m != null and m.alive and m.kind == K_UNIT and m.order == O_GATHER and m.gphase == G_MINING and m.gnode == nd.id


func _miner_count(nd: Ent) -> int:
	var n := 0
	for id in nd.miners:
		if _slot_holder(nd, id):
			n += 1
	return n


## Take a mining slot at nd for u (prunes stale holders first). Called in entity id order, so the
## lowest id gets a freed slot first.
func _take_slot(nd: Ent, u: Ent) -> bool:
	var keep: Array = []
	for id in nd.miners:
		if id != u.id and _slot_holder(nd, id):
			keep.append(id)
	if keep.size() >= node_miners:
		nd.miners = keep
		return false
	keep.append(u.id)
	nd.miners = keep
	return true


## Nearest explored node with a free mining slot within node_search_tiles of u (ties: lower id).
func _free_node(u: Ent, exclude: int) -> Ent:
	var best: Ent = null
	var bd := 1 << 62
	var lim := int(rules.get("node_search_tiles", 16)) * MT
	var ex: PackedByteArray = players[u.owner].explored
	for e: Ent in _order:
		if e.alive and e.kind == K_RESOURCE and e.id != exclude and e.amount > 0 and ex[e.ty * W + e.tx] != 0:
			var dx := e.x - u.x
			var dy := e.y - u.y
			var d := dx * dx + dy * dy
			if d < bd and d <= lim * lim and _miner_count(e) < node_miners:
				bd = d
				best = e
	return best


## A worker at an occupied node waits next to it; after miner_wait_switch_ticks it moves to the
## nearest free node if there is one (and otherwise keeps waiting and checks again later).
func _wait_for_slot(u: Ent, nd: Ent) -> void:
	u.waiting = true
	u.path = PackedInt32Array()
	u.path_i = 0
	u.need_path = false
	u.state = S_GATHERING
	u.fx = nd.x - u.x
	u.fy = nd.y - u.y
	u.wait_t += 1
	if u.wait_t < int(rules.get("miner_wait_switch_ticks", 20)):
		return
	u.wait_t = 0
	var alt := _free_node(u, nd.id)
	if alt != null:
		u.waiting = false
		u.gnode = alt.id
		_set_dest(u, alt.x, alt.y, alt.tx - 1, alt.ty - 1, alt.tx + 1, alt.ty + 1)


func _gather(u: Ent) -> void:
	match u.gphase:
		G_TO_NODE:
			var nd: Ent = ents.get(u.gnode)
			if nd == null or not nd.alive:
				nd = _free_node(u, -1) if v2 and node_miners > 0 else null
				if nd == null:
					nd = _nearest_node(u, u.x, u.y)
				if nd == null:
					_set_idle(u)
					return
				u.gnode = nd.id
				if v2:
					u.waiting = false    # its node ran dry while it waited: walking to a new one
					u.wait_t = 0
				_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)
			if _dist_to(u, nd) <= int(rules.get("gather_range", 1300)):
				if v2 and node_miners > 0:
					if not _take_slot(nd, u):
						_wait_for_slot(u, nd)
						return
					u.waiting = false
					u.wait_t = 0
				u.gphase = G_MINING
				u.mine_t = u.gather_ticks
				u.path = PackedInt32Array()
				u.path_i = 0
				u.need_path = false
				u.state = S_GATHERING
				return
			if u.path_i >= u.path.size() and not u.need_path:
				_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)
			_advance(u)
			u.state = S_GATHERING if u.carrying > 0 else S_MOVING
		G_MINING:
			u.state = S_GATHERING
			var nd: Ent = ents.get(u.gnode)
			if nd == null or not nd.alive:
				u.gphase = G_TO_NODE
				return
			u.fx = nd.x - u.x
			u.fy = nd.y - u.y
			u.mine_t -= 1
			if u.mine_t > 0:
				return
			var take := mini(u.carry_cap - u.carrying, nd.amount)
			if v2:
				# yield_pct: a trip carries carry * yield_pct / 100; the mining slot frees now
				take = clampi(u.carry_cap * nd.yld / 100 - u.carrying, 0, nd.amount)
				nd.miners.erase(u.id)
			nd.amount -= take
			nd.hp = nd.amount
			u.carrying += take
			_event("gather", nd.x, nd.y, {"from": u.id, "to": nd.id, "owner": u.owner})
			if nd.amount <= 0 and nd.alive:
				nd.alive = false
				_dead.append(nd)
			u.gphase = G_TO_DROP
			var hq := _nearest_drop(u)
			if hq == null:
				_set_idle(u)
				return
			_set_dest(u, hq.x, hq.y, hq.tx - 1, hq.ty - 1, hq.tx + hq.w, hq.ty + hq.h)
			u.dpath = hq.id
		G_TO_DROP:
			var hq := _nearest_drop(u)
			if hq == null:
				_set_idle(u)
				return
			if v2 and hq.id != u.dpath:
				# the nearest drop-off changed (one died or a closer one finished): re-route
				_set_dest(u, hq.x, hq.y, hq.tx - 1, hq.ty - 1, hq.tx + hq.w, hq.ty + hq.h)
				u.dpath = hq.id
			if _dist_to(u, hq) <= int(rules.get("deposit_range", 900)):
				var pl: Player = players[u.owner]
				pl.brass += u.carrying
				pl.resources_gathered += u.carrying
				_event("deposit", u.x, u.y, {"from": u.id, "to": hq.id, "owner": u.owner, "damage": u.carrying})
				u.carrying = 0
				u.gphase = G_TO_NODE
				var nd: Ent = ents.get(u.gnode)
				if nd == null or not nd.alive:
					nd = _free_node(u, -1) if v2 and node_miners > 0 else null
					if nd == null:
						nd = _nearest_node(u, u.x, u.y)
					if nd == null:
						_set_idle(u)
						return
					u.gnode = nd.id
				_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)
				u.state = S_GATHERING
				return
			if u.path_i >= u.path.size() and not u.need_path:
				_set_dest(u, hq.x, hq.y, hq.tx - 1, hq.ty - 1, hq.tx + hq.w, hq.ty + hq.h)
			_advance(u)
			u.state = S_GATHERING


func _construct(u: Ent) -> void:
	var b: Ent = ents.get(u.site)
	if b == null or not b.alive or b.done:
		_set_idle(u)
		return
	if _dist_to(u, b) <= int(rules.get("build_range", 900)):
		u.state = S_BUILDING
		u.path = PackedInt32Array()
		u.path_i = 0
		u.need_path = false
		u.fx = b.x - u.x
		u.fy = b.y - u.y
		var before := b.max_hp * 9 / 10 * b.bprog / b.btotal
		b.bprog += 1
		var after := b.max_hp * 9 / 10 * b.bprog / b.btotal
		b.hp = mini(b.max_hp, b.hp + after - before)
		if b.bprog >= b.btotal:
			b.done = true
			var pl: Player = players[b.owner]
			pl.buildings_built += 1
			_event("build_done", b.x, b.y, {"to": b.id, "from": u.id, "unit_type": b.type, "owner": b.owner})
			_note(b.owner, "%s %d finished" % [b.type, b.id])
			if v2 and b.dropoff:
				_invalidate_drops(b.owner)
			_set_idle(u)
		return
	if u.path_i >= u.path.size() and not u.need_path:
		_set_dest(u, b.x, b.y, b.tx - 1, b.ty - 1, b.tx + b.w, b.ty + b.h)
	_advance(u)


func _ability(u: Ent) -> void:
	if v2 and u.ability == "jam":
		_ability_jam(u)
		return
	var t: Ent = ents.get(u.target)
	if t == null or not t.alive or t.owner == u.owner or not _vis(u.owner, t):
		_clear_orders(u)
		return
	var d := _dist_to(u, t)
	if d <= u.ab_range:
		u.fx = t.ox - u.x
		u.fy = t.oy - u.y
		var old := t.owner
		_note(old, "worker %d was hijacked!" % t.id)
		t.owner = u.owner
		t.drop = -1
		_set_idle(t)
		t.carrying = 0
		if v2:
			_recompute(t, false)    # the new owner's techs apply (e.g. logistics carry)
			t.hp = mini(t.hp, t.max_hp)
		u.ab_ready = tick + u.ab_cd
		players[u.owner].ability_ready = tick + u.ab_pcd
		_event("ability", u.x, u.y, {"from": u.id, "to": t.id, "unit_type": u.ability, "owner": u.owner, "tx": float(t.x) / MT, "ty": float(t.y) / MT})
		_note(u.owner, "hijacked enemy worker %d" % t.id)
		_clear_orders(u)
		return
	var tt := _tile_of_p(t.ox, t.oy, u.owner)
	if u.chase_tile != tt and tick >= u.repath_tick or (u.path_i >= u.path.size() and not u.need_path):
		u.chase_tile = tt
		u.repath_tick = tick + 20
		_set_dest(u, t.ox, t.oy, tt % W, tt / W, tt % W, tt / W)
	_advance(u)


## v2 Hackers tank jam: walk into ability range of the target building (like hijack), then the
## building cannot fire until tick + jam_ticks.
func _ability_jam(u: Ent) -> void:
	var t: Ent = ents.get(u.target)
	if t == null or not t.alive or t.owner == u.owner or t.kind != K_BUILDING or not _vis(u.owner, t):
		_clear_orders(u)
		return
	if _dist_to(u, t) <= u.ab_range:
		u.fx = t.x - u.x
		u.fy = t.y - u.y
		t.jammed_until = tick + u.jam_ticks
		u.ab_ready = tick + u.ab_cd
		_event("jam", u.x, u.y, {"from": u.id, "to": t.id, "owner": u.owner, "unit_type": "jam",
			"tx": float(t.x) / MT, "ty": float(t.y) / MT, "until": t.jammed_until})
		_note(u.owner, "jammed enemy %s %d until tick %d" % [t.type, t.id, t.jammed_until])
		_note(t.owner, "%s %d jammed (cannot fire) until tick %d" % [t.type, t.id, t.jammed_until])
		_clear_orders(u)
		return
	if (u.path_i >= u.path.size() and not u.need_path) or u.chase_tile == -1:
		u.chase_tile = t.ty * W + t.tx
		var rt := _ring_slack(u.ab_range)
		_set_dest(u, t.x, t.y, t.tx - 1 - rt, t.ty - 1 - rt, t.tx + t.w + rt, t.ty + t.h + rt)
	_advance(u)


# ---------------------------------------------------------------- buildings

func _update_building(b: Ent) -> void:
	if not b.done:
		b.state = S_CONSTRUCTING
		return
	if b.dmg > 0 and b.jammed_until <= tick:
		_turret(b)
	if b.rtech != "":
		b.rprog += 1
		if b.rprog >= b.rtotal:
			_finish_research(b)
	if b.queue.is_empty():
		b.state = S_IDLE
		return
	b.state = S_TRAINING
	b.qprog += 1
	var ut: String = b.queue[0]
	if b.qprog < _train_ticks(b.owner, b.faction, ut):
		return
	b.queue.remove_at(0)
	b.qprog = 0
	var tx := b.rally_x if b.rally_set else W * MT / 2
	var ty := b.rally_y if b.rally_set else H * MT / 2
	var pt := _spawn_point(b, tx, ty, 0)
	var u := _spawn_unit(b.owner, ut, pt.x, pt.y, b.faction)
	var pl: Player = players[b.owner]
	pl.units_built += 1
	_event("train_done", u.x, u.y, {"from": b.id, "to": u.id, "unit_type": ut, "owner": b.owner})
	_note(b.owner, "%s %d ready at %s %d" % [ut, u.id, b.type, b.id])
	if b.rally_set:
		if b.rally_node != -1 and u.carry_cap > 0 and ents.has(b.rally_node) and ents[b.rally_node].alive:
			_start_gather(u, b.rally_node)
		else:
			u.order = O_MOVE
			_set_dest_point(u, b.rally_x, b.rally_y)


## Train time of unit type ut for this owner (v2: minus the owner's train_pct effects).
func _train_ticks(owner: int, faction: String, ut: String) -> int:
	var tt := int(udata[ut][faction]["train_ticks"])
	if v2 and owner >= 0:
		var pct := int(players[owner].fx.get(ut, {}).get("train_pct", 0))
		if pct != 0:
			tt = maxi(1, _pct_of(tt, 100 - pct))
	return tt


## v * pct / 100 rounded to nearest (half up), integer-only. Percent effects round so small values
## still move (Cutout dmg 6 * 115% = 6.9 -> 7, where truncation would leave 6).
static func _pct_of(v: int, pct: int) -> int:
	return (v * pct + 50) / 100


## v2: a research finished. Its effects apply to every existing own entity now (stats are rebuilt
## from data base + all done effects) and to future spawns.
func _finish_research(b: Ent) -> void:
	var tech := b.rtech
	var pl: Player = players[b.owner]
	b.rtech = ""
	b.rprog = 0
	b.rtotal = 0
	if not pl.tech_done.has(tech):
		pl.tech_done.append(tech)
		pl.tech_mask |= 1 << tech_ids.find(tech)
	_rebuild_fx(pl)
	for e: Ent in _order:
		if e.alive and e.owner == b.owner and e.kind != K_RESOURCE:
			_recompute(e, true)
	_event("research_done", b.x, b.y, {"from": b.id, "owner": b.owner, "tech": tech, "unit_type": b.type})
	_note(b.owner, "research %s done (%s)" % [tech, String(tdata[tech].get("name", tech))])


## Sum every done tech's effects per affected type ("army" = every unit type except worker).
func _rebuild_fx(pl: Player) -> void:
	var fx := {}
	for tech in pl.tech_done:
		for ef in tdata[tech].get("effects", []):
			var ts = ef.get("types", [])
			var lst: Array = army_types if (ts is String and ts == "army") else (ts if ts is Array else [])
			var key := String(ef.get("key", ""))
			for t in lst:
				if not fx.has(t):
					fx[t] = {}
				fx[t][key] = int(fx[t].get(key, 0)) + int(ef.get("value", 0))
	pl.fx = fx


## v2: recompute an entity's tech-affected stats from its data base values plus the owner's done
## effects (never compounded). raise_hp: current hp rises by the max-hp increase (hp_pct).
func _recompute(e: Ent, raise_hp: bool) -> void:
	var st: Dictionary = udata[e.type][e.faction] if e.kind == K_UNIT else bdata[e.type][e.faction]
	var fx: Dictionary = players[e.owner].fx.get(e.type, {})
	e.dmg = _pct_of(int(st.get("dmg", 0)), 100 + int(fx.get("dmg_pct", 0)))
	e.armor = int(st.get("armor", 0)) + int(fx.get("armor_add", 0))
	e.rng = int(st.get("range", 0)) + int(fx.get("range_add", 0))
	e.ab_range = int(st.get("ability_range", 0)) + int(fx.get("ability_range_add", 0))
	if e.kind == K_UNIT:
		e.speed = _pct_of(int(st.get("speed", 100)), 100 + int(fx.get("speed_pct", 0)))
		e.carry_cap = int(st.get("carry", 0)) + int(fx.get("carry_add", 0))
		e.slow_ticks = _pct_of(int(st.get("slow_ticks", 0)), 100 + int(fx.get("slow_ticks_pct", 0)))
	var mh := _pct_of(int(st["hp"]), 100 + int(fx.get("hp_pct", 0)))
	if raise_hp and mh > e.max_hp:
		e.hp += mh - e.max_hp
	e.max_hp = mh
	if e.hp > e.max_hp:
		e.hp = e.max_hp


# ---------------------------------------------------------------- spatial

func _build_cells() -> void:
	for c in _cells:
		c.clear()
	for e: Ent in _order:
		if e.alive and e.kind != K_RESOURCE:
			_cells[clampi(e.y / 8000, 0, _ch - 1) * _cw + clampi(e.x / 8000, 0, _cw - 1)].append(e)


## Light local avoidance: push overlapping units apart (gathering workers ghost through).
func _separate() -> void:
	var keys := PackedInt64Array()
	var list: Array = []
	for e: Ent in _order:
		if e.alive and e.kind == K_UNIT and e.order != O_GATHER and e.state != S_BUILDING and not e.flying:
			keys.append((e.x << 20) | list.size())
			list.append(e)
	var n := keys.size()
	if n < 2:
		return
	keys.sort()
	var maxr := 1100
	# accumulate all pushes first, then apply: order-independent (mirror-symmetric)
	var acc_x := PackedInt32Array()
	var acc_y := PackedInt32Array()
	acc_x.resize(list.size())
	acc_y.resize(list.size())
	acc_x.fill(0)
	acc_y.fill(0)
	for i in n:
		var ai := keys[i] & 0xFFFFF
		var a: Ent = list[ai]
		for j in range(i + 1, n):
			var bi := keys[j] & 0xFFFFF
			var b: Ent = list[bi]
			var dx := b.x - a.x
			if dx > maxr:
				break
			var dy := b.y - a.y
			if dy > maxr or dy < -maxr:
				continue
			var rr := a.radius + b.radius
			var d2 := dx * dx + dy * dy
			if d2 >= rr * rr:
				continue
			var d := isqrt(d2)
			var push := (rr - d) / 2 + 1
			if push > 60:
				push = 60
			var ux: int
			var uy: int
			if d == 0:
				# exact overlap: the lower id goes -x, the higher +x; flipped when both belong to
				# player 1 so the split is the 180-degree mirror of player 0's
				ux = 1000 if a.id < b.id else -1000
				if a.owner == 1 and b.owner == 1:
					ux = -ux
				uy = 0
				d = 1000
			else:
				ux = dx * 1000 / d
				uy = dy * 1000 / d
			# moving units yield to stationary ones (and attackers hold ground)
			var wa := 1 if a.state != S_ATTACKING else 0
			var wb := 1 if b.state != S_ATTACKING else 0
			if wa + wb == 0:
				wa = 1
				wb = 1
			acc_x[ai] -= ux * push * wa / 1000
			acc_y[ai] -= uy * push * wa / 1000
			acc_x[bi] += ux * push * wb / 1000
			acc_y[bi] += uy * push * wb / 1000
	for i in list.size():
		if acc_x[i] != 0 or acc_y[i] != 0:
			_nudge(list[i], clampi(acc_x[i], -120, 120), clampi(acc_y[i], -120, 120))


func _nudge(e: Ent, dx: int, dy: int) -> void:
	if dx == 0 and dy == 0:
		return
	var nx := clampi(e.x + dx, 1, W * MT - 1)
	var ny := clampi(e.y + dy, 1, H * MT - 1)
	if block[_tile_of_p(nx, ny, e.owner)] == 0:
		e.x = nx
		e.y = ny


# ---------------------------------------------------------------- fog

## Half-widths per row of a radius-r tile disc (row j <-> dy = j - r).
func _circle(r: int) -> PackedInt32Array:
	if _circles.has(r):
		return _circles[r]
	var o := PackedInt32Array()
	for dy in range(-r, r + 1):
		var hw := 0
		while (hw + 1) * (hw + 1) + dy * dy <= r * r + r:
			hw += 1
		o.append(hw)
	_circles[r] = o
	return o


func _update_fog() -> void:
	if v2:
		_detect_sensors()
	for p: Player in players:
		var vis := PackedByteArray()
		vis.resize(W * H)
		vis.fill(0)
		var ex := p.explored
		var done := {}
		for e: Ent in _order:
			if not e.alive or e.owner != p.idx:
				continue
			var r := e.vision / MT
			var ct := _tile_of_p(e.x, e.y, p.idx)
			var key := ct * 64 + r
			if done.has(key):
				continue
			done[key] = true
			var cx := ct % W
			var cy := ct / W
			var hws := _circle(r)
			for j in hws.size():
				var yy := cy - r + j
				if yy < 0 or yy >= H:
					continue
				var hw := hws[j]
				var row := yy * W
				var k := row + maxi(cx - hw, 0)
				var kend := row + mini(cx + hw, W - 1)
				while k <= kend:
					vis[k] = 1
					ex[k] = 1
					k += 1
		if v2:
			_fog_extra_v2(p, vis, ex)
		p.visible = vis
		p.explored = ex
		# remember enemy buildings
		for e: Ent in _order:
			if e.alive and e.kind == K_BUILDING and e.owner != p.idx and _vis(p.idx, e):
				var kb := [e.type, e.tx, e.ty, e.w, e.h, tick, e.x, e.y]
				if v2:
					kb.append(e.doctrine)    # v2: a lab's doctrine is remembered once seen
				p.known[e.id] = kb
		var gone: Array = []
		for id in p.known:
			if not ents.has(id) or not ents[id].alive or ents[id].owner == p.idx:
				var kb: Array = p.known[id]
				if vis[_tile_of_p(kb[6], kb[7], p.idx)] != 0:
					gone.append(id)
		for id in gone:
			p.known.erase(id)


## v2 vision extras for player p: owned masts and active sweeps (expired sweeps are dropped here).
func _fog_extra_v2(p: Player, vis: PackedByteArray, ex: PackedByteArray) -> void:
	for m: Mast in masts:
		if m.owner == p.idx:
			_stamp(vis, ex, m.ty * W + m.tx, _mast_rule("vision", 6000) / MT)
	if p.reveals.is_empty():
		return
	var keep: Array = []
	for rv in p.reveals:
		if int(rv[3]) > tick:
			keep.append(rv)
			_stamp(vis, ex, _tile_of_p(int(rv[0]), int(rv[1]), p.idx), int(rv[2]) / MT)
	p.reveals = keep


## Mark a radius-r tile disc around tile index ct as visible and explored.
func _stamp(vis: PackedByteArray, ex: PackedByteArray, ct: int, r: int) -> void:
	var cx := ct % W
	var cy := ct / W
	var hws := _circle(r)
	for j in hws.size():
		var yy := cy - r + j
		if yy < 0 or yy >= H:
			continue
		var hw := hws[j]
		var row := yy * W
		var k := row + maxi(cx - hw, 0)
		var kend := row + mini(cx + hw, W - 1)
		while k <= kend:
			vis[k] = 1
			ex[k] = 1
			k += 1


## v2 sensors: an enemy detects a sensor while one of its units or buildings is within the
## sensor's stealth_radius (centre to centre). Recomputed at the fog cadence; read by _vis/_acquire.
func _detect_sensors() -> void:
	for s: Ent in _order:
		if not s.alive or s.stealth <= 0:
			continue
		var det := 0
		var r2 := s.stealth * s.stealth
		for e: Ent in _order:
			if not e.alive or e.owner < 0 or e.owner == s.owner or ((det >> e.owner) & 1) == 1:
				continue
			if e.kind == K_RESOURCE:
				continue
			var dx := e.x - s.x
			var dy := e.y - s.y
			if dx * dx + dy * dy <= r2:
				det |= 1 << e.owner
		s.det = det


func _vis(p: int, e: Ent) -> bool:
	if _omni_p >= 0 and _omni_p == p:
		return true
	if e.stealth > 0 and e.owner != p and ((e.det >> p) & 1) == 0:
		return false
	var v: PackedByteArray = players[p].visible
	if e.kind == K_UNIT:
		return v[_tile_of_p(e.ox, e.oy, p)] != 0
	if v[_tile_of_p(e.x, e.y, p)] != 0:
		return true
	var x1 := e.tx + e.w - 1
	var y1 := e.ty + e.h - 1
	return v[e.ty * W + e.tx] != 0 or v[e.ty * W + x1] != 0 or v[y1 * W + e.tx] != 0 or v[y1 * W + x1] != 0


func is_visible_to(p: int, id: int) -> bool:
	var e: Ent = ents.get(id)
	if e == null or not e.alive:
		return _mast_ids.has(id)    # v2 masts are public map objects (v1: always false here)
	if p < 0 or e.owner == p:
		return true
	if e.kind == K_RESOURCE:
		return players[p].explored[e.ty * W + e.tx] != 0
	return _vis(p, e)


# ================================================================ view / observe

func _ent_dict(e: Ent) -> Dictionary:
	var d := {
		"id": e.id, "owner": e.owner, "kind": KIND_NAMES[e.kind], "type": e.type,
		"x": float(e.x) / MT, "y": float(e.y) / MT, "hp": e.hp, "max_hp": e.max_hp,
		"facing": atan2(float(e.fy), float(e.fx)) if e.kind == K_UNIT else 0.0,
		"state": STATE_NAMES[e.state], "target": e.target, "progress": 1.0, "carrying": e.carrying,
		"faction": e.faction,
	}
	if e.kind == K_BUILDING:
		d["progress"] = float(e.bprog) / float(e.btotal) if not e.done else 1.0
		d["tx"] = e.tx
		d["ty"] = e.ty
		d["w"] = e.w
		d["h"] = e.h
		d["queue"] = e.queue.duplicate()
		d["train_progress"] = float(e.qprog) / float(_train_ticks(e.owner, e.faction, e.queue[0])) if not e.queue.is_empty() else 0.0
		d["state"] = STATE_NAMES[S_CONSTRUCTING] if not e.done else (STATE_NAMES[S_TRAINING] if not e.queue.is_empty() else "idle")
		if v2:
			if e.rtech != "":
				d["research"] = e.rtech
				d["research_progress"] = float(e.rprog) / float(maxi(1, e.rtotal))
			if e.doctrine != "":
				d["doctrine"] = e.doctrine
			if e.jammed_until > tick:
				d["jammed"] = true
			if e.stealth > 0:
				d["stealth"] = true
	elif e.kind == K_RESOURCE:
		d["amount"] = e.amount
		d["state"] = "idle"
		d["tx"] = e.tx
		d["ty"] = e.ty
		d["w"] = 1
		d["h"] = 1
		if v2 and e.yld != 100:
			d["yield_pct"] = e.yld
	else:
		d["radius"] = float(e.radius) / MT
		d["slowed"] = e.slowed_until > tick
		d["order"] = ORDER_NAMES[e.order]
		if v2:
			if e.flying:
				d["flying"] = true
			if e.waiting:
				d["waiting"] = true
	return d


## v2 view() entity for a mast (public state, shown to every player).
func _mast_dict(m: Mast) -> Dictionary:
	return {
		"id": m.id, "owner": m.owner, "kind": "mast", "type": "mast",
		"x": float(m.x) / MT, "y": float(m.y) / MT, "hp": 0, "max_hp": 0, "facing": 0.0,
		"state": "contested" if m.contested else "idle", "target": -1,
		"progress": float(m.progress) / float(maxi(1, _mast_rule("capture_ticks", 300))),
		"capturer": m.capturer, "contested": m.contested, "carrying": 0, "faction": "",
		"tx": m.tx, "ty": m.ty, "w": 1, "h": 1,
	}


func _view(p: int) -> Dictionary:
	var out: Array = []
	var ex: PackedByteArray = _all_visible if p < 0 else players[p].explored
	for e: Ent in _order:
		if not e.alive:
			continue
		if p < 0 or e.owner == p:
			out.append(_ent_dict(e))
		elif e.kind == K_RESOURCE:
			if ex[e.ty * W + e.tx] != 0:
				out.append(_ent_dict(e))
		elif _vis(p, e):
			out.append(_ent_dict(e))
	if p >= 0:
		var pl: Player = players[p]
		for id in pl.known:
			var e: Ent = ents.get(id)
			if e != null and e.alive and _vis(p, e):
				continue
			var kb: Array = pl.known[id]
			out.append({"id": id, "owner": 1 - p, "kind": "building", "type": kb[0], "x": float(kb[6]) / MT, "y": float(kb[7]) / MT,
				"tx": kb[1], "ty": kb[2], "w": kb[3], "h": kb[4], "hp": -1, "max_hp": -1, "facing": 0.0, "state": "idle",
				"target": -1, "progress": 1.0, "carrying": 0, "ghost": true, "last_seen_tick": kb[5]})
			if kb.size() > 8 and String(kb[8]) != "":
				out[out.size() - 1]["doctrine"] = kb[8]
	if v2:
		for m: Mast in masts:
			out.append(_mast_dict(m))
	return {
		"tick": tick,
		"entities": out,
		"visible": _all_visible if p < 0 else players[p].visible,
		"explored": _all_visible if p < 0 else players[p].explored,
		"width": W, "height": H,
	}


func _clock(t: int) -> String:
	var s := t / TICKS_PER_SEC
	return "%02d:%02d" % [s / 60, s % 60]


func _bld_obs(b: Ent) -> Dictionary:
	var q: Array = []
	for i in b.queue.size():
		var ut: String = b.queue[i]
		var tt := _train_ticks(b.owner, b.faction, ut)
		q.append({"unit": ut, "left_ticks": tt - b.qprog if i == 0 else tt})
	var d := {"id": b.id, "type": b.type, "x": _f1(b.x), "y": _f1(b.y), "tile": [b.tx, b.ty], "hp": b.hp, "max_hp": b.max_hp, "done": b.done, "queue": q}
	if not b.done:
		d["progress"] = b.bprog * 100 / b.btotal
	if b.rally_set:
		d["rally"] = {"x": _f1(b.rally_x), "y": _f1(b.rally_y)}
	if v2:
		if not b.done:
			# the worker building it, or null: an unattended site can be resumed with build
			var bu := _site_builder(b)
			d["builder"] = bu if bu != -1 else null
		if b.rtech != "":
			d["researching"] = {"tech": b.rtech, "left_ticks": b.rtotal - b.rprog}
		if b.doctrine != "":
			d["doctrine"] = b.doctrine
		if b.jammed_until > tick:
			d["jammed"] = true
		if _has_ability(b):
			d["ability"] = b.ability
			d["ability_ready_in"] = maxi(0, b.ab_ready - tick)
	return d


func _unit_obs(u: Ent) -> Dictionary:
	var d := {"id": u.id, "type": u.type, "x": _f1(u.x), "y": _f1(u.y), "hp": u.hp, "max_hp": u.max_hp,
		"state": STATE_NAMES[u.state], "orders": ORDER_NAMES[u.order]}
	if u.target != -1:
		d["target"] = u.target
	if u.carry_cap > 0:
		d["carrying"] = u.carrying
		if u.order == O_GATHER:
			d["target"] = u.gnode
	if v2:
		if _has_ability(u):
			d["ability"] = u.ability
			d["ability_ready_in"] = maxi(0, maxi(u.ab_ready, players[u.owner].ability_ready if u.ab_pcd > 0 else 0) - tick)
	elif u.ability != "":
		d["ability"] = u.ability
		d["ability_ready_in"] = maxi(0, maxi(u.ab_ready, players[u.owner].ability_ready) - tick)
	if u.slowed_until > tick:
		d["slowed"] = true
	if v2:
		if u.waiting and u.order == O_GATHER:
			d["waiting"] = true
		if u.flying:
			d["flying"] = true
	return d


func _observe(p: int) -> Dictionary:
	var pl: Player = players[p]
	var en: int = 1 - p
	var hq = null
	var blds: Array = []
	var units: Array = []
	var unit_ents: Array = []
	var enemies: Array = []
	var resources: Array = []
	var idle_workers: Array = []
	var idle_blds: Array = []
	var army := 0
	var threats := 0
	var hq_ent: Ent = null
	var has_worker := false
	var train: Dictionary = {}
	var omni := _omni_p == p
	var waiting_ws: Array = []
	for e: Ent in _order:
		if not e.alive:
			continue
		if e.owner == p:
			if e.kind == K_BUILDING:
				if e.type == "hq" and hq == null:
					hq = _bld_obs(e)
					hq_ent = e
				else:
					blds.append(_bld_obs(e))
				if v2:
					if e.done and not e.trains.is_empty():
						var tl := _trainable(p, e)
						if not tl.is_empty():
							train[str(e.id)] = tl
							if e.queue.is_empty():
								idle_blds.append(e.id)
				elif e.done and not e.trains.is_empty():
					train[str(e.id)] = e.trains.duplicate()
					if e.queue.is_empty():
						idle_blds.append(e.id)
			else:
				unit_ents.append(e)
				if e.type == "worker":
					has_worker = true
					if e.order == O_IDLE:
						idle_workers.append(e.id)
					elif v2 and e.waiting and e.order == O_GATHER:
						waiting_ws.append(e.id)
				else:
					army += e.pop
	for e: Ent in _order:
		if not e.alive:
			continue
		if e.kind == K_RESOURCE:
			if omni or pl.explored[e.ty * W + e.tx] != 0:
				var rd := {"id": e.id, "type": e.type, "x": _f1(e.x), "y": _f1(e.y), "amount": e.amount}
				if v2 and e.yld != 100:
					rd["yield_pct"] = e.yld
				resources.append(rd)
		elif e.owner == en and _vis(p, e):
			var d := {"id": e.id, "type": e.type, "x": _f1(e.x), "y": _f1(e.y), "hp": e.hp, "max_hp": e.max_hp, "owner": e.owner}
			if e.kind == K_BUILDING:
				d["kind"] = "building"
			if v2:
				if e.doctrine != "":
					d["doctrine"] = e.doctrine
				if e.jammed_until > tick:
					d["jammed"] = true
				if e.flying:
					d["flying"] = true
			enemies.append(d)
			if hq_ent != null and e.kind == K_UNIT and e.dmg > 0 and _dist_to(e, hq_ent) <= 12 * MT:
				threats += 1
	if unit_ents.size() > obs_group_over:
		var groups := {}
		for e: Ent in unit_ents:
			if not groups.has(e.type):
				groups[e.type] = {"type": e.type, "count": 0, "ids": [], "sx": 0, "sy": 0, "hp": 0, "max_hp": 0, "states": {}}
			var g: Dictionary = groups[e.type]
			g["count"] += 1
			g["ids"].append(e.id)
			g["sx"] += e.x
			g["sy"] += e.y
			g["hp"] += e.hp
			g["max_hp"] += e.max_hp
			var sn: String = STATE_NAMES[e.state]
			g["states"][sn] = g["states"].get(sn, 0) + 1
		for k in groups:
			var g: Dictionary = groups[k]
			units.append({"type": g["type"], "count": g["count"], "ids": g["ids"],
				"center": [_f1(g["sx"] / g["count"]), _f1(g["sy"] / g["count"])],
				"hp_pct": g["hp"] * 100 / maxi(1, g["max_hp"]), "states": g["states"]})
	else:
		for e: Ent in unit_ents:
			units.append(_unit_obs(e))
	var known: Array = []
	if omni:
		for e: Ent in _order:
			if e.alive and e.owner == en and e.kind == K_BUILDING:
				var kd := {"id": e.id, "type": e.type, "x": _f1(e.x), "y": _f1(e.y), "last_seen_tick": tick}
				if v2 and e.doctrine != "":
					kd["doctrine"] = e.doctrine
				known.append(kd)
	else:
		for id in pl.known:
			var kb: Array = pl.known[id]
			known.append({"id": id, "type": kb[0], "x": _f1(kb[6]), "y": _f1(kb[7]), "last_seen_tick": kb[5]})
			if kb.size() > 8 and String(kb[8]) != "":
				known[known.size() - 1]["doctrine"] = kb[8]
	var can_build: Array = []
	if has_worker:
		if v2:
			can_build = _can_build_v2(p)
		else:
			for bt in BUILD_TYPES:
				var req := String(bdata[bt].get("requires", ""))
				if req == "" or _has_done(p, req):
					can_build.append(bt)
	var spots := {}
	if hq_ent != null and not can_build.is_empty():
		if v2:
			spots = _build_spots_v2(p, hq_ent, can_build)
		else:
			spots = {"3x3": _build_spots(p, hq_ent, 3, 3, 3)}
	var evs: Array = []
	var since := tick - 200
	for nt in pl.notes:
		if int(nt[0]) >= since:
			evs.append(nt[1])
	if evs.size() > 12:
		evs = evs.slice(evs.size() - 12)
	var o := {
		"tick": tick, "clock": _clock(tick), "you": p, "faction": pl.faction,
		"map": {"name": map_name, "w": W, "h": H, "your_start": [pl.start_x, pl.start_y],
			"enemy_start": [players[en].start_x, players[en].start_y]},
		"resources": {"brass": pl.brass, "pop": _pop_used(p), "pop_cap": pop_cap(p)},
		"last_decision": pl.last_decision,
		"own": {"hq": hq, "buildings": blds, "units": units},
		"visible_enemies": enemies,
		"visible_resources": resources,
		"known_enemy_buildings": known,
		"summary": {"own_army_supply": army, "idle_workers": idle_workers, "idle_buildings": idle_blds, "threats_near_hq": threats},
		"available": {"train": train, "build": can_build, "build_spots": spots},
		"events": evs,
	}
	if v2:
		return _observe_v2(p, o, waiting_ws, omni)
	return o


## v2 observation (spec-v2 §7): the v1 shape plus ruleset, pop_max, bases, tech, masts,
## mast_hold, summary.waiting_workers, available.research and available.expansions.
func _observe_v2(p: int, o: Dictionary, waiting_ws: Array, omni: bool) -> Dictionary:
	var pl: Player = players[p]
	var en := 1 - p
	o["resources"]["pop_max"] = int(rules.get("pop_max", 60))
	o["summary"]["waiting_workers"] = waiting_ws
	o["available"]["research"] = _available_research(p)
	o["available"]["expansions"] = _expansions(p, omni)
	var res: Array = []
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.rtech != "":
			res.append({"tech": e.rtech, "building": e.id, "left_ticks": e.rtotal - e.rprog})
	var doc := _doctrine_of(p)
	var ms: Array = []
	var ct := maxi(1, _mast_rule("capture_ticks", 300))
	for m: Mast in masts:
		ms.append({"id": m.id, "x": _f1(m.x), "y": _f1(m.y), "owner": _rel(m.owner, p), "progress": m.progress * 100 / ct,
			"capturing": null if m.capturer < 0 else _rel(m.capturer, p), "contested": m.contested})
	return {
		"tick": o["tick"], "clock": o["clock"], "ruleset": "v2", "you": o["you"], "faction": o["faction"], "map": o["map"],
		"resources": o["resources"],
		"last_decision": o["last_decision"],
		"own": o["own"],
		"bases": _bases(p, omni),
		"tech": {"done": pl.tech_done.duplicate(), "researching": res, "doctrine": doc if doc != "" else null},
		"visible_enemies": o["visible_enemies"],
		"visible_resources": o["visible_resources"],
		"known_enemy_buildings": o["known_enemy_buildings"],
		"masts": ms,
		"mast_hold": {"you": pl.mast_hold, "enemy": players[en].mast_hold, "need": _mast_rule("victory_ticks", 0),
			"majority": masts.size() / 2 + 1 if not masts.is_empty() else 0},
		"summary": o["summary"],
		"available": o["available"],
		"events": o["events"],
	}


func _rel(owner: int, p: int) -> String:
	if owner < 0:
		return "none"
	return "you" if owner == p else "enemy"


## v2: unit types building b can train now (tech-gated units only once their tech is done).
func _trainable(p: int, b: Ent) -> Array:
	var out: Array = []
	for ut in b.trains:
		if _tech_ok(p, String(udata[ut][b.faction].get("requires_tech", ""))):
			out.append(ut)
	return out


## v2: building types this player can place now (faction has the type, requirement finished,
## below max_count).
func _can_build_v2(p: int) -> Array:
	var out: Array = []
	var f: String = players[p].faction
	for bt in build_types:
		var bd: Dictionary = bdata[bt]
		if not bd.has(f):
			continue
		var req := String(bd.get("requires", ""))
		if req != "" and not _has_done(p, req):
			continue
		var mc := int(bd.get("max_count", 0))
		if mc > 0 and _count_own(p, bt) >= mc:
			continue
		out.append(bt)
	return out


## v2: {"<building id>": [techs startable now]} (all rules except brass).
func _available_research(p: int) -> Dictionary:
	var out := {}
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_BUILDING and e.done and e.rtech == "" and not e.researches.is_empty():
			var lst: Array = []
			for t in e.researches:
				if _research_error(p, e, String(t), {}, false).is_empty():
					lst.append(t)
			if not lst.is_empty():
				out[str(e.id)] = lst
	return out


## v2: own finished drop-offs with the nodes within rules.base_radius_tiles of their centre.
## miners = own workers gathering from those nodes; waiting = the ones queued for a slot.
func _bases(p: int, omni: bool) -> Array:
	var br := int(rules.get("base_radius_tiles", 10)) * MT
	var ex: PackedByteArray = players[p].explored
	var per_node := {}
	for e: Ent in _order:
		if e.alive and e.owner == p and e.kind == K_UNIT and e.order == O_GATHER:
			var a: Array = per_node.get(e.gnode, [0, 0])
			a[0] += 1
			if e.waiting:
				a[1] += 1
			per_node[e.gnode] = a
	var out: Array = []
	for b: Ent in _order:
		if not (b.alive and b.owner == p and b.kind == K_BUILDING and b.dropoff and b.done):
			continue
		var nodes := 0
		var left := 0
		var miners := 0
		var waiting := 0
		for n: Ent in _order:
			if n.alive and n.kind == K_RESOURCE and n.amount > 0 and (omni or ex[n.ty * W + n.tx] != 0):
				var dx := n.x - b.x
				var dy := n.y - b.y
				if dx * dx + dy * dy <= br * br:
					nodes += 1
					left += n.amount
					var a: Array = per_node.get(n.id, [0, 0])
					miners += a[0]
					waiting += a[1]
		out.append({"id": b.id, "type": b.type, "x": _f1(b.x), "y": _f1(b.y), "nodes": nodes, "brass_left": left, "miners": miners, "waiting": waiting})
	return out


## v2: explored map sites: {x, y (depot top-left), kind, nodes, brass_left, taken: "you"|"enemy"|null}.
## taken = a drop-off of that side within 6 tiles (own: any, incl. under construction; enemy:
## remembered in known_enemy_buildings).
func _expansions(p: int, omni: bool) -> Array:
	var out: Array = []
	if sites.is_empty():
		return out
	var br := int(rules.get("base_radius_tiles", 10)) * MT
	var dw := int(bdata.get("depot", {}).get("w", 3))
	var dh := int(bdata.get("depot", {}).get("h", 3))
	var pl: Player = players[p]
	var ex: PackedByteArray = pl.explored
	var tk := EXPANSION_TAKEN_MT * EXPANSION_TAKEN_MT
	for s in sites:
		var sx: int = s["x"] * MT + dw * MT / 2
		var sy: int = s["y"] * MT + dh * MT / 2
		var ct := clampi(int(s["y"]) + dh / 2, 0, H - 1) * W + clampi(int(s["x"]) + dw / 2, 0, W - 1)
		if not omni and ex[ct] == 0:
			continue
		# nodes are counted around the depot centre; a home site counts its side's whole home
		# mineral line, i.e. around the nearer start's HQ centre (docs/maps.md)
		var nx := sx
		var ny := sy
		if String(s["kind"]) == "home":
			var q := 0
			var ax: int = players[0].start_x * MT - sx
			var ay: int = players[0].start_y * MT - sy
			var bx: int = players[1].start_x * MT - sx
			var by: int = players[1].start_y * MT - sy
			if bx * bx + by * by < ax * ax + ay * ay:
				q = 1
			nx = players[q].start_x * MT
			ny = players[q].start_y * MT
		var nodes := 0
		var left := 0
		for n: Ent in _order:
			if n.alive and n.kind == K_RESOURCE and n.amount > 0 and (omni or ex[n.ty * W + n.tx] != 0):
				var dx := n.x - nx
				var dy := n.y - ny
				if dx * dx + dy * dy <= br * br:
					nodes += 1
					left += n.amount
		var taken = null
		for e: Ent in _order:
			if e.alive and e.kind == K_BUILDING and e.dropoff and (e.owner == p or (omni and e.owner == 1 - p)):
				var dx := e.x - sx
				var dy := e.y - sy
				if dx * dx + dy * dy <= tk:
					taken = "you" if e.owner == p else "enemy"
					if e.owner == p:
						break
		if taken == null and not omni:
			for id in pl.known:
				var kb: Array = pl.known[id]
				if bool(bdata.get(kb[0], {}).get("dropoff", false)):
					var dx: int = kb[6] - sx
					var dy: int = kb[7] - sy
					if dx * dx + dy * dy <= tk:
						taken = "enemy"
						break
		out.append({"x": s["x"], "y": s["y"], "kind": s["kind"], "nodes": nodes, "brass_left": left, "taken": taken})
	return out


## v2 build spots: "3x3" near the HQ as in v1, and "2x2" valid turret spots near your anchors.
## Tiles under enemy sensors you have not detected count as open, so the list never reveals them.
func _build_spots_v2(p: int, hq_ent: Ent, can_build: Array) -> Dictionary:
	var hidden := {}
	for e: Ent in _order:
		if e.alive and e.stealth > 0 and e.owner != p and not _vis(p, e):
			for yy in range(e.ty, e.ty + e.h):
				for xx in range(e.tx, e.tx + e.w):
					hidden[yy * W + xx] = true
	var out := {"3x3": _spots_near(p, hq_ent, 3, 3, 3, 4, 12, hidden, "", [])}
	if can_build.has("turret"):
		var at: Array = bdata["turret"].get("anchor_types", ["hq"])
		var lst: Array = []
		for e: Ent in _order:
			if lst.size() >= 3:
				break
			if e.alive and e.owner == p and e.kind == K_BUILDING and e.done and at.has(e.type):
				_spots_near(p, e, 2, 2, 3, 3, 8, hidden, "turret", lst)
		out["2x2"] = lst
	return out


## v1 _build_spots generalised, mirror-fair: rings r0..r1 around anchor b, biased toward the map
## centre, with a 1-tile walkway; `hidden` tiles count as open; anchor_type != "" also applies its
## anchor rule. Player 1 searches in the mirrored frame (point symmetry), so on a symmetric state its
## spots are exactly the mirror of player 0's (the v1 _build_spots, kept unchanged for v1, puts
## player 1's spots one tile further out). Appends to `out` (dedup) until it holds n spots.
func _spots_near(p: int, b: Ent, bw: int, bh: int, n: int, r0: int, r1: int, hidden: Dictionary, anchor_type: String, out: Array) -> Array:
	if out.size() >= n:
		return out
	var mir := p == 1
	var cx := (W - b.w - b.tx if mir else b.tx) + b.w / 2
	var cy := (H - b.h - b.ty if mir else b.ty) + b.h / 2
	var ex: PackedByteArray = players[p].explored
	var dirx := 1 if cx < W / 2 else -1
	var diry := 1 if cy < H / 2 else -1
	for r in range(r0, r1 + 1):
		for k in range(-r, r + 1):
			for side in 2:
				var tx: int
				var ty: int
				if side == 0:
					tx = cx + dirx * r - (bw / 2)
					ty = cy + k * diry - (bh / 2)
				else:
					tx = cx + k * dirx - (bw / 2)
					ty = cy + diry * r - (bh / 2)
				if mir:
					tx = W - bw - tx
					ty = H - bh - ty
				if tx < 1 or ty < 1 or tx + bw + 1 > W or ty + bh + 1 > H:
					continue
				var ok := true
				for yy in range(ty - 1, ty + bh + 1):
					for xx in range(tx - 1, tx + bw + 1):
						var kk := yy * W + xx
						if (block[kk] != 0 and not hidden.has(kk)) or ex[kk] == 0:
							ok = false
							break
					if not ok:
						break
				if ok and anchor_type != "" and not _anchored(p, anchor_type, tx, ty):
					ok = false
				if ok:
					var dup := false
					for sp in out:
						if absi(sp[0] - tx) < bw + 1 and absi(sp[1] - ty) < bh + 1:
							dup = true
					if not dup:
						out.append([tx, ty])
						if out.size() >= n:
							return out
	return out


## Suggest up to n valid top-left placements for a bw x bh building near the HQ (keeps a 1-tile
## walkway around the footprint and avoids hugging brass nodes).
func _build_spots(p: int, hq: Ent, bw: int, bh: int, n: int) -> Array:
	var out: Array = []
	var cx := hq.tx + hq.w / 2
	var cy := hq.ty + hq.h / 2
	var ex: PackedByteArray = players[p].explored
	# bias toward the map centre (away from the corner the HQ sits in)
	var dirx := 1 if cx < W / 2 else -1
	var diry := 1 if cy < H / 2 else -1
	for r in range(4, 13):
		for k in range(-r, r + 1):
			for side in 2:
				var tx: int
				var ty: int
				if side == 0:
					tx = cx + dirx * r - (bw / 2)
					ty = cy + k * diry - (bh / 2)
				else:
					tx = cx + k * dirx - (bw / 2)
					ty = cy + diry * r - (bh / 2)
				if tx < 1 or ty < 1 or tx + bw + 1 > W or ty + bh + 1 > H:
					continue
				var ok := true
				for yy in range(ty - 1, ty + bh + 1):
					for xx in range(tx - 1, tx + bw + 1):
						var kk := yy * W + xx
						if block[kk] != 0 or ex[kk] == 0:
							ok = false
							break
					if not ok:
						break
				if ok:
					var dup := false
					for s in out:
						if absi(s[0] - tx) < bw + 1 and absi(s[1] - ty) < bh + 1:
							dup = true
					if not dup:
						out.append([tx, ty])
						if out.size() >= n:
							return out
	return out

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

const TYPE_CODES := {"worker": 1, "infantry": 2, "tank": 3, "hq": 10, "barracks": 11, "factory": 12, "brass_node": 20}
const UNIT_TYPES := ["worker", "infantry", "tank"]
const BUILD_TYPES := ["barracks", "factory"]
const TOOLS := ["move", "attack", "attack_move", "stop", "gather", "build", "train", "cancel", "set_rally", "use_ability", "group", "wait", "note"]

const DATA_DIR := "res://data/"
const PATH_BUDGET_PER_TICK := 4    # A* searches per player per tick (per player, so id order gives no side an edge)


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

static var _json_cache := {}


# ================================================================ API

func _init(cfg: Dictionary = {}) -> void:
	config = cfg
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
	if _winner == -1 and t + 1 >= max_ticks:
		_decide_by_hp()
	if t % 100 == 0:
		_prune_events()
	tick = t + 1


## Validate + queue a command. apply_tick -1 = next step. Returns {"ok":bool, "error":String?}.
func submit(player: int, cmd: Dictionary, apply_tick: int = -1) -> Dictionary:
	if player != 0 and player != 1:
		return _err("bad_args", "player must be 0 or 1")
	var tool = cmd.get("tool", cmd.get("name", ""))
	if not (tool is String) or not TOOLS.has(tool):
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
	for p: Player in players:
		hsh = _mix(hsh, p.brass)
		hsh = _mix(hsh, p.resources_gathered)
		hsh = _mix(hsh, p.kills)
		hsh = _mix(hsh, p.known.size())
		hsh = _mix(hsh, p.ability_ready)
	hsh = _mix(hsh, _projs.size())
	for pr: Proj in _projs:
		hsh = _mix(hsh, pr.impact)
		hsh = _mix(hsh, pr.target)
		hsh = _mix(hsh, pr.dmg)
	hsh = _mix(hsh, _queue.size())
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
		return String(udata[type][faction].get("name", type))
	if bdata.has(type):
		return String(bdata[type][faction].get("name", type))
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
		block[e.ty * W + e.tx] = 3
		_add_ent(e)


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
	for yy in range(ty, ty + b.h):
		for xx in range(tx, tx + b.w):
			block[yy * W + xx] = 2
	if type == "hq":
		players[owner].hq_alive += 1
	_add_ent(b)
	_evict_units(b)
	return b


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
		if not e.alive or e.kind != K_UNIT:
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
			if not (b is String) or not BUILD_TYPES.has(b):
				return "building must be one of %s" % [BUILD_TYPES]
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
			if not (ut is String) or not UNIT_TYPES.has(ut):
				return "unit must be one of %s" % [UNIT_TYPES]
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
	return n


func _ent_err(id: int) -> String:
	if ents.has(id) and ents[id].alive:
		return ""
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
	return int(rules.get("pop_cap", 40))


## Placement error code ("" = ok) for building `type` with top-left (tx,ty) for player p.
func placement_error(p: int, type: String, tx: int, ty: int) -> String:
	if not bdata.has(type):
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
	return ""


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
	return _err("bad_tool")


## Reservations of this player's queued-but-not-yet-applied commands (submit-time validation only).
func _pending(p: int) -> Dictionary:
	var cost := 0
	var pop := 0
	var q := {}
	var rects: Array = []
	var fac: String = players[p].faction
	for it in _queue:
		if it[2] != p:
			continue
		var c: Dictionary = it[3]
		if c["tool"] == "train":
			var st: Dictionary = udata[c["unit"]][fac]
			cost += int(st["cost"]) * int(c["count"])
			pop += int(st["pop"]) * int(c["count"])
			q[c["building"]] = int(q.get(c["building"], 0)) + int(c["count"])
		elif c["tool"] == "build":
			cost += int(bdata[c["building"]][fac]["cost"])
			rects.append([c["x"], c["y"], int(bdata[c["building"]]["w"]), int(bdata[c["building"]]["h"])])
	return {"cost": cost, "pop": pop, "q": q, "rects": rects}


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
	var gt0 := _tile_of_p(gx, gy, owner)
	var gtx := gt0 % W
	var gty := gt0 / W
	if block[gty * W + gtx] != 0:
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
				if is_blocked(xx, yy):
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
	elif point_goal:
		wp.append(u.gx)
		wp.append(u.gy)
	u.path = wp
	u.path_i = 0


## Follow the current path. Returns true when the destination has been reached (or no path).
func _advance(u: Ent) -> bool:
	if u.need_path:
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


# ================================================================ unit logic

func _update_unit(u: Ent) -> void:
	if u.cd > 0:
		u.cd -= 1
	u.state = S_IDLE
	# --- current combat target
	if u.target != -1 and u.order != O_ABILITY:
		var t: Ent = ents.get(u.target)
		if t == null or not t.alive or t.owner == u.owner or t.owner < 0 or not _vis(u.owner, t) \
				or (u.order == O_IDLE and _dist_to(u, t) > u.vision):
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
			var rt := maxi(0, u.rng / MT - 1)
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
				var d := _center_dist(u, e) if units_only else _dist_to(u, e)
				if d > radius:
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
		if t.kind == K_BUILDING:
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
						total += _damage(e, sd, pr.owner, pr.src)
	_event("hit", ix, iy, {"from": pr.src, "to": pr.target, "unit_type": pr.utype, "owner": pr.owner, "damage": total, "splash": float(pr.splash) / MT})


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
	var a0: bool = players[0].hq_alive > 0
	var a1: bool = players[1].hq_alive > 0
	if not a0 and not a1:
		_winner = 2
	elif not a0:
		_winner = 1
	elif not a1:
		_winner = 0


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
		_event("alert", 0, 0, {"owner": -1, "reason": "elimination"})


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
	else:
		u.gphase = G_TO_NODE
		var nd: Ent = ents[nid]
		_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)


func _nearest_drop(u: Ent) -> Ent:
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


func _gather(u: Ent) -> void:
	match u.gphase:
		G_TO_NODE:
			var nd: Ent = ents.get(u.gnode)
			if nd == null or not nd.alive:
				nd = _nearest_node(u, u.x, u.y)
				if nd == null:
					_set_idle(u)
					return
				u.gnode = nd.id
				_set_dest(u, nd.x, nd.y, nd.tx - 1, nd.ty - 1, nd.tx + 1, nd.ty + 1)
			if _dist_to(u, nd) <= int(rules.get("gather_range", 1300)):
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
		G_TO_DROP:
			var hq := _nearest_drop(u)
			if hq == null:
				_set_idle(u)
				return
			if _dist_to(u, hq) <= int(rules.get("deposit_range", 900)):
				var pl: Player = players[u.owner]
				pl.brass += u.carrying
				pl.resources_gathered += u.carrying
				_event("deposit", u.x, u.y, {"from": u.id, "to": hq.id, "owner": u.owner, "damage": u.carrying})
				u.carrying = 0
				u.gphase = G_TO_NODE
				var nd: Ent = ents.get(u.gnode)
				if nd == null or not nd.alive:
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
			_set_idle(u)
		return
	if u.path_i >= u.path.size() and not u.need_path:
		_set_dest(u, b.x, b.y, b.tx - 1, b.ty - 1, b.tx + b.w, b.ty + b.h)
	_advance(u)


func _ability(u: Ent) -> void:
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


# ---------------------------------------------------------------- buildings

func _update_building(b: Ent) -> void:
	if not b.done:
		b.state = S_CONSTRUCTING
		return
	if b.dmg > 0:
		_turret(b)
	if b.queue.is_empty():
		b.state = S_IDLE
		return
	b.state = S_TRAINING
	b.qprog += 1
	var ut: String = b.queue[0]
	var st: Dictionary = udata[ut][b.faction]
	if b.qprog < int(st["train_ticks"]):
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
		if e.alive and e.kind == K_UNIT and e.order != O_GATHER and e.state != S_BUILDING:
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
		p.visible = vis
		p.explored = ex
		# remember enemy buildings
		for e: Ent in _order:
			if e.alive and e.kind == K_BUILDING and e.owner != p.idx and _vis(p.idx, e):
				p.known[e.id] = [e.type, e.tx, e.ty, e.w, e.h, tick, e.x, e.y]
		var gone: Array = []
		for id in p.known:
			if not ents.has(id) or not ents[id].alive or ents[id].owner == p.idx:
				var kb: Array = p.known[id]
				if vis[_tile_of_p(kb[6], kb[7], p.idx)] != 0:
					gone.append(id)
		for id in gone:
			p.known.erase(id)


func _vis(p: int, e: Ent) -> bool:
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
		return false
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
		d["train_progress"] = float(e.qprog) / float(udata[e.queue[0]][e.faction]["train_ticks"]) if not e.queue.is_empty() else 0.0
		d["state"] = STATE_NAMES[S_CONSTRUCTING] if not e.done else (STATE_NAMES[S_TRAINING] if not e.queue.is_empty() else "idle")
	elif e.kind == K_RESOURCE:
		d["amount"] = e.amount
		d["state"] = "idle"
		d["tx"] = e.tx
		d["ty"] = e.ty
		d["w"] = 1
		d["h"] = 1
	else:
		d["radius"] = float(e.radius) / MT
		d["slowed"] = e.slowed_until > tick
		d["order"] = ORDER_NAMES[e.order]
	return d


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
		var tt := int(udata[ut][b.faction]["train_ticks"])
		q.append({"unit": ut, "left_ticks": tt - b.qprog if i == 0 else tt})
	var d := {"id": b.id, "type": b.type, "x": _f1(b.x), "y": _f1(b.y), "tile": [b.tx, b.ty], "hp": b.hp, "max_hp": b.max_hp, "done": b.done, "queue": q}
	if not b.done:
		d["progress"] = b.bprog * 100 / b.btotal
	if b.rally_set:
		d["rally"] = {"x": _f1(b.rally_x), "y": _f1(b.rally_y)}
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
	if u.ability != "":
		d["ability"] = u.ability
		d["ability_ready_in"] = maxi(0, maxi(u.ab_ready, players[u.owner].ability_ready) - tick)
	if u.slowed_until > tick:
		d["slowed"] = true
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
				if e.done and not e.trains.is_empty():
					train[str(e.id)] = e.trains.duplicate()
					if e.queue.is_empty():
						idle_blds.append(e.id)
			else:
				unit_ents.append(e)
				if e.type == "worker":
					has_worker = true
					if e.order == O_IDLE:
						idle_workers.append(e.id)
				else:
					army += e.pop
	for e: Ent in _order:
		if not e.alive:
			continue
		if e.kind == K_RESOURCE:
			if pl.explored[e.ty * W + e.tx] != 0:
				resources.append({"id": e.id, "type": e.type, "x": _f1(e.x), "y": _f1(e.y), "amount": e.amount})
		elif e.owner == en and _vis(p, e):
			var d := {"id": e.id, "type": e.type, "x": _f1(e.x), "y": _f1(e.y), "hp": e.hp, "max_hp": e.max_hp, "owner": e.owner}
			if e.kind == K_BUILDING:
				d["kind"] = "building"
			enemies.append(d)
			if hq_ent != null and e.kind == K_UNIT and e.dmg > 0 and _dist_to(e, hq_ent) <= 12 * MT:
				threats += 1
	if unit_ents.size() > 30:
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
	for id in pl.known:
		var kb: Array = pl.known[id]
		known.append({"id": id, "type": kb[0], "x": _f1(kb[6]), "y": _f1(kb[7]), "last_seen_tick": kb[5]})
	var can_build: Array = []
	if has_worker:
		for bt in BUILD_TYPES:
			var req := String(bdata[bt].get("requires", ""))
			if req == "" or _has_done(p, req):
				can_build.append(bt)
	var spots := {}
	if hq_ent != null and not can_build.is_empty():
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
	return o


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

class_name ScriptedBot
extends "res://ai/controller.gd"
## Baseline opponent (spec §6 controller type "scripted", levels easy|normal|hard).
##
## Fairness: it reads ONLY the fog-filtered observe() dict plus public rules
## (costs, map terrain, symmetric start layout) and emits ordinary §5 commands.
## Deterministic: no RNG; lists are processed in id order.
##
## Plan: workers -> barracks -> factory, keep workers saturated, keep production
## running, defend the base, attack in growing waves, focus the HQ once in reach.

const _Rules = preload("res://ai/game_rules.gd")
const _Tools = preload("res://ai/tools.gd")
const _LlmPrompt = preload("res://ai/llm_controller.gd")
const _PromptLib = preload("res://ai/prompt.gd")

## record_prompt (config): also record the lite prompt an LLM in this seat would see, so the bot's
## decisions export as SFT rows in the student's own input format. true, or a dict of
## LlmController.lite_messages opts. Defaults suit an imitation target of plain tool calls:
const TEACHER_PROMPT := {"native_tools": true, "advisor": true, "advisor_pick": false, "plan": true, "max_commands": 12}
var _teacher: Dictionary = {}          # empty = off
var _teacher_notes = _PromptLib.Notes.new()

const LEVELS := {
	"easy": {"every": 40, "workers": 8, "barracks_at": 7, "max_barracks": 1, "max_factory": 1, "factory_at": 7200,
		"first_wave": 8, "wave_growth": 2, "attack_after": 7200, "focus_hq": false,
		"defend_radius": 10.0, "scout_at": -1, "hijack": false, "pull_workers": false,
		"reissue": 200, "queue_depth": 1, "retreat_frac": 0.0, "advantage": 0.0, "regroup": false},
	"normal": {"every": 20, "workers": 12, "barracks_at": 7, "max_barracks": 2, "max_factory": 1, "factory_at": 3600,
		"first_wave": 8, "wave_growth": 3, "attack_after": 4800, "focus_hq": true,
		"defend_radius": 14.0, "scout_at": 2400, "hijack": true, "pull_workers": false,
		"reissue": 100, "queue_depth": 2, "retreat_frac": 0.3, "advantage": 0.0, "regroup": true},
	"hard": {"every": 10, "workers": 16, "barracks_at": 6, "max_barracks": 3, "max_factory": 2, "factory_at": 2400,
		"first_wave": 10, "wave_growth": 4, "attack_after": 3600, "focus_hq": true,
		"defend_radius": 16.0, "scout_at": 1500, "hijack": true, "pull_workers": true,
		"reissue": 60, "queue_depth": 2, "retreat_frac": 0.35, "advantage": 1.2, "regroup": true,
		# Faction-neutral strength: compare armies by brass value, not unit count (Suits field
		# fewer, pricier units); scale the worker target by worker carry; when pop-capped and
		# floating brass, leave pop for factory units (more strength per pop).
		"value_compare": true, "carry_scaled_workers": true, "tank_pref": false,
		# Per-faction overrides (merged at the first decision). Hackers mass cheap units, so the
		# hard Hackers bot waits for a bigger first wave; tuned so hard-vs-hard Hackers vs Suits
		# is near 50/50 (docs/ai.md).
		"hackers": {"first_wave": 14, "wave_growth": 2}},
}
const BUILD_TIMEOUT := 500       # ticks before a placement is considered failed
const HIJACK_COOLDOWN := 1200    # our own conservative re-try interval
const ARMY_TYPES := ["infantry", "tank"]

var level: String = "normal"
var P: Dictionary

# Memory (built only from past observations / own orders).
var _pending: Dictionary = {}         # building type -> {"until": tick, "count_before": n, "worker": id}
var _attempt_idx: Dictionary = {}     # building type -> candidate index
var _rallied: Dictionary = {}         # building id -> true
var _attack_active := false
var _wave_size := 0
var _waves_sent := 0
var _last_attack_order := -100000
var _targets_cleared: Array = []      # Vector2 positions found empty
var _scout_sent := false
var _hijack_ready: Dictionary = {}    # unit id -> tick
var _hijack_targets: Array = []       # enemy worker ids we tried to hijack
var _hijack_tries := 0
var _hijack_wins := 0
var _known_enemy_hq: Dictionary = {}  # last known enemy hq dict
var _enemy_army_est := 0.0            # decaying max of visible enemy combat units
var _faction_tuned := false
var _enemy_value_est := 0.0           # same, in brass value (value_compare levels)
var _regroup_until := -1              # tick until which the wave regroups before pushing
var _cost_floor: Dictionary = {}      # learned minimum costs (orders that silently failed)
var _train_probe: Dictionary = {}     # building id -> {"unit", "brass"} for trains issued into an empty queue
var _last_errors: Dictionary = {}     # error code -> count, from ctx.last_results
var _enemy_start := Vector2(-1, -1)   # from obs.map.enemy_start (public map info) if present
# Strategy knobs beyond the levels (all off by default, so easy/normal/hard are unchanged; league variants set them):
#   target "hq"|"economy"|"army": what an attack wave goes for first (economy = the enemy mining area, mirrored
#     from our own; army = the nearest visible enemy army away from our base), the hq after that
#   harass N (+ harass_at): a raiding squad of N units kept apart from the main army, sent at the enemy workers
#   tank_ratio r: barracks hold off on infantry while tanks are under r of the army and brass is short; extra
#     factories need no second barracks when r >= 0.5
#   stage_fwd d: tiles from the hq to the staging point (7 by default; the regroup point is d + 7)
#   all_in: no more workers once the first wave has gone out
var _harass_ids: Array = []
var _harass_refill := 0
var _last_harass_order := -100000
var _eco_done := false
var _target_kind := "hq"
## Ruleset v2 (docs/spec-v2.md §10): observations with "ruleset": "v2" go to scripted_bot_v2.gd, created on
## the first one with this controller's config. Loaded at run time (not preloaded) so v1 never parses it.
var _v2: RefCounted = null


func _init(p_player: int = 0, p_config: Dictionary = {}, p_faction: String = "") -> void:
	super(p_player, p_config, p_faction)
	level = String(p_config.get("level", "normal"))
	if not LEVELS.has(level):
		level = "normal"
	P = LEVELS[level]
	# Optional per-key overrides for experiments/balance sweeps: {"level": "hard", "tune": {"workers": 14}}
	if typeof(p_config.get("tune")) == TYPE_DICTIONARY:
		P = P.duplicate()
		P.merge(p_config.tune, true)
	_wave_size = int(P.first_wave)
	var rp: Variant = p_config.get("record_prompt", false)
	if typeof(rp) == TYPE_DICTIONARY or (typeof(rp) == TYPE_BOOL and rp):
		_teacher = TEACHER_PROMPT.duplicate()
		if typeof(rp) == TYPE_DICTIONARY:
			_teacher.merge(rp, true)


func describe() -> String:
	return "scripted:" + level


func prompt_meta() -> Dictionary:
	return {"model": "scripted:" + level, "backend": "scripted", "system_hash": ""}


# ---------------------------------------------------------------------------
# Observation helpers
# ---------------------------------------------------------------------------

static func _v(d: Dictionary) -> Vector2:
	if d.has("center") and typeof(d.center) == TYPE_ARRAY and d.center.size() >= 2:
		return Vector2(float(d.center[0]), float(d.center[1]))
	return Vector2(float(d.get("x", 0)), float(d.get("y", 0)))


## Flatten own units; grouped entries ({type,count,ids,center}) expand to one row per id.
static func own_units(obs: Dictionary) -> Array:
	var out: Array = []
	for u in obs.get("own", {}).get("units", []):
		if u.has("ids"):
			for id in u.ids:
				out.append({"id": int(id), "type": String(u.get("type", "")), "x": _v(u).x, "y": _v(u).y,
					"state": String(u.get("state", "unknown")), "grouped": true})
		else:
			var c: Dictionary = u.duplicate()
			c.id = int(u.get("id", -1))
			out.append(c)
	out.sort_custom(func(a, b): return a.id < b.id)
	return out


static func own_buildings(obs: Dictionary) -> Array:
	var out: Array = []
	var own: Dictionary = obs.get("own", {})
	var hq: Variant = own.get("hq", null)
	if typeof(hq) == TYPE_DICTIONARY and not hq.is_empty():
		var h: Dictionary = hq.duplicate()
		h["type"] = "hq"
		if not h.has("done"):
			h["done"] = true
		out.append(h)
	for b in own.get("buildings", []):
		if String(b.get("type", "")) == "hq" and typeof(hq) == TYPE_DICTIONARY and int(b.get("id", -1)) == int(hq.get("id", -2)):
			continue
		out.append(b)
	out.sort_custom(func(a, b): return int(a.id) < int(b.id))
	return out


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


func _enemy_faction() -> String:
	return "hackers" if faction == "suits" else "suits"


## Brass value of the combat units in `es` (own units or visible enemies of faction `fac`).
## Grouped entries ({"type", "ids"}) count every id.
func _value(es: Array, fac: String) -> float:
	var v := 0.0
	for e in es:
		var t := String(e.get("type", ""))
		if ARMY_TYPES.has(t):
			v += float(_Rules.cost(t, fac)) * (e.ids.size() if e.has("ids") else 1)
	return v


func _cost(id: String) -> int:
	return max(_Rules.cost(id, faction if faction != "" else "hackers"), int(_cost_floor.get(id, 0)))


## Results of submit() are not reported back to controllers, so learn from the next
## observation: a train issued into an empty queue that is still empty means we could
## not afford it -> raise our cost estimate above the brass we had.
## Round to 0.1 tile from this player's side of the map. Plain snappedf rounds .x5 ties up for
## both players, which is a consistent 0.05-tile shift in opposite directions on a mirrored map.
func _snap(v: float, size: int) -> float:
	# rounded in player-relative coordinates; the tiny bias resolves exact .x5 ties (common for
	# centroids of 0.1-rounded positions) the same way whichever side the float noise fell on
	if player == 1:
		return float(size) - snappedf(float(size) - v + 0.0001, 0.1)
	return snappedf(v + 0.0001, 0.1)


func _learn_costs(buildings: Array, tick: int) -> void:
	for b in buildings:
		var bid := int(b.id)
		if _train_probe.has(bid):
			var pr: Dictionary = _train_probe[bid]
			var could_finish: bool = int(pr.front_left) >= 0 and int(pr.front_left) <= tick - int(pr.tick)
			if _queue_len(b) <= int(pr.qlen) and not could_finish and int(pr.brass) + 1 > _cost(pr.unit):
				_cost_floor[pr.unit] = min(int(pr.brass) + 1, 2000)
	_train_probe.clear()


## ctx.last_results (runner >= AI lane amendment): [{"cmd", "result"}] of our previous
## decision. Authoritative, so it replaces the observation-based guesses when present.
## Returns true if results were available.
func _learn_from_results(results: Variant) -> bool:
	if typeof(results) != TYPE_ARRAY or results.is_empty():
		return false
	var re := RegEx.create_from_string("costs (\\d+)")
	for r in results:
		if typeof(r) != TYPE_DICTIONARY:
			continue
		var c: Dictionary = r.get("cmd", {})
		var res: Dictionary = r.get("result", {})
		if res.get("ok", true) or res.get("error", "") == "pending":
			continue
		var err := String(res.get("error", ""))
		var tool := String(c.get("tool", ""))
		_last_errors[err] = int(_last_errors.get(err, 0)) + 1
		match err:
			"cant_afford":
				var what := String(c.get("unit", "")) if tool == "train" else String(c.get("building", ""))
				var m := re.search(String(res.get("detail", "")))
				if what != "" and m:
					var per := int(m.get_string(1)) / maxi(1, int(c.get("count", 1)))
					_cost_floor[what] = maxi(int(_cost_floor.get(what, 0)), per)
			"bad_placement":
				var bt := String(c.get("building", ""))
				if _pending.has(bt):
					_pending.erase(bt)
				_attempt_idx[bt] = int(_attempt_idx.get(bt, 0)) + 1
			"no_ability":
				if _hijack_wins == 0:
					_hijack_tries = 1 << 20
	return true


static func _front_left(b: Dictionary) -> int:
	var q: Array = b.get("queue", [])
	if q.is_empty():
		return -1
	if typeof(q[0]) == TYPE_DICTIONARY and q[0].has("left_ticks"):
		return int(q[0].left_ticks)
	return 0  # unknown: assume it may have finished (no learning)


func _train(cmds: Array, b: Dictionary, unit_t: String, brass: int, tick: int) -> void:
	cmds.append({"tool": "train", "building": int(b.id), "unit": unit_t, "count": 1})
	_train_probe[int(b.id)] = {"unit": unit_t, "brass": brass, "qlen": _queue_len(b), "front_left": _front_left(b), "tick": tick}


# ---------------------------------------------------------------------------
# Decision
# ---------------------------------------------------------------------------

func decide(obs: Dictionary, ctx: Dictionary) -> Dictionary:
	if String(obs.get("ruleset", "")) == "v2":
		if _v2 == null:
			_v2 = load("res://ai/scripted_bot_v2.gd").new(player, config, faction)
		var d2: Dictionary = _v2.decide(obs, ctx)
		decision_made.emit(player, d2)
		return d2
	if faction == "":
		faction = String(obs.get("faction", "hackers"))
	if not _faction_tuned:
		_faction_tuned = true
		if typeof(P.get(faction)) == TYPE_DICTIONARY:  # per-faction level overrides
			P = P.duplicate()
			P.merge(P[faction], true)
			_wave_size = int(P.first_wave)
	var tick := int(obs.get("tick", ctx.get("tick", 0)))
	var cmds: Array = []
	var why := PackedStringArray()
	var brass := int(obs.get("resources", {}).get("brass", 0))
	var pop := int(obs.get("resources", {}).get("pop", 0))
	var pop_cap := int(obs.get("resources", {}).get("pop_cap", 40))
	var map: Dictionary = obs.get("map", {})
	var mw := int(map.get("w", 64))
	var mh := int(map.get("h", 64))
	var es: Variant = map.get("enemy_start", null)
	if typeof(es) == TYPE_ARRAY and es.size() >= 2:
		_enemy_start = Vector2(float(es[0]), float(es[1]))
	var units := own_units(obs)
	var buildings := own_buildings(obs)
	var hq: Dictionary = {}
	for b in buildings:
		if b.type == "hq":
			hq = b
	if _learn_from_results(ctx.get("last_results", null)):
		_train_probe.clear()
	else:
		_learn_costs(buildings, tick)
	var workers: Array = units.filter(func(u): return u.type == "worker")
	var army: Array = units.filter(func(u): return ARMY_TYPES.has(u.type))
	var all_army: Array = army   # army minus the harass squad below; abilities use every unit
	if int(P.get("harass", 0)) > 0:
		_harass_ids = _harass_ids.filter(func(id): return all_army.any(func(u): return int(u.id) == int(id)))
		army = army.filter(func(u): return not _harass_ids.has(int(u.id)))
	var enemies: Array = obs.get("visible_enemies", [])
	var nodes: Array = obs.get("visible_resources", []).filter(func(r): return int(r.get("amount", 1)) > 0)
	var home: Vector2 = _v(hq) if not hq.is_empty() else (_v(buildings[0]) if not buildings.is_empty() else Vector2(mw / 2.0, mh / 2.0))
	var center := Vector2(mw / 2.0, mh / 2.0)
	var fwd := (center - home).normalized() if center.distance_to(home) > 0.5 else Vector2(1, 1).normalized()
	var stage_d := float(P.get("stage_fwd", 7.0))
	var staging := home + fwd * stage_d
	staging = Vector2(clampf(staging.x, 1, mw - 2), clampf(staging.y, 1, mh - 2))
	for kb in obs.get("known_enemy_buildings", []):
		if String(kb.get("type", "")) == "hq":
			_known_enemy_hq = kb
	for e in enemies:
		if String(e.get("type", "")) == "hq":
			_known_enemy_hq = e

	var reserved_brass := 0   # saving for a building

	# --- 1. Defense ---------------------------------------------------------
	var threats: Array = []
	for e in enemies:
		var ep := _v(e)
		for b in buildings:
			if ep.distance_to(_v(b)) <= float(P.defend_radius):
				threats.append(e)
				break
	threats.sort_custom(func(a, b): return _v(a).distance_to(home) < _v(b).distance_to(home))
	var defending := not threats.is_empty() and not army.is_empty()
	if not threats.is_empty():
		var tgt: Dictionary = threats[0]
		var tp := _v(tgt)
		if not army.is_empty():
			cmds.append({"tool": "attack_move", "units": _ids(army), "x": _snap(tp.x, mw), "y": _snap(tp.y, mh)})
			why.append("defend: %d enemies near base -> army to (%d,%d)" % [threats.size(), tp.x, tp.y])
			if _attack_active and army.size() < _wave_size:
				_attack_active = false
		var hostile_army := threats.filter(func(e): return String(e.get("type", "")) != "worker")
		# Pull workers only against a small raid without armour (never into tanks).
		if P.pull_workers and _Rules.can_attack("worker", faction) and army.size() < hostile_army.size() and hostile_army.size() <= 3 \
				and not hostile_army.any(func(e): return String(e.get("type", "")) == "tank"):
			var pulled: Array = []
			for w in workers:
				if _v(w).distance_to(tp) < 10.0 and pulled.size() < 4:
					pulled.append(w)
			if not pulled.is_empty():
				cmds.append({"tool": "attack", "units": _ids(pulled), "target": int(tgt.id)})
				why.append("pull %d workers to defend" % pulled.size())
				workers = workers.filter(func(w): return not pulled.has(w))

	# --- 2. Economy -----------------------------------------------------------
	var builder_ids: Array = []
	for t in _pending:
		builder_ids.append(int(_pending[t].get("worker", -1)))
	var idle_ids: Array = []
	var summary: Dictionary = obs.get("summary", {})
	if summary.has("idle_workers"):
		for id in summary.idle_workers:
			idle_ids.append(int(id))
	else:
		for w in workers:
			if String(w.get("state", "")) == "idle":
				idle_ids.append(int(w.id))
	idle_ids = idle_ids.filter(func(id): return not builder_ids.has(id) and workers.any(func(w): return int(w.id) == id))
	if not nodes.is_empty() and not idle_ids.is_empty():
		var load := {}
		for w in workers:
			if String(w.get("state", "")) == "gathering" or String(w.get("orders", "")) == "gather":
				var tid := int(w.get("target", -1))
				load[tid] = int(load.get(tid, 0)) + 1
		var by_node := {}
		for id in idle_ids:
			var best := _pick_node(nodes, home, load)
			if best < 0:
				break
			load[best] = int(load.get(best, 0)) + 1
			if not by_node.has(best):
				by_node[best] = []
			by_node[best].append(id)
		for nid in by_node:
			cmds.append({"tool": "gather", "units": by_node[nid], "node": nid})
		why.append("eco: %d idle workers -> gather" % idle_ids.size())
	var queued_workers := _queued_of(hq, "worker") if not hq.is_empty() else 0
	var want_workers := int(P.workers)
	if P.get("carry_scaled_workers", false):
		want_workers = int(round(want_workers * 8.0 / maxf(1.0, _Rules.stat("worker", faction, "carry", 8.0))))

	# --- 3. Build order -------------------------------------------------------
	var count := {"barracks": 0, "factory": 0}
	var done := {"barracks": 0, "factory": 0}
	for b in buildings:
		if count.has(b.type):
			count[b.type] += 1
			if b.get("done", true):
				done[b.type] += 1
	for t in _pending.keys():
		if count[t] > int(_pending[t].count_before):
			_pending.erase(t)  # placement succeeded
		elif tick > int(_pending[t].until):
			_pending.erase(t)  # failed; try next spot
			_attempt_idx[t] = int(_attempt_idx.get(t, 0)) + 1
	var build_next := ""
	var want_barracks := 1 if workers.size() >= int(P.barracks_at) or tick >= 3000 else 0
	var want_factory := 1
	# Floating brass with every production building busy -> add production.
	var all_busy := true
	for b in buildings:
		if b.type != "hq" and b.get("done", true) and _queue_len(b) == 0:
			all_busy = false
	var surplus: bool = brass >= _cost("barracks") + _cost("tank") and all_busy and done.barracks >= 1 \
			and workers.size() >= want_workers - 2
	if surplus:
		if count.factory >= 1 and count.factory < int(P.max_factory) and (count.barracks >= 2 or float(P.get("tank_ratio", -1.0)) >= 0.5):
			want_factory = count.factory + 1
		elif count.barracks < int(P.max_barracks):
			want_barracks = count.barracks + 1
	var available_build: Array = obs.get("available", {}).get("build", [])
	var factory_ok: bool = done.barracks >= 1 and (available_build.is_empty() or available_build.has("factory"))
	if count.barracks < want_barracks and not _pending.has("barracks"):
		build_next = "barracks"
	elif factory_ok and count.factory < want_factory and tick >= int(P.factory_at) and not _pending.has("factory"):
		build_next = "factory"
	if build_next != "" and not hq.is_empty():
		var c := _cost(build_next)
		if brass >= c:
			var builder := _pick_builder(workers, home, builder_ids)
			var spot := _find_spot(build_next, home, fwd, buildings, nodes, mw, mh, String(map.get("name", "")),
				obs.get("available", {}).get("build_spots", {}))
			if builder >= 0 and spot.x >= 0:
				cmds.append({"tool": "build", "unit": builder, "building": build_next, "x": spot.x, "y": spot.y})
				_pending[build_next] = {"until": tick + BUILD_TIMEOUT, "count_before": count[build_next], "worker": builder}
				brass -= c
				why.append("build %s at (%d,%d) with worker %d" % [build_next, spot.x, spot.y, builder])
		else:
			reserved_brass = c
			why.append("saving for %s (%d/%d)" % [build_next, brass, c])

	# Workers (after deciding about the build so we can save).
	var all_in_now: bool = P.get("all_in", false) and _waves_sent >= 1
	if not hq.is_empty() and not all_in_now and workers.size() + queued_workers < want_workers and _queue_len(hq) < int(P.queue_depth) \
			and pop < pop_cap and brass - reserved_brass >= _cost("worker"):
		_train(cmds, hq, "worker", brass, tick)
		brass -= _cost("worker")
		why.append("train worker (%d/%d)" % [workers.size() + queued_workers + 1, want_workers])
	if not hq.is_empty() and not _rallied.has(int(hq.id)) and not nodes.is_empty():
		var n0 := _pick_node(nodes, home, {})
		var np := _v(_find(nodes, n0))
		cmds.append({"tool": "set_rally", "building": int(hq.id), "x": _snap(np.x, mw), "y": _snap(np.y, mh), "node": n0})
		_rallied[int(hq.id)] = true

	# --- 4. Production --------------------------------------------------------
	for b in buildings:
		if not b.get("done", true) or b.type == "hq":
			continue
		var unit_t := "infantry" if b.type == "barracks" else ("tank" if b.type == "factory" else "")
		if unit_t == "":
			continue
		if not _rallied.has(int(b.id)):
			cmds.append({"tool": "set_rally", "building": int(b.id), "x": _snap(staging.x, mw), "y": _snap(staging.y, mh)})
			_rallied[int(b.id)] = true
		var depth := int(P.queue_depth) + (2 if brass >= 600 and level != "easy" else 0)
		# Pop-tight and brass-rich: keep pop free for a tank instead of more infantry.
		if unit_t == "infantry" and P.get("tank_pref", false) and done.factory >= 1 \
				and brass >= _cost("tank") + _cost("infantry") and pop_cap - pop <= _Rules.pop("tank", faction) + _Rules.pop("infantry", faction):
			continue
		var tr := float(P.get("tank_ratio", -1.0))
		if unit_t == "infantry" and tr >= 0.0 and done.factory >= 1 and brass - reserved_brass < _cost("tank") + _cost("infantry"):
			var n_tanks := all_army.filter(func(u): return String(u.type) == "tank").size()
			if float(n_tanks) < tr * float(maxi(1, all_army.size())):
				continue
		if _queue_len(b) < depth and pop + _Rules.pop(unit_t, faction) <= pop_cap \
				and brass - reserved_brass >= _cost(unit_t):
			_train(cmds, b, unit_t, brass, tick)
			brass -= _cost(unit_t)
			pop += _Rules.pop(unit_t, faction)

	# --- 5. Army: scout, waves, focus HQ --------------------------------------
	if P.scout_at >= 0 and not _scout_sent and tick >= int(P.scout_at) and _known_enemy_hq.is_empty():
		var scout := -1
		if not army.is_empty():
			scout = int(army[0].id)
		elif level == "hard" and workers.size() >= 6:
			scout = _pick_builder(workers, home, builder_ids)
		if scout >= 0:
			var guess := _enemy_target(home, mw, mh)
			cmds.append({"tool": "move", "units": [scout], "x": guess.x, "y": guess.y})
			_scout_sent = true
			why.append("scout %d -> (%d,%d)" % [scout, guess.x, guess.y])
	var seen_army := enemies.filter(func(e): return ARMY_TYPES.has(String(e.get("type", "")))).size()
	_enemy_army_est = maxf(float(seen_army), _enemy_army_est * 0.98)
	var vc: bool = P.get("value_compare", false)
	var my_val := _value(army, faction)
	_enemy_value_est = maxf(_value(enemies, _enemy_faction()), _enemy_value_est * 0.98)
	if not defending:
		var maxed := pop >= pop_cap - 2 and army.size() >= 4
		if vc:
			# obs pop includes queued units; "maxed" means the fielded army fills the cap.
			var field_pop := workers.size()
			for u in army:
				field_pop += _Rules.pop(String(u.type), faction)
			maxed = field_pop >= pop_cap - 4 and army.size() >= 4
		var strong_enough := float(army.size()) >= _enemy_army_est * float(P.advantage)
		if vc:
			strong_enough = my_val >= _enemy_value_est * float(P.advantage)
		if not _attack_active and (army.size() >= _wave_size and strong_enough or maxed) and tick >= int(P.attack_after):
			_attack_active = true
			_eco_done = false
			_waves_sent += 1
			_last_attack_order = -100000
			_regroup_until = tick + 400 if P.regroup else -1
			# "pop maxed" when the cap, not the wave size, called this wave: the PLAN line can then say why in numbers the
			# student sees (its population and cap), not the bot's private wave size.
			var by_cap: bool = maxed and not (army.size() >= _wave_size and strong_enough)
			why.append("wave %d: attacking with %d units (enemy est %.0f)%s" % [_waves_sent, army.size(), _enemy_army_est,
				(" pop maxed %d/%d" % [pop, pop_cap]) if by_cap else ""])
		var fwd_rally := home + fwd * (stage_d + 7.0)
		if _attack_active and tick < _regroup_until:
			var near_rally := army.filter(func(u): return _v(u).distance_to(fwd_rally) < 5.0).size()
			if near_rally >= int(ceil(army.size() * 0.8)):
				_regroup_until = -1
			elif tick - _last_attack_order >= int(P.reissue):
				cmds.append({"tool": "move", "units": _ids(army), "x": _snap(fwd_rally.x, mw), "y": _snap(fwd_rally.y, mh)})
				_last_attack_order = tick
				why.append("regroup %d/%d at (%d,%d)" % [near_rally, army.size(), fwd_rally.x, fwd_rally.y])
		if _attack_active and tick >= _regroup_until:
			var army_c := _centroid(army)
			var near_enemies := enemies.filter(func(e): return _v(e).distance_to(army_c) < 9.0 and String(e.get("type", "")) != "hq" and String(e.get("kind", "unit")) != "building")
			var outnumbered: bool = level == "hard" and near_enemies.size() >= 4 and near_enemies.size() > army.size() * 1.5
			var losing_small: bool = near_enemies.size() > army.size()
			if vc:
				var near_val := _value(near_enemies, _enemy_faction())
				outnumbered = near_val >= 4.0 * _Rules.cost("infantry", _enemy_faction()) and near_val > my_val * 1.5
				losing_small = near_val > my_val
			if outnumbered or (army.size() < max(2, int(ceil(_wave_size * float(P.retreat_frac)))) and losing_small):
				_attack_active = false
				_wave_size += int(P.wave_growth)
				cmds.append({"tool": "move", "units": _ids(army), "x": _snap(staging.x, mw), "y": _snap(staging.y, mh)})
				why.append("retreat: army %d vs %d" % [army.size(), near_enemies.size()])
			elif army.is_empty():
				_attack_active = false
				_wave_size += int(P.wave_growth)
			else:
				var target := _wave_target(home, nodes, enemies, army_c, mw, mh)
				var tmode := String(P.get("target", "hq"))
				var ehq_visible: Dictionary = {}
				for e in enemies:
					if String(e.get("type", "")) == "hq":
						ehq_visible = e
				if not ehq_visible.is_empty() and P.focus_hq and near_enemies.size() <= army.size() / 3 \
						and _v(ehq_visible).distance_to(army_c) < 12.0:
					if tick - _last_attack_order >= int(P.reissue) / 2:
						cmds.append({"tool": "attack", "units": _ids(army), "target": int(ehq_visible.id)})
						_last_attack_order = tick
						why.append("focus enemy HQ %d" % int(ehq_visible.id))
				elif tick - _last_attack_order >= int(P.reissue):
					# Target found empty? Move on to the next guess.
					if army_c.distance_to(target) < 5.0 and near_enemies.is_empty() and ehq_visible.is_empty() \
							and tmode == "economy" and not _eco_done:
						_eco_done = true   # the mining area is clear: on to the hq
						target = _enemy_target(home, mw, mh)
						_target_kind = "hq"
					elif army_c.distance_to(target) < 5.0 and near_enemies.is_empty() and ehq_visible.is_empty():
						_targets_cleared.append(target)
						if _known_enemy_hq.is_empty() == false and _v(_known_enemy_hq).distance_to(target) < 6.0:
							_known_enemy_hq = {}
						target = _enemy_target(home, mw, mh)
					if _target_kind == "economy":
						why.append("raid economy at (%d,%d)" % [target.x, target.y])
					elif _target_kind == "army":
						why.append("hunt army at (%d,%d)" % [target.x, target.y])
					if P.regroup and army_c.distance_to(target) > 12.0:
						# Advance as a blob: step 8 tiles from the centroid; stragglers converge.
						var step_p: Vector2 = army_c + (Vector2(target) - army_c).normalized() * 8.0
						var front: Array = army.filter(func(u): return _v(u).distance_to(army_c) <= 6.0)
						var lag: Array = army.filter(func(u): return _v(u).distance_to(army_c) > 6.0)
						if not front.is_empty():
							cmds.append({"tool": "attack_move", "units": _ids(front), "x": _snap(step_p.x, mw), "y": _snap(step_p.y, mh)})
						if not lag.is_empty():
							cmds.append({"tool": "attack_move", "units": _ids(lag), "x": _snap(army_c.x, mw), "y": _snap(army_c.y, mh)})
						why.append("advance %d units (+%d stragglers) -> (%d,%d) toward (%d,%d)" % [front.size(), lag.size(), step_p.x, step_p.y, target.x, target.y])
					else:
						cmds.append({"tool": "attack_move", "units": _ids(army), "x": target.x, "y": target.y})
						why.append("attack-move %d units -> (%d,%d)" % [army.size(), target.x, target.y])
					_last_attack_order = tick
				else:
					var idle_army := army.filter(func(u): return String(u.get("state", "")) == "idle")
					if not idle_army.is_empty() and not P.regroup:
						cmds.append({"tool": "attack_move", "units": _ids(idle_army), "x": target.x, "y": target.y})
		else:
			why.append("army %d/%d gathering at staging (pop %d/%d)" % [army.size(), _wave_size, pop, pop_cap])

	# --- 5b. Harass squad: N units kept apart, raiding the enemy mining area ----------
	var hz := int(P.get("harass", 0))
	if hz > 0 and tick >= int(P.get("harass_at", 2400)):
		if _harass_ids.size() < maxi(1, hz / 2) and army.size() >= hz + 2 and tick >= _harass_refill and not defending:
			var pool: Array = army.filter(func(u): return String(u.type) == "infantry")
			if pool.size() < hz:
				pool = army
			for u in pool.slice(0, hz):
				if not _harass_ids.has(int(u.id)):
					_harass_ids.append(int(u.id))
			army = army.filter(func(u): return not _harass_ids.has(int(u.id)))
			_harass_refill = tick + 1200
		if not _harass_ids.is_empty() and tick - _last_harass_order >= int(P.reissue):
			var squad: Array = all_army.filter(func(u): return _harass_ids.has(int(u.id)))
			var sc := _centroid(squad)
			var foes: Array = enemies.filter(func(e): return ARMY_TYPES.has(String(e.get("type", ""))) and _v(e).distance_to(sc) < 8.0)
			if foes.size() > squad.size():
				cmds.append({"tool": "move", "units": _ids(squad), "x": _snap(staging.x, mw), "y": _snap(staging.y, mh)})
				why.append("harass squad falls back from %d enemies" % foes.size())
			else:
				var eco := _eco_target(home, nodes, mw, mh)
				cmds.append({"tool": "attack_move", "units": _ids(squad), "x": eco.x, "y": eco.y})
				why.append("harass: %d units -> (%d,%d)" % [squad.size(), eco.x, eco.y])
			_last_harass_order = tick

	# Hackers: hijack enemy workers in range. Give up if it never works (sim without abilities).
	for id in _hijack_targets:
		if units.any(func(u): return int(u.id) == int(id)):
			_hijack_wins += 1
	_hijack_targets.clear()
	if P.hijack and faction == "hackers" and (_hijack_tries < 4 or _hijack_wins > 0):
		for u in all_army:
			if u.type != "infantry" or tick < int(_hijack_ready.get(int(u.id), 0)):
				continue
			for e in enemies:
				if String(e.get("type", "")) == "worker" and _v(e).distance_to(_v(u)) <= 4.0 and not _hijack_targets.has(int(e.id)):
					cmds.append({"tool": "use_ability", "unit": int(u.id), "ability": "hijack", "target": int(e.id)})
					_hijack_targets.append(int(e.id))
					_hijack_tries += 1
					_hijack_ready[int(u.id)] = tick + HIJACK_COOLDOWN
					why.append("hijack worker %d" % int(e.id))
					break

	# --- finish ---------------------------------------------------------------
	var batch := _Tools.validate_batch(cmds, mw, mh)
	var out: Array = batch.commands
	out.append({"tool": "wait", "ticks": int(P.every)})
	var thinking := "[%s bot t=%d] brass %d, workers %d, army %d. %s" % [level, tick,
		int(obs.get("resources", {}).get("brass", 0)), workers.size(), army.size(), "; ".join(why)]
	var d := make_decision(out, thinking, 0, {}, {"level": level, "rejected": batch.rejected, "dropped": batch.dropped})
	d["prompt_meta"] = prompt_meta()
	if not _teacher.is_empty():
		# What an LLM in this seat would have been shown for this exact observation.
		var lm := _LlmPrompt.lite_messages(obs, ctx, faction, _teacher_notes.get_all(), _teacher)
		d.prompt_meta.merge({"teacher": true, "prompt_style": "rules" if bool(_teacher.get("rules", false)) else "lite",
			"system_prompt": lm.system,
			"user_prompt": lm.user, "system_hash": str(String(lm.system).hash()), "prompt_opts": _teacher.duplicate()}, true)
		var plan := ""
		if bool(_teacher.get("plan", true)):
			plan = plan_text(why, out)
			d.raw["plan"] = plan
		# Notes as an LLM seat writes them (its PLAN line and the tools it called), so the recorded prompts match
		# what the student sees in its own games. Rules recordings leave wait() out: their SFT rows strip it.
		var noted: Array = out
		if bool(_teacher.get("rules", false)):
			noted = out.filter(func(c): return String(c.get("tool", "")) != "wait")
		_teacher_notes.push(tick, _PromptLib.summarize(("PLAN: " + plan) if plan != "" else "", noted))
	decision_made.emit(player, d)
	return d


## Reason patterns -> [kind, template]. Kind "m" = military intent, "e" = economy. $1.. are
## the regex groups. First match wins per reason.
const _PLAN_RULES := [
	["^defend: (\\d+) enemies near base -> army to \\((\\d+),(\\d+)\\)", "m", "$1 enemy units are at my base, so the whole army defends at ($2,$3)"],
	["^pull (\\d+) workers", "m", "pull $1 workers in to help defend"],
	["^retreat: army (\\d+) vs (\\d+)", "m", "retreat, my $1 units are outnumbered by $2"],
	["^wave (\\d+): attacking with (\\d+) units \\(enemy est (\\d+)\\) pop maxed (\\d+)/(\\d+)", "m", "my population is maxed ($4 of $5), so all $2 units attack now"],
	["^wave (\\d+): attacking with (\\d+) units \\(enemy est (\\d+)\\)", "m", "attack now with $2 units (about $3 enemy units seen)"],
	["^wave (\\d+): attacking with (\\d+) units", "m", "attack now with $2 units"],
	["^regroup (\\d+)/(\\d+) at \\((\\d+),(\\d+)\\)", "m", "regroup the army at ($3,$4) before pushing ($1 of $2 there)"],
	["^focus enemy HQ", "m", "focus fire on the enemy hq"],
	["^advance (\\d+) units.*\\((\\d+),(\\d+)\\)", "m", "push $1 units toward ($2,$3)"],
	["^attack-move (\\d+) units -> \\((\\d+),(\\d+)\\)", "m", "attack-move $1 units to ($2,$3)"],
	# The wave size ($2) is the bot's private knob: the student cannot see it, so the PLAN line states only what it can.
	["^army (\\d+)/(\\d+) gathering at staging \\(pop (\\d+)/(\\d+)\\)", "m", "gather the army at the staging point ($1 units, population $3 of $4)"],
	["^army (\\d+)/(\\d+) gathering", "m", "gather the army at the staging point ($1 units)"],
	["^hijack worker (\\d+)", "m", "hijack enemy worker $1"],
	["^raid economy at \\((\\d+),(\\d+)\\)", "m", "hit the enemy mining area at ($1,$2)"],
	["^hunt army at \\((\\d+),(\\d+)\\)", "m", "go after the enemy army at ($1,$2)"],
	["^harass: (\\d+) units -> \\((\\d+),(\\d+)\\)", "m", "send $1 units to raid the enemy workers at ($2,$3)"],
	["^harass squad falls back", "m", "pull the raiding squad back to the staging point"],
	["^scout (\\d+) -> \\((\\d+),(\\d+)\\)", "m", "scout toward ($2,$3) to find the enemy"],
	["^eco: (\\d+) idle workers", "e", "send $1 idle workers to brass"],
	["^build (\\w+) at \\((\\d+),(\\d+)\\)", "e", "build a $1 at ($2,$3)"],
	["^saving for (\\w+) \\((\\d+)/(\\d+)\\)", "e", "save brass for a $1 ($2 of $3)"],
	["^train worker \\((\\d+)/(\\d+)\\)", "e", "train workers toward $2"],
]


## The bot's reasons for this decision as a PLAN line in the words an LLM would use (1-2
## sentences: military intent first, then economy), so teacher rows match a PLAN-style prompt.
static func plan_text(why: Array, cmds: Array) -> String:
	var mil := PackedStringArray()
	var eco := PackedStringArray()
	for w in why:
		var t := String(w)
		for rule in _PLAN_RULES:
			var m := RegEx.create_from_string(rule[0]).search(t)
			if m == null:
				continue
			var text := String(rule[2])
			for g in range(m.get_group_count(), 0, -1):
				text = text.replace("$%d" % g, m.get_string(g))
			if rule[1] == "m":
				if not text in mil:
					mil.append(text)
			elif not text in eco:
				eco.append(text)
			break
	for c in cmds:
		if String(c.get("tool", "")) == "train" and String(c.get("unit", "")) in ["infantry", "tank"]:
			eco.append("keep the barracks training army units")
			break
	var parts := PackedStringArray()
	if not mil.is_empty():
		parts.append(", then ".join(mil.slice(0, 2)))
	if not eco.is_empty():
		parts.append(", ".join(eco.slice(0, 3)))
	if parts.is_empty():
		return "Nothing needs new orders right now, so I wait for production."
	var out := PackedStringArray()
	for p in parts:
		out.append(p.substr(0, 1).to_upper() + p.substr(1) + ".")
	return " ".join(out)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

static func _ids(units: Array) -> Array:
	var out: Array = []
	for u in units:
		out.append(int(u.id))
	return out


static func _find(list: Array, id: int) -> Dictionary:
	for e in list:
		if int(e.get("id", -1)) == id:
			return e
	return {}


static func _centroid(units: Array) -> Vector2:
	if units.is_empty():
		return Vector2.ZERO
	var s := Vector2.ZERO
	for u in units:
		s += _v(u)
	return s / units.size()


## Nearest node, spreading load: score = distance + 4 * workers already assigned (cap 3/node soft).
static func _pick_node(nodes: Array, home: Vector2, load: Dictionary) -> int:
	var best := -1
	var best_s := INF
	for n in nodes:
		var id := int(n.id)
		var s := _v(n).distance_to(home) + 4.0 * float(load.get(id, 0))
		if s < best_s - 0.0001:
			best_s = s
			best = id
	return best


## Worker closest to home that is not already building and not carrying much.
static func _pick_builder(workers: Array, home: Vector2, exclude: Array) -> int:
	var best := -1
	var best_s := INF
	for w in workers:
		var id := int(w.id)
		if exclude.has(id) or String(w.get("state", "")) in ["building", "constructing"]:
			continue
		var s := _v(w).distance_to(home) + 0.5 * float(w.get("carrying", 0))
		if s < best_s - 0.0001:
			best_s = s
			best = id
	return best


## Where to send the army: last-known enemy HQ, else other known enemy building,
## else the mirrored start (maps have symmetric starts), else other corners.
## Where a wave goes first (P.target): the enemy mining area, the nearest visible enemy army away from our
## base, or (default, and after the mining area is cleared) the enemy hq. Sets _target_kind for the PLAN line.
func _wave_target(home: Vector2, nodes: Array, enemies: Array, army_c: Vector2, mw: int, mh: int) -> Vector2i:
	var mode := String(P.get("target", "hq"))
	if mode == "army":
		var foes: Array = enemies.filter(func(e): return ARMY_TYPES.has(String(e.get("type", ""))) \
				and _v(e).distance_to(home) > float(P.defend_radius))
		if not foes.is_empty():
			foes.sort_custom(func(a, b): return _v(a).distance_to(army_c) < _v(b).distance_to(army_c))
			_target_kind = "army"
			var fp := _v(foes[0])
			return Vector2i(clampi(int(fp.x), 0, mw - 1), clampi(int(fp.y), 0, mh - 1))
	elif mode == "economy" and not _eco_done:
		_target_kind = "economy"
		return _eco_target(home, nodes, mw, mh)
	_target_kind = "hq"
	return _enemy_target(home, mw, mh)


## The enemy mining area: their base (known hq, public start, or the mirror of ours) offset the way our nearest
## brass node sits from our hq, mirrored (start layouts are symmetric).
func _eco_target(home: Vector2, nodes: Array, mw: int, mh: int) -> Vector2i:
	var base := Vector2(mw - home.x, mh - home.y)
	if not _known_enemy_hq.is_empty():
		base = _v(_known_enemy_hq)
	elif _enemy_start.x >= 0.0:
		base = _enemy_start
	var off := Vector2(3, 3) * (fwd_sign(home, mw, mh))
	if not nodes.is_empty():
		var n0 := _pick_node(nodes, home, {})
		off = _v(_find(nodes, n0)) - home
	var p := base - off
	return Vector2i(clampi(int(p.x), 1, mw - 2), clampi(int(p.y), 1, mh - 2))


static func fwd_sign(home: Vector2, mw: int, mh: int) -> Vector2:
	return Vector2(-1.0 if home.x < mw / 2.0 else 1.0, -1.0 if home.y < mh / 2.0 else 1.0)


func _enemy_target(home: Vector2, mw: int, mh: int) -> Vector2i:
	if not _known_enemy_hq.is_empty():
		var p := _v(_known_enemy_hq)
		return Vector2i(int(p.x), int(p.y))
	# home is a point (HQ centre), so its mirror is mw - x.
	var guesses: Array = [Vector2(mw - home.x, mh - home.y), Vector2(mw - home.x, home.y),
		Vector2(home.x, mh - home.y), Vector2(mw / 2.0, mh / 2.0)]
	if _enemy_start.x >= 0.0:  # public map info (obs.map.enemy_start), when the sim gives it
		guesses.push_front(_enemy_start)
	for g in guesses:
		var cleared := false
		for c in _targets_cleared:
			if Vector2(c).distance_to(g) < 6.0:
				cleared = true
		if not cleared:
			return Vector2i(clampi(int(g.x), 0, mw - 1), clampi(int(g.y), 0, mh - 1))
	_targets_cleared.clear()
	return Vector2i(int(guesses[0].x), int(guesses[0].y))


## Deterministic placement search: rings 4..10 tiles from home, angles fanning out
## from the direction toward map centre. Avoids own buildings, brass nodes, the
## home->nearest-node mining lane, blocked terrain and map edges. Skips the first
## `_attempt_idx[type]` valid spots (previous attempts that did not appear).
func _find_spot(btype: String, home: Vector2, fwd: Vector2, buildings: Array, nodes: Array,
		mw: int, mh: int, map_name: String, sim_spots: Variant = {}) -> Vector2i:
	var fp := _Rules.footprint(btype, faction)
	var terrain := _Rules.map_terrain(map_name)
	var skip := int(_attempt_idx.get(btype, 0))
	var lane_end := home
	if not nodes.is_empty():
		var nn := _pick_node(nodes, home, {})
		lane_end = _v(_find(nodes, nn))
	# Prefer the sim's suggested placements (obs.available.build_spots, keyed "WxH"):
	# they are already checked against terrain and our explored tiles. Keep the mining
	# lane clear when we can; otherwise take them in order.
	if typeof(sim_spots) == TYPE_DICTIONARY:
		var sp: Variant = sim_spots.get("%dx%d" % [fp.x, fp.y], [])
		if typeof(sp) == TYPE_ARRAY and not sp.is_empty():
			var clear: Array = []
			for s in sp:
				if typeof(s) == TYPE_ARRAY and s.size() >= 2:
					var c := Vector2(float(s[0]) + fp.x / 2.0, float(s[1]) + fp.y / 2.0)
					if lane_end == home or _dist_to_segment(c, home, lane_end) >= fp.x / 2.0 + 1.0:
						clear.append(Vector2i(int(s[0]), int(s[1])))
			if clear.is_empty():
				for s in sp:
					if typeof(s) == TYPE_ARRAY and s.size() >= 2:
						clear.append(Vector2i(int(s[0]), int(s[1])))
			if not clear.is_empty():
				return clear[skip % clear.size()]
	var base_ang := fwd.angle()
	var angles := [0.0, 0.5, -0.5, 1.0, -1.0, 1.5, -1.5, 2.1, -2.1, 2.7, -2.7]
	var found := 0
	for r in [5.0, 6.5, 8.0, 9.5, 11.0]:
		for a in angles:
			var p: Vector2 = home + Vector2.from_angle(base_ang + float(a)) * float(r)
			# Round (not floor): floor biases both players toward the same world corner, which is
			# a one-tile asymmetry under the 180-degree map rotation.
			var tl := Vector2i(int(round(p.x - fp.x / 2.0)), int(round(p.y - fp.y / 2.0)))
			if not _spot_ok(tl, fp, buildings, nodes, home, lane_end, mw, mh, terrain):
				continue
			if found >= skip:
				return tl
			found += 1
	return Vector2i(-1, -1)


func _spot_ok(tl: Vector2i, fp: Vector2i, buildings: Array, nodes: Array, home: Vector2,
		lane_end: Vector2, mw: int, mh: int, terrain: Dictionary) -> bool:
	if tl.x < 1 or tl.y < 1 or tl.x + fp.x > mw - 1 or tl.y + fp.y > mh - 1:
		return false
	var c := Vector2(tl.x + fp.x / 2.0, tl.y + fp.y / 2.0)
	for b in buildings:
		var bfp := _Rules.footprint(String(b.type), faction)
		# observe() building x,y are centres (docs/sim.md). A second "top-left" reading used to
		# shift the exclusion zone toward the map centre for P0 only (mirror asymmetry).
		if c.distance_to(_v(b)) < (fp.x + bfp.x) / 2.0 + 2.5:
			return false
	for n in nodes:
		if c.distance_to(_v(n)) < fp.x / 2.0 + 2.0:
			return false
	if lane_end != home and _dist_to_segment(c, home, lane_end) < fp.x / 2.0 + 1.0:
		return false
	if not terrain.is_empty():
		for yy in range(tl.y, tl.y + fp.y):
			for xx in range(tl.x, tl.x + fp.x):
				if _Rules.tile_blocked(terrain, xx, yy):
					return false
	return true


static func _dist_to_segment(p: Vector2, a: Vector2, b: Vector2) -> float:
	var ab := b - a
	var l2 := ab.length_squared()
	if l2 < 0.0001:
		return p.distance_to(a)
	var t := clampf((p - a).dot(ab) / l2, 0.0, 1.0)
	return p.distance_to(a + ab * t)

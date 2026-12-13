extends RefCounted
## Stateless "advisor" for LLM prompts: from one observation, suggests a short list of
## concrete, valid next commands (a standard opener and macro loop) with one-line reasons.
## It uses only observe() data, like any player reading the screen. The LLM may follow,
## adapt or ignore it; prompt_meta records that an advisor was shown.
##
## Opener: workers to ~6, barracks at the first suggested spot, workers to 10, a second
## barracks once brass floats, infantry nonstop, defend threats near home, attack_move
## the enemy hq (known, else map.enemy_start) once the army reaches the wave size.

const _Rules = preload("res://ai/game_rules.gd")
const _PromptLib = preload("res://ai/prompt.gd")

const WORKERS_BEFORE_BARRACKS := 6
const WORKERS_TARGET := 10
const WAVE_SIZE := 8
const LATE_WAVE_SIZE := 5       # after LATE_TICK, attack with fewer
const LATE_TICK := 9000
const DEFEND_RADIUS := 14.0
const ARMY_TYPES := ["infantry", "tank"]


static func _v(e: Dictionary) -> Vector2:
	return Vector2(float(e.get("x", 0)), float(e.get("y", 0)))


static func _centroid(es: Array) -> Vector2:
	var c := Vector2.ZERO
	for e in es:
		c += _v(e)
	return c / max(1, es.size())


static func _ids(es: Array) -> Array:
	var out: Array = []
	for e in es:
		out.append(int(e.id))
	return out


## Returns {"calls": [cmd dicts in §5 form], "why": [String], "target": Vector2i, "wave": int}.
static func advise(obs: Dictionary) -> Dictionary:
	var faction := String(obs.get("faction", "hackers"))
	var tick := int(obs.get("tick", 0))
	var res: Dictionary = obs.get("resources", {})
	var brass := int(res.get("brass", 0))
	var pop := int(res.get("pop", 0))
	var pop_cap := int(res.get("pop_cap", 40))
	var own: Dictionary = obs.get("own", {})
	var hq: Dictionary = own.get("hq", {}) if typeof(own.get("hq")) == TYPE_DICTIONARY else {}
	var buildings: Array = own.get("buildings", [])
	var units: Array = _PromptLib.own_units(obs)   # grouped (>30 units) entries expanded
	var avail: Dictionary = obs.get("available", {})
	var map: Dictionary = obs.get("map", {})
	var calls: Array = []
	var why: Array = []
	if hq.is_empty():
		return {"calls": [], "why": ["no hq left"], "target": Vector2i(-1, -1), "wave": WAVE_SIZE}
	var home := _v(hq)
	var workers: Array = units.filter(func(u): return String(u.get("type", "")) == "worker")
	var army: Array = units.filter(func(u): return ARMY_TYPES.has(String(u.get("type", ""))))
	var barracks: Array = buildings.filter(func(b): return String(b.get("type", "")) == "barracks")
	var done_barracks: Array = barracks.filter(func(b): return b.get("done", true))
	var hq_queue: Array = hq.get("queue", [])
	var queued_workers := hq_queue.size()
	var c_worker := _Rules.cost("worker", faction)
	var c_inf := _Rules.cost("infantry", faction)
	var c_bar := _Rules.cost("barracks", faction)

	# 1. Defend: enemy fighters near our base.
	var enemies: Array = obs.get("visible_enemies", [])
	var threats: Array = enemies.filter(func(e): return String(e.get("type", "")) != "worker" \
		and ARMY_TYPES.has(String(e.get("type", ""))) and _v(e).distance_to(home) < DEFEND_RADIUS)
	var defending := false
	if not threats.is_empty() and not army.is_empty():
		var c := _centroid(threats)
		calls.append({"tool": "attack_move", "units": _ids(army), "x": int(c.x), "y": int(c.y)})
		why.append("%d enemy fighters near your base: defend with all %d army units" % [threats.size(), army.size()])
		defending = true

	# 2. Idle workers -> nearest brass node.
	var nodes: Array = obs.get("visible_resources", []).filter(func(r): return int(r.get("amount", 1)) > 0)
	var idle: Array = workers.filter(func(w): return String(w.get("state", "")) == "idle")
	if not idle.is_empty() and not nodes.is_empty():
		var wc := _centroid(idle)
		var best: Dictionary = nodes[0]
		for n in nodes:
			if _v(n).distance_to(wc) < _v(best).distance_to(wc):
				best = n
		calls.append({"tool": "gather", "units": _ids(idle), "node": int(best.id)})
		why.append("%d idle workers: send them to brass node %d" % [idle.size(), int(best.id)])

	# 3. Build order.
	var spots: Array = []
	var bs: Variant = avail.get("build_spots", {})
	if typeof(bs) == TYPE_DICTIONARY:
		var fp := _Rules.footprint("barracks", faction)
		var l: Variant = bs.get("%dx%d" % [fp.x, fp.y], [])
		if typeof(l) == TYPE_ARRAY:
			spots = l
	var can_build_barracks: bool = avail.get("build", ["barracks"]).has("barracks") and not spots.is_empty()
	var want_barracks := 0
	if workers.size() + queued_workers >= WORKERS_BEFORE_BARRACKS or tick > 2400:
		want_barracks = 1
	if done_barracks.size() >= 1 and brass >= c_bar + c_inf * 2:
		want_barracks = 2
	var reserve := 0
	if barracks.size() < want_barracks and can_build_barracks:
		if brass >= c_bar:
			var builder := _pick_builder(workers, Vector2(float(spots[0][0]), float(spots[0][1])))
			if builder >= 0:
				calls.append({"tool": "build", "unit": builder, "building": "barracks", "x": int(spots[0][0]), "y": int(spots[0][1])})
				why.append("build barracks #%d at suggested spot (%d,%d) (cost %d, you have %d)" % [barracks.size() + 1, int(spots[0][0]), int(spots[0][1]), c_bar, brass])
				brass -= c_bar
		else:
			reserve = c_bar
			why.append("save brass for a barracks (%d/%d)" % [brass, c_bar])

	# 4. Workers.
	if workers.size() + queued_workers < WORKERS_TARGET and queued_workers < 2 and pop < pop_cap \
			and brass - reserve >= c_worker:
		calls.append({"tool": "train", "building": int(hq.id), "unit": "worker", "count": 1})
		why.append("train a worker at hq %d (%d/%d workers)" % [int(hq.id), workers.size() + queued_workers + 1, WORKERS_TARGET])
		brass -= c_worker

	# 5. Infantry from every finished barracks with a short queue.
	for b in done_barracks:
		var q: Array = b.get("queue", [])
		if q.size() >= 2 or pop >= pop_cap:
			continue
		var n := mini(2 - q.size(), (brass - reserve) / max(1, c_inf))
		if n > 0:
			calls.append({"tool": "train", "building": int(b.id), "unit": "infantry", "count": n})
			why.append("train %d infantry at barracks %d" % [n, int(b.id)])
			brass -= n * c_inf

	# 6. Attack wave.
	var target := Vector2i(-1, -1)
	for kb in obs.get("known_enemy_buildings", []):
		if String(kb.get("type", "")) == "hq":
			target = Vector2i(int(kb.x), int(kb.y))
	if target.x < 0:
		for e in enemies:
			if String(e.get("type", "")) == "hq":
				target = Vector2i(int(e.x), int(e.y))
	if target.x < 0:
		var es: Variant = map.get("enemy_start", null)
		if typeof(es) == TYPE_ARRAY and es.size() >= 2:
			target = Vector2i(int(es[0]), int(es[1]))
		else:
			var mw := int(map.get("w", 64))
			var mh := int(map.get("h", 64))
			target = Vector2i(mw - 1 - int(home.x), mh - 1 - int(home.y))
	var wave := WAVE_SIZE if tick < LATE_TICK else LATE_WAVE_SIZE
	if not defending and army.size() >= wave:
		calls.append({"tool": "attack_move", "units": _ids(army), "x": target.x, "y": target.y})
		why.append("army of %d >= %d: attack_move to the enemy hq area (%d,%d)" % [army.size(), wave, target.x, target.y])
	elif not defending and not army.is_empty():
		why.append("army %d/%d: keep building before attacking" % [army.size(), wave])

	if calls.is_empty():
		calls.append({"tool": "wait", "ticks": 60})
		why.append("nothing useful to do: wait 60 ticks")
	return {"calls": calls, "why": why, "target": target, "wave": wave}


## A gathering worker close to `at` (keeps idle ones for mining); -1 if none.
static func _pick_builder(workers: Array, at: Vector2) -> int:
	var best := -1
	var bd := INF
	for w in workers:
		var d := _v(w).distance_to(at)
		if String(w.get("state", "")) == "building":
			continue
		if d < bd:
			bd = d
			best = int(w.id)
	return best

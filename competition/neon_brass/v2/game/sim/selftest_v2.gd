extends SceneTree
## Ruleset v2 sim self-test (docs/spec-v2.md). Run:
##   godot --headless --path game -s res://sim/selftest_v2.gd
## Exit code 0 = all checks passed. Uses inline map dictionaries only (no dependency on map files).

const SimScript := preload("res://sim/sim.gd")

var fails := 0
var checks := 0


func _init() -> void:
	var t0 := Time.get_ticks_msec()
	test_ruleset_config()
	test_saturation()
	test_income_cap()
	test_yield()
	test_depot_and_pop()
	test_dropoff_reroute()
	test_turret()
	test_damage_table()
	test_counters_in_combat()
	test_siege()
	test_drone()
	test_research_cost_cancel()
	test_research_effects()
	test_doctrines()
	test_requires_tech_drone()
	test_jam()
	test_faction_techs()
	test_doctrine_visibility()
	test_sweep()
	test_sensor()
	test_masts()
	test_mast_victory()
	test_win_reasons()
	test_observation()
	test_obs_grouping()
	test_real_maps()
	test_ring_trap()
	test_site_resume()
	test_hash_coverage()
	test_determinism()
	test_perf()
	print("")
	print("SELFTEST_V2 %s: %d checks, %d failed (%.1fs)" % ["PASS" if fails == 0 else "FAIL", checks, fails, (Time.get_ticks_msec() - t0) / 1000.0])
	quit(0 if fails == 0 else 1)


func check(cond: bool, what: String) -> void:
	checks += 1
	if not cond:
		fails += 1
		print("  FAIL: ", what)


func section(name: String) -> void:
	print("[%s]" % name)


# ------------------------------------------------------------------ helpers

## A point-symmetric w x h map. pairs: [[x, y, amount, yield_pct?], ...] for player 0's side; each
## is followed by its mirror (spec-v2 A3 ordering). walls: [[x0, y0, x1, y1], ...] blocked rects
## (mirrored too). masts: [[x, y], ...] (mirrored). sites: [[x, y, kind], ...] depot top-lefts.
func sym_map(w: int, h: int, pairs: Array, walls: Array = [], masts: Array = [], sites: Array = [], starts: Array = []) -> Dictionary:
	var rows: Array = []
	for y in h:
		var row := ""
		for x in w:
			var bl := false
			for r in walls:
				if (x >= r[0] and x <= r[2] and y >= r[1] and y <= r[3]) or (w - 1 - x >= r[0] and w - 1 - x <= r[2] and h - 1 - y >= r[1] and h - 1 - y <= r[3]):
					bl = true
			row += "#" if bl else "."
		rows.append(row)
	var res: Array = []
	for pr in pairs:
		var a := {"type": "brass_node", "x": pr[0], "y": pr[1], "amount": pr[2]}
		var b := {"type": "brass_node", "x": w - 1 - pr[0], "y": h - 1 - pr[1], "amount": pr[2]}
		if pr.size() > 3:
			a["yield_pct"] = pr[3]
			b["yield_pct"] = pr[3]
		res.append(a)
		res.append(b)
	var ms: Array = []
	for m in masts:
		ms.append({"x": m[0], "y": m[1]})
		ms.append({"x": w - 1 - m[0], "y": h - 1 - m[1]})
	var ss: Array = []
	for s in sites:
		ss.append({"x": s[0], "y": s[1], "kind": s[2]})
		ss.append({"x": w - 3 - s[0], "y": h - 3 - s[1], "kind": s[2]})
	var st: Array = starts if not starts.is_empty() else [{"x": 7, "y": 7}, {"x": w - 7, "y": h - 7}]
	return {"name": "v2_test_%dx%d" % [w, h], "width": w, "height": h, "ruleset": "v2", "starts": st,
		"tiles": rows, "resources": res, "masts": ms, "sites": ss}


## Standard 48x48 test map: 4 home nodes, a natural pair, a rich centre pair (yield 150), two masts
## and two expansion sites per side.
func std_map() -> Dictionary:
	return sym_map(48, 48, [[12, 3, 1000], [13, 6, 1000], [3, 12, 1000], [6, 13, 1000],
			[4, 28, 1500], [7, 29, 1500], [22, 22, 2000, 150]],
		[], [[10, 34]], [[4, 24, "natural"], [18, 18, "centre"]])


## An empty open map (no nodes) for focused unit tests.
func open_map(w: int = 48, h: int = 48, walls: Array = [], pairs: Array = [], masts: Array = []) -> Dictionary:
	return sym_map(w, h, pairs, walls, masts)


func v2(map: Dictionary, seed: int = 1, f0: String = "hackers", f1: String = "suits", rules: Dictionary = {}) -> SimScript:
	var cfg := {"ruleset": "v2", "seed": seed, "map": map, "players": [{"faction": f0}, {"faction": f1}]}
	if not rules.is_empty():
		cfg["rules"] = rules
	return SimScript.new(cfg)


func run(s: SimScript, n: int) -> void:
	for i in n:
		s.step()


func ids_of(s: SimScript, p: int, type: String) -> Array:
	var out: Array = []
	for e in s._order:
		if e.alive and e.owner == p and e.type == type:
			out.append(e.id)
	return out


func first_of(s: SimScript, p: int, type: String) -> int:
	var a := ids_of(s, p, type)
	return a[0] if not a.is_empty() else -1


func node_at(s: SimScript, x: int, y: int) -> int:
	for e in s._order:
		if e.alive and e.kind == SimScript.K_RESOURCE and e.tx == x and e.ty == y:
			return e.id
	return -1


func kill(s: SimScript, id: int) -> void:
	var e = s.debug_ent(id)
	e.hp = 0
	e.alive = false
	s._dead.append(e)
	s._cleanup()


func err(r: Dictionary) -> String:
	return String(r.get("error", "ok"))


func unit_obs(o: Dictionary, id: int) -> Dictionary:
	for u in o["own"]["units"]:
		if u.has("id") and int(u["id"]) == id:
			return u
	return {}


func bld_obs(o: Dictionary, id: int) -> Dictionary:
	if o["own"]["hq"] != null and int(o["own"]["hq"]["id"]) == id:
		return o["own"]["hq"]
	for b in o["own"]["buildings"]:
		if int(b["id"]) == id:
			return b
	return {}


func site_of(o: Dictionary, x: int, y: int) -> Dictionary:
	for e in o["available"]["expansions"]:
		if int(e["x"]) == x and int(e["y"]) == y:
			return e
	return {}


func enemy_ids(o: Dictionary) -> Array:
	var out: Array = []
	for e in o["visible_enemies"]:
		out.append(int(e["id"]))
	return out


func shots_from(s: SimScript, id: int, since: int) -> int:
	var n := 0
	for ev in s.events_since(since):
		if ev["type"] == "shot" and int(ev.get("from", -1)) == id:
			n += 1
	return n


## Finish building b's research now (test shortcut: progress to one tick before the end, then step).
func finish_research(s: SimScript, bid: int) -> void:
	var b = s.debug_ent(bid)
	b.rprog = b.rtotal - 1
	s.step()


## Give player p a finished tech without the research (test shortcut that goes through the same
## completion path as a real research).
func grant(s: SimScript, p: int, tech: String) -> void:
	var lab := -1
	for e in s._order:
		if e.alive and e.owner == p and e.type == "lab" and e.done and e.rtech == "":
			lab = e.id
			break
	if lab == -1:
		lab = s.debug_spawn(p, "lab", 20 if p == 0 else 25, 3 if p == 0 else 42)
	var b = s.debug_ent(lab)
	b.rtech = tech
	b.rtotal = 1
	b.rprog = 0
	s.step()


# ------------------------------------------------------------------ tests

func test_ruleset_config() -> void:
	section("ruleset selection / data / map choice")
	var s := v2(std_map())
	check(s.v2 and s.ruleset == "v2", "config ruleset v2 -> v2 sim")
	check(String(s.rules.get("ruleset", "")) == "v2", "v2 rules loaded from data/v2")
	check(s.tdata.has("weapons") and s.tech_ids.size() == 8, "tech.json loaded (%d techs)" % s.tech_ids.size())
	check(int(s.bdata["hq"].get("pop_provided", 0)) == 15 and s.udata.has("siege"), "v2 units/buildings loaded")
	var v1 := SimScript.new({"seed": 1, "map": "res://data/maps/test_small.json"})
	check(not v1.v2 and v1.ruleset == "v1" and not v1.rules.has("ruleset"), "no ruleset key -> v1 data")
	var v1b := SimScript.new({"seed": 1, "ruleset": "v1", "map": "res://data/maps/test_small.json"})
	check(not v1b.v2, "ruleset v1 explicit -> v1")
	# map choice: no map -> default_map; "pool" -> map_pool[seed % len]
	check(String(s._v2_map_choice({})) == "district_two", "v2 default map is district_two")
	var pool: Array = s.rules["map_pool"]
	for sd in [0, 1, 2, 3, 7, -1]:
		s.seed_value = sd
		check(String(s._v2_map_choice({"map": "pool"})) == String(pool[posmod(sd, pool.size())]), "pool map for seed %d" % sd)
	s.seed_value = 1
	check(String(s._v2_map_choice({"map": "canal_cross"})) == "canal_cross", "explicit v2 map kept")
	if FileAccess.file_exists("res://data/maps/district_two.json"):
		var sp := SimScript.new({"ruleset": "v2", "seed": 4, "map": "pool"})
		check(sp.observe(0)["map"]["name"] == String(pool[4 % pool.size()]), "pool map loaded and reported in observe().map.name")
	check(s.observe(0)["map"]["name"] == "v2_test_48x48", "observe().map.name is the map used")
	check(s.observe(0).get("ruleset", "") == "v2", "observe().ruleset = v2")
	check(not v1.observe(0).has("ruleset"), "v1 observe has no ruleset key")
	# tools: research only in v2
	check(err(v1.submit(0, {"tool": "research", "building": 1, "tech": "weapons"})) == "bad_tool", "research is bad_tool in v1")
	check(err(s.submit(0, {"tool": "research", "building": 1, "tech": "nonsense"})) == "bad_args", "unknown tech -> bad_args")
	# nested rules override keeps the other mast keys
	var so := v2(std_map(), 1, "hackers", "suits", {"mast": {"victory_ticks": 0}})
	check(so._mast_rule("victory_ticks", -1) == 0 and so._mast_rule("capture_ticks", -1) == 300, "rules.mast override merges one level deep")


func test_saturation() -> void:
	section("node saturation: 1 miner per node, wait, switch")
	# two nodes 3 tiles apart east of the HQ; no other nodes within reach
	var s := v2(open_map(48, 48, [], [[14, 7, 1000], [14, 10, 1000]]))
	var a := node_at(s, 14, 7)
	var b := node_at(s, 14, 10)
	var ws := ids_of(s, 0, "worker")
	check(s.submit(0, {"tool": "gather", "units": [ws[0], ws[1]], "node": a})["ok"], "two workers sent to one node")
	var max_mining := 0
	var waited := -1
	var waited_obs := false
	var switched := false
	var mined_b := false
	for t in 500:
		s.step()
		var n := 0
		for id in [ws[0], ws[1]]:
			var e = s.debug_ent(id)
			if e.gphase == SimScript.G_MINING and e.gnode == a:
				n += 1
			if e.waiting and waited == -1:
				waited = id
				var o := s.observe(0)
				waited_obs = unit_obs(o, id).get("waiting", false) == true and o["summary"]["waiting_workers"].has(id) \
						and unit_obs(o, id)["state"] == "gathering"
		max_mining = maxi(max_mining, n)
		if waited != -1:
			var we = s.debug_ent(waited)
			if we.gnode == b:
				switched = true
			if we.gnode == b and we.gphase == SimScript.G_MINING:
				mined_b = true
	check(max_mining == 1, "never more than node_miners (1) mining one node (max %d)" % max_mining)
	check(waited != -1, "the second worker waits at the occupied node")
	check(waited_obs, "observe reports waiting:true, state gathering, summary.waiting_workers")
	check(switched, "after miner_wait_switch_ticks the waiter switches to the free node")
	check(mined_b, "the switched worker mines the other node")
	# switch timing: waiting worker keeps its node for 20 ticks
	var s2 := v2(open_map(48, 48, [], [[14, 7, 1000], [14, 10, 1000]]))
	var a2 := node_at(s2, 14, 7)
	var w2 := ids_of(s2, 0, "worker")
	s2.submit(0, {"tool": "gather", "units": [w2[0], w2[1]], "node": a2})
	var first_wait := -1
	var switch_tick := -1
	for t in 400:
		s2.step()
		for id in [w2[0], w2[1]]:
			var e = s2.debug_ent(id)
			if e.waiting and first_wait == -1:
				first_wait = s2.tick
			if first_wait != -1 and switch_tick == -1 and e.gnode != a2:
				switch_tick = s2.tick
	check(first_wait != -1 and switch_tick - first_wait == 19, "switch after 20 waiting ticks (waited %d..%d)" % [first_wait, switch_tick])
	# v1 keeps unlimited sharing
	var v1 := SimScript.new({"seed": 1, "map": open_map(48, 48, [], [[14, 7, 1000]])})
	var nv := node_at(v1, 14, 7)
	v1.submit(0, {"tool": "gather", "units": ids_of(v1, 0, "worker"), "node": nv})
	var both := false
	for t in 300:
		v1.step()
		var n := 0
		for id in ids_of(v1, 0, "worker"):
			if v1.debug_ent(id).gphase == SimScript.G_MINING:
				n += 1
		if n >= 2:
			both = true
	check(both, "v1: several workers mine one node at once (no saturation)")


func test_income_cap() -> void:
	section("saturation caps income at one node")
	var incomes := {}
	for nw in [2, 8]:
		var s := v2(open_map(48, 48, [], [[12, 7, 5000]]))
		var nd := node_at(s, 12, 7)
		var ws := ids_of(s, 0, "worker")
		while ws.size() < nw:
			ws.append(s.debug_spawn(0, "worker", 9.5, 9.5))
		ws = ws.slice(0, nw)
		s.submit(0, {"tool": "gather", "units": ws, "node": nd})
		var b0: int = s.players[0].brass
		run(s, 1200)
		incomes[nw] = s.players[0].brass - b0
	var carry: int = s_carry("hackers")
	var cap: int = (1200 / 120 + 1) * carry
	print("  1 node, 60 s: 2 workers +%d, 8 workers +%d (cap %d)" % [incomes[2], incomes[8], cap])
	check(incomes[8] <= cap, "8 workers on one node cannot exceed one miner's throughput (%d <= %d)" % [incomes[8], cap])
	check(incomes[8] - incomes[2] <= 2 * carry, "8 workers earn about what 2 earn (%d vs %d)" % [incomes[8], incomes[2]])
	check(incomes[2] > 0, "income flows")


func s_carry(f: String) -> int:
	var s := v2(open_map())
	return int(s.udata["worker"][f]["carry"])


func test_yield() -> void:
	section("yield_pct")
	var s := v2(open_map(48, 48, [], [[12, 7, 5000, 150]]))
	var nd := node_at(s, 12, 7)
	var w: int = ids_of(s, 0, "worker")[0]
	s.submit(0, {"tool": "gather", "units": [w], "node": nd})
	var got := -1
	for t in 400:
		s.step()
		var e = s.debug_ent(w)
		if e.gphase == SimScript.G_TO_DROP:
			got = e.carrying
			break
	check(got == s_carry("hackers") * 150 / 100, "a trip from a 150%% node carries carry*150/100 (%d)" % got)
	check(s.observe(0)["visible_resources"][0].get("yield_pct", 0) == 150, "observe reports yield_pct on rich nodes")


func test_depot_and_pop() -> void:
	section("depot: drop-off and population")
	var s := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	var o := s.observe(0)
	check(o["resources"]["pop_cap"] == 15 and o["resources"]["pop_max"] == 60, "HQ alone: pop_cap 15, pop_max 60 (%s)" % [o["resources"]])
	var hq := first_of(s, 0, "hq")
	# fill to 15/15 and check the pop_cap detail
	for i in 11:
		s.debug_spawn(0, "worker", 9.5, 9.5)
	var r := s.submit(0, {"tool": "train", "building": hq, "unit": "worker"})
	check(err(r) == "pop_cap" and String(r.get("detail", "")) == "pop 15/15: finish a depot (+10, max 60)", "pop_cap detail says how to fix (%s)" % [r])
	# a depot under construction gives nothing; a finished one +10
	var s2 := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	var w: int = ids_of(s2, 0, "worker")[0]
	s2.debug_set_brass(0, 1000)
	check(s2.submit(0, {"tool": "build", "unit": w, "building": "depot", "x": 12, "y": 4})["ok"], "build a depot near the HQ")
	run(s2, 5)
	var dep := first_of(s2, 0, "depot")
	check(dep != -1 and not s2.debug_ent(dep).done and s2.pop_cap(0) == 15, "depot under construction adds no pop (%d)" % s2.pop_cap(0))
	run(s2, 500)
	check(s2.debug_ent(dep).done and s2.pop_cap(0) == 25, "finished depot adds +10 pop (%d)" % s2.pop_cap(0))
	for i in 6:
		s2.debug_spawn(0, "depot", 4 + i * 4, 20)
	check(s2.pop_cap(0) == 60, "pop_cap is capped at pop_max 60 (%d)" % s2.pop_cap(0))
	# a far node with a depot next to it: deposits go to the depot
	var s3 := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	var far := node_at(s3, 30, 7)
	var dep3 := s3.debug_spawn(0, "depot", 26, 6)
	var w3: int = ids_of(s3, 0, "worker")[0]
	# the far node must be explored to gather it
	s3.debug_spawn(0, "infantry", 29.5, 9.5)
	s3.submit(0, {"tool": "gather", "units": [w3], "node": far})
	var b0: int = s3.players[0].brass
	run(s3, 600)
	var to_depot := 0
	var to_hq := 0
	for ev in s3.events_since(0):
		if ev["type"] == "deposit":
			if int(ev["to"]) == dep3:
				to_depot += 1
			else:
				to_hq += 1
	check(to_depot >= 2 and to_hq == 0, "worker returns brass to the nearer depot (%d depot, %d hq)" % [to_depot, to_hq])
	check(s3.players[0].brass > b0, "depot deposits add brass")
	check(s3.observe(0)["bases"].size() == 2, "observe().bases lists hq and depot")


func test_dropoff_reroute() -> void:
	section("drop-off cache invalidation")
	# a depot dies: workers re-route to the HQ
	var s := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	var far := node_at(s, 30, 7)
	var dep := s.debug_spawn(0, "depot", 26, 6)
	var hq := first_of(s, 0, "hq")
	s.debug_spawn(0, "infantry", 29.5, 9.5)
	var w: int = ids_of(s, 0, "worker")[0]
	s.submit(0, {"tool": "gather", "units": [w], "node": far})
	# wait until it is carrying toward the depot
	for t in 600:
		s.step()
		var e = s.debug_ent(w)
		if e.gphase == SimScript.G_TO_DROP and e.dpath == dep:
			break
	check(s.debug_ent(w).dpath == dep, "worker heading to the depot")
	kill(s, dep)
	s.step()
	check(s.debug_ent(w).dpath == hq and s.debug_ent(w).drop == hq, "after the depot dies the worker re-routes to the HQ")
	var dep_hq := false
	var t0: int = s.tick
	run(s, 900)
	for ev in s.events_since(t0):
		if ev["type"] == "deposit" and int(ev["to"]) == hq:
			dep_hq = true
	check(dep_hq, "brass reaches the HQ after the depot died")
	# a new depot finishes: cached drop-offs are dropped, returning workers switch to it
	var s2 := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	var far2 := node_at(s2, 30, 7)
	s2.debug_spawn(0, "infantry", 29.5, 9.5)
	var w2: int = ids_of(s2, 0, "worker")[0]
	s2.submit(0, {"tool": "gather", "units": [w2], "node": far2})
	for t in 800:
		s2.step()
		if s2.debug_ent(w2).gphase == SimScript.G_TO_DROP:
			break
	check(s2.debug_ent(w2).gphase == SimScript.G_TO_DROP and s2.debug_ent(w2).dpath == first_of(s2, 0, "hq"), "worker returning to the HQ")
	var dep2 := s2.debug_spawn(0, "depot", 26, 6)
	s2.step()
	check(s2.debug_ent(w2).dpath == dep2, "a newly finished depot closer to the worker takes over its return trip")


func test_turret() -> void:
	section("turret: anchor rule, fire, jam")
	var s := v2(open_map())
	s.debug_set_brass(0, 2000)
	var w: int = ids_of(s, 0, "worker")[0]
	var r := s.submit(0, {"tool": "build", "unit": w, "building": "turret", "x": 11, "y": 7})
	check(err(r) == "requires_building" and String(r.get("detail", "")).contains("barracks"), "turret requires a finished barracks (%s)" % [r])
	s.debug_spawn(0, "barracks", 2, 12)
	# HQ centre is (7,7); a 2x2 at (11,7) has centre (12,8): 5.1 tiles -> ok
	check(s.submit(0, {"tool": "build", "unit": w, "building": "turret", "x": 11, "y": 7})["ok"], "turret within 8 tiles of the HQ ok")
	# far spot: explore it first so only the anchor rule can fail
	s.debug_spawn(0, "infantry", 20.5, 7.5)
	run(s, 11)
	r = s.submit(0, {"tool": "build", "unit": w, "building": "turret", "x": 18, "y": 7})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("must be within 8 tiles of your hq or a depot"), "turret 12 tiles out -> bad_placement with anchor detail (%s)" % [r])
	check(s.placement_error(0, "turret", 18, 7) == "bad_placement", "placement_error applies the anchor rule")
	# boundary: centre exactly 8 tiles from the HQ centre (7,7) -> (15,7): top-left (14,6)
	check(s.placement_error(0, "turret", 14, 6) == "", "centre exactly 8 tiles away is inside the radius")
	check(s.placement_error(0, "turret", 15, 6) == "bad_placement", "centre 9 tiles away is outside")
	# a finished depot anchors too
	s.debug_spawn(0, "depot", 20, 10)
	check(s.placement_error(0, "turret", 18, 7) == "", "a finished depot is an anchor")
	var o := s.observe(0)
	var spots: Array = o["available"]["build_spots"].get("2x2", [])
	check(spots.size() > 0, "observe suggests 2x2 turret spots (%d)" % spots.size())
	var all_ok := true
	for sp in spots:
		if s.placement_error(0, "turret", sp[0], sp[1]) != "":
			all_ok = false
	check(all_ok, "every suggested 2x2 spot is a valid turret placement")
	# fires at enemy units in range (units only), like the HQ turret
	var s2 := v2(open_map(), 1, "hackers", "suits", {"damage_jitter_pct": 0})
	var tu := s2.debug_spawn(0, "turret", 20, 20)
	var en := s2.debug_spawn(1, "infantry", 25.0, 21.0)
	var hp0: int = s2.debug_ent(en).hp
	run(s2, 40)
	check(shots_from(s2, tu, 0) > 0, "turret fires at an enemy unit in range")
	check(s2.debug_ent(en) == null or s2.debug_ent(en).hp < hp0, "turret shots deal damage")
	# jammed: no shots while tick < jammed_until
	var s3 := v2(open_map(), 1, "hackers", "suits", {"damage_jitter_pct": 0})
	var tu3 := s3.debug_spawn(0, "turret", 20, 20)
	s3.debug_spawn(1, "tank", 25.0, 21.0)
	s3.debug_ent(tu3).jammed_until = 100
	run(s3, 90)
	check(shots_from(s3, tu3, 0) == 0, "jammed turret does not fire")
	check(s3.observe(0)["own"]["buildings"][0].get("jammed", false) == true, "observe marks own jammed building")
	run(s3, 40)
	check(shots_from(s3, tu3, 0) > 0, "turret fires again after the jam ends")


func test_damage_table() -> void:
	section("damage table: every weapon vs every armour class (+ splash)")
	var s := v2(open_map())
	var light := s.debug_spawn(1, "worker", 30.5, 30.5)      # light, armour 0 (suits worker)
	var armd := s.debug_spawn(1, "tank", 34.5, 30.5)         # armoured, armour 1
	var stru := s.debug_spawn(1, "barracks", 30, 36)         # structure, armour 2 (suits)
	var table: Dictionary = s.rules["damage_table"]
	var targets := {"light": light, "armoured": armd, "structure": stru}
	for wpn in ["rifle", "cannon", "charge", "blast", "bolt"]:
		for cls in ["light", "armoured", "structure"]:
			var t = s.debug_ent(targets[cls])
			t.hp = 10000
			var pr := SimScript.Proj.new()
			pr.owner = 0
			pr.src = -1
			pr.target = t.id
			pr.dmg = 100
			pr.wpn = wpn
			s._impact(pr)
			var want := maxi(1, 100 * int(table[wpn][cls]) / 100 - t.armor)
			check(10000 - t.hp == want, "%s vs %s: %d damage (want %d)" % [wpn, cls, 10000 - t.hp, want])
	# splash uses each victim's own class
	var s2 := v2(open_map())
	var main := s2.debug_spawn(1, "worker", 30.5, 30.5)
	var v_light := s2.debug_spawn(1, "worker", 31.0, 30.5)
	var v_arm := s2.debug_spawn(1, "tank", 30.5, 31.2)
	var tb: Dictionary = s2.rules["damage_table"]
	s2._build_cells()    # splash looks units up in the spatial grid, rebuilt every step
	for wpn in ["cannon", "blast", "charge"]:
		for id in [main, v_light, v_arm]:
			s2.debug_ent(id).hp = 10000
		var pr := SimScript.Proj.new()
		pr.owner = 0
		pr.src = -1
		pr.target = main
		pr.x = 30500
		pr.y = 30500
		pr.dmg = 100
		pr.splash = 1500
		pr.splash_pct = 60
		pr.wpn = wpn
		s2._impact(pr)
		var sd := 100 * 60 / 100
		var wl := maxi(1, sd * int(tb[wpn]["light"]) / 100 - s2.debug_ent(v_light).armor)
		var wa := maxi(1, sd * int(tb[wpn]["armoured"]) / 100 - s2.debug_ent(v_arm).armor)
		check(10000 - s2.debug_ent(v_light).hp == wl, "%s splash vs light: %d (want %d)" % [wpn, 10000 - s2.debug_ent(v_light).hp, wl])
		check(10000 - s2.debug_ent(v_arm).hp == wa, "%s splash vs armoured: %d (want %d)" % [wpn, 10000 - s2.debug_ent(v_arm).hp, wa])
	# minimum 1 damage
	var t = s.debug_ent(stru)
	t.hp = 1000
	var pr2 := SimScript.Proj.new()
	pr2.owner = 0
	pr2.target = stru
	pr2.dmg = 2
	pr2.wpn = "rifle"
	s._impact(pr2)
	check(1000 - t.hp == 1, "damage floor is 1")
	check(not s.udata["tank"]["hackers"].has("building_pct"), "v2 data has no building_pct")


func test_counters_in_combat() -> void:
	section("counters through real fire (antiarmor vs tank vs infantry)")
	# antiarmor (charge) hits a tank much harder than an infantry
	var dmg_vs := {}
	for tt in ["tank", "infantry"]:
		var s := v2(open_map(), 3, "hackers", "suits", {"damage_jitter_pct": 0})
		var aa := s.debug_spawn(0, "antiarmor", 20.5, 20.5)
		var tg := s.debug_spawn(1, tt, 23.5, 20.5)
		var tgt = s.debug_ent(tg)
		tgt.dmg = 0    # target does not shoot back
		tgt.hp = 5000
		run(s, 30)
		dmg_vs[tt] = 5000 - s.debug_ent(tg).hp
		check(shots_from(s, aa, 0) >= 1, "antiarmor fires at %s" % tt)
	print("  antiarmor first volley: vs tank %d, vs infantry %d" % [dmg_vs["tank"], dmg_vs["infantry"]])
	check(dmg_vs["tank"] > 3 * dmg_vs["infantry"], "charge vs armoured >> charge vs light")


func test_siege() -> void:
	section("siege: min_range")
	var s := v2(open_map(), 1, "hackers", "suits", {"damage_jitter_pct": 0})
	var sg := s.debug_spawn(0, "siege", 20.5, 20.5)
	var close := s.debug_spawn(1, "worker", 22.0, 20.5)   # 1.5 tiles: inside min_range 2.5
	run(s, 30)
	check(s.debug_ent(sg).target == -1, "auto-acquire skips a target inside min_range")
	check(s.submit(0, {"tool": "attack", "units": [sg], "target": close})["ok"], "explicit attack on a too-close target accepted")
	var x0: int = s.debug_ent(sg).x
	run(s, 120)
	var e = s.debug_ent(sg)
	check(shots_from(s, sg, 0) == 0, "siege never fires inside min_range")
	check(e.order == SimScript.O_ATTACK and e.target == close and e.x == x0, "it holds position with the attack order")
	# move the target out to 6 tiles: in range, outside min_range -> fires
	var c = s.debug_ent(close)
	c.x = 26500
	c.ox = c.x
	var t0: int = s.tick
	run(s, 100)
	check(shots_from(s, sg, t0) > 0, "siege fires at a target between min_range and range")
	# auto-acquire a target in its band (spotted by a friend, beyond its own vision)
	var s2 := v2(open_map(), 1, "hackers", "suits", {"damage_jitter_pct": 0})
	var sg2 := s2.debug_spawn(0, "siege", 10.5, 20.5)
	s2.debug_spawn(0, "infantry", 16.5, 22.5)              # spotter
	var far := s2.debug_spawn(1, "worker", 19.0, 20.5)     # 8.5 tiles (range 9, vision 7)
	run(s2, 120)
	check(shots_from(s2, sg2, 0) > 0, "idle siege engages a spotted target beyond its own vision")
	check(s2.debug_ent(far) == null or s2.debug_ent(far).hp < s2.debug_ent(far).max_hp, "the spotted target takes damage")


func test_drone() -> void:
	section("drone: flies over blocked tiles")
	# a solid wall at x = 22..25 across the whole map
	var s := v2(open_map(48, 48, [[22, 0, 23, 47]]), 1, "suits", "hackers")
	check(s.is_blocked(22, 20) and s.is_blocked(25, 20), "wall present")
	var d := s.debug_spawn(0, "drone", 18.5, 20.5)
	var e = s.debug_ent(d)
	check(e.flying, "drone is flying")
	check(s.submit(0, {"tool": "move", "units": [d], "x": 30.5, "y": 20.5})["ok"], "move across the wall")
	var over_wall := false
	var ticks := 0
	for t in 200:
		s.step()
		ticks += 1
		if s.is_blocked(e.x / 1000, e.y / 1000):
			over_wall = true
		if e.order == SimScript.O_IDLE:
			break
	check(over_wall, "drone passed over blocked tiles")
	check(absi(e.x - 30500) <= 1 and absi(e.y - 20500) <= 1, "drone reached the goal (%d,%d)" % [e.x, e.y])
	var straight: int = (12000 + e.speed - 1) / e.speed
	check(ticks <= straight + 2, "straight line, no detour (%d ticks, straight %d)" % [ticks, straight])
	# a ground unit cannot cross
	var g := s.debug_spawn(0, "infantry", 18.5, 22.5)
	s.submit(0, {"tool": "move", "units": [g], "x": 30.5, "y": 22.5})
	run(s, 200)
	check(s.debug_ent(g).x < 22000, "ground unit stays on its side of the wall")
	# goal on a blocked tile: the drone hovers there
	s.submit(0, {"tool": "move", "units": [d], "x": 22.5, "y": 10.5})
	run(s, 100)
	check(absi(e.x - 22500) <= 1 and s.is_blocked(e.x / 1000, e.y / 1000), "drone can stop over a blocked tile")
	# clamped to the map
	s.submit(0, {"tool": "move", "units": [d], "x": 0.0, "y": 0.0})
	run(s, 300)
	check(e.x >= 0 and e.y >= 0 and e.x < 48000 and e.y < 48000, "position stays on the map")
	# no separation, no eviction
	var d2 := s.debug_spawn(0, "drone", 10.5, 30.5)
	var d3 := s.debug_spawn(0, "drone", 10.5, 30.5)
	run(s, 20)
	check(s.debug_ent(d2).x == s.debug_ent(d3).x and s.debug_ent(d2).y == s.debug_ent(d3).y, "drones are not pushed apart")
	s.debug_spawn(0, "barracks", 10, 30)
	check(s.debug_ent(d2).x == 10500 and s.debug_ent(d2).y == 30500, "drones are not evicted by a new building")
	check(s.observe(0)["own"]["units"][0].has("id"), "observe ok with drones")
	var fl := false
	for u in s.observe(0)["own"]["units"]:
		if int(u["id"]) == d2 and u.get("flying", false):
			fl = true
	check(fl, "observe marks drones flying:true")
	# drones are hit by every weapon
	var s2 := v2(open_map(), 1, "suits", "hackers", {"damage_jitter_pct": 0})
	var dr := s2.debug_spawn(0, "drone", 20.5, 20.5)
	s2.debug_spawn(1, "infantry", 23.5, 20.5)
	s2.debug_ent(dr).dmg = 0
	run(s2, 40)
	check(s2.debug_ent(dr) == null or s2.debug_ent(dr).hp < s2.debug_ent(dr).max_hp, "infantry hits a drone")


func test_research_cost_cancel() -> void:
	section("research: validation, cost at apply, reservation at submit, cancel refund")
	var s := v2(open_map())
	var lab1 := s.debug_spawn(0, "lab", 12, 3)
	var lab2 := s.debug_spawn(0, "lab", 12, 12)
	var r := s.submit(0, {"tool": "research", "building": lab1, "tech": "weapons"})
	check(err(r) == "requires_building" or r["ok"], "research accepted or needs requirement (%s)" % [r])
	s.debug_set_brass(0, 200)
	s._queue.clear()
	check(s.submit(0, {"tool": "research", "building": lab1, "tech": "weapons"})["ok"], "research weapons (150) ok with 200 brass")
	check(s.players[0].brass == 200, "not charged at submit")
	r = s.submit(0, {"tool": "research", "building": lab2, "tech": "armor"})
	check(err(r) == "cant_afford", "pending research reserves its cost at submit (%s)" % [r])
	r = s.submit(0, {"tool": "research", "building": lab2, "tech": "weapons"})
	check(err(r) == "bad_args", "same tech already pending -> bad_args (%s)" % [r])
	s.debug_set_brass(0, 1000)
	r = s.submit(0, {"tool": "research", "building": lab1, "tech": "armor"})
	check(err(r) == "queue_full", "a lab with a pending research is busy (%s)" % [r])
	s.debug_set_brass(0, 200)
	s.step()
	check(s.players[0].brass == 50, "charged when applied (%d)" % s.players[0].brass)
	var b = s.debug_ent(lab1)
	check(b.rtech == "weapons" and b.rprog == 1, "research in progress (prog %d)" % b.rprog)
	var o := s.observe(0)
	check(bld_obs(o, lab1).get("researching", {}).get("tech", "") == "weapons", "observe own.buildings[].researching")
	check(o["tech"]["researching"].size() == 1 and o["tech"]["researching"][0]["building"] == lab1, "observe tech.researching")
	s.debug_set_brass(0, 1000)
	r = s.submit(0, {"tool": "research", "building": lab1, "tech": "armor"})
	check(err(r) == "queue_full" and String(r.get("detail", "")).contains("cancel"), "one research at a time per building (%s)" % [r])
	r = s.submit(0, {"tool": "research", "building": lab2, "tech": "weapons"})
	check(err(r) == "bad_args", "tech in progress elsewhere -> bad_args (%s)" % [r])
	s.debug_set_brass(0, 50)
	check(s.submit(0, {"tool": "cancel", "building": lab1, "index": 0})["ok"], "cancel research")
	s.step()
	check(s.players[0].brass == 200 and b.rtech == "", "cancel refunds in full (%d)" % s.players[0].brass)
	check(err(s.submit(0, {"tool": "cancel", "building": lab1, "index": 0})) == "bad_args", "cancel with nothing to cancel -> bad_args")
	# progress 1 per tick, done after `ticks`
	s.submit(0, {"tool": "research", "building": lab1, "tech": "logistics"})
	s.step()
	var ticks: int = s.tdata["logistics"]["ticks"]
	run(s, ticks - 2)
	check(not s.players[0].tech_done.has("logistics"), "not done one tick early")
	run(s, 1)
	check(s.players[0].tech_done.has("logistics"), "done after exactly `ticks` ticks")
	var ev := false
	for e in s.events_since(0):
		if e["type"] == "research_done" and e["tech"] == "logistics" and int(e["from"]) == lab1 and int(e["owner"]) == 0:
			ev = true
	check(ev, "research_done event {tech, from, owner}")
	check(err(s.submit(0, {"tool": "research", "building": lab2, "tech": "logistics"})) == "bad_args", "already researched -> bad_args")
	# not a lab / not finished / not own
	var hq := first_of(s, 0, "hq")
	check(err(s.submit(0, {"tool": "research", "building": hq, "tech": "armor"})) == "bad_args", "HQ cannot research")
	check(err(s.submit(1, {"tool": "research", "building": lab2, "tech": "armor"})) == "not_owner", "enemy lab -> not_owner")
	s.debug_set_brass(0, 1000)
	var w: int = ids_of(s, 0, "worker")[0]
	s.debug_spawn(0, "barracks", 2, 16)
	var spot: Array = s.observe(0)["available"]["build_spots"]["3x3"][0]
	check(s.submit(0, {"tool": "build", "unit": w, "building": "lab", "x": spot[0], "y": spot[1]})["ok"], "build another lab")
	s.step()
	var lab3: int = ids_of(s, 0, "lab")[2]
	check(err(s.submit(0, {"tool": "research", "building": lab3, "tech": "armor"})) == "requires_building", "unfinished lab -> requires_building")
	var ar: Dictionary = s.observe(0)["available"]["research"]
	check(ar.has(str(lab2)) and not ar.has(str(lab3)) and not ar[str(lab2)].has("logistics") and ar[str(lab2)].has("armor"), "available.research lists startable techs per finished idle lab (%s)" % [ar])


func test_research_effects() -> void:
	section("research effects: existing + new units, hp_pct, carry, speed, train time")
	var s := v2(open_map(), 1, "hackers", "suits")
	var inf0 := s.debug_spawn(0, "infantry", 10.5, 20.5)
	var tank0 := s.debug_spawn(0, "tank", 12.5, 20.5)
	var w0: int = ids_of(s, 0, "worker")[0]
	var base_inf: int = s.udata["infantry"]["hackers"]["dmg"]
	grant(s, 0, "weapons")
	check(s.debug_ent(inf0).dmg == (base_inf * 115 + 50) / 100, "weapons: existing infantry dmg %d -> %d" % [base_inf, s.debug_ent(inf0).dmg])
	check(s.debug_ent(tank0).dmg == (22 * 115 + 50) / 100, "weapons: existing tank dmg -> %d" % s.debug_ent(tank0).dmg)
	check(s.debug_ent(w0).dmg == 0, "weapons does not touch workers (army only)")
	var inf1 := s.debug_spawn(0, "infantry", 10.5, 22.5)
	check(s.debug_ent(inf1).dmg == s.debug_ent(inf0).dmg, "new units get the upgrade")
	grant(s, 0, "weapons")    # granting twice must not compound
	check(s.debug_ent(inf0).dmg == (base_inf * 115 + 50) / 100, "effects are never compounded")
	grant(s, 0, "armor")
	check(s.debug_ent(inf0).armor == int(s.udata["infantry"]["hackers"]["armor"]) + 1, "armor +1")
	grant(s, 0, "logistics")
	check(s.debug_ent(w0).carry_cap == s_carry("hackers") + 2, "logistics: worker carry %d -> %d" % [s_carry("hackers"), s.debug_ent(w0).carry_cap])
	grant(s, 0, "mobility")
	check(s.debug_ent(tank0).speed == (130 * 112 + 50) / 100, "mobility: tank speed -> %d" % s.debug_ent(tank0).speed)
	check(s.debug_ent(w0).speed == 135, "mobility does not touch workers")
	grant(s, 0, "swarm")
	check(s.debug_ent(inf0).speed == (150 * (100 + 12 + 15) + 50) / 100, "mobility + swarm stack on infantry speed (%d)" % s.debug_ent(inf0).speed)
	check(s.debug_ent(inf0).ab_range == 5000 + 2000, "swarm: hijack range +2 tiles (%d)" % s.debug_ent(inf0).ab_range)
	check(s._train_ticks(0, "hackers", "infantry") == (180 * 70 + 50) / 100, "swarm: infantry train time -30%% (%d)" % s._train_ticks(0, "hackers", "infantry"))
	var hq := first_of(s, 0, "hq")
	s.debug_spawn(0, "barracks", 14, 14)
	var bar := first_of(s, 0, "barracks")
	s.debug_set_brass(0, 1000)
	s.submit(0, {"tool": "train", "building": bar, "unit": "infantry"})
	s.step()
	check(int(bld_obs(s.observe(0), bar)["queue"][0]["left_ticks"]) == 126 - 1, "observe queue left_ticks uses the shortened train time")
	run(s, 125)
	check(ids_of(s, 0, "infantry").size() == 3, "infantry trained in 126 ticks")
	# overclock: tank dmg +20 (stacks with weapons), slow ticks doubled
	var s2 := v2(open_map(), 1, "hackers", "suits")
	var tk := s2.debug_spawn(0, "tank", 12.5, 20.5)
	grant(s2, 0, "overclock")
	check(s2.debug_ent(tk).dmg == (22 * 120 + 50) / 100 and s2.debug_ent(tk).slow_ticks == 80, "overclock: tank dmg %d, slow_ticks %d" % [s2.debug_ent(tk).dmg, s2.debug_ent(tk).slow_ticks])
	# fortress: hp_pct raises max and current hp by the delta, range_add
	var s3 := v2(open_map(), 1, "suits", "hackers")
	var tu := s3.debug_spawn(0, "turret", 12, 12)
	var t = s3.debug_ent(tu)
	t.hp = 400
	var enf := s3.debug_spawn(0, "infantry", 20.5, 20.5)
	grant(s3, 0, "fortress")
	check(t.max_hp == 750 and t.hp == 650, "fortress: turret max_hp 500 -> %d, damaged hp 400 -> %d" % [t.max_hp, t.hp])
	check(t.rng == 6000 + 2000, "fortress: turret range +2 tiles (%d)" % t.rng)
	check(s3.debug_ent(enf).armor == 1 + 1, "fortress: Enforcer armour +1")
	var tu2 := s3.debug_spawn(0, "turret", 16, 12)
	check(s3.debug_ent(tu2).max_hp == 750 and s3.debug_ent(tu2).hp == 750, "a new turret is built with the bonus")
	# a turret under construction when fortress lands
	var s4 := v2(open_map(), 1, "suits", "hackers")
	s4.debug_spawn(0, "barracks", 2, 14)
	s4.debug_set_brass(0, 1000)
	var w4: int = ids_of(s4, 0, "worker")[0]
	s4.submit(0, {"tool": "build", "unit": w4, "building": "turret", "x": 11, "y": 7})
	s4.step()
	var tc := first_of(s4, 0, "turret")
	var hp_before: int = s4.debug_ent(tc).hp
	grant(s4, 0, "fortress")
	check(s4.debug_ent(tc).max_hp == 750 and s4.debug_ent(tc).hp > hp_before, "a turret under construction gets the hp bonus too")
	run(s4, 600)
	check(s4.debug_ent(tc).done and s4.debug_ent(tc).hp == 750, "it finishes at the boosted max hp (%d)" % s4.debug_ent(tc).hp)


func test_doctrines() -> void:
	section("doctrines: exclusive (pending, in progress, done, cancelled)")
	var s := v2(open_map(), 1, "hackers", "suits")
	var la := s.debug_spawn(0, "lab", 12, 3)
	var lb := s.debug_spawn(0, "lab", 12, 12)
	s.debug_set_brass(0, 2000)
	check(s.submit(0, {"tool": "research", "building": la, "tech": "swarm"})["ok"], "swarm accepted")
	var r := s.submit(0, {"tool": "research", "building": lb, "tech": "overclock"})
	check(err(r) == "limit_reached" and String(r["detail"]).begins_with("doctrine already chosen: swarm"), "pending doctrine blocks another (%s)" % [r])
	check(s.submit(0, {"tool": "research", "building": lb, "tech": "weapons"})["ok"], "upgrades are not exclusive")
	s.step()
	r = s.submit(0, {"tool": "research", "building": la, "tech": "overclock"})
	check(err(r) == "queue_full" or err(r) == "limit_reached", "busy lab / doctrine chosen (%s)" % [r])
	var lc := s.debug_spawn(0, "lab", 20, 3)
	r = s.submit(0, {"tool": "research", "building": lc, "tech": "overclock"})
	check(err(r) == "limit_reached" and String(r["detail"]).contains("cancel"), "in-progress doctrine blocks another (%s)" % [r])
	check(s.observe(0)["tech"]["doctrine"] == "swarm", "observe tech.doctrine = in-progress doctrine")
	check(not s.observe(0)["available"]["research"].get(str(lc), []).has("overclock"), "available.research hides other doctrines")
	s.submit(0, {"tool": "cancel", "building": la, "index": 0})
	s.step()
	check(s.observe(0)["tech"]["doctrine"] == null, "cancelling frees the doctrine choice")
	check(s.submit(0, {"tool": "research", "building": lc, "tech": "overclock"})["ok"], "another doctrine allowed after cancel")
	s.step()
	finish_research(s, lc)
	check(s.players[0].tech_done.has("overclock"), "overclock done")
	r = s.submit(0, {"tool": "research", "building": la, "tech": "swarm"})
	check(err(r) == "limit_reached" and String(r["detail"]) == "doctrine already chosen: overclock", "done doctrine blocks the rest (%s)" % [r])
	# a doctrine lab destroyed mid-research frees the choice
	var s2 := v2(open_map(), 1, "suits", "hackers")
	var l2 := s2.debug_spawn(0, "lab", 12, 3)
	var l3 := s2.debug_spawn(0, "lab", 12, 12)
	s2.debug_set_brass(0, 2000)
	s2.submit(0, {"tool": "research", "building": l2, "tech": "fortress"})
	s2.step()
	kill(s2, l2)
	check(s2.submit(0, {"tool": "research", "building": l3, "tech": "drone_wing"})["ok"], "lab destroyed mid-research frees the doctrine")


func test_requires_tech_drone() -> void:
	section("requires_tech: drone needs drone_wing")
	var s := v2(open_map(), 1, "suits", "hackers")
	var lab := s.debug_spawn(0, "lab", 12, 3)
	s.debug_set_brass(0, 2000)
	var r := s.submit(0, {"tool": "train", "building": lab, "unit": "drone"})
	check(err(r) == "requires_tech" and String(r["detail"]).contains("drone_wing"), "drone before drone_wing -> requires_tech (%s)" % [r])
	check(not s.observe(0)["available"]["train"].has(str(lab)), "lab not in available.train before drone_wing")
	s.submit(0, {"tool": "research", "building": lab, "tech": "drone_wing"})
	s.step()
	finish_research(s, lab)
	check(s.observe(0)["available"]["train"].get(str(lab), []) == ["drone"], "available.train[lab] = [drone] after drone_wing")
	check(s.submit(0, {"tool": "train", "building": lab, "unit": "drone"})["ok"], "drone trainable after drone_wing")
	run(s, 260)
	check(ids_of(s, 0, "drone").size() == 1, "drone trained")
	# Hackers: the lab trains nothing and cannot train drones
	var h := v2(open_map(), 1, "hackers", "suits")
	var hl := h.debug_spawn(0, "lab", 12, 3)
	check(err(h.submit(0, {"tool": "train", "building": hl, "unit": "drone"})) == "bad_args", "hackers lab cannot train drones")
	check(not h.observe(0)["available"]["train"].has(str(hl)), "hackers lab not in available.train")


func test_jam() -> void:
	section("jam: Hackers tank, needs overclock")
	var s := v2(open_map(), 1, "hackers", "suits", {"damage_jitter_pct": 0})
	var tk := s.debug_spawn(0, "tank", 10.5, 20.5)
	var et := s.debug_spawn(1, "turret", 24, 20)
	s.debug_spawn(0, "infantry", 18.5, 21.5)   # spotter
	run(s, 11)
	var r := s.submit(0, {"tool": "use_ability", "unit": tk, "ability": "jam", "target": et})
	check(err(r) == "no_ability" and String(r["detail"]).contains("overclock"), "jam before overclock -> no_ability (%s)" % [r])
	check(not unit_obs(s.observe(0), tk).has("ability"), "observe: tank has no ability before overclock")
	grant(s, 0, "overclock")
	var uo := unit_obs(s.observe(0), tk)
	check(uo.get("ability", "") == "jam" and uo.get("ability_ready_in", -1) == 0, "observe: tank reports jam once unlocked (%s)" % [uo])
	var hq1 := first_of(s, 1, "hq")
	check(err(s.submit(0, {"tool": "use_ability", "unit": tk, "ability": "jam", "target": first_of(s, 1, "worker")})) == "bad_args", "jam target must be a firing building")
	var t0: int = s.tick
	check(s.submit(0, {"tool": "use_ability", "unit": tk, "ability": "jam", "target": et})["ok"], "jam accepted (target out of range: walks)")
	var jammed_at := -1
	for i in 300:
		s.step()
		if s.debug_ent(et).jammed_until > s.tick:
			jammed_at = s.tick
			break
	check(jammed_at != -1, "tank walked into range and jammed the turret")
	var ev := {}
	for e in s.events_since(t0):
		if e["type"] == "jam":
			ev = e
	check(int(ev.get("from", -1)) == tk and int(ev.get("to", -1)) == et and int(ev.get("until", 0)) == s.debug_ent(et).jammed_until, "jam event {from, to, until} (%s)" % [ev])
	check(s.debug_ent(et).jammed_until - jammed_at <= 200 and s.debug_ent(et).jammed_until - jammed_at >= 198, "jam lasts jam_ticks")
	var vis := false
	for e in s.observe(0)["visible_enemies"]:
		if int(e["id"]) == et and e.get("jammed", false):
			vis = true
	check(vis, "visible enemy building shows jammed")
	var t1: int = s.tick
	run(s, 150)
	check(shots_from(s, et, t1) == 0, "jammed turret holds fire while the tank sits in its range")
	var r2 := s.submit(0, {"tool": "use_ability", "unit": tk, "ability": "jam", "target": et})
	check(err(r2) == "on_cooldown", "jam on cooldown (%s)" % [r2])
	check(hq1 != -1, "sanity")
	# jam has no player-wide cooldown: a fresh tank can jam right after
	var tk2 := s.debug_spawn(0, "tank", 18.5, 19.5)
	check(s.submit(0, {"tool": "use_ability", "unit": tk2, "ability": "jam", "target": et})["ok"], "jam cooldown is per tank")


func test_faction_techs() -> void:
	section("faction-only techs")
	var h := v2(open_map(), 1, "hackers", "suits")
	var hl := h.debug_spawn(0, "lab", 12, 3)
	h.debug_set_brass(0, 2000)
	for t in ["fortress", "drone_wing"]:
		var r := h.submit(0, {"tool": "research", "building": hl, "tech": t})
		check(err(r) == "bad_args" and String(r["detail"]).contains("suits-only"), "hackers cannot research %s (%s)" % [t, r])
	var su := v2(open_map(), 1, "suits", "hackers")
	var sl := su.debug_spawn(0, "lab", 12, 3)
	su.debug_set_brass(0, 2000)
	for t in ["swarm", "overclock"]:
		var r := su.submit(0, {"tool": "research", "building": sl, "tech": t})
		check(err(r) == "bad_args" and String(r["detail"]).contains("hackers-only"), "suits cannot research %s (%s)" % [t, r])
	check(not h.observe(0)["available"]["research"][str(hl)].has("fortress"), "available.research only lists own-faction techs")
	# sensors are Hackers-only; sweep is Suits-only
	var w: int = ids_of(su, 0, "worker")[0]
	check(err(su.submit(0, {"tool": "build", "unit": w, "building": "sensor", "x": 12, "y": 12})) == "bad_args", "suits cannot build sensors")
	check(not su.observe(0)["available"]["build"].has("sensor"), "sensor not in suits available.build")
	check(err(h.submit(0, {"tool": "use_ability", "unit": first_of(h, 0, "hq"), "ability": "sweep", "x": 30, "y": 30})) == "no_ability", "hackers HQ has no sweep")


func test_doctrine_visibility() -> void:
	section("doctrine visible on the enemy lab from research start; remembered")
	var s := v2(open_map(), 1, "hackers", "suits")
	var lab := s.debug_spawn(1, "lab", 30, 30)
	s.debug_set_brass(1, 1000)
	s.submit(1, {"tool": "research", "building": lab, "tech": "drone_wing"})
	s.step()
	var sc := s.debug_spawn(0, "infantry", 28.5, 27.5)
	run(s, 10)
	var seen := ""
	for e in s.observe(0)["visible_enemies"]:
		if int(e["id"]) == lab:
			seen = String(e.get("doctrine", ""))
	check(seen == "drone_wing", "visible enemy lab carries doctrine while researching (%s)" % seen)
	s.submit(0, {"tool": "move", "units": [sc], "x": 5.5, "y": 20.5})
	run(s, 200)
	var still := false
	var kd := ""
	for e in s.observe(0)["known_enemy_buildings"]:
		if int(e["id"]) == lab:
			still = true
			kd = String(e.get("doctrine", ""))
	check(not enemy_ids(s.observe(0)).has(lab), "lab out of sight")
	check(still and kd == "drone_wing", "known_enemy_buildings keeps the doctrine (%s)" % kd)
	var ghost := false
	for e in s.view(0)["entities"]:
		if int(e["id"]) == lab and e.get("ghost", false) and e.get("doctrine", "") == "drone_wing":
			ghost = true
	check(ghost, "view ghost keeps the doctrine")


func test_sweep() -> void:
	section("sweep: Suits HQ reveal, cost, cooldown, expiry")
	var s := v2(open_map(), 1, "suits", "hackers")
	var hq := first_of(s, 0, "hq")
	var foe := s.debug_spawn(1, "infantry", 36.5, 36.5)
	run(s, 10)
	check(not enemy_ids(s.observe(0)).has(foe), "enemy far away is fogged")
	var hb := bld_obs(s.observe(0), hq)
	check(hb.get("ability", "") == "sweep" and hb.get("ability_ready_in", -1) == 0, "observe: HQ reports sweep (%s)" % [hb])
	var b0: int = s.players[0].brass
	var t0: int = s.tick
	check(s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 36.0, "y": 36.0})["ok"], "sweep accepted")
	r_dup(s, hq)
	s.step()
	check(s.players[0].brass == b0 - 50, "sweep costs 50 (%d)" % (b0 - s.players[0].brass))
	check(enemy_ids(s.observe(0)).has(foe), "swept enemy visible immediately")
	check(s.is_visible_to(0, foe), "is_visible_to agrees")
	var ev := {}
	for e in s.events_since(t0):
		if e["type"] == "sweep":
			ev = e
	check(int(ev.get("from", -1)) == hq and int(ev.get("owner", -1)) == 0 and float(ev.get("radius", 0)) == 10.0, "sweep event {from, owner, radius, until} (%s)" % [ev])
	run(s, 100)
	check(enemy_ids(s.observe(0)).has(foe), "still revealed after 100 ticks (fog updates include the circle)")
	var r := s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 10.0, "y": 36.0})
	check(err(r) == "on_cooldown", "sweep cooldown (%s)" % [r])
	run(s, 80)
	check(not enemy_ids(s.observe(0)).has(foe), "reveal expires after sweep_ticks")
	var waited := 0
	while bld_obs(s.observe(0), hq).get("ability_ready_in", -1) != 0 and waited < 2000:
		s.step()
		waited += 1
	check(s.tick - t0 == 900, "sweep ready again exactly ability_cooldown (900) ticks after use (%d)" % (s.tick - t0))
	s.debug_set_brass(0, 40)
	check(err(s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 10.0, "y": 36.0})) == "cant_afford", "sweep with 40 brass -> cant_afford")
	s.debug_set_brass(0, 500)
	var ro := s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 90.0, "y": 36.0})
	check(err(ro) == "bad_args", "off-map sweep rejected (%s)" % [ro])
	check(err(s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep"})) == "bad_args", "sweep without x,y -> bad_args")
	check(s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 10.0, "y": 36.0})["ok"], "ready again after the cooldown")


func r_dup(s: SimScript, hq: int) -> void:
	var r := s.submit(0, {"tool": "use_ability", "unit": hq, "ability": "sweep", "x": 20.0, "y": 36.0})
	check(err(r) == "on_cooldown", "a second sweep queued in the same decision is rejected (%s)" % [r])


func test_sensor() -> void:
	section("sensor: stealth, detection, max_count")
	var s := v2(open_map(), 1, "hackers", "suits")
	var sen := s.debug_spawn(0, "sensor", 30, 30)
	var foe := s.debug_spawn(1, "infantry", 34.5, 30.5)    # 4 tiles away: sees the tile, not the sensor
	run(s, 11)
	check(s.players[1].visible[30 * 48 + 30] == 1, "the sensor tile is inside the enemy's vision")
	check(not enemy_ids(s.observe(1)).has(sen), "undetected sensor not in visible_enemies")
	check(not s.is_visible_to(1, sen), "is_visible_to false")
	var vfound := false
	for e in s.view(1)["entities"]:
		if int(e["id"]) == sen:
			vfound = true
	check(not vfound, "undetected sensor not in view()")
	check(err(s.submit(1, {"tool": "attack", "units": [foe], "target": sen})) == "not_visible", "cannot attack an undetected sensor")
	run(s, 40)
	check(s.debug_ent(sen).hp == s.debug_ent(sen).max_hp and s.debug_ent(foe).target != sen, "idle enemy does not auto-acquire it")
	var known := false
	for k in s.observe(1)["known_enemy_buildings"]:
		if int(k["id"]) == sen:
			known = true
	check(not known, "not remembered either")
	check(s.observe(0)["own"]["buildings"].size() == 1, "owner sees its sensor")
	# its vision works for the owner
	check(s.is_visible_to(0, foe), "sensor gives the owner vision")
	# build_spots never reveal it: identical with and without the hidden sensor
	# detection within stealth_radius (1.5 tiles centre to centre)
	s.debug_ent(foe).x = 31500
	s.debug_ent(foe).y = 30500
	s.debug_ent(foe).ox = 31500
	s.debug_ent(foe).oy = 30500
	run(s, 11)
	check(enemy_ids(s.observe(1)).has(sen), "detected from within 1.5 tiles")
	check(s.submit(1, {"tool": "attack", "units": [foe], "target": sen})["ok"], "detected sensor can be attacked")
	run(s, 30)
	check(s.debug_ent(sen) == null or s.debug_ent(sen).hp < s.debug_ent(sen).max_hp, "detected sensor takes fire")
	var kn := false
	for k in s.observe(1)["known_enemy_buildings"]:
		if int(k["id"]) == sen:
			kn = true
	check(kn, "detected sensor is remembered")
	# max_count 4 including pending builds
	var s2 := v2(open_map(), 1, "hackers", "suits")
	s2.debug_set_brass(0, 2000)
	for i in 3:
		s2.debug_spawn(0, "sensor", 12 + i * 2, 16)
	var w: int = ids_of(s2, 0, "worker")[0]
	check(s2.submit(0, {"tool": "build", "unit": w, "building": "sensor", "x": 12, "y": 12})["ok"], "4th sensor (pending) ok")
	var r := s2.submit(0, {"tool": "build", "unit": w, "building": "sensor", "x": 14, "y": 12})
	check(err(r) == "limit_reached" and String(r["detail"]).contains("4/4"), "5th sensor with one pending -> limit_reached (%s)" % [r])
	s2.step()
	check(not s2.observe(0)["available"]["build"].has("sensor"), "sensor leaves available.build at the limit")
	r = s2.submit(0, {"tool": "build", "unit": w, "building": "sensor", "x": 14, "y": 12})
	check(err(r) == "limit_reached", "5th sensor with 4 alive -> limit_reached")
	# enemy build_spots do not avoid an undetected sensor
	var s3 := v2(open_map(), 1, "hackers", "suits")
	var base_spots = s3.observe(1)["available"]["build_spots"]["3x3"]
	var sp: Array = base_spots[0]
	s3.debug_spawn(0, "sensor", sp[0] + 1, sp[1] + 1)
	check(s3.observe(1)["available"]["build_spots"]["3x3"] == base_spots, "enemy build_spots unchanged by a hidden sensor")
	# sensors do not keep a player alive (elimination)
	var s4 := v2(open_map(), 1, "hackers", "suits")
	for id in ids_of(s4, 0, "worker"):
		kill(s4, id)
	s4.debug_spawn(0, "sensor", 20, 20)
	s4.debug_set_brass(0, 0)
	run(s4, 120)
	check(s4.winner() == 1 and s4.win_reason() == "elimination", "a player left with only sensors is eliminated (%d %s)" % [s4.winner(), s4.win_reason()])


func test_masts() -> void:
	section("masts: capture, contested, decay, income, vision")
	var s := v2(open_map(48, 48, [], [], [[12, 30]]))   # masts at (12,30) and (35,17)
	check(s.masts.size() == 2, "two masts")
	var m = s.masts[0]
	var m2 = s.masts[1]
	check(m.id > 0 and not s.ents.has(m.id) and m2.id == m.id + 1, "mast ids from next_id, kept out of ents (%d)" % m.id)
	check(s.is_blocked(12, 30) and s.block[30 * 48 + 12] == 4, "mast blocks its tile with code 4")
	var o := s.observe(0)
	check(o["masts"].size() == 2 and o["masts"][0]["owner"] == "none" and o["masts"][0]["capturing"] == null, "observe masts (%s)" % [o["masts"][0]])
	check(o["mast_hold"]["majority"] == 2 and o["mast_hold"]["need"] == int(s.rules["mast"]["victory_ticks"]), "mast_hold (%s)" % [o["mast_hold"]])
	var vm := false
	for e in s.view(0)["entities"]:
		if e["kind"] == "mast" and int(e["id"]) == m.id and int(e["owner"]) == -1:
			vm = true
	check(vm, "view() includes masts (kind mast, owner -1)")
	check(s.is_visible_to(0, m.id) and s.is_visible_to(1, m2.id), "masts are public (is_visible_to)")
	check(s.debug_ent(m.id) == null and not s.is_blocked(12, 29), "a mast is not an entity; only its own tile blocks")
	# commands on a mast id
	var inf := s.debug_spawn(0, "infantry", 12.5, 28.0)
	check(err(s.submit(0, {"tool": "attack", "units": [inf], "target": m.id})) == "bad_args", "attack a mast -> bad_args")
	check(err(s.submit(0, {"tool": "move", "units": [inf, m.id], "x": 5, "y": 5})) == "bad_args", "mast id in a unit list -> bad_args")
	check(err(s.submit(0, {"tool": "gather", "units": [ids_of(s, 0, "worker")[0]], "node": m.id})) == "bad_args", "gather a mast -> bad_args")
	# workers do not capture
	var wk := s.debug_spawn(1, "worker", 35.5, 15.5)
	run(s, 100)
	check(m2.progress == 0, "workers do not capture")
	# capture
	var t0: int = s.tick
	var captured_at := -1
	for i in 400:
		s.step()
		if m.owner == 0:
			captured_at = s.tick
			break
	check(captured_at != -1 and m.owner == 0, "army unit within capture_radius captures (owner %d)" % m.owner)
	check(captured_at - t0 <= 300 + 20, "capture takes capture_ticks (%d)" % (captured_at - t0))
	var ev := {}
	for e in s.events_since(t0):
		if e["type"] == "mast_capture":
			ev = e
	check(int(ev.get("to", -1)) == m.id and int(ev.get("owner", -1)) == 0 and int(ev.get("prev_owner", 99)) == -1, "mast_capture event {to, owner, prev_owner} (%s)" % [ev])
	check(s.observe(0)["masts"][0]["owner"] == "you" and s.observe(1)["masts"][0]["owner"] == "enemy", "observe owner relative to the viewer")
	# income
	var b0: int = s.players[0].brass
	var g0: int = s.players[0].resources_gathered
	run(s, 200)
	check(s.players[0].brass - b0 == 10 and s.players[0].resources_gathered - g0 == 10, "owned mast pays 5 per 100 ticks (+%d)" % (s.players[0].brass - b0))
	check(s.stats()[0]["mast_income"] >= 10, "stats().mast_income")
	# vision: move away, the mast still shows its surroundings to its owner
	var spy := s.debug_spawn(1, "worker", 15.5, 33.5)
	s.submit(0, {"tool": "move", "units": [inf], "x": 5.5, "y": 10.5})
	run(s, 150)
	check(s.is_visible_to(0, spy), "mast owner sees around the mast")
	# enemy capture attempt: progress, contested, decay
	var en := s.debug_spawn(1, "infantry", 12.5, 32.0)
	s.debug_ent(en).dmg = 0
	run(s, 100)
	check(m.capturer == 1 and m.progress > 0, "enemy alone builds capture progress (%d)" % m.progress)
	var prog: int = m.progress
	var mine := s.debug_spawn(0, "infantry", 11.0, 30.5)
	s.debug_ent(mine).dmg = 0
	run(s, 60)
	check(m.contested and m.progress == prog, "both present: contested, progress frozen (%d -> %d)" % [prog, m.progress])
	check(s.observe(0)["masts"][0]["contested"] == true, "observe contested")
	kill(s, en)
	run(s, 30)
	check(m.progress < prog and m.owner == 0, "owner alone: enemy progress decays (%d)" % m.progress)
	kill(s, mine)
	run(s, 300)
	check(m.progress == 0 and m.capturer == -1, "progress decays to 0 and capturer clears")
	# a capturer switch restarts progress
	var a1 := s.debug_spawn(1, "infantry", 35.5, 15.0)
	s.debug_ent(a1).dmg = 0
	run(s, 100)
	var p1: int = m2.progress
	kill(s, a1)
	var a0 := s.debug_spawn(0, "infantry", 35.5, 15.0)
	s.debug_ent(a0).dmg = 0
	run(s, 10)
	check(p1 > 0 and m2.capturer == 0 and m2.progress == 10, "capturer change restarts progress at 0 (+10)")
	check(wk != -1, "sanity")


func test_mast_victory() -> void:
	section("mast victory")
	var s := v2(open_map(48, 48, [], [], [[12, 30]]), 1, "hackers", "suits", {"mast": {"victory_ticks": 200}})
	for m in s.masts:
		var u := s.debug_spawn(0, "infantry", float(m.tx) + 0.5, float(m.ty) - 1.5)
		s.debug_ent(u).dmg = 0
	var t0: int = s.tick
	var hold_seen := false
	while s.winner() == -1 and s.tick < 1000:
		s.step()
		if s.players[0].mast_hold > 0 and s.observe(0)["mast_hold"]["you"] == s.players[0].mast_hold:
			hold_seen = true
	check(s.winner() == 0 and s.win_reason() == "mast", "holding the majority for victory_ticks wins (%d %s)" % [s.winner(), s.win_reason()])
	check(hold_seen, "observe mast_hold.you counts up")
	var ev := false
	for e in s.events_since(t0):
		if e["type"] == "mast_victory" and int(e["owner"]) == 0:
			ev = true
	check(ev, "mast_victory event")
	# losing the majority resets the count
	var s2 := v2(open_map(48, 48, [], [], [[12, 30]]), 1, "hackers", "suits", {"mast": {"victory_ticks": 2000}})
	for m in s2.masts:
		m.owner = 0
	run(s2, 100)
	check(s2.players[0].mast_hold == 100, "hold accumulates 10 per check (%d)" % s2.players[0].mast_hold)
	s2.masts[1].owner = 1
	run(s2, 10)
	check(s2.players[0].mast_hold == 0, "losing the majority resets the hold")
	# victory_ticks 0 = off
	var s3 := v2(open_map(48, 48, [], [], [[12, 30]]), 1, "hackers", "suits", {"mast": {"victory_ticks": 0}})
	for m in s3.masts:
		m.owner = 0
	run(s3, 500)
	check(s3.winner() == -1, "victory_ticks 0 disables mast victory")


func test_win_reasons() -> void:
	section("win_reason in v2 (+ check order)")
	var s := v2(open_map())
	check(s.win_reason() == "", "running -> empty")
	var h1 = s.debug_ent(first_of(s, 1, "hq"))
	h1.hp = 1
	var k := s.debug_spawn(0, "infantry", 38.0, 38.0)
	run(s, 5)
	check(s.submit(0, {"tool": "attack", "units": [k], "target": h1.id})["ok"], "attack the enemy HQ")
	run(s, 200)
	check(s.winner() == 0 and s.win_reason() == "hq", "HQ destroyed -> hq (%d %s)" % [s.winner(), s.win_reason()])
	kill(s, first_of(s, 1, "worker"))
	check(s.win_reason() == "hq", "win_reason is stable after the end")
	var s2 := SimScript.new({"ruleset": "v2", "seed": 2, "map": open_map(), "max_ticks": 30})
	s2.debug_ent(first_of(s2, 1, "hq")).hp -= 50
	run(s2, 40)
	check(s2.winner() == 0 and s2.win_reason() == "tick_cap" and s2.tick == 30, "tick cap -> tick_cap")
	# same tick: p0 would reach mast victory, but p0's HQ dies first -> p1 wins by "hq"
	var s3 := v2(open_map(48, 48, [], [], [[12, 30]]), 1, "hackers", "suits", {"mast": {"victory_ticks": 100}})
	run(s3, 10)
	for m in s3.masts:
		m.owner = 0
	s3.players[0].mast_hold = 90
	check(s3.tick % 10 == 0, "next step runs a mast check")
	var h0 = s3.debug_ent(first_of(s3, 0, "hq"))
	h0.hp = 0
	h0.alive = false
	s3._dead.append(h0)
	s3.step()
	check(s3.winner() == 1 and s3.win_reason() == "hq", "HQ check runs before mast victory (%d %s)" % [s3.winner(), s3.win_reason()])
	# control: without the HQ loss the same tick is a mast win for p0
	var s4 := v2(open_map(48, 48, [], [], [[12, 30]]), 1, "hackers", "suits", {"mast": {"victory_ticks": 100}})
	run(s4, 10)
	for m in s4.masts:
		m.owner = 0
	s4.players[0].mast_hold = 90
	s4.step()
	check(s4.winner() == 0 and s4.win_reason() == "mast", "control: mast victory that tick (%d %s)" % [s4.winner(), s4.win_reason()])


func test_observation() -> void:
	section("observation: v2 fields, v1 shape unchanged, observe_full")
	var s := v2(std_map(), 5)
	var o := s.observe(0)
	for k in ["tick", "clock", "ruleset", "you", "faction", "map", "resources", "last_decision", "own", "bases", "tech",
			"visible_enemies", "visible_resources", "known_enemy_buildings", "masts", "mast_hold", "summary", "available", "events"]:
		check(o.has(k), "v2 observe has '%s'" % k)
	check(o["resources"].has("pop_max"), "resources.pop_max")
	check(o["summary"].has("waiting_workers"), "summary.waiting_workers")
	for k in ["train", "build", "build_spots", "research", "expansions"]:
		check(o["available"].has(k), "available.%s" % k)
	check(o["tech"] == {"done": [], "researching": [], "doctrine": null}, "tech at start (%s)" % [o["tech"]])
	check(o["bases"].size() == 1 and o["bases"][0]["type"] == "hq" and o["bases"][0]["nodes"] == 4, "bases: the HQ with 4 home nodes (%s)" % [o["bases"]])
	check(o["available"]["build"] == ["barracks", "depot", "sensor"], "available.build at start (hackers) (%s)" % [o["available"]["build"]])
	check(not o["available"]["build_spots"].has("2x2"), "no 2x2 spots before turrets are buildable")
	check(site_of(o, 4, 24).is_empty() and site_of(o, 18, 18).is_empty(), "unexplored sites are not listed (%s)" % [o["available"]["expansions"]])
	# explore the natural (site top-left (4,24), nodes (4,28) and (7,29))
	var sc := s.debug_spawn(0, "infantry", 5.5, 26.5)
	run(s, 11)
	o = s.observe(0)
	var nat := site_of(o, 4, 24)
	check(not nat.is_empty() and nat["kind"] == "natural" and nat["nodes"] == 2 and nat["brass_left"] == 3000 and nat["taken"] == null,
			"explored natural site listed with its nodes (%s)" % [nat])
	check(s.placement_error(0, "depot", 4, 24) == "", "a free site's x,y is a valid depot top-left")
	s.debug_spawn(0, "barracks", 12, 10)
	o = s.observe(0)
	check(o["available"]["build"].has("turret") and o["available"]["build"].has("lab"), "turret/lab buildable after barracks")
	check(o["available"]["build_spots"]["2x2"].size() > 0, "2x2 spots after barracks")
	# taken: own depot at a site (under construction counts)
	var wk: int = ids_of(s, 0, "worker")[0]
	s.debug_set_brass(0, 500)
	check(s.submit(0, {"tool": "build", "unit": wk, "building": "depot", "x": 4, "y": 24})["ok"], "depot ordered at the natural")
	run(s, 2)
	check(site_of(s.observe(0), 4, 24).get("taken", "?") == "you", "site with own depot (being built) -> taken you")
	check(s.observe(0)["bases"].size() == 1, "an unfinished depot is not a base yet")
	# enemy depot seen, then remembered -> taken enemy
	var ed := s.debug_spawn(1, "depot", 41, 21)
	var spot := s.debug_spawn(0, "infantry", 40.5, 18.5)
	s.debug_ent(spot).dmg = 0
	run(s, 11)
	check(site_of(s.observe(0), 41, 21).get("taken", "?") == "enemy", "site with a visible enemy depot -> taken enemy")
	kill(s, spot)
	run(s, 11)
	o = s.observe(0)
	check(not enemy_ids(o).has(ed) and site_of(o, 41, 21).get("taken", "?") == "enemy", "remembered enemy depot keeps the site taken")
	check(sc != -1, "sanity")
	var js := JSON.stringify(o)
	check(JSON.parse_string(js) is Dictionary, "v2 observe is JSON-safe")
	print("  v2 observe json chars: %d (~%d tokens)" % [js.length(), js.length() / 4])
	# observe_full: same shape, no fog
	var far := s.debug_spawn(1, "tank", 30.5, 40.5)
	run(s, 11)
	var of := s.observe_full(0)
	check(of.keys() == s.observe(0).keys(), "observe_full has the same keys")
	check(enemy_ids(of).has(far) and not enemy_ids(s.observe(0)).has(far), "observe_full sees fogged enemies")
	check(of["visible_resources"].size() == resources_total(s) and s.observe(0)["visible_resources"].size() < resources_total(s), "observe_full lists every node (%d)" % of["visible_resources"].size())
	var kb_full := 0
	for e in of["known_enemy_buildings"]:
		kb_full += 1
	check(kb_full == ids_of(s, 1, "hq").size() + ids_of(s, 1, "depot").size(), "observe_full known = every enemy building")
	check(s._omni_p == -1, "observe_full leaves no state behind")
	# v1 shape unchanged: exactly the v1 keys, no v2 keys anywhere
	var v1 := SimScript.new({"seed": 5, "map": "res://data/maps/district_one.json"})
	var o1 := v1.observe(0)
	check(o1.keys() == ["tick", "clock", "you", "faction", "map", "resources", "last_decision", "own", "visible_enemies", "visible_resources", "known_enemy_buildings", "summary", "available", "events"], "v1 observe keys unchanged (%s)" % [o1.keys()])
	check(o1["resources"].keys() == ["brass", "pop", "pop_cap"] and o1["resources"]["pop_cap"] == 40, "v1 resources unchanged")
	check(o1["summary"].keys() == ["own_army_supply", "idle_workers", "idle_buildings", "threats_near_hq"], "v1 summary unchanged")
	check(o1["available"].keys() == ["train", "build", "build_spots"] and o1["available"]["build_spots"].keys() == ["3x3"], "v1 available unchanged")
	check(o1["available"]["build"] == ["barracks"], "v1 build list unchanged")
	var o1f := v1.observe_full(0)
	check(o1f.keys() == o1.keys() and not o1f.has("ruleset"), "observe_full keeps the v1 shape in v1")
	check(v1.view(0)["entities"].size() > 0 and not v1.stats()[0].has("mast_income"), "v1 view/stats unchanged")


## Alive own units of player p.
func own_units_n(s: SimScript, p: int) -> int:
	var n := 0
	for e in s._order:
		if e.alive and e.owner == p and e.kind == SimScript.K_UNIT:
			n += 1
	return n


## Spawns units for player p (alternating infantry and workers on a grid from (x0,y0)) until p has n.
func fill_units(s: SimScript, p: int, n: int, x0: float, y0: float) -> void:
	var i := 0
	while own_units_n(s, p) < n:
		s.debug_spawn(p, "infantry" if i % 2 == 0 else "worker", x0 + (i % 10), y0 + (i / 10))
		i += 1


## True when every own.units entry is one unit: id, x, y, hp, state, and no group keys.
func per_unit(units: Array) -> bool:
	for u in units:
		if u.has("ids") or u.has("count") or not (u.has("id") and u.has("x") and u.has("y") and u.has("hp") and u.has("state")):
			return false
	return true


func test_obs_grouping() -> void:
	section("observation: v2 own.units per unit up to pop_max, grouped above; v1 groups above 30")
	var s := v2(open_map(), 5)
	check(s.obs_group_over == 60, "v2 groups only above pop_max 60 (%d)" % s.obs_group_over)
	# every v2 unit costs at least 1 pop and pop_cap <= pop_max, so a legal army is always per unit
	var min_pop := 1000
	for t in s.udata:
		if String(t).begins_with("_"):
			continue
		for f in ["hackers", "suits"]:
			if s.udata[t].has(f):
				min_pop = mini(min_pop, int(s.udata[t][f]["pop"]))
	check(min_pop >= 1, "every v2 unit costs at least 1 pop (min %d)" % min_pop)
	for n in [31, 45, 60]:
		fill_units(s, 0, n, 14.5, 14.5)
		var u: Array = s.observe(0)["own"]["units"]
		check(u.size() == n and per_unit(u), "v2: %d own units -> %d per-unit entries with id/x/y/hp/state (%d)" % [n, n, u.size()])
		check(per_unit(s.observe_full(0)["own"]["units"]), "v2 observe_full: %d own units per unit" % n)
	# the per-unit entries carry what the groups hid: each worker's state, each infantry's ability clock
	var o := s.observe(0)
	var wk: Array = o["own"]["units"].filter(func(e): return e["type"] == "worker")
	var inf: Array = o["own"]["units"].filter(func(e): return e["type"] == "infantry")
	check(not wk.is_empty() and wk.all(func(e): return e.has("carrying")), "v2 per-unit workers report carrying")
	check(not inf.is_empty() and inf.all(func(e): return e.has("ability") and e.has("ability_ready_in")), "v2 per-unit hacker infantry report their ability clock")
	# above pop_max (only reachable by debug spawns): grouped, every id still listed
	fill_units(s, 0, 61, 14.5, 14.5)
	var g: Array = s.observe(0)["own"]["units"]
	var cnt := 0
	var gids: Array = []
	for e in g:
		cnt += int(e.get("count", 0))
		gids.append_array(e.get("ids", []))
	var all_ids: Array = []
	for e in s._order:
		if e.alive and e.owner == 0 and e.kind == SimScript.K_UNIT:
			all_ids.append(e.id)
	gids.sort()
	all_ids.sort()
	check(g.all(func(e): return e.has("ids") and e.has("count") and e.has("center")) and cnt == 61 and gids == all_ids,
		"v2: 61 own units -> per-type groups listing every id (%d entries, %d units)" % [g.size(), cnt])
	check(per_unit(s.observe(1)["own"]["units"]), "the other player's own.units stay per unit")
	# the threshold follows a per-match pop_max override, never below the v1 30
	check(v2(open_map(), 5, "hackers", "suits", {"pop_max": 80}).obs_group_over == 80, "pop_max 80 -> per unit up to 80")
	check(v2(open_map(), 5, "hackers", "suits", {"pop_max": 20}).obs_group_over == 30, "pop_max 20 -> per unit up to 30")
	# v1 unchanged: per unit up to 30, grouped from 31
	var v1 := SimScript.new({"seed": 5, "map": "res://data/maps/district_one.json"})
	check(v1.obs_group_over == 30, "v1 threshold stays 30")
	fill_units(v1, 0, 30, 10.5, 10.5)
	var u30: Array = v1.observe(0)["own"]["units"]
	check(u30.size() == 30 and per_unit(u30), "v1: 30 own units -> per unit")
	fill_units(v1, 0, 31, 10.5, 10.5)
	var u31: Array = v1.observe(0)["own"]["units"]
	check(u31.all(func(e): return e.has("ids") and e.has("count")) and u31.size() == 2, "v1: 31 own units -> grouped by type (%d entries)" % u31.size())


func resources_total(s: SimScript) -> int:
	var n := 0
	for e in s._order:
		if e.alive and e.kind == SimScript.K_RESOURCE:
			n += 1
	return n


# ------------------------------------------------------------------ v2 scripted bot (determinism / perf)

## A small v2 bot that touches most v2 mechanics: depots, turrets, labs, research, doctrines,
## sensors, sweeps, counters, siege, drones and masts. Commands depend only on observe().
class Bot2:
	var p := 0
	var step_n := 0

	func _init(player: int) -> void:
		p = player

	func act(s) -> void:
		step_n += 1
		var o: Dictionary = s.observe(p)
		var brass: int = o["resources"]["brass"]
		var hq = o["own"]["hq"]
		if hq == null:
			return
		var f: String = o["faction"]
		var workers: Array = []
		var army: Array = []
		var by_type := {}
		for u in o["own"]["units"]:
			var ids: Array = u["ids"] if u.has("count") else [u["id"]]
			for id in ids:
				if u["type"] == "worker":
					workers.append(id)
				else:
					army.append(id)
				by_type[u["type"]] = by_type.get(u["type"], []) + [id]
		var res: Array = o["visible_resources"]
		var hx: float = hq["x"]
		var hy: float = hq["y"]
		res.sort_custom(func(a, b): return (a["x"] - hx) ** 2 + (a["y"] - hy) ** 2 < (b["x"] - hx) ** 2 + (b["y"] - hy) ** 2)
		var k := 0
		for wid in o["summary"]["idle_workers"]:
			if res.is_empty():
				break
			s.submit(p, {"tool": "gather", "units": [wid], "node": res[k % mini(5, res.size())]["id"]})
			k += 1
		if workers.size() < 9 and hq["queue"].size() < 2:
			s.submit(p, {"tool": "train", "building": hq["id"], "unit": "worker"})
		var blds := {}
		for b in o["own"]["buildings"]:
			blds[b["type"]] = blds.get(b["type"], []) + [b]
		var spots: Array = o["available"]["build_spots"].get("3x3", [])
		var builder: int = workers[workers.size() - 1] if not workers.is_empty() else -1
		var can: Array = o["available"]["build"]
		var want := ""
		if not blds.has("barracks"):
			want = "barracks"
		elif o["resources"]["pop_cap"] - o["resources"]["pop"] < 4 and blds.get("depot", []).size() < 3 and can.has("depot"):
			want = "depot"
		elif not blds.has("lab") and can.has("lab"):
			want = "lab"
		elif not blds.has("factory") and can.has("factory"):
			want = "factory"
		elif blds.get("turret", []).size() < 2 and can.has("turret"):
			want = "turret"
		elif f == "hackers" and blds.get("sensor", []).size() < 2 and can.has("sensor"):
			want = "sensor"
		if want != "" and builder != -1:
			var at: Array = []
			if want == "turret":
				var sp2: Array = o["available"]["build_spots"].get("2x2", [])
				if not sp2.is_empty():
					at = sp2[0]
			elif want == "sensor":
				var es: Array = o["map"]["enemy_start"]
				at = [int((hx + es[0]) / 2) + (step_n % 5), int((hy + es[1]) / 2)]
			elif want == "depot":
				for e in o["available"]["expansions"]:
					if e["taken"] == null:
						at = [e["x"], e["y"]]
						break
				if at.is_empty() and not spots.is_empty():
					at = spots[0]
			elif not spots.is_empty():
				at = spots[0]
			if not at.is_empty():
				s.submit(p, {"tool": "build", "unit": builder, "building": want, "x": at[0], "y": at[1]})
		# research: an upgrade, then a doctrine, then the rest; save brass for it
		var saving := false
		for bid in o["available"]["research"]:
			var lst: Array = o["available"]["research"][bid]
			var doc := "drone_wing" if f == "suits" else "overclock"
			var pick: String = doc if lst.has(doc) and o["tech"]["done"].size() >= 1 else lst[0]
			var rr: Dictionary = s.submit(p, {"tool": "research", "building": int(bid), "tech": pick})
			if rr.get("error", "") == "cant_afford" and army.size() >= 4:
				saving = true
		# production
		for bid in o["available"]["train"]:
			if saving:
				break
			var opts: Array = o["available"]["train"][bid]
			if opts.has("worker"):
				continue
			var ut: String = opts[(step_n + int(bid)) % opts.size()]
			s.submit(p, {"tool": "train", "building": int(bid), "unit": ut})
		# abilities
		if hq.get("ability", "") == "sweep" and hq.get("ability_ready_in", 1) == 0 and brass > 200:
			var es2: Array = o["map"]["enemy_start"]
			s.submit(p, {"tool": "use_ability", "unit": hq["id"], "ability": "sweep", "x": es2[0], "y": es2[1]})
		for tid in by_type.get("tank", []):
			for e in o["visible_enemies"]:
				if e["type"] == "turret" or e["type"] == "hq":
					s.submit(p, {"tool": "use_ability", "unit": tid, "ability": "jam", "target": e["id"]})
					break
		# army: masts first, then the enemy base
		var t: int = o["tick"]
		if army.size() >= 6 and t % 400 < 10:
			var goal: Array = o["map"]["enemy_start"]
			for m in o["masts"]:
				if m["owner"] != "you":
					goal = [m["x"], m["y"] + 2.0]
					break
			if army.size() >= 16:
				goal = o["map"]["enemy_start"]
			s.submit(p, {"tool": "attack_move", "units": army, "x": goal[0], "y": goal[1]})


func play2(cfg: Dictionary, ticks: int, hashes: Array) -> SimScript:
	var s := SimScript.new(cfg)
	var bots := [Bot2.new(0), Bot2.new(1)]
	while s.tick < ticks and s.winner() == -1:
		if s.tick % 10 == 0:
			bots[0].act(s)
			bots[1].act(s)
		s.step()
		if s.tick % 100 == 0:
			hashes.append(s.state_hash())
	return s


## The v2 map files (map lane): load, masts block, sites, mirror-fair suggestions, a bot smoke run.
func test_real_maps() -> void:
	section("v2 maps: district_two, canal_cross, long_haul")
	var d := SimScript.new({"ruleset": "v2", "seed": 1})
	check(d.map_name == "district_two" and d.W == 72, "no map -> district_two (%s %d)" % [d.map_name, d.W])
	for mn in ["district_two", "canal_cross", "long_haul"]:
		if not FileAccess.file_exists("res://data/maps/%s.json" % mn):
			check(false, "map file %s exists" % mn)
			continue
		var s := SimScript.new({"ruleset": "v2", "seed": 3, "map": mn, "players": [{"faction": "hackers"}, {"faction": "suits"}]})
		var W: int = s.W
		var H: int = s.H
		var blocked := true
		for m in s.masts:
			if s.block[m.ty * W + m.tx] != 4:
				blocked = false
		check(s.masts.size() % 2 == 0 and s.masts.size() >= 4 and blocked, "%s: %d masts, each blocks its tile (code 4)" % [mn, s.masts.size()])
		check(s.sites.size() >= 8, "%s: %d sites" % [mn, s.sites.size()])
		var o0 := s.observe(0)
		var o1 := s.observe(1)
		check(o0["bases"].size() == 1 and o0["bases"][0]["nodes"] == 5 and o1["bases"][0]["nodes"] == 5, "%s: HQ base has the 5 home nodes" % mn)
		var home0 := {}
		for e in o0["available"]["expansions"]:
			if e["kind"] == "home":
				home0 = e
		check(home0.get("nodes", 0) == 5 and home0.get("taken", null) == "you", "%s: home site counts the 5 home nodes and is taken by the HQ (%s)" % [mn, home0])
		# mirror fairness of everything placement-related at tick 0
		var m0: Array = []
		for e in o0["available"]["expansions"]:
			m0.append([W - 3 - int(e["x"]), H - 3 - int(e["y"]), e["kind"], e["nodes"], e["brass_left"], e["taken"]])
		var m1: Array = []
		for e in o1["available"]["expansions"]:
			m1.append([int(e["x"]), int(e["y"]), e["kind"], e["nodes"], e["brass_left"], e["taken"]])
		m0.sort()
		m1.sort()
		check(m0 == m1, "%s: expansions are mirror-identical for both players" % mn)
		var sp0: Array = []
		for sp in o0["available"]["build_spots"]["3x3"]:
			sp0.append([W - 3 - int(sp[0]), H - 3 - int(sp[1])])
		check(sp0.size() == 3 and sp0 == o1["available"]["build_spots"]["3x3"], "%s: 3x3 build spots are mirror-exact (%s vs %s)" % [mn, sp0, o1["available"]["build_spots"]["3x3"]])
		var bsp: Array = o0["available"]["build_spots"]["3x3"][0]
		s.debug_spawn(0, "barracks", bsp[0], bsp[1])
		s.debug_spawn(1, "barracks", W - 3 - bsp[0], H - 3 - bsp[1])
		o0 = s.observe(0)
		o1 = s.observe(1)
		var t0: Array = []
		for sp in o0["available"]["build_spots"].get("2x2", []):
			t0.append([W - 2 - int(sp[0]), H - 2 - int(sp[1])])
		check(t0.size() == 3 and t0 == o1["available"]["build_spots"].get("2x2", []), "%s: 2x2 turret spots are mirror-exact (%s)" % [mn, t0])
		var ok_all := true
		for sp in o0["available"]["build_spots"]["2x2"]:
			if s.placement_error(0, "turret", sp[0], sp[1]) != "":
				ok_all = false
		check(ok_all, "%s: every 2x2 spot is a valid turret placement" % mn)
		# bot smoke run
		var hs: Array = []
		var sm := play2({"ruleset": "v2", "seed": 5, "map": mn, "players": [{"faction": "suits"}, {"faction": "hackers"}]}, 6000, hs)
		var st := sm.stats()
		print("  %s: %d ticks, winner %d, gathered %d/%d, techs %s/%s, masts %s" % [mn, sm.tick, sm.winner(), st[0]["resources_gathered"], st[1]["resources_gathered"], st[0]["techs"], st[1]["techs"], sm.masts.map(func(m): return m.owner)])
		check(st[0]["resources_gathered"] > 500 and st[1]["resources_gathered"] > 500, "%s: both bots mine" % mn)


## Every piece of new v2 state moves state_hash (mutate, compare, restore).
## A* searches player p made in the tick just stepped (the budget refills at the start of a tick).
func searches(s: SimScript, p: int) -> int:
	return SimScript.PATH_BUDGET_PER_TICK - s._budget[p]


## Put unit id at (x, y) tiles (test shortcut).
func place(s: SimScript, id: int, x: float, y: float) -> void:
	var e = s.debug_ent(id)
	e.x = int(round(x * 1000))
	e.y = int(round(y * 1000))
	e.ox = e.x
	e.oy = e.y


## True when unit u stands on a tile of building b's one-tile goal ring (footprint excluded).
func in_ring(s: SimScript, u, b) -> bool:
	var tx: int = u.x / 1000
	var ty: int = u.y / 1000
	var inside: bool = tx >= b.tx and tx < b.tx + b.w and ty >= b.ty and ty < b.ty + b.h
	return not inside and tx >= b.tx - 1 and tx <= b.tx + b.w and ty >= b.ty - 1 and ty <= b.ty + b.h


func test_ring_trap() -> void:
	section("ring trap: in the goal ring but out of range, unreachable goals")
	if not FileAccess.file_exists("res://data/maps/district_two.json"):
		check(false, "district_two map file exists")
		return
	# The reported case: district_two, Suits mirror, seed 200, a depot on the natural site (26,7).
	# The miner of node (24,4) stops at (25.5, 6.2): inside the depot's ring, 0.94 tiles from it.
	var cfg := {"ruleset": "v2", "seed": 200, "map": "district_two", "players": [{"faction": "suits"}, {"faction": "suits"}]}
	var s := SimScript.new(cfg)
	var dep := s.debug_spawn(0, "depot", 26, 7)
	var nd := node_at(s, 24, 4)
	var w: int = ids_of(s, 0, "worker")[0]
	var u = s.debug_ent(w)
	place(s, w, 25.5, 6.2)
	check(in_ring(s, u, s.debug_ent(dep)) and s._dist_to(u, s.debug_ent(dep)) > 900 and s._dist_to(u, s.debug_ent(nd)) <= 1300,
		"(25.5, 6.2): in gather range of (24,4), in the depot ring, %d mt from the depot (> deposit range)" % s._dist_to(u, s.debug_ent(dep)))
	u.carrying = u.carry_cap
	check(s.submit(0, {"tool": "gather", "units": [w], "node": nd})["ok"], "the miner is sent to (24,4) carrying a full load")
	var g0: int = s.players[0].resources_gathered
	var first_dep := -1
	var used := 0
	var max_run := 0
	var run_len := 0
	var t0: int = s.tick
	for i in 900:
		s.step()
		var k := searches(s, 0)
		used += k
		run_len = run_len + 1 if k > 0 else 0
		max_run = maxi(max_run, run_len)
		if first_dep < 0 and s.players[0].resources_gathered > g0:
			first_dep = i + 1
	var deps := 0
	for ev in s.events_since(t0):
		if ev["type"] == "deposit" and int(ev["from"]) == w and int(ev["to"]) == dep:
			deps += 1
	check(first_dep > 0 and first_dep <= 10, "the trapped miner deposits at the depot within 10 ticks (tick %d)" % first_dep)
	check(deps >= 5, "and keeps cycling: %d deposits at the depot in 900 ticks" % deps)
	check(used <= deps + 2 and max_run <= 1, "no search every tick: %d searches in 900 ticks, at most %d ticks in a row" % [used, max_run])
	# Four workers on four corner points of the depot ring (each > 0.9 tiles away) plus an army unit
	# ordered to move on the same tick: before the fix the workers took the whole path budget
	# (4 searches per tick, served in id order) and the army never got a path.
	var s2 := SimScript.new(cfg)
	var dep2 := s2.debug_spawn(0, "depot", 26, 7)
	var nd2 := node_at(s2, 24, 4)
	var ws2 := ids_of(s2, 0, "worker")
	var pts := [[25.5, 6.2], [29.9, 6.1], [25.1, 10.9], [29.9, 10.9]]
	var far_ok := ws2.size() >= 4
	for i in mini(4, ws2.size()):
		place(s2, ws2[i], pts[i][0], pts[i][1])
		var e = s2.debug_ent(ws2[i])
		e.carrying = e.carry_cap
		if s2._dist_to(e, s2.debug_ent(dep2)) <= 900 or not in_ring(s2, e, s2.debug_ent(dep2)):
			far_ok = false
	check(far_ok, "four points in the depot ring, each out of deposit range")
	var inf := s2.debug_spawn(0, "infantry", 20.5, 14.5)
	var iu = s2.debug_ent(inf)
	check(inf > ws2[3], "the army unit is served after the workers (higher id)")
	s2.submit(0, {"tool": "gather", "units": ws2.slice(0, 4), "node": nd2})
	s2.submit(0, {"tool": "move", "units": [inf], "x": 40.5, "y": 20.5})
	var ix: int = iu.x
	var used2 := 0
	for i in 3:
		s2.step()
		used2 += searches(s2, 0)
	check(iu.x > ix, "the army unit moves within 3 ticks (x %d -> %d)" % [ix, iu.x])
	for i in 60:
		s2.step()
		used2 += searches(s2, 0)
	var depositors := {}
	for ev in s2.events_since(0):
		if ev["type"] == "deposit" and int(ev["to"]) == dep2:
			depositors[int(ev["from"])] = true
	check(depositors.size() == 4, "all four ring-corner workers deposit at the depot (%d)" % depositors.size())
	check(used2 <= 12, "%d searches in 63 ticks for the 5 units (4 per tick before the fix)" % used2)
	# gather side: a worker on a tile next to its node but out of gather range mines without a search
	var s3 := SimScript.new(cfg)
	var nd3 := node_at(s3, 24, 4)
	var w3: int = ids_of(s3, 0, "worker")[0]
	var u3 = s3.debug_ent(w3)
	place(s3, w3, 23.05, 3.05)
	check(s3._dist_to(u3, s3.debug_ent(nd3)) > 1300, "(23.05, 3.05) is next to node (24,4) but out of gather range")
	s3.step()    # fog update: the node becomes visible
	check(s3.submit(0, {"tool": "gather", "units": [w3], "node": nd3})["ok"], "gather (24,4)")
	var mined := -1
	var used3 := 0
	for i in 30:
		s3.step()
		used3 += searches(s3, 0)
		if u3.gphase == SimScript.G_MINING:
			mined = i + 1
			break
	check(mined > 0 and used3 == 0, "it starts mining (tick %d) with %d searches" % [mined, used3])
	# attack chase: v2 rings around a building are sized so that every ring tile centre is in range
	var ok_slack := true
	for r in [900, 1300, 2000, 2121, 2122, 2200, 3000, 3500, 4000, 5000, 5500, 6000, 7000, 9000, 9500]:
		var k: int = s._ring_slack(r)
		if k > maxi(0, r / 1000 - 1):
			ok_slack = false
		# the farthest tile centre of a ring grown by 1 + k around a footprint is a corner one
		if sqrt(2.0) * (k + 0.5) * 1000.0 > r or sqrt(2.0) * (k + 1.5) * 1000.0 <= r:
			ok_slack = false
	check(ok_slack, "_ring_slack: the largest ring whose tile centres are all in range, never larger than v1's")
	var a := SimScript.new({"ruleset": "v2", "seed": 3, "map": "district_two", "players": [{"faction": "suits"}, {"faction": "suits"}]})
	var hq = a.debug_ent(first_of(a, 1, "hq"))
	var k5: int = a._ring_slack(5000)
	# the far corner of the ring's corner tile: inside the goal rect, out of range
	var cx: float = hq.tx - 1 - k5 + 0.05
	var cy: float = hq.ty - 1 - k5 + 0.05
	var ai := a.debug_spawn(0, "infantry", cx, cy)
	place(a, ai, cx, cy)
	var au = a.debug_ent(ai)
	check(a._dist_to(au, hq) > au.rng, "infantry at the ring corner (%.2f, %.2f) is %d mt from the HQ (range %d)" % [cx, cy, a._dist_to(au, hq), au.rng])
	check(a.submit(0, {"tool": "attack", "units": [ai], "target": hq.id})["ok"], "attack the HQ")
	var used4 := 0
	var ta: int = a.tick
	for i in 40:
		a.step()
		used4 += searches(a, 0)
	check(shots_from(a, ai, ta) > 0 and used4 == 0, "it steps into range and fires (%d shots, %d searches)" % [shots_from(a, ai, ta), used4])
	# an unreachable goal: one search per NOPATH_WAIT ticks, not one per tick. A walled box holds an
	# enemy worker 6 tiles from the nearest reachable tile (infantry range 5).
	var walls := [[3, 29, 14, 29], [3, 40, 14, 40], [3, 30, 3, 39], [14, 30, 14, 39]]
	var b := v2(open_map(64, 64, walls), 1, "suits", "suits")
	b.debug_spawn(0, "worker", 6.5, 34.5)    # inside the box too: gives vision of the prey
	var prey := b.debug_spawn(1, "worker", 8.5, 34.5)
	var hunter := b.debug_spawn(0, "infantry", 8.5, 20.5)
	var hu = b.debug_ent(hunter)
	b.step()
	check(b.submit(0, {"tool": "attack", "units": [hunter], "target": prey})["ok"], "attack a worker inside a walled box")
	var settled := -1
	for i in 200:
		b.step()
		if hu.nopath_until > b.tick:
			settled = i
			break
	var used5 := 0
	var maxrun5 := 0
	var run5 := 0
	var hx: int = hu.x
	var hy: int = hu.y
	for i in 200:
		b.step()
		var k := searches(b, 0)
		used5 += k
		run5 = run5 + 1 if k > 0 else 0
		maxrun5 = maxi(maxrun5, run5)
	check(settled >= 0 and b._dist_to(hu, b.debug_ent(prey)) > hu.rng, "the hunter reaches the closest tile (tick %d) and stays out of range" % settled)
	check(used5 <= 200 / SimScript.NOPATH_WAIT + 1 and maxrun5 <= 1, "then searches %d times in 200 ticks (once per %d ticks)" % [used5, SimScript.NOPATH_WAIT])
	check(absi(hu.x - hx) + absi(hu.y - hy) <= 1000, "and stays put instead of walking into the wall")
	check(b.submit(0, {"tool": "move", "units": [hunter], "x": 30.5, "y": 20.5})["ok"], "a new order")
	var hx2: int = hu.x
	b.step()
	b.step()
	check(hu.x > hx2, "a new order searches at once (no leftover wait)")


## The own building entry of id in player p's observation ({} if absent).
func own_bld(s: SimScript, p: int, id: int) -> Dictionary:
	var o := s.observe(p)
	for b in o["own"]["buildings"]:
		if int(b["id"]) == id:
			return b
	return {}


## Scenario for test_site_resume: a barracks site loses its builder, a second worker resumes it.
## Returns [sim, site id, worker ids].
func resume_scenario() -> Array:
	var s := v2(open_map(48, 48, [], [[30, 7, 3000]]))
	s.debug_set_brass(0, 1000)
	var ws := ids_of(s, 0, "worker")
	s.submit(0, {"tool": "build", "unit": ws[0], "building": "barracks", "x": 12, "y": 4})
	var site := -1
	for i in 600:
		s.step()
		site = first_of(s, 0, "barracks")
		if site != -1 and s.debug_ent(site).bprog > 30:
			break
	return [s, site, ws]


func test_site_resume() -> void:
	section("construction site resume")
	var sc := resume_scenario()
	var s: SimScript = sc[0]
	var site: int = sc[1]
	var ws: Array = sc[2]
	var b = s.debug_ent(site)
	check(site != -1 and b.bprog > 30 and not b.done, "a barracks site is under construction (%d/%d)" % [b.bprog if b else -1, b.btotal if b else -1])
	check(own_bld(s, 0, site).get("builder", -2) == ws[0], "observe: builder is the worker building it")
	kill(s, ws[0])
	var prog: int = b.bprog
	run(s, 50)
	check(b.bprog == prog and not b.done, "without a builder the site stops at %d" % prog)
	check(own_bld(s, 0, site).has("builder") and own_bld(s, 0, site)["builder"] == null, "observe: builder null on an unattended site")
	# rejections: another type on the site's top-left
	var r := s.submit(0, {"tool": "build", "unit": ws[1], "building": "depot", "x": 12, "y": 4})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("build barracks there to resume it"), "a different type is rejected and the detail says how to resume (%s)" % [r])
	r = s.submit(0, {"tool": "build", "unit": ws[1], "building": "barracks", "x": 13, "y": 4})
	check(err(r) == "bad_placement", "the same type one tile off is not a resume (%s)" % err(r))
	# resume: free, even with no brass
	s.debug_set_brass(0, 0)
	r = s.submit(0, {"tool": "build", "unit": ws[1], "building": "barracks", "x": 12, "y": 4})
	check(r["ok"], "resume with 0 brass accepted (%s)" % [r])
	r = s.submit(0, {"tool": "build", "unit": ws[2], "building": "barracks", "x": 12, "y": 4})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("one builder per site"), "a second resume of the same site in the same tick is rejected (%s)" % [r])
	var t0: int = s.tick
	s.step()
	var u1 = s.debug_ent(ws[1])
	check(u1.order == SimScript.O_BUILD and u1.site == site, "the worker takes the site over")
	var ev_ok := false
	for ev in s.events_since(t0):
		if ev["type"] == "build_start" and int(ev["from"]) == ws[1] and int(ev["to"]) == site and ev.get("resume", false):
			ev_ok = true
	check(ev_ok, "build_start event with resume: true")
	check(s.players[0].brass == 0 and ids_of(s, 0, "barracks").size() == 1, "no cost and no new building (brass %d)" % s.players[0].brass)
	check(own_bld(s, 0, site).get("builder", -2) == ws[1], "observe: the new builder")
	r = s.submit(0, {"tool": "build", "unit": ws[2], "building": "barracks", "x": 12, "y": 4})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("worker %d" % ws[1]), "a resume while another worker builds is rejected (%s)" % [r])
	check(s.submit(0, {"tool": "build", "unit": ws[1], "building": "barracks", "x": 12, "y": 4})["ok"], "the builder itself may repeat the order")
	var done_t := -1
	for i in 1500:
		s.step()
		if b.done:
			done_t = i
			break
	check(b.done and b.bprog == b.btotal and b.hp == b.max_hp, "the resumed site finishes (after %d ticks, hp %d/%d)" % [done_t, b.hp, b.max_hp])
	check(s.players[0].brass == 0 and s.stats()[0]["buildings_built"] == 1, "still free; one building built")
	s.debug_set_brass(0, 1000)    # the rejections below are placement ones, not cant_afford
	r = s.submit(0, {"tool": "build", "unit": ws[2], "building": "barracks", "x": 12, "y": 4})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("already stands"), "a finished building is not resumable (%s)" % [r])
	# an enemy site is not resumable
	var es := s._spawn_building(1, "barracks", 20, 4, false)
	var spy := s.debug_spawn(1, "worker", 21.5, 8.5)
	s.debug_set_brass(1, 1000)
	place(s, ws[2], 18.5, 8.5)    # player 0 sees the enemy site (fog updates every 10 ticks)
	run(s, 10)
	r = s.submit(0, {"tool": "build", "unit": ws[2], "building": "barracks", "x": 20, "y": 4})
	check(err(r) == "bad_placement" and String(r.get("detail", "")).contains("an enemy barracks"), "player 0 cannot resume player 1's site (%s)" % [r])
	s.step()
	check(es.owner == 1 and s.players[0].brass == 1000 and s.debug_ent(ws[2]).order != SimScript.O_BUILD, "the enemy site stays theirs, nothing paid")
	check(s.submit(1, {"tool": "build", "unit": spy, "building": "barracks", "x": 20, "y": 4})["ok"], "its owner can resume it")
	# v1 has no resume
	var v1 := SimScript.new({"seed": 1, "map": open_map(48, 48, [], [[30, 7, 3000]])})
	v1.debug_set_brass(0, 1000)
	var vw := ids_of(v1, 0, "worker")
	v1.submit(0, {"tool": "build", "unit": vw[0], "building": "barracks", "x": 12, "y": 4})
	run(v1, 120)
	var vsite := first_of(v1, 0, "barracks")
	kill(v1, vw[0])
	var vb: int = v1.players[0].brass
	check(vsite != -1 and err(v1.submit(0, {"tool": "build", "unit": vw[1], "building": "barracks", "x": 12, "y": 4})) == "bad_placement" and v1.players[0].brass == vb, "v1: no resume (bad_placement)")
	# deterministic
	var h: Array = []
	for k in 2:
		var sk: Array = resume_scenario()
		var sx: SimScript = sk[0]
		kill(sx, sk[2][0])
		sx.submit(0, {"tool": "build", "unit": sk[2][1], "building": "barracks", "x": 12, "y": 4})
		run(sx, 400)
		h.append([sx.state_hash(), sx.debug_ent(sk[1]).bprog])
	check(h[0] == h[1], "resume is deterministic (%s)" % [h])


func test_hash_coverage() -> void:
	section("state_hash covers every v2 state field")
	var s := v2(open_map(48, 48, [], [[14, 7, 1000]], [[12, 30]]))
	var lab := s.debug_spawn(0, "lab", 20, 3)
	var w: int = ids_of(s, 0, "worker")[0]
	var nd := node_at(s, 14, 7)
	run(s, 5)
	var h0 := s.state_hash()
	var m = s.masts[0]
	var b = s.debug_ent(lab)
	var u = s.debug_ent(w)
	var r = s.debug_ent(nd)
	var pl = s.players[0]
	var cases := [
		["mast owner", func(): m.owner = 0, func(): m.owner = -1],
		["mast capturer", func(): m.capturer = 1, func(): m.capturer = -1],
		["mast progress", func(): m.progress = 10, func(): m.progress = 0],
		["mast contested", func(): m.contested = true, func(): m.contested = false],
		["tech_mask", func(): pl.tech_mask = 4, func(): pl.tech_mask = 0],
		["mast_hold", func(): pl.mast_hold = 10, func(): pl.mast_hold = 0],
		["mast_income", func(): pl.mast_income = 5, func(): pl.mast_income = 0],
		["reveals", func(): pl.reveals.append([1000, 1000, 10000, 99]), func(): pl.reveals.clear()],
		["research tech", func(): b.rtech = "armor", func(): b.rtech = ""],
		["research progress", func(): b.rprog = 7, func(): b.rprog = 0],
		["doctrine", func(): b.doctrine = "swarm", func(): b.doctrine = ""],
		["jammed_until", func(): b.jammed_until = 50, func(): b.jammed_until = 0],
		["building ability cooldown", func(): b.ab_ready = 50, func(): b.ab_ready = 0],
		["sensor detection", func(): b.det = 2, func(): b.det = 0],
		["building max_hp", func(): b.max_hp += 1, func(): b.max_hp -= 1],
		["worker waiting", func(): u.waiting = true, func(): u.waiting = false],
		["worker wait_t", func(): u.wait_t = 3, func(): u.wait_t = 0],
		["worker drop-off path", func(): u.dpath = 99, func(): u.dpath = -1],
		["unit dmg", func(): u.dmg += 1, func(): u.dmg -= 1],
		["unit speed", func(): u.speed += 1, func(): u.speed -= 1],
		["unit max_hp", func(): u.max_hp += 1, func(): u.max_hp -= 1],
		["unit nopath_until", func(): u.nopath_until = 77, func(): u.nopath_until = 0],
		["node slots", func(): r.miners.append(w), func(): r.miners.clear()],
	]
	for cs in cases:
		cs[1].call()
		var h1 := s.state_hash()
		cs[2].call()
		check(h1 != h0 and s.state_hash() == h0, "state_hash covers %s" % cs[0])


func test_determinism() -> void:
	section("determinism / replay (v2)")
	var cfg := {"ruleset": "v2", "seed": 42, "map": std_map(), "players": [{"faction": "hackers"}, {"faction": "suits"}],
		"rules": {"mast": {"victory_ticks": 2400}}}
	var h1: Array = []
	var h2: Array = []
	var s1 := play2(cfg, 9000, h1)
	var s2 := play2(cfg, 9000, h2)
	check(h1.size() >= 40 and h1 == h2, "same seed + same commands -> identical state_hash every 100 ticks (%d samples)" % h1.size())
	var fh := SimScript.replay_hash(cfg, s1.action_log(), s1.tick)
	check(fh == s1.state_hash(), "replay from action_log reproduces the final hash (%d vs %d)" % [fh, s1.state_hash()])
	var back: Array = JSON.parse_string(JSON.stringify(s1.action_log()))
	var cfg_back: Dictionary = JSON.parse_string(JSON.stringify(cfg))
	check(SimScript.replay_hash(cfg_back, back, s1.tick) == s1.state_hash(), "replay survives a JSON round trip (config and actions)")
	var h3: Array = []
	var cfg3 := cfg.duplicate()
	cfg3["seed"] = 43
	play2(cfg3, 3000, h3)
	check(h3 != h1.slice(0, h3.size()), "different seed -> different trajectory")
	# what the run exercised
	var used := {}
	for a in s1.action_log():
		var c: Dictionary = a["cmd"]
		var key := String(c["tool"])
		if c.has("building") and c["building"] is String:
			key += ":" + String(c["building"])
		if c.has("tech"):
			key += ":" + String(c["tech"])
		if c.has("ability"):
			key += ":" + String(c["ability"])
		used[key] = int(used.get(key, 0)) + 1
	var evt := {}
	for p in 2:
		for n in s1.players[p].notes:
			pass
	for e in s1.events_since(0):
		evt[e["type"]] = true
	print("  %d log entries, %d ticks, winner %d (%s), final hash %d" % [s1.action_log().size(), s1.tick, s1.winner(), s1.win_reason(), s1.state_hash()])
	print("  commands used: %s" % [used.keys()])
	print("  p0 techs %s, p1 techs %s; masts owners %s" % [s1.players[0].tech_done, s1.players[1].tech_done, [s1.masts[0].owner, s1.masts[1].owner]])
	check(used.has("build:depot") and used.has("build:turret") and used.has("build:lab"), "the run built depots, turrets and labs")
	check(used.keys().filter(func(x): return String(x).begins_with("research:")).size() >= 2, "the run researched")
	var st := s1.stats()
	check(st[0]["kills"] + st[1]["kills"] > 0, "the run had combat")
	# state clone through the runner's deep copy keeps the hash (branching / GRPO)
	# (clone mid-game, run the clone first and the original after: shared state would diverge)
	if ResourceLoader.exists("res://runner/state_clone.gd"):
		var SC = load("res://runner/state_clone.gd")
		var hm: Array = []
		var sm := play2(cfg, 5000, hm)
		check(sm.winner() == -1, "mid-game sim for the clone test")
		var c = SC.copy(sm, {})
		check(c.state_hash() == sm.state_hash(), "runner state_clone copy keeps the v2 hash")
		var hc: Array = []
		var ho: Array = []
		for i in 300:
			c.step()
			hc.append(c.state_hash())
		for i in 300:
			sm.step()
			ho.append(sm.state_hash())
		check(hc == ho, "a cloned v2 sim evolves exactly like the original (no shared state)")


func test_perf() -> void:
	section("performance (v2)")
	var s := SimScript.new({"ruleset": "v2", "seed": 9, "map": std_map(), "players": [{"faction": "hackers"}, {"faction": "suits"}]})
	var bots := [Bot2.new(0), Bot2.new(1)]
	while s.tick < 4000:
		if s.tick % 10 == 0:
			bots[0].act(s)
			bots[1].act(s)
		s.step()
	var mix := ["infantry", "antiarmor", "tank", "siege", "infantry"]
	for p in 2:
		for i in 25:
			var x := 20.5 + (i % 5) + (p * 6 - 3)
			var y := 20.5 + (i / 5) + p * 3
			s.debug_spawn(p, mix[i % mix.size()], x, y)
		for i in 3:
			s.debug_spawn(p, "drone" if p == 1 else "infantry", 22.5 + i, 18.5 + p * 8)
	var n_ent := 0
	for e in s._order:
		if e.alive:
			n_ent += 1
	var n := 2000
	var t0 := Time.get_ticks_usec()
	for i in n:
		if s.winner() != -1:
			break
		s.step()
	var us := Time.get_ticks_usec() - t0
	var tps := n * 1000000.0 / maxf(1.0, us)
	var t1 := Time.get_ticks_usec()
	for i in 50:
		s.observe(0)
	var obs_us := (Time.get_ticks_usec() - t1) / 50.0
	print("  %d entities + %d masts, %d ticks in %.1f ms -> %.0f ticks/s (headless, sim only); observe %.2f ms" % [n_ent, s.masts.size(), n, us / 1000.0, tps, obs_us / 1000.0])
	check(n_ent >= 100, "bench has ~120 entities (%d)" % n_ent)
	check(tps >= 2000.0, "v2 headless sim >= 2000 ticks/s (got %.0f)" % tps)

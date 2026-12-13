extends RefCounted
## Scripted bot, ruleset v2 (game/ai/scripted_bot_v2.gd, docs/spec-v2.md §10): config layering, delegation from
## ScriptedBot, command validity against the v2 schema and the fog, determinism, and each mechanic on a small
## hand-built observation of district_two (player 0, hq at 10,10). Strength is measured with real matches, not here.

const Bot = preload("res://ai/scripted_bot.gd")
const BotV2 = preload("res://ai/scripted_bot_v2.gd")
const Tools = preload("res://ai/tools.gd")
const Rules = preload("res://ai/game_rules.gd")
const Prompt = preload("res://ai/prompt.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")

const CTX := {"tick": 0, "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fixed"}


static func known_ids(obs: Dictionary) -> Dictionary:
	var ids := {}
	var own: Dictionary = obs.own
	if own.hq != null:
		ids[int(own.hq.id)] = "own"
	for b in own.buildings:
		ids[int(b.id)] = "own"
	for u in own.units:
		if u.has("ids"):
			for id in u.ids:
				ids[int(id)] = "own"
		else:
			ids[int(u.id)] = "own"
	for e in obs.get("visible_enemies", []):
		ids[int(e.id)] = "enemy"
	for r in obs.get("visible_resources", []):
		ids[int(r.id)] = "res"
	return ids


## Every command is valid v2 (and already normalised), references only own or visible ids, orders each unit at
## most once, and the decision ends with a wait inside the 12-command limit.
static func check_commands(t, obs: Dictionary, d: Dictionary, label: String) -> void:
	var ids := known_ids(obs)
	var mw := int(obs.map.w)
	var mh := int(obs.map.h)
	t.check(d.commands.size() <= Tools.MAX_COMMANDS, label + ": at most 12 commands including the wait")
	t.check(not d.commands.is_empty() and d.commands.back().tool == "wait", label + ": ends with wait")
	var ordered := {}
	for c in d.commands:
		var v := Tools.validate(c, mw, mh, "v2")
		t.check(v.ok and v.cmd == c, label + ": valid normalised v2 command: " + str(c))
		var us: Array = c.get("units", [])
		if c.has("unit") and typeof(c.unit) == TYPE_INT:
			us = us + [c.unit]
		for id in us:
			t.check(ids.get(int(id), "") == "own", label + ": unit %d is own" % id)
			t.check(not ordered.has(int(id)), label + ": unit %d ordered once" % id)
			ordered[int(id)] = true
		if c.has("building"):
			if typeof(c.building) == TYPE_INT:
				t.check(ids.get(int(c.building), "") == "own", label + ": building %d is own" % c.building)
		if c.has("target"):
			t.check(ids.get(int(c.target), "") == "enemy", label + ": target %d is a visible enemy" % c.target)
		if c.has("node"):
			t.check(ids.get(int(c.node), "") == "res", label + ": node %d is visible" % c.node)
	t.check(d.thinking != "", label + ": has thinking text")
	t.eq(d.latency_ms, 0, label + ": scripted latency 0")


static func tools_of(d: Dictionary, tool_name: String) -> Array:
	return d.commands.filter(func(c): return c.tool == tool_name)


static func node(id: int, x: float, y: float, amount: int = 1000) -> Dictionary:
	return {"id": id, "type": "brass_node", "x": x, "y": y, "amount": amount}


static func unit(id: int, type: String, x: float, y: float, extra: Dictionary = {}) -> Dictionary:
	var u := {"id": id, "type": type, "x": x, "y": y, "hp": 50, "max_hp": 50, "state": "idle", "orders": "idle"}
	u.merge(extra, true)
	return u


static func bld(id: int, type: String, x: float, y: float, done: bool = true, extra: Dictionary = {}) -> Dictionary:
	var b := {"id": id, "type": type, "x": x, "y": y, "hp": 400, "max_hp": 400, "done": done, "queue": []}
	b.merge(extra, true)
	return b


## A small v2 observation on district_two for player 0 (home nodes and sites as in the map file).
static func obs_v2(faction: String = "hackers", tick: int = 0) -> Dictionary:
	var nodes := [node(11, 3.5, 11.5), node(13, 3.5, 7.5), node(15, 5.5, 5.5), node(17, 7.5, 3.5), node(19, 11.5, 3.5)]
	var workers := []
	for i in 4:
		workers.append(unit(100 + i, "worker", 10.0 + i, 13.0, {"hp": 40, "max_hp": 40, "carrying": 0}))
	return {
		"ruleset": "v2", "tick": tick, "you": 0, "faction": faction,
		"map": {"name": "district_two", "w": 72, "h": 72, "your_start": [10, 10], "enemy_start": [62, 62]},
		"resources": {"brass": 500, "pop": 4, "pop_cap": 15, "pop_max": 60},
		"tech": {"done": [], "researching": [], "doctrine": null},
		"own": {"hq": {"id": 1, "x": 10.0, "y": 10.0, "tile": [8, 8], "hp": 2000, "max_hp": 2000, "queue": []},
			"buildings": [], "units": workers},
		"visible_enemies": [], "visible_resources": nodes, "known_enemy_buildings": [],
		"masts": [{"id": 3, "x": 27.0, "y": 44.0, "owner": "none", "progress": 0, "capturing": null, "contested": false},
			{"id": 4, "x": 44.0, "y": 27.0, "owner": "none", "progress": 0, "capturing": null, "contested": false},
			{"id": 5, "x": 56.0, "y": 15.0, "owner": "none", "progress": 0, "capturing": null, "contested": false},
			{"id": 6, "x": 15.0, "y": 56.0, "owner": "none", "progress": 0, "capturing": null, "contested": false}],
		"mast_hold": {"you": 0, "enemy": 0, "need": 3600, "majority": 3},
		"bases": [{"id": 1, "type": "hq", "x": 10.0, "y": 10.0, "nodes": 5, "brass_left": 5000, "miners": 0, "waiting": 0}],
		"summary": {"own_army_supply": 0, "idle_workers": [100, 101, 102, 103], "idle_buildings": [1], "threats_near_hq": 0, "waiting_workers": 0},
		"available": {"train": {"1": ["worker"]}, "build": ["barracks", "depot", "sensor"] if faction == "hackers" else ["barracks", "depot"],
			"build_spots": {"3x3": [[13, 5], [5, 13], [14, 14]], "2x2": [[14, 9], [9, 14], [15, 15]]},
			"research": {}, "expansions": [{"x": 8, "y": 14, "kind": "home", "nodes": 2, "brass_left": 2000, "taken": "you"}]},
		"events": [],
	}


## Mid game on the same map: barracks, factory, lab, a depot, workers mining, an army at staging.
static func obs_mid(faction: String = "hackers", tick: int = 6000) -> Dictionary:
	var o := obs_v2(faction, tick)
	o.resources = {"brass": 900, "pop": 30, "pop_cap": 25, "pop_max": 60}
	o.resources.pop_cap = 35
	o.own.buildings = [bld(40, "barracks", 14.5, 14.5, true, {"tile": [13, 13]}), bld(44, "factory", 16.5, 9.5, true, {"tile": [15, 8]}),
		bld(48, "lab", 6.5, 15.5, true, {"tile": [5, 14]}), bld(52, "depot", 9.5, 15.5, true, {"tile": [8, 14]})]
	var units: Array = []
	var nids := [11, 13, 15, 17, 19]
	for i in 10:
		units.append(unit(100 + i, "worker", 6.0 + i * 0.5, 7.0, {"hp": 40, "max_hp": 40, "state": "gathering", "orders": "gather",
			"target": nids[i % 5], "carrying": 0}))
	var types := ["infantry", "infantry", "infantry", "antiarmor", "tank", "infantry", "infantry", "siege"]
	for i in types.size():
		var ex := {}
		if types[i] == "infantry" and faction == "hackers":
			ex = {"ability": "hijack", "ability_ready_in": 0}
		units.append(unit(200 + i, types[i], 20.0 + (i % 3), 20.0 + i / 3, ex))
	o.own.units = units
	o.summary.idle_workers = []
	o.bases = [{"id": 1, "type": "hq", "x": 10.0, "y": 10.0, "nodes": 5, "brass_left": 4500, "miners": 5, "waiting": 5}]
	o.available.train = {"1": ["worker"], "40": ["infantry", "antiarmor"], "44": ["tank", "siege"]}
	o.available.build = ["barracks", "factory", "depot", "turret", "lab"] + (["sensor"] if faction == "hackers" else [])
	o.available.research = {"48": ["weapons", "armor", "logistics", "mobility"] + (["swarm", "overclock"] if faction == "hackers" else ["fortress", "drone_wing"])}
	o.available.expansions = [{"x": 26, "y": 7, "kind": "natural", "nodes": 4, "brass_left": 6000, "taken": null}]
	o.visible_resources = o.visible_resources + [node(21, 22.5, 6.5, 1500), node(23, 24.5, 4.5, 1500), node(25, 27.5, 3.5, 1500), node(27, 31.5, 4.5, 1500)]
	return o


static func first(d: Dictionary, pred: Callable) -> Dictionary:
	for c in d.commands:
		if pred.call(c):
			return c
	return {}


func run(t) -> bool:
	# --- config layering ------------------------------------------------------------------------------------------
	var p := BotV2.config_for("hard", {"preset": "turtle", "tune": {"turrets": 5}})
	t.eq(int(p.turrets), 5, "tune overrides the preset")
	t.eq(String(p.doctrine), "fortress", "preset overlays the level")
	t.eq(int(p.scout_at), 1200, "level value kept where the preset is silent")
	t.eq(String(p._preset), "turtle", "preset name carried")
	t.eq(String(BotV2.config_for("normal", {"tune": {"preset": "rush"}})._preset), "rush", "preset inside tune")
	t.eq(String(BotV2.config_for("normal", {"preset": "bogus"})._preset), "", "unknown preset ignored")
	for k in BotV2.DEFAULTS:
		for lvl in BotV2.LEVELS:
			t.check(BotV2.config_for(lvl, {}).has(k), "%s has knob %s" % [lvl, k])
	for pr in BotV2.PRESETS:
		for k in BotV2.PRESETS[pr]:
			t.check(BotV2.DEFAULTS.has(k), "preset %s knob %s is a known knob" % [pr, k])
	for lvl in BotV2.LEVELS:
		for k in BotV2.LEVELS[lvl]:
			if k == "hackers" or k == "suits":
				for fk in BotV2.LEVELS[lvl][k]:
					t.check(BotV2.DEFAULTS.has(fk), "level %s %s knob %s is a known knob" % [lvl, k, fk])
				continue
			t.check(BotV2.DEFAULTS.has(k), "level %s knob %s is a known knob" % [lvl, k])
	# per-faction overrides: each layer's override applies right after that layer, so a later layer wins
	t.eq(int(BotV2.config_for("hard", {}, "hackers").scout_at), 2400, "hard Hackers scout later (level override)")
	t.eq(int(BotV2.config_for("hard", {}, "suits").scout_at), 1200, "hard Suits keep the level value")
	t.eq(int(BotV2.config_for("hard", {}, "suits").max_barracks), 3, "hard Suits may build a third barracks (level override)")
	t.eq(int(BotV2.config_for("hard", {}, "hackers").max_barracks), 2, "... hard Hackers keep two")
	t.eq(int(BotV2.config_for("hard", {"tune": {"scout_at": 600}}, "hackers").scout_at), 600, "tune beats a level faction override")
	var pf := BotV2.config_for("hard", {"tune": {"hackers": {"workers": 14}}}, "hackers")
	t.eq(int(pf.workers), 14, "tune faction override applies")
	t.eq(int(pf.scout_at), 2400, "tune faction override merges with the level's instead of replacing it")
	t.check(not pf.has("hackers") and not pf.has("suits"), "faction keys resolved when the faction is known")
	var pu := BotV2.config_for("hard", {"tune": {"hackers": {"workers": 14}}})
	t.eq(int(pu.hackers.scout_at), 2400, "faction unknown: overrides of all layers kept together")
	t.eq(int(pu.hackers.workers), 14, "faction unknown: tune override kept")
	var blate = BotV2.new(0, {"level": "hard"})
	await blate.decide(obs_v2("hackers", 0), CTX)
	t.eq(int(blate.P.scout_at), 2400, "a bot that learns its faction from the observation applies the override")
	var blate_s = BotV2.new(0, {"level": "hard"})
	await blate_s.decide(obs_v2("suits", 0), CTX)
	t.eq(int(blate_s.P.scout_at), 1200, "... and only for its own faction")
	t.eq(BotV2.new(0, {"level": "hard", "preset": "boom"}).describe(), "scripted:hard:boom", "describe names level and preset")
	t.eq(BotV2.new(0, {"level": "bogus"}).level, "normal", "unknown level -> normal")

	# --- doctrine resolution ---------------------------------------------------------------------------------------
	var cases := [["hackers", "fortress", "overclock"], ["hackers", "drone_wing", "swarm"], ["suits", "swarm", "drone_wing"],
		["suits", "overclock", "fortress"], ["suits", "fortress", "fortress"], ["hackers", "none", ""], ["hackers", "swarm", "swarm"]]
	for c in cases:
		var b = BotV2.new(0, {"level": "normal", "tune": {"doctrine": c[1]}}, c[0])
		await b.decide(obs_v2(c[0]), CTX)
		t.eq(b._doctrine, c[2], "%s asked for %s -> %s" % c)

	# --- delegation from ScriptedBot -----------------------------------------------------------------------------
	var o0 := obs_v2()
	var wrapper = Bot.new(0, {"type": "scripted", "level": "hard"}, "hackers")
	var got := []
	wrapper.decision_made.connect(func(pl, dd): got.append(dd))
	var dw: Dictionary = await wrapper.decide(o0, CTX)
	t.check(wrapper._v2 != null, "v2 observation creates the v2 bot")
	t.eq(String(dw.prompt_meta.get("ruleset", "")), "v2", "v2 decision prompt_meta")
	t.eq(got.size(), 1, "wrapper emits decision_made once")
	var dd2: Dictionary = await BotV2.new(0, {"type": "scripted", "level": "hard"}, "hackers").decide(obs_v2(), CTX)
	t.eq(JSON.stringify(dw.commands), JSON.stringify(dd2.commands), "wrapper decision == direct v2 bot decision")
	var v1obs: Dictionary = Fixtures.load_fixture("early_game")
	var w1 = Bot.new(0, {"type": "scripted", "level": "hard"}, "hackers")
	await w1.decide(v1obs, CTX)
	t.check(w1._v2 == null, "v1 observation never creates the v2 bot")

	# --- opening: gather, train, rally ----------------------------------------------------------------------------
	for lvl in ["easy", "normal", "hard"]:
		var o := obs_v2()
		var d: Dictionary = await BotV2.new(0, {"level": lvl}, "hackers").decide(o, CTX)
		check_commands(t, o, d, "open/" + lvl)
		var gathered := []
		for c in tools_of(d, "gather"):
			gathered.append_array(c.units)
		gathered.sort()
		t.eq(gathered, [100, 101, 102, 103], "open/%s: idle workers gather" % lvl)
		t.eq(tools_of(d, "gather").size() >= 2, true, "open/%s: workers spread over nodes" % lvl)
		t.check(tools_of(d, "train").any(func(c): return c.unit == "worker"), "open/%s: trains a worker" % lvl)
		t.check(tools_of(d, "set_rally").any(func(c): return c.building == 1 and c.has("node")), "open/%s: hq rally on a node" % lvl)
		var again: Dictionary = await BotV2.new(0, {"level": lvl}, "hackers").decide(obs_v2(), CTX)
		t.eq(JSON.stringify(again.commands), JSON.stringify(d.commands), "open/%s: deterministic" % lvl)

	# --- supply depot before the cap ------------------------------------------------------------------------------
	var os := obs_v2("hackers", 900)
	os.resources = {"brass": 300, "pop": 12, "pop_cap": 15, "pop_max": 60}
	os.summary.idle_workers = []
	var ds: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(os, CTX)
	check_commands(t, os, ds, "supply")
	var dep := first(ds, func(c): return c.tool == "build" and c.building == "depot")
	t.check(not dep.is_empty(), "supply: builds a depot at pop 12/15: " + ds.thinking)
	t.check(ds.thinking.contains("depot for supply"), "supply: says why")
	# a rejected placement is not retried
	var bs = BotV2.new(0, {"level": "normal"}, "hackers")
	var d1: Dictionary = await bs.decide(os, CTX)
	var b1 := first(d1, func(c): return c.tool == "build")
	var ctx2 := CTX.duplicate()
	ctx2["last_results"] = [{"cmd": b1, "result": {"ok": false, "error": "bad_placement", "detail": "blocked"}}]
	var os2 := os.duplicate(true)
	os2.tick = 920
	var d2: Dictionary = await bs.decide(os2, ctx2)
	var b2 := first(d2, func(c): return c.tool == "build")
	t.check(not b2.is_empty() and (b2.x != b1.x or b2.y != b1.y), "supply: a bad placement moves to another spot (%s then %s)" % [str(b1), str(b2)])

	# --- mid game: every level and preset stays valid -------------------------------------------------------------
	for fac in ["hackers", "suits"]:
		for lvl in ["easy", "normal", "hard"]:
			var o := obs_mid(fac)
			var d: Dictionary = await BotV2.new(0, {"level": lvl}, fac).decide(o, CTX)
			check_commands(t, o, d, "mid/%s/%s" % [fac, lvl])
		for pr in BotV2.PRESETS:
			var o := obs_mid(fac)
			var b = BotV2.new(0, {"level": "normal", "preset": pr}, fac)
			var d: Dictionary = await b.decide(o, CTX)
			check_commands(t, o, d, "mid/%s/%s" % [fac, pr])
			var d_again: Dictionary = await BotV2.new(0, {"level": "normal", "preset": pr}, fac).decide(obs_mid(fac), CTX)
			t.eq(JSON.stringify(d_again.commands), JSON.stringify(d.commands), "mid/%s/%s: deterministic" % [fac, pr])
	var fx: Dictionary = Fixtures.load_fixture("v2_mid_game")
	for lvl in ["easy", "normal", "hard"]:
		var d: Dictionary = await BotV2.new(0, {"level": lvl}, "hackers").decide(fx, CTX)
		check_commands(t, fx, d, "fixture/" + lvl)

	# --- expansion, research, production --------------------------------------------------------------------------
	var om := obs_mid("hackers")
	var bm = BotV2.new(0, {"level": "hard"}, "hackers")
	var dm: Dictionary = await bm.decide(om, CTX)
	# the natural is listed (its centre tile is explored) but nothing of ours stands close enough to have seen its
	# whole footprint, which the sim requires: a worker walks there first, and no depot is ordered yet
	t.check(first(dm, func(c): return c.tool == "build" and c.building == "depot" and c.x == 26 and c.y == 7).is_empty()
		and dm.thinking.contains("looks at the natural site (26,7)"), "hard sends a worker to look at the natural: " + dm.thinking)
	var walker: int = bm._exp_worker
	var mvw := first(dm, func(c): return c.tool == "move" and c.units.has(walker))
	t.check(walker >= 100 and walker < 110 and not mvw.is_empty() and Vector2(mvw.x, mvw.y).distance_to(Vector2(27.5, 8.5)) < 1.0,
		"the walker heads for the site: %s" % [mvw])
	# still on its way: it keeps walking, no depot
	var omw := obs_mid("hackers", 6021)
	for u in omw.own.units:
		if int(u.id) == walker:
			u.x = 22.0
			u.y = 8.0
	var dmw: Dictionary = await bm.decide(omw, CTX)
	t.check(first(dmw, func(c): return c.tool == "build" and c.building == "depot" and c.x == 26 and c.y == 7).is_empty(),
		"no depot while the walker is still more than its vision minus EXP_SEE away: " + dmw.thinking)
	# there: the sim fixed the ring trap, so the walker puts the depot on the natural site (26,7) itself
	var oma := obs_mid("hackers", 6042)
	for u in oma.own.units:
		if int(u.id) == walker:
			u.x = 26.5
			u.y = 8.0
	var dma: Dictionary = await bm.decide(oma, CTX)
	t.check(not first(dma, func(c): return c.tool == "build" and c.building == "depot" and c.x == 26 and c.y == 7 and int(c.unit) == walker).is_empty(),
		"then the walker expands to the natural site (26,7): " + dma.thinking)
	t.eq(bm._exp_tl({"x": 26, "y": 7, "kind": "natural"}), Vector2i(26, 7), "the site's own spot while it has not failed")
	var bm1 = BotV2.new(1, {"level": "hard"}, "hackers")
	bm1._begin(om, CTX)
	bm1._bad_spots[bm1._spot_key("depot", Vector2i(43, 62))] = true
	var alt: Vector2i = bm1._exp_tl({"x": 43, "y": 62, "kind": "natural"})
	t.check(alt.x >= 41 and alt.x <= 45 and alt.y >= 60 and alt.y <= 64 and alt != Vector2i(43, 62),
		"a failed site spot moves to an open spot within two tiles: %s" % str(alt))
	bm._bad_spots[bm._spot_key("depot", Vector2i(26, 7))] = true
	var alt0: Vector2i = bm._exp_tl({"x": 26, "y": 7, "kind": "natural"})
	t.eq(alt0 - Vector2i(26, 7), -(alt - Vector2i(43, 62)), "player 1 shifts the mirrored natural the mirrored way")
	t.check(tools_of(dm, "research").size() == 1, "hard researches at the idle lab")
	var dr: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "overclock"}, "hackers").decide(obs_mid("hackers"), CTX)
	t.check(not first(dr, func(c): return c.tool == "research" and c.tech == "overclock").is_empty(), "overclock preset researches overclock")
	var dr2: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "turtle"}, "suits").decide(obs_mid("suits"), CTX)
	t.check(not first(dr2, func(c): return c.tool == "research" and c.tech == "fortress").is_empty(), "turtle Suits research fortress")
	var od := obs_mid("hackers")
	od.tech = {"done": [], "researching": [{"tech": "swarm", "building": 48, "left_ticks": 600}], "doctrine": "swarm"}
	od.own.buildings[2]["researching"] = {"tech": "swarm", "left_ticks": 600}
	var dd: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "overclock"}, "hackers").decide(od, CTX)
	t.eq(tools_of(dd, "research").size(), 0, "a researching lab gets no second research")
	var units_trained := {}
	for c in tools_of(dm, "train"):
		units_trained[c.unit] = true
	t.check(units_trained.has("worker") or units_trained.size() >= 1, "hard keeps training")
	var trained_at := {}
	for c in tools_of(dm, "train"):
		t.check(c.unit in Array(om.available.train.get(str(c.building), [])), "train %s at %d is listed in available.train" % [c.unit, c.building])
		trained_at[c.building] = true
	var drush: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "rush"}, "hackers").decide(obs_mid("hackers"), CTX)
	t.check(tools_of(drush, "train").all(func(c): return c.unit in ["worker", "infantry", "antiarmor"]), "rush trains no tanks or siege")
	t.eq(tools_of(drush, "research").size(), 0, "rush researches nothing")

	# --- turrets at a base ---------------------------------------------------------------------------------------
	var ot := obs_mid("hackers", 6000)
	var dt: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "turtle"}, "hackers").decide(ot, CTX)
	var tur := first(dt, func(c): return c.tool == "build" and c.building == "turret")
	t.check(not tur.is_empty(), "turtle builds a turret: " + dt.thinking)
	if not tur.is_empty():
		t.check(Vector2(tur.x + 1.0, tur.y + 1.0).distance_to(Vector2(10, 10)) <= 8.0, "turret within 8 tiles of the hq")

	# --- masts ----------------------------------------------------------------------------------------------------
	var omast := obs_mid("hackers", 6000)
	var dmast: Dictionary = await BotV2.new(0, {"level": "normal", "preset": "mast"}, "hackers").decide(omast, CTX)
	t.check(dmast.thinking.contains("mast: "), "mast preset sends a squad: " + dmast.thinking)
	var oal := obs_mid("hackers", 6000)
	oal.masts[0].owner = "enemy"
	oal.masts[1].owner = "enemy"
	oal.masts[2].owner = "enemy"
	oal.mast_hold = {"you": 0, "enemy": 900, "need": 3600, "majority": 3}
	var dal: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(oal, CTX)
	check_commands(t, oal, dal, "mast alarm")
	t.check(dal.thinking.contains("contest enemy majority"), "enemy majority: the army contests a mast: " + dal.thinking)
	# a squad that loses a unit leaves that mast alone for MAST_COOL ticks instead of feeding it
	var rxm := RegEx.new()
	rxm.compile("mast: \\d+ units -> mast (\\d+)")
	var bhot = BotV2.new(0, {"level": "normal", "preset": "mast"}, "hackers")
	var dh1: Dictionary = await bhot.decide(obs_mid("hackers", 6000), CTX)
	var mh1 := rxm.search(dh1.thinking)
	t.check(mh1 != null and not bhot._mast_ids.is_empty(), "mast squad formed: " + dh1.thinking)
	if mh1 != null and not bhot._mast_ids.is_empty():
		var hot_id := int(mh1.get_string(1))
		var lost_id := int(bhot._mast_ids[0])
		var oh2 := obs_mid("hackers", 6021)
		oh2.own.units = oh2.own.units.filter(func(u): return int(u.id) != lost_id)
		var dh2: Dictionary = await bhot.decide(oh2, CTX)
		check_commands(t, oh2, dh2, "mast squad after a loss")
		t.eq(int(bhot._mast_hot.get(hot_id, -1)), 6021 + BotV2.MAST_COOL, "a loss marks mast %d hot" % hot_id)
		var mh2 := rxm.search(dh2.thinking)
		t.check(mh2 == null or int(mh2.get_string(1)) != hot_id, "the squad does not go back to mast %d: %s" % [hot_id, dh2.thinking])

	# --- expansion escort -----------------------------------------------------------------------------------------
	var besc = BotV2.new(0, {"level": "normal", "tune": {"mast_squad": 0, "scout_at": -1}}, "hackers")
	var de1: Dictionary = await besc.decide(obs_mid("hackers", 6000), CTX)
	t.check(de1.thinking.contains("expand: "), "mid game expands: " + de1.thinking)
	var oe2 := obs_mid("hackers", 6021)
	var de2: Dictionary = await besc.decide(oe2, CTX)
	check_commands(t, oe2, de2, "expansion escort")
	t.check(de2.thinking.contains("escort: 2 units guard the expansion"), "two units guard the expansion: " + de2.thinking)
	var esc := first(de2, func(c): return c.tool == "attack_move" and c.units.size() == 2 and besc._escort_ids.has(int(c.units[0])))
	t.check(not esc.is_empty(), "escort order for the escort ids %s" % [besc._escort_ids])
	t.check(besc._escort_ids.all(func(id): return id >= 200 and id != 207), "escorts are army units, not siege: %s" % [besc._escort_ids])
	var besy = BotV2.new(0, {"level": "easy"}, "hackers")
	await besy.decide(obs_mid("hackers", 6000), CTX)
	var dy2: Dictionary = await besy.decide(obs_mid("hackers", 6021), CTX)
	t.check(not dy2.thinking.contains("escort:") and besy._escort_ids.is_empty(), "easy never escorts: " + dy2.thinking)

	# --- construction sites ---------------------------------------------------------------------------------------
	# a site whose builder is gone (dead or hijacked) is resumed by another worker (build of the same type at its
	# top-left, free); with enemy army at the site it is written off at once
	for case in ["gone", "here", "gone_enemy"]:
		var gone: bool = case != "here"
		var bsite = BotV2.new(0, {"level": "normal"}, "hackers")
		var osite1 := obs_mid("hackers", 6000)
		osite1.own.buildings.append(bld(90, "depot", 27.5, 9.5, false, {"tile": [26, 8], "progress": 11}))
		await bsite.decide(osite1, CTX)
		bsite._site_builder[90] = 999 if gone else 100
		var osite2 := obs_mid("hackers", 6060)
		osite2.own.buildings.append(bld(90, "depot", 27.5, 9.5, false, {"tile": [26, 8], "progress": 11}))
		if case == "gone_enemy":
			osite2.visible_enemies.append({"id": 940, "type": "infantry", "x": 30.0, "y": 11.0, "hp": 105, "max_hp": 105, "owner": 1})
		var ds2: Dictionary = await bsite.decide(osite2, CTX)
		check_commands(t, osite2, ds2, "site builder %s" % case)
		var rb := first(ds2, func(c): return c.tool == "build" and c.building == "depot" and c.x == 26 and c.y == 8)
		t.eq(not rb.is_empty(), case == "gone", "a resume build at the site's top-left (%s): %s" % [case, rb])
		t.eq(bsite._abandoned.has(90), case == "gone_enemy", "site 90 written off only with enemy army at it (%s)" % case)
		if case == "gone":
			t.check(int(rb.get("unit", -1)) != 999 and int(bsite._site_builder.get(90, -1)) == int(rb.get("unit", -1)),
				"the resuming worker becomes the site's builder")
			t.check(ds2.thinking.contains("site 90 (depot) lost its builder 999 -> worker %d resumes it" % int(rb.get("unit", -1))), "resume reason: " + ds2.thinking)
		elif case == "gone_enemy":
			t.check(ds2.thinking.contains("site 90 (depot) lost its builder 999 -> written off"), "write-off reason: " + ds2.thinking)
		else:
			t.check(not ds2.thinking.contains("site 90 (depot) lost its builder"), "a site with its builder is left alone")
	# with the sim's `builder` field: a site nobody builds (builder null) is resumed by a free worker after LOST_TICKS
	# even when its old builder is alive (taken for something else); a site with a builder is left alone; with enemy
	# army at it the site is written off once, then resumed when the enemy has gone; at most MAX_RESUMES times
	for case in ["null", "attended"]:
		var bst = BotV2.new(0, {"level": "normal", "tune": {"expand_at": -1}}, "hackers")
		var st_obs := func(tick: int, enemy: bool = false) -> Dictionary:
			var o := obs_mid("hackers", tick)
			o.own.buildings.append(bld(91, "depot", 27.5, 9.5, false, {"tile": [26, 8], "progress": 20,
				"builder": null if case == "null" else 100}))
			if case == "attended":
				o.own.units[0]["orders"] = "build"
				o.own.units[0]["state"] = "building"
			if enemy:
				o.visible_enemies.append({"id": 941, "type": "infantry", "x": 30.0, "y": 11.0, "hp": 105, "max_hp": 105, "owner": 1})
			return o
		await bst.decide(st_obs.call(6000), CTX)
		var d_early: Dictionary = await bst.decide(st_obs.call(6000 + BotV2.LOST_TICKS - 1), CTX)
		t.check(first(d_early, func(c): return c.tool == "build" and c.x == 26 and c.y == 8).is_empty(), "no resume before LOST_TICKS (%s)" % case)
		var o_st: Dictionary = st_obs.call(6000 + BotV2.LOST_TICKS)
		var d_st: Dictionary = await bst.decide(o_st, CTX)
		var kick := first(d_st, func(c): return c.tool == "build" and c.building == "depot" and c.x == 26 and c.y == 8)
		if case == "attended":
			t.check(kick.is_empty() and not bst._abandoned.has(91), "a site with a builder is left alone: " + d_st.thinking)
			continue
		check_commands(t, o_st, d_st, "unattended site")
		t.check(not kick.is_empty() and d_st.thinking.contains("site 91 (depot) lost its builder -1 -> worker %d resumes it" % int(kick.get("unit", -1))),
			"a site nobody builds is resumed: " + d_st.thinking)
		# the resume did not take (still null, no progress): after another LOST_TICKS, with enemy army at it -> written off once
		var d_en: Dictionary = await bst.decide(st_obs.call(6000 + 2 * BotV2.LOST_TICKS, true), CTX)
		t.check(bst._abandoned.has(91) and d_en.thinking.contains("site 91 (depot) lost its builder"), "enemy at the site -> written off: " + d_en.thinking)
		var d_en2: Dictionary = await bst.decide(st_obs.call(6020 + 2 * BotV2.LOST_TICKS, true), CTX)
		t.check(not d_en2.thinking.contains("site 91"), "written off once, not every decision: " + d_en2.thinking)
		var d_back: Dictionary = await bst.decide(st_obs.call(6040 + 2 * BotV2.LOST_TICKS), CTX)
		t.check(not first(d_back, func(c): return c.tool == "build" and c.x == 26 and c.y == 8).is_empty() and not bst._abandoned.has(91),
			"the enemy gone, the written-off site is resumed: " + d_back.thinking)
		var tk := 6040 + 2 * BotV2.LOST_TICKS
		for i in 4:
			tk += BotV2.LOST_TICKS
			await bst.decide(st_obs.call(tk), CTX)
		t.eq(int(bst._site_resumes.get(91, 0)), BotV2.MAX_RESUMES, "at most MAX_RESUMES resume orders per site")
		t.check(bst._abandoned.has(91), "then it is written off for good")

	# --- supply never blocks on placement --------------------------------------------------------------------------
	# a crowded base: every ring candidate and sim suggestion has failed (bad spots), so the depot for supply comes
	# from the full tile scan around home, on a seen, open tile
	var bcr = BotV2.new(0, {"level": "normal", "tune": {"expand_at": -1}}, "hackers")
	var ocr := obs_mid("hackers", 6000)
	ocr.resources.pop = 34
	bcr._begin(ocr, CTX)
	var fpd := Vector2i(3, 3)
	var dvec: Vector2 = bcr._estart - bcr._home
	for r in [5.0, 6.5, 8.0, 9.0, 10.5, 12.0]:
		for a in [0.0, 0.5, -0.5, 1.0, -1.0, 1.5, -1.5, 2.1, -2.1, 2.7, -2.7, 3.14]:
			var cand: Vector2 = bcr._home + Vector2.from_angle(dvec.angle() + float(a)) * float(r)
			bcr._bad_spots[bcr._spot_key("depot", Vector2i(roundi(cand.x - 1.5), roundi(cand.y - 1.5)))] = true
	for s in ocr.available.build_spots["3x3"]:
		bcr._bad_spots[bcr._spot_key("depot", Vector2i(s[0], s[1]))] = true
	var bad_n: int = bcr._bad_spots.size()
	var dcr: Dictionary = await bcr.decide(ocr, CTX)
	check_commands(t, ocr, dcr, "crowded base")
	var cdep := first(dcr, func(c): return c.tool == "build" and c.building == "depot")
	t.check(not cdep.is_empty() and dcr.thinking.contains("build depot for supply"), "a crowded base still builds its supply depot: " + dcr.thinking)
	if not cdep.is_empty():
		var tlc := Vector2i(int(cdep.x), int(cdep.y))
		bcr._pending.clear()   # the order itself is pending now; check the spot against the rest
		t.check(not bcr._bad_spots.has(bcr._spot_key("depot", tlc)) and bcr._spot_ok(tlc, fpd, 1.0, false), "on an open, untried tile %s" % str(tlc))
		t.check(Vector2(tlc.x + 1.5, tlc.y + 1.5).distance_to(bcr._home) <= BotV2.CROWD_R + 1.0, "within CROWD_R of home")
	t.eq(bcr._bad_spots.size(), bad_n, "no spot was marked bad on the way")
	t.check(not dcr.thinking.contains("no spot or builder"), "no placement failure reported")
	# nothing anywhere: the failure is reported (not silent) and the scan rests for CROWD_RETRY ticks
	var bnone = BotV2.new(0, {"level": "normal", "tune": {"expand_at": -1}}, "hackers")
	var onone := obs_mid("hackers", 6000)
	onone.resources.pop = 34
	onone.available.build_spots = {}
	bnone._begin(onone, CTX)
	for y in range(0, 72):
		for x in range(0, 72):
			bnone._bad_spots[bnone._spot_key("depot", Vector2i(x, y))] = true
	var dnone: Dictionary = await bnone.decide(onone, CTX)
	t.check(first(dnone, func(c): return c.tool == "build" and c.building == "depot").is_empty(), "no depot without a spot")
	t.check(dnone.thinking.contains("no spot or builder for a supply depot"), "the failure is reported: " + dnone.thinking)
	t.check(int(bnone._crowd_retry.get("depot", -1)) == 6000 + BotV2.CROWD_RETRY, "and the scan rests for CROWD_RETRY ticks")
	# supply never waits for an expansion: the natural is not explored yet, so a worker walks to look at it and the
	# depot for supply goes up at home in the same decision
	var bex = BotV2.new(0, {"level": "normal"}, "hackers")
	var oex := obs_mid("hackers", 6000)
	oex.resources.pop = 34
	oex.available.expansions = []
	var dex: Dictionary = await bex.decide(oex, CTX)
	check_commands(t, oex, dex, "supply while expanding")
	t.check(dex.thinking.contains("expand: worker") and dex.thinking.contains("looks at the"), "a worker goes to look at the site: " + dex.thinking)
	var hdep := first(dex, func(c): return c.tool == "build" and c.building == "depot")
	t.check(not hdep.is_empty() and Vector2(int(hdep.x) + 1.5, int(hdep.y) + 1.5).distance_to(bex._home) <= BotV2.CROWD_R + 1.0,
		"and the supply depot goes up at home: " + dex.thinking)

	# --- defence --------------------------------------------------------------------------------------------------
	var odf := obs_mid("hackers", 6000)
	odf.visible_enemies = [{"id": 900, "type": "infantry", "x": 13.0, "y": 12.0, "hp": 105, "max_hp": 105, "owner": 1},
		{"id": 901, "type": "tank", "x": 14.0, "y": 12.0, "hp": 420, "max_hp": 420, "owner": 1}]
	var ddf: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(odf, CTX)
	check_commands(t, odf, ddf, "defend")
	t.check(ddf.thinking.contains("defend: 2 enemies near base"), "defends against units at the base: " + ddf.thinking)
	# hold_home: an attack worth more than the army, still more than HOLD_R from the hq, is met beside the hq
	# (a move there, not an attack-move out); once it is that close the army goes at it; easy never holds; and no
	# building is started within ENEMY_CLEAR of the enemy army
	var big_attack := func(x: float, y: float) -> Dictionary:
		var o := obs_mid("hackers", 6000)
		o.resources.pop = 34
		o.visible_enemies = []
		for i in 8:
			o.visible_enemies.append({"id": 970 + i, "type": "tank", "x": x + (i % 3), "y": y + i / 3, "hp": 420, "max_hp": 420, "owner": 1})
		return o
	for lvl in ["normal", "easy"]:
		var ofar: Dictionary = big_attack.call(21.0, 5.0)
		var bh = BotV2.new(0, {"level": lvl}, "hackers")
		var dfar: Dictionary = await bh.decide(ofar, CTX)
		check_commands(t, ofar, dfar, "hold %s" % lvl)
		var holds: bool = dfar.thinking.contains("outmatch the army") and dfar.thinking.contains("hold at the hq")
		t.eq(holds, lvl == "normal", "%s holds beside the hq against a bigger attack still far from it: %s" % [lvl, dfar.thinking])
		if lvl == "normal":
			var mv := first(dfar, func(c): return c.tool == "move" and c.units.size() >= 4 and c.units.all(func(id): return id >= 200))
			t.check(not mv.is_empty() and Vector2(mv.x, mv.y).distance_to(bh._home) <= 3.5, "the army moves next to the hq: %s" % [mv])
			for c in tools_of(dfar, "build"):
				var fpb: Vector2i = bh._fp(String(c.building))
				var cc := Vector2(int(c.x) + fpb.x / 2.0, int(c.y) + fpb.y / 2.0)
				t.check(ofar.visible_enemies.all(func(e): return cc.distance_to(Vector2(e.x, e.y)) >= BotV2.ENEMY_CLEAR),
					"no %s started next to the enemy army: %s" % [c.building, c])
			# only two of the eight still in sight (less than the army alone): the attack keeps its largest value in
			# this defence, so the army keeps holding instead of going out to the part it sees
			var opart: Dictionary = big_attack.call(21.0, 5.0)
			opart.tick = 6021
			opart.visible_enemies = opart.visible_enemies.slice(0, 2)
			var dpart: Dictionary = await bh.decide(opart, CTX)
			t.check(dpart.thinking.contains("defend: 2 enemies") and dpart.thinking.contains("hold at the hq"),
				"a part of the attack in sight does not pull the army out: " + dpart.thinking)
			var bfresh = BotV2.new(0, {"level": lvl}, "hackers")
			var dfresh: Dictionary = await bfresh.decide(big_attack.call(21.0, 5.0).merged({"visible_enemies": opart.visible_enemies}, true), CTX)
			t.check(not dfresh.thinking.contains("hold at the hq") and dfresh.thinking.contains("defend: 2 enemies near base"),
				"while two alone, met fresh, are fought: " + dfresh.thinking)
			# the same two as the vanguard of an army seen a moment ago (far from our buildings, so no defence then):
			# the army we know of counts, so the army holds
			var bvg = BotV2.new(0, {"level": lvl}, "hackers")
			var ovg0: Dictionary = big_attack.call(40.0, 40.0)
			ovg0.tick = 5979
			var dvg0: Dictionary = await bvg.decide(ovg0, CTX)
			t.check(not dvg0.thinking.contains("defend:"), "an army far from our buildings is no threat: " + dvg0.thinking)
			var dvg: Dictionary = await bvg.decide(big_attack.call(21.0, 5.0).merged({"visible_enemies": opart.visible_enemies}, true), CTX)
			t.check(dvg.thinking.contains("defend: 2 enemies") and dvg.thinking.contains("hold at the hq"),
				"a vanguard of a bigger army seen before is met at the hq: " + dvg.thinking)
	# counter_attack (hard): an attack that broke on our defence is answered at once, but not when what the enemy
	# still has (here: the eight tanks seen, now out of sight) is worth more than our army
	for big in [false, true]:
		var bca = BotV2.new(0, {"level": "hard", "tune": {"mast_squad": 0, "expand_at": -1, "scout_at": -1}}, "hackers")
		var oca1: Dictionary = big_attack.call(14.0, 8.0)
		oca1.visible_enemies = oca1.visible_enemies.slice(0, 8 if big else 2)
		var dca1: Dictionary = await bca.decide(oca1, CTX)
		t.check(dca1.thinking.contains("defend: %d enemies near base" % oca1.visible_enemies.size()), "the attack is fought: " + dca1.thinking)
		var oca2 := obs_mid("hackers", 6021)
		oca2.resources.pop = 34
		var dca2: Dictionary = await bca.decide(oca2, CTX)
		t.eq(dca2.thinking.contains("counter-attack:"), not big, "counter-attack after %s attack: %s" % ["a big" if big else "a small", dca2.thinking])
	# safe_expand (hard): with two bases, a third waits while the enemy army we know of is worth more than ours;
	# normal does not wait (it stops at two bases anyway, so here it is given a third)
	for se_case in [["hard", {}, false], ["hard", {}, true], ["normal", {"max_bases": 3}, true]]:
		var se_bot = BotV2.new(0, {"level": se_case[0], "tune": se_case[1].merged({"expand_sat": 0.1})}, "hackers")
		var se_obs: Dictionary = big_attack.call(50.0, 50.0)
		se_obs.own.buildings = se_obs.own.buildings + [bld(56, "depot", 27.5, 8.5, true, {"tile": [26, 7]})]
		if not se_case[2]:
			se_obs.visible_enemies = []
		se_bot._begin(se_obs, CTX)
		se_bot._update_intel()
		t.eq(se_bot._base_count(), 2, "safe_expand: two bases (hq and the natural)")
		var se_waits: bool = se_case[0] == "hard" and se_case[2]
		t.eq(se_bot._expansion_due(), not se_waits, "safe_expand: %s %s a third base with %s enemy army known" % [se_case[0],
			"waits for" if se_waits else "takes", "a bigger" if se_case[2] else "no"])
	var onear: Dictionary = big_attack.call(14.0, 8.0)
	var dnear: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(onear, CTX)
	t.check(not dnear.thinking.contains("hold at the hq") and dnear.thinking.contains("defend: 8 enemies near base"),
		"an attack at the hq is fought: " + dnear.thinking)

	# --- abilities ------------------------------------------------------------------------------------------------
	var oh := obs_mid("hackers", 6000)
	oh.visible_enemies = [{"id": 950, "type": "worker", "x": 22.0, "y": 22.0, "hp": 50, "max_hp": 50, "owner": 1}]
	var dh: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(oh, CTX)
	t.check(not first(dh, func(c): return c.tool == "use_ability" and c.ability == "hijack" and c.target == 950).is_empty(), "hijacks a worker in range")
	var oj := obs_mid("hackers", 6000)
	oj.tech = {"done": ["overclock"], "researching": [], "doctrine": "overclock"}
	for u in oj.own.units:
		if u.type == "tank":
			u["ability"] = "jam"
			u["ability_ready_in"] = 0
	oj.visible_enemies = [{"id": 960, "type": "turret", "kind": "building", "x": 26.0, "y": 24.0, "hp": 400, "max_hp": 400, "owner": 1}]
	oj.known_enemy_buildings = [{"id": 960, "type": "turret", "x": 26.0, "y": 24.0, "last_seen_tick": 6000}]
	var dj: Dictionary = await BotV2.new(0, {"level": "normal"}, "hackers").decide(oj, CTX)
	check_commands(t, oj, dj, "jam")
	t.check(not first(dj, func(c): return c.tool == "use_ability" and c.ability == "jam" and c.target == 960 and c.unit == 204).is_empty(),
		"overclock tank jams the turret: " + dj.thinking)
	var osw := obs_mid("suits", 6000)
	osw.own.hq["ability"] = "sweep"
	osw.own.hq["ability_ready_in"] = 0
	var dsw: Dictionary = await BotV2.new(0, {"level": "normal"}, "suits").decide(osw, CTX)
	check_commands(t, osw, dsw, "sweep")
	t.check(not first(dsw, func(c): return c.tool == "use_ability" and c.ability == "sweep" and c.unit == 1 and c.has("x")).is_empty(),
		"Suits sweep the enemy: " + dsw.thinking)
	osw.own.hq["ability_ready_in"] = 300
	var dsw2: Dictionary = await BotV2.new(0, {"level": "normal"}, "suits").decide(osw, CTX)
	t.eq(tools_of(dsw2, "use_ability").filter(func(c): return c.ability == "sweep").size(), 0, "no sweep while it cools down")
	var osn := obs_mid("hackers", 6000)
	osn.own.units[0]["state"] = "idle"
	osn.own.units[0]["orders"] = "idle"
	osn.own.units[0]["x"] = 19.0
	osn.own.units[0]["y"] = 24.0
	var dsn: Dictionary = await BotV2.new(0, {"level": "hard", "tune": {"expand_at": -1, "turrets": 0, "lab_at": -1}}, "hackers").decide(osn, CTX)
	t.check(not first(dsn, func(c): return c.tool == "build" and c.building == "sensor").is_empty(), "Hackers place a sensor: " + dsn.thinking)

	# --- siege push against a turret ------------------------------------------------------------------------------
	var osg := obs_mid("hackers", 9000)
	osg.visible_enemies = [{"id": 970, "type": "turret", "kind": "building", "x": 30.0, "y": 30.0, "hp": 400, "max_hp": 400, "owner": 1}]
	osg.known_enemy_buildings = [{"id": 970, "type": "turret", "x": 30.0, "y": 30.0, "last_seen_tick": 9000},
		{"id": 2, "type": "hq", "x": 62.0, "y": 62.0, "last_seen_tick": 3000}]
	var bsg = BotV2.new(0, {"level": "normal"}, "hackers")
	await bsg.decide(obs_mid("hackers", 8990), CTX)
	bsg._attack_active = true
	bsg._regroup_until = -1
	bsg._last_attack_order = -100000
	var dsg: Dictionary = await bsg.decide(osg, CTX)
	check_commands(t, osg, dsg, "siege")
	t.check(not first(dsg, func(c): return c.tool == "attack" and c.target == 970 and c.units == [207]).is_empty(),
		"siege shells the turret: " + dsg.thinking)
	t.check(dsg.thinking.contains("siege: 1 siege shell turret 970"), "says why")

	# --- focus fire ------------------------------------------------------------------------------------------------
	var off := obs_mid("hackers", 9000)
	off.visible_enemies = [
		{"id": 980, "type": "infantry", "x": 25.0, "y": 22.0, "hp": 50, "max_hp": 50, "owner": 1},
		{"id": 981, "type": "infantry", "x": 26.0, "y": 21.0, "hp": 12, "max_hp": 50, "owner": 1},
		{"id": 982, "type": "tank", "x": 26.0, "y": 23.0, "hp": 200, "max_hp": 200, "owner": 1},
		{"id": 983, "type": "antiarmor", "x": 25.5, "y": 24.0, "hp": 30, "max_hp": 70, "owner": 1}]
	for fl in [true, false]:
		var bff = BotV2.new(0, {"level": "normal", "tune": {"focus_fire": fl, "mast_squad": 0, "scout_at": -1, "expand_at": -1}}, "hackers")
		await bff.decide(obs_mid("hackers", 8990), CTX)
		bff._attack_active = true
		bff._regroup_until = -1
		bff._last_attack_order = -100000
		var dff: Dictionary = await bff.decide(off, CTX)
		check_commands(t, off, dff, "focus fire %s" % str(fl))
		var att: Array = tools_of(dff, "attack").filter(func(c): return [980, 981, 982, 983].has(int(c.target)))
		if fl:
			var by_t := {}
			var shooters: Array = []
			for c in att:
				by_t[int(c.target)] = c.units.size()
				shooters.append_array(c.units)
			t.eq(by_t, {981: 1, 983: 2, 980: 4}, "focus fire: the three weakest, shooters in proportion to hp: " + dff.thinking)
			shooters.sort()
			t.eq(shooters, [200, 201, 202, 203, 204, 205, 206], "focus fire: every shooter once, the siege left alone")
			t.check(dff.thinking.contains("focus fire: 1 units on infantry 981 (hp 12)"), "focus fire says why")
		else:
			t.eq(att.size(), 0, "no focus fire unless the knob is on: " + dff.thinking)

	# --- grouped own units (more than 30) -------------------------------------------------------------------------
	var og := obs_mid("suits", 8000)
	og.own.units = [{"type": "worker", "count": 20, "ids": range(100, 120), "center": [7.0, 7.0], "hp_pct": 100, "states": {"gathering": 20}},
		{"type": "infantry", "count": 14, "ids": range(200, 214), "center": [20.0, 20.0], "hp_pct": 100, "states": {"idle": 14}}]
	var dg: Dictionary = await BotV2.new(0, {"level": "hard"}, "suits").decide(og, CTX)
	check_commands(t, og, dg, "grouped")

	# --- teacher mode ---------------------------------------------------------------------------------------------
	var bt = BotV2.new(0, {"level": "hard", "record_prompt": true}, "hackers")
	var dtch: Dictionary = await bt.decide(obs_mid("hackers"), CTX)
	t.eq(bool(dtch.prompt_meta.get("teacher", false)), true, "teacher prompt recorded")
	t.eq(String(dtch.prompt_meta.system_prompt), Prompt.system_prompt_rules(true, false, 12, true, "v2"), "teacher system prompt is the v2 rules prompt")
	t.check(String(dtch.raw.get("plan", "")) != "", "teacher PLAN line: " + String(dtch.raw.get("plan", "")))
	t.check(not String(dtch.raw.plan).contains("wave size"), "PLAN line has no private knobs")
	t.eq(BotV2.plan_text(["expand: depot at (26,7) natural with worker 101"], []), "Expand with a depot at (26,7).", "PLAN: expand")
	t.eq(BotV2.plan_text(["defend: 8 enemies (their army 1680) outmatch the army (900) -> hold at the hq (13,11)"], []),
		"8 enemy units outmatch my army, so it waits beside the hq at (13,11) where the hq fights too.", "PLAN: hold at the hq")
	t.eq(BotV2.plan_text(["siege: 2 siege shell turret 9 at (30,31), 6 units hold at (25,26)"], []),
		"Siege shells the turret at (30,31) from range while 6 units hold at (25,26).", "PLAN: siege")
	t.eq(BotV2.plan_text(["wave 2: attacking with 14 units (enemy est 9)", "doctrine overclock at lab 48"], []),
		"Attack now with 14 units (about 9 enemy units seen). Research the overclock doctrine.", "PLAN: v1 pattern + doctrine")
	t.eq(BotV2.plan_text(["mast: 2 units -> mast 58 at (21,58)", "harass: 1 units -> (67,57)", "focus enemy HQ 2"], []),
		"Focus fire on the enemy hq, then send 2 units to take the mast at (21,58), then send 1 unit to raid the enemy workers at (67,57).",
		"PLAN: the main army's order comes before squads, up to three parts, '1 unit'")
	t.eq(BotV2.plan_text(["army 0/14 gathering at staging (pop 12/30)"], []),
		"Nothing needs new orders right now, so I wait for production.", "PLAN: gathering an empty army says nothing")
	t.eq(BotV2.plan_text(["army 9/14 gathering at staging (pop 30/40)"], []),
		"Gather the army at the staging point (9 units, population 30 of 40).", "PLAN: gathering")
	# every reason that comes with an order says something (pilot audit 2026-12-11: these three were silent)
	t.eq(BotV2.plan_text(["focus fire: 3 units on infantry 100 (hp 50)", "focus fire: 2 units on tank 115 (hp 216)",
			"mast: 2 units -> mast 58 at (21,58)"], []),
		"Focus fire on nearby enemy units, then send 2 units to take the mast at (21,58).", "PLAN: focus fire, once, before squads")
	t.eq(BotV2.plan_text(["escort: 2 units guard the expansion at (53,69)"], []),
		"Send 2 units to guard the expansion at (53,69).", "PLAN: escort")
	t.eq(BotV2.plan_text(["site 297 (depot) lost its builder 61 -> worker 7 resumes it"], []),
		"Send a worker to finish the depot.", "PLAN: resume a site")
	t.eq(BotV2.plan_text(["site 191 (depot) lost its builder 184 -> written off"], []),
		"Nothing needs new orders right now, so I wait for production.", "PLAN: a written-off site gives no order")
	t.eq(BotV2.plan_text(["counter-attack: their attack (900) broke, we kept 700 of 800"], []),
		"Their attack broke on my defence, so the army hits back now.", "PLAN: counter-attack")
	return true

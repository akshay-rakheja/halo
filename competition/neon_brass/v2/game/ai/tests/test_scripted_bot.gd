extends RefCounted

const Bot = preload("res://ai/scripted_bot.gd")
const Tools = preload("res://ai/tools.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")
const FakeWorld = preload("res://ai/dev/fake_world.gd")
const Driver = preload("res://ai/dev/match_driver.gd")

const CTX := {"tick": 0, "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fixed"}


## Every id a command references must be visible in the observation (fog respected).
static func known_ids(obs: Dictionary) -> Dictionary:
	var ids := {}
	var own: Dictionary = obs.own
	if own.hq != null:
		ids[int(own.hq.id)] = "own"
	for b in own.buildings:
		ids[int(b.id)] = "own"
	for u in own.units:
		ids[int(u.id)] = "own"
	for e in obs.visible_enemies:
		ids[int(e.id)] = "enemy"
	for r in obs.visible_resources:
		ids[int(r.id)] = "res"
	return ids


static func check_commands(t, obs: Dictionary, d: Dictionary, label: String) -> void:
	var ids := known_ids(obs)
	t.check(d.commands.size() <= Tools.MAX_COMMANDS + 1, label + ": <= 12 commands + wait")
	t.check(not d.commands.is_empty() and d.commands.back().tool == "wait", label + ": ends with wait")
	for c in d.commands:
		var v := Tools.validate(c)
		t.check(v.ok and v.cmd == c, label + ": command is valid+normalised §5: " + str(c))
		for k in ["units"]:
			if c.has(k):
				for id in c[k]:
					t.check(ids.get(int(id), "") == "own", label + ": unit %d is own" % id)
		for k in ["unit", "building"]:
			if c.has(k) and typeof(c[k]) == TYPE_INT:
				t.check(ids.get(int(c[k]), "") == "own", label + ": %s %d is own" % [k, c[k]])
		if c.has("target"):
			t.check(ids.get(int(c.target), "") == "enemy", label + ": target visible enemy")
		if c.has("node"):
			t.check(ids.get(int(c.node), "") == "res", label + ": node visible")
	t.check(d.thinking != "", label + ": has thinking text")
	t.eq(d.latency_ms, 0, label + ": scripted latency 0")


static func tools_of(d: Dictionary, tool_name: String) -> Array:
	return d.commands.filter(func(c): return c.tool == tool_name)


func run(t) -> bool:
	# --- early game fixture ----------------------------------------------------
	var obs: Dictionary = Fixtures.load_fixture("early_game")
	for lvl in ["easy", "normal", "hard"]:
		var bot = Bot.new(0, {"type": "scripted", "level": lvl}, "hackers")
		var d: Dictionary = await bot.decide(obs, CTX)
		check_commands(t, obs, d, "early/" + lvl)
		var gathered := []
		for c in tools_of(d, "gather"):
			gathered.append_array(c.units)
		gathered.sort()
		t.eq(gathered, [10, 11, 12, 13], "early/%s: all idle workers gather" % lvl)
		t.eq(tools_of(d, "train").size(), 1, "early/%s: trains a worker" % lvl)
		t.eq(tools_of(d, "set_rally").size(), 1, "early/%s: hq rally to brass" % lvl)
		var d2: Dictionary = await Bot.new(0, {"level": lvl}, "hackers").decide(obs, CTX)
		t.eq(JSON.stringify(d2.commands), JSON.stringify(d.commands), "early/%s: deterministic" % lvl)
	t.eq(Bot.new(0, {"level": "easy"}).P.every, 40, "easy decides every 40 ticks")
	t.eq(Bot.new(0, {"level": "bogus"}).level, "normal", "unknown level -> normal")

	# --- mid game: barracks done, 8 infantry, idle worker -----------------------
	obs = Fixtures.load_fixture("mid_game")
	var nb = Bot.new(0, {"level": "normal"}, "hackers")
	var d3: Dictionary = await nb.decide(obs, CTX)
	check_commands(t, obs, d3, "mid/normal")
	t.check(tools_of(d3, "train").any(func(c): return c.building == 9 and c.unit == "infantry"), "mid/normal: barracks trains infantry")
	t.check(tools_of(d3, "gather").any(func(c): return c.units.has(22)), "mid/normal: idle worker 22 back to work")
	t.check(tools_of(d3, "attack_move").all(func(c): return c.x < 30), "mid/normal: only defends (enemy 88 near barracks), no push before 4:00")
	var hb = Bot.new(0, {"level": "hard"}, "hackers")
	var d4: Dictionary = await hb.decide(obs, CTX)
	check_commands(t, obs, d4, "mid/hard")
	t.check(tools_of(d4, "build").any(func(c): return c.building == "factory"), "mid/hard: builds factory")
	# sim-suggested placements (obs.available.build_spots) win over our own search
	var spotted: Dictionary = obs.duplicate(true)
	if typeof(spotted.get("available")) != TYPE_DICTIONARY:
		spotted["available"] = {}
	spotted.available["build_spots"] = {"3x3": [[27, 5]]}
	var d_spot: Dictionary = await Bot.new(0, {"level": "hard"}, "hackers").decide(spotted, CTX)
	var fb: Array = tools_of(d_spot, "build")
	t.check(fb.size() == 1 and fb[0].x == 27 and fb[0].y == 5, "mid/hard: uses obs.available.build_spots")
	var late: Dictionary = obs.duplicate(true)
	late.tick = 5000
	late.visible_enemies = []
	var lb = Bot.new(0, {"level": "normal"}, "hackers")
	await lb.decide(late, CTX)  # wave starts: regroup phase
	late.tick = 5500            # regroup timed out -> push
	var d5: Dictionary = await lb.decide(late, CTX)
	var am := tools_of(d5, "attack_move")
	t.check(not am.is_empty() and am[0].units.size() == 8, "late/normal: wave of 8 attacks")
	var army_c := Vector2(16.75, 14.0)
	t.check(not am.is_empty() and Vector2(am[0].x, am[0].y).distance_to(Vector2(55, 55)) < army_c.distance_to(Vector2(55, 55)) - 5.0,
		"late/normal: advances toward last-known enemy hq")

	# --- under attack: defend + hijack ------------------------------------------
	obs = Fixtures.load_fixture("under_attack")
	var d6: Dictionary = await Bot.new(0, {"level": "normal"}, "hackers").decide(obs, CTX)
	check_commands(t, obs, d6, "defend/normal")
	var dm := tools_of(d6, "attack_move")
	t.check(not dm.is_empty() and Vector2(dm[0].x, dm[0].y).distance_to(Vector2(12, 12)) < 1.0, "defend: army to nearest threat")
	t.check(tools_of(d6, "use_ability").any(func(c): return c.ability == "hijack" and c.target == 91), "defend: hackers hijack enemy worker")
	var d7: Dictionary = await Bot.new(0, {"level": "normal"}, "suits").decide(obs, CTX)
	t.check(tools_of(d7, "use_ability").is_empty(), "suits never hijack")
	var no_army: Dictionary = obs.duplicate(true)
	no_army.own.units = no_army.own.units.filter(func(u): return u.type == "worker")
	no_army.visible_enemies = no_army.visible_enemies.filter(func(e): return e.type != "tank")
	var d8: Dictionary = await Bot.new(0, {"level": "hard"}, "hackers").decide(no_army, CTX)
	var pulls: bool = tools_of(d8, "attack").any(func(c): return c.target == 90 or c.target == 92)
	if preload("res://ai/game_rules.gd").can_attack("worker", "hackers"):
		t.check(pulls, "hard: pulls workers vs bigger army")
	else:
		t.check(not pulls, "hard: never pulls workers that deal no damage (units.json dmg 0)")

	# --- grouped units (spec §9 > 30 units) -------------------------------------
	var grouped: Dictionary = Fixtures.load_fixture("mid_game")
	grouped.own.units = grouped.own.units.filter(func(u): return u.type == "worker")
	grouped.own.units.append({"type": "infantry", "count": 3, "ids": [70, 71, 72], "center": [15.0, 14.0]})
	grouped.tick = 6000
	var gb = Bot.new(0, {"level": "normal", "type": "scripted"}, "hackers")
	gb._wave_size = 3
	var d9: Dictionary = await gb.decide(grouped, CTX)
	t.check(tools_of(d9, "attack_move").any(func(c): return c.units == [70, 71, 72]), "grouped unit ids resolved")

	# --- teacher mode: student prompt + PLAN line ---------------------------------
	var tb = Bot.new(0, {"type": "scripted", "level": "hard", "record_prompt": true}, "hackers")
	var td: Dictionary = await tb.decide(Fixtures.load_fixture("mid_game"), CTX)
	t.check(bool(td.prompt_meta.get("teacher", false)), "teacher: prompt_meta.teacher")
	t.check(String(td.prompt_meta.get("user_prompt", "")).contains("STATE"), "teacher: student user prompt recorded")
	t.check(String(td.prompt_meta.get("system_prompt", "")).contains("PLAN"), "teacher: prompt asks for a PLAN line")
	var tplan := String(td.raw.get("plan", ""))
	t.check(tplan.length() > 10 and not tplan.contains("->"), "teacher: plan is prose: " + tplan)
	# Rules recordings: the next prompt's notes carry the PLAN line and the tools called, without wait().
	var rb = Bot.new(0, {"type": "scripted", "level": "hard", "record_prompt": {"rules": true, "advisor": false}}, "hackers")
	var rd: Dictionary = await rb.decide(Fixtures.load_fixture("mid_game"), CTX)
	t.eq(String(rd.prompt_meta.get("prompt_style", "")), "rules", "teacher rules: prompt_style")
	var obs2: Dictionary = Fixtures.load_fixture("mid_game")
	obs2.tick = int(obs2.get("tick", 0)) + 40
	var rd2: Dictionary = await rb.decide(obs2, CTX)
	var u2 := String(rd2.prompt_meta.get("user_prompt", ""))
	var p1 := String(rd.raw.get("plan", ""))
	# summarize() keeps the last 140 characters of the PLAN line, for LLM seats and recordings alike.
	t.check(u2.contains("Your recent notes: t") and p1.length() > 20 and u2.contains(p1.substr(p1.length() - 40, 30)),
		"teacher rules: notes carry the PLAN line")
	var note_line := u2.substr(u2.find("Your recent notes"), u2.find("STATE") - u2.find("Your recent notes"))
	t.check(not note_line.contains("wait"), "teacher rules: notes leave wait() out: " + note_line)
	var plain: Dictionary = await Bot.new(0, {"level": "hard"}, "hackers").decide(Fixtures.load_fixture("mid_game"), CTX)
	t.check(not plain.raw.has("plan"), "no plan without record_prompt")
	t.eq(Bot.plan_text(["defend: 4 enemies near base -> army to (10,12)", "eco: 3 idle workers -> gather"], []),
		"4 enemy units are at my base, so the whole army defends at (10,12). Send 3 idle workers to brass.", "plan: defend + eco")
	t.eq(Bot.plan_text(["wave 2: attacking with 14 units (enemy est 9)", "build factory at (20,8) with worker 5"],
		[{"tool": "train", "building": 3, "unit": "tank", "count": 2}]),
		"Attack now with 14 units (about 9 enemy units seen). Build a factory at (20,8), keep the barracks training army units.", "plan: wave + build + train")
	t.eq(Bot.plan_text(["wave 1: attacking with 22 units (enemy est 30) pop maxed 39/40"], []),
		"My population is maxed (39 of 40), so all 22 units attack now.", "plan: wave called by the population cap")
	t.eq(Bot.plan_text(["army 9/14 gathering at staging (pop 30/40)"], []),
		"Gather the army at the staging point (9 units, population 30 of 40).", "plan: gather states only what the student sees")
	t.check(not Bot.plan_text(["army 9/14 gathering at staging (pop 30/40)"], []).contains("14"), "plan: no private wave size")
	t.eq(Bot.plan_text([], []), "Nothing needs new orders right now, so I wait for production.", "plan: idle")

	# --- whole matches in the fake world ----------------------------------------
	var results := {}
	# Mirror matchups (same faction) so the fake world's faction balance doesn't decide.
	for pair in [["normal", "easy", "hackers"], ["hard", "normal", "hackers"], ["easy", "hard", "suits"], ["normal", "hard", "suits"]]:
		var w = FakeWorld.new([pair[2], pair[2]])
		var cs := [Bot.new(0, {"level": pair[0]}, pair[2]), Bot.new(1, {"level": pair[1]}, pair[2])]
		var built := {"barracks": -1, "factory": -1}
		var on_dec := func(p: int, o: Dictionary, _d: Dictionary) -> void:
			if p != 0:
				return
			for b in o.own.buildings:
				if b.done and built.get(b.type, 0) < 0:
					built[b.type] = o.tick
		var r: Dictionary = await Driver.run(w, cs, 24000, on_dec)
		results["%s_vs_%s" % [pair[0], pair[1]]] = r
		var total: int = r.commands[0] + r.commands[1]
		var rej: int = r.rejected[0] + r.rejected[1]
		print("    fake match %s vs %s (%s mirror): winner=%d ticks=%d cmds=%s rejected=%s errors=%s barracks@%d factory@%d" % [
			pair[0], pair[1], pair[2], r.winner, r.ticks, r.commands, r.rejected, r.errors, built.barracks, built.factory])
		t.check(rej * 10 <= total, "%s vs %s: <10%% of commands rejected (%d/%d)" % [pair[0], pair[1], rej, total])
		t.check(built.barracks > 0 and built.barracks < 6000, "%s: barracks done by 5:00" % pair[0])
		t.check(pair[0] == "easy" or r.ticks < 12000 or (built.factory > 0 and built.factory < 12000), "%s: factory done by 10:00" % pair[0])
	t.eq(results.normal_vs_easy.winner, 0, "normal beats easy")
	t.eq(results.hard_vs_normal.winner, 0, "hard beats normal")
	t.eq(results.easy_vs_hard.winner, 1, "hard beats easy (as p1)")
	t.eq(results.normal_vs_hard.winner, 1, "hard beats normal (as p1)")
	return true

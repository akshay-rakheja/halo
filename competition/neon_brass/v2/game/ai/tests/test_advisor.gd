extends RefCounted
## advisor.gd, the lite prompt, ctx.last_results text, and the scripted bot learning from last_results.

const Advisor = preload("res://ai/advisor.gd")
const Prompt = preload("res://ai/prompt.gd")
const Tools = preload("res://ai/tools.gd")
const Bot = preload("res://ai/scripted_bot.gd")
const Rules = preload("res://ai/game_rules.gd")

const BASE := {
	"tick": 600, "faction": "hackers",
	"map": {"name": "district_one", "w": 64, "h": 64, "your_start": [8, 8], "enemy_start": [56, 56]},
	"resources": {"brass": 400, "pop": 6, "pop_cap": 40},
	"own": {
		"hq": {"id": 1, "type": "hq", "x": 8.0, "y": 8.0, "hp": 2000, "max_hp": 2000, "done": true, "queue": []},
		"buildings": [],
		"units": [
			{"id": 3, "type": "worker", "x": 12.0, "y": 6.0, "state": "gathering"},
			{"id": 4, "type": "worker", "x": 12.0, "y": 7.0, "state": "gathering"},
			{"id": 5, "type": "worker", "x": 6.0, "y": 12.0, "state": "gathering"},
			{"id": 6, "type": "worker", "x": 7.0, "y": 12.0, "state": "gathering"},
			{"id": 7, "type": "worker", "x": 9.0, "y": 9.0, "state": "idle"},
			{"id": 8, "type": "worker", "x": 9.0, "y": 10.0, "state": "idle"},
		],
	},
	"visible_enemies": [],
	"visible_resources": [{"id": 11, "type": "brass_node", "x": 13.5, "y": 4.5, "amount": 1500},
		{"id": 13, "type": "brass_node", "x": 4.5, "y": 13.5, "amount": 1500}],
	"known_enemy_buildings": [],
	"available": {"train": {"1": ["worker"]}, "build": ["barracks"], "build_spots": {"3x3": [[13, 13], [15, 9]]}},
	"events": [],
}


static func _tools(calls: Array, name: String) -> Array:
	return calls.filter(func(c): return c.tool == name)


func run(t) -> bool:
	# --- opener: idle workers gather, barracks at the first suggested spot, worker training
	var a := Advisor.advise(BASE)
	var g := _tools(a.calls, "gather")
	t.check(g.size() == 1 and g[0].units == [7, 8], "advisor: idle workers gather")
	var b := _tools(a.calls, "build")
	t.check(b.size() == 1 and b[0].building == "barracks" and b[0].x == 13 and b[0].y == 13, "advisor: barracks at first build spot")
	t.check(b.size() == 1 and [3, 4, 5, 6, 7, 8].has(b[0].unit), "advisor: builder is our worker")
	t.check(not _tools(a.calls, "train").is_empty(), "advisor: trains a worker with leftover brass")
	for c in a.calls:
		t.check(Tools.validate(c, 64, 64).ok, "advisor call valid: " + JSON.stringify(c))

	# --- poor: saves for barracks instead of spending on workers
	var poor: Dictionary = BASE.duplicate(true)
	poor.resources.brass = Rules.cost("barracks", "hackers") - 10
	var ap := Advisor.advise(poor)
	t.check(_tools(ap.calls, "build").is_empty() and _tools(ap.calls, "train").is_empty(), "advisor: saves for barracks")

	# --- army: barracks trains, wave attacks enemy start, defense overrides
	var mid: Dictionary = BASE.duplicate(true)
	mid.tick = 4000
	mid.own.buildings = [{"id": 20, "type": "barracks", "x": 14.5, "y": 14.5, "done": true, "queue": []}]
	mid.available.train["20"] = ["infantry"]
	for i in 8:
		mid.own.units.append({"id": 100 + i, "type": "infantry", "x": 15.0, "y": 15.0, "state": "idle"})
	var am := Advisor.advise(mid)
	t.check(_tools(am.calls, "train").any(func(c): return c.building == 20 and c.unit == "infantry"), "advisor: barracks trains infantry")
	var atk := _tools(am.calls, "attack_move")
	t.check(atk.size() == 1 and atk[0].x == 56 and atk[0].y == 56 and atk[0].units.size() == 8, "advisor: wave of 8 attacks enemy start")
	mid.visible_enemies = [{"id": 90, "type": "infantry", "x": 16.0, "y": 12.0}]
	var ad := Advisor.advise(mid)
	var dm := _tools(ad.calls, "attack_move")
	t.check(dm.size() == 1 and dm[0].x == 16 and dm[0].y == 12, "advisor: defends instead of attacking")

	# --- lite prompt
	var up := Prompt.user_message_lite(BASE, {"tick": 600, "last_results": []}, [], a, true)
	t.check(up.contains("Can build: barracks") and up.contains("(13,13)") and up.contains("<tool_call>"), "lite prompt: spots + advisor calls in text protocol")
	t.check(up.length() < 2000, "lite prompt is short (%d chars)" % up.length())
	var sp := Prompt.system_prompt_lite("suits", true, false, 6)
	t.check(sp.contains("at most 6 tool calls") and sp.contains("CHEAT SHEET") and sp.contains(Prompt.THINK_TIME_RULE), "lite system prompt")

	var spp := Prompt.system_prompt_lite("hackers", true, false, 6, true, true)
	t.check(spp.contains(Prompt.PLAN_RULE) and spp.contains("USE 1,2"), "plan prompt: rule + example")
	t.check(Prompt.user_message_lite(BASE, {"tick": 600}, [], a, true, true).contains("PLAN: <1-2 sentences"), "plan reminder in user prompt")
	t.eq(Prompt.extract_plan("PLAN: Rush with 8 infantry.\nUSE 1,2"), "Rush with 8 infantry.", "extract_plan")
	t.eq(Prompt.extract_plan("**Plan:** defend the hq <tool_call>{}</tool_call>"), "defend the hq", "extract_plan markdown + inline call")
	t.eq(Prompt.extract_plan("USE 1"), "", "no plan")
	t.eq(Prompt.stream_prose("PLAN: x\nUSE 1\n<tool_call>{\"name\""), "PLAN: x\nUSE 1", "stream_prose cuts tool calls")

	# --- last_results text
	var lr := [
		{"cmd": {"tool": "build", "unit": 7, "building": "barracks", "x": 11, "y": 9}, "result": {"ok": false, "error": "bad_placement", "detail": "blocked"}},
		{"cmd": {"tool": "gather", "units": [7], "node": 11}, "result": {"ok": true}},
		{"cmd": {"tool": "wait", "ticks": 40}, "result": {"ok": true, "local": true}},
	]
	var rt := Prompt.results_text(lr)
	t.check(rt.contains("1 command(s) accepted") and rt.contains("bad_placement") and rt.contains("REJECTED"), "results text: " + rt)
	t.eq(Prompt.results_text([]), "", "no results -> no line")
	var full := Prompt.user_message(BASE, {"tick": 600, "last_results": lr}, [])
	t.check(full.contains("bad_placement"), "full prompt includes last results")

	# --- USE parsing
	const L = preload("res://ai/llm_controller.gd")
	t.eq(L.parse_use("Economy first.\nUSE 1,2", 3), [1, 2], "USE 1,2")
	t.eq(L.parse_use("Go. USE [1] [3] and 9", 3), [1, 3], "USE with brackets, out-of-range dropped")
	t.eq(L.parse_use("use: all", 2), [1, 2], "use all at line start")
	t.eq(L.parse_use("I will use 2 barracks later.", 3), [], "lowercase use mid-sentence ignored")
	t.eq(L.parse_use("nothing", 3), [], "no USE")

	# --- scripted bot learns from last_results
	var bot = Bot.new(0, {"level": "normal"}, "hackers")
	await bot.decide(BASE, {"tick": 600})
	var c_bar: int = bot._cost("barracks")
	await bot.decide(BASE, {"tick": 620, "last_results": [
		{"cmd": {"tool": "build", "unit": 7, "building": "barracks", "x": 13, "y": 13}, "result": {"ok": false, "error": "cant_afford", "detail": "barracks costs %d, have 10" % (c_bar + 77)}},
		{"cmd": {"tool": "train", "building": 1, "unit": "worker", "count": 2}, "result": {"ok": false, "error": "cant_afford", "detail": "2 x worker costs 500, have 10"}}]})
	t.eq(bot._cost("barracks"), c_bar + 77, "bot: cant_afford detail raises barracks cost")
	t.eq(bot._cost("worker"), 250, "bot: per-unit cost from count")
	var before := int(bot._attempt_idx.get("barracks", 0))
	await bot.decide(BASE, {"tick": 640, "last_results": [
		{"cmd": {"tool": "build", "unit": 7, "building": "barracks", "x": 13, "y": 13}, "result": {"ok": false, "error": "bad_placement"}}]})
	t.eq(int(bot._attempt_idx.get("barracks", 0)), before + 1, "bot: bad_placement -> next spot")
	return true

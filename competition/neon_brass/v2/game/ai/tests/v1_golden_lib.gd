extends RefCounted
## Ruleset v1 lock for the AI lane: every v1 prompt, tool schema, validation result and scripted-bot decision on the
## fixture observations, as one {key: text} dict. tests/golden/v1_golden.json holds the output recorded before the v2
## work; test_v1_golden.gd fails on any byte that differs. Re-record only for an intended v1 change:
##   godot --headless --path game -s res://ai/dev/v1_golden_record.gd
## The recorder also captures a few real-sim v1 observations (stored in the golden file as inputs), so the prompts are
## checked on real observations and not only on the hand-written fixtures.

const Prompt = preload("res://ai/prompt.gd")
const Tools = preload("res://ai/tools.gd")
const Rules = preload("res://ai/game_rules.gd")
const Advisor = preload("res://ai/advisor.gd")
const Repair = preload("res://ai/repair.gd")
const Bot = preload("res://ai/scripted_bot.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")

const PATH := "res://ai/tests/golden/v1_golden.json"

## Sample raw tool calls covering every v1 tool, aliases, and v2-only names (which v1 must keep rejecting).
const RAW_CALLS := [
	{"tool": "move", "units": [21.0, "22", 21], "x": "10.5", "y": 70},
	{"name": "gather", "arguments": "{\"unit_ids\": 5, \"node_id\": 55}"},
	{"function": {"name": "Attack-Move", "arguments": {"units": [1, 2], "x": 3, "y": 4}}},
	{"name": "train", "building": 9, "type": "tank"},
	{"tool": "train", "building": 9, "unit": "drone"},
	{"tool": "train", "building": 9, "unit": "antiarmor", "count": 2},
	{"tool": "build", "worker": 4, "type": "factory", "x": 12.7, "y": 3},
	{"tool": "build", "unit": 4, "building": "depot", "x": 12, "y": 3},
	{"tool": "build", "unit": 4, "building": "turret", "x": 12, "y": 3},
	{"tool": "research", "building": 7, "tech": "weapons"},
	{"tool": "upgrade", "building": 7, "tech": "weapons"},
	{"tool": "use_ability", "unit": 7, "ability": "hijack", "target": 91},
	{"tool": "use_ability", "unit": 1, "ability": "sweep", "x": 30, "y": 30},
	{"tool": "use_ability", "unit": 7, "ability": "jam"},
	{"tool": "use_ability", "unit": 1, "ability": "hijack", "x": 3},
	{"tool": "cancel", "building": 3, "index": 0},
	{"tool": "set_rally", "building": 3, "x": 5, "y": 5, "node": 55},
	{"tool": "group", "op": "set", "slot": 1},
	{"tool": "wait", "ticks": 1000},
	{"tool": "note", "text": "plan"},
	{"tool": "stop", "units": "1,2,3"},
	{"tool": "attack", "units": [1], "target": "enemy hq"},
	{"tool": "nuke"},
]


static func _j(v: Variant) -> String:
	return JSON.stringify(v, "", false)


## All outputs for the given input observations ({name: obs}).
static func build(observations: Dictionary) -> Dictionary:
	var out := {}
	out["tools_json"] = Tools.tools_json()
	out["tool_list_text"] = Tools.tool_list_text()
	out["anthropic_tools"] = _j(Tools.anthropic_tools())
	for f in ["hackers", "suits", "other"]:
		out["rules_text/" + f] = Rules.rules_text(f)
	out["rules_reference"] = "\n".join(Rules.rules_reference())
	for f in ["hackers", "suits"]:
		for nt in [true, false]:
			for tp in [false, true]:
				out["system/full/%s/%s/%s" % [f, nt, tp]] = Prompt.system_prompt(f, nt, tp)
				for pick in [false, true]:
					for plan in [false, true]:
						out["system/lite/%s/%s/%s/%s/%s" % [f, nt, tp, pick, plan]] = Prompt.system_prompt_lite(f, nt, tp, 6, pick, plan)
	for nt in [true, false]:
		for tp in [false, true]:
			for plan in [false, true]:
				for mc in [6, 12]:
					out["system/rules/%s/%s/%s/%d" % [nt, tp, plan, mc]] = Prompt.system_prompt_rules(nt, tp, mc, plan)
	var Ctl = load("res://ai/llm_controller.gd")
	var notes := ["t100: did: train | PLAN: grow", "t200: did: gather,build"]
	var results := [{"cmd": {"tool": "build", "unit": 4, "building": "barracks", "x": 1, "y": 1},
		"result": {"ok": false, "error": "bad_placement", "detail": "blocked"}},
		{"cmd": {"tool": "train", "building": 1, "unit": "worker", "count": 1}, "result": {"ok": true}}]
	var names := observations.keys()
	names.sort()
	for name in names:
		var obs: Dictionary = observations[name]
		var ctx := {"tick": int(obs.get("tick", 0)), "last_cost": {"ms": 1500, "ticks": 30}, "max_ticks": 36000,
			"last_results": results}
		out["user/full/" + name] = Prompt.user_message(obs, ctx, notes)
		out["compact/" + name] = _j(Prompt.compact_obs(obs))
		out["state/%s/false" % name] = Prompt.state_text(obs, false)
		out["state/%s/true" % name] = Prompt.state_text(obs, true)
		var adv: Dictionary = Advisor.advise(obs)
		out["advise/" + name] = _j(adv)
		for f in ["hackers", "suits"]:
			for plan in [false, true]:
				out["user/rules/%s/%s/%s" % [name, f, plan]] = Prompt.user_message_rules(obs, ctx, notes, f, plan)
		for opts in [{}, {"rules": true, "max_commands": 12}, {"native_tools": false, "advisor_pick": false, "plan": false},
				{"advisor": false}, {"hybrid_prompt": true, "max_commands": 12}]:
			var lm: Dictionary = Ctl.lite_messages(obs, ctx, String(obs.get("faction", "hackers")), notes, opts)
			out["lite_messages/%s/%s" % [name, _j(opts)]] = _j(lm)
		for i in RAW_CALLS.size():
			var rp := Repair.repair(RAW_CALLS[i], obs)
			out["repair/%s/%d" % [name, i]] = _j(rp)
	for i in RAW_CALLS.size():
		out["validate/%d" % i] = _j(Tools.validate(RAW_CALLS[i], 64, 64))
		out["validate72/%d" % i] = _j(Tools.validate(RAW_CALLS[i], 72, 72))
	out["validate_batch"] = _j(Tools.validate_batch(RAW_CALLS))
	out["validate_batch6"] = _j(Tools.validate_batch(RAW_CALLS, 64, 64, 6))
	# Scripted bot: one decision per fixture, level and faction (plus a tuned variant and teacher mode).
	for name in names:
		var obs: Dictionary = observations[name]
		for lvl in ["easy", "normal", "hard"]:
			for f in ["hackers", "suits"]:
				var b = Bot.new(0, {"type": "scripted", "level": lvl}, f)
				var d: Dictionary = b.decide(obs, {"tick": int(obs.get("tick", 0)), "last_results": results})
				out["bot/%s/%s/%s" % [name, lvl, f]] = _j({"commands": d.commands, "thinking": d.thinking, "raw": d.raw})
		var tuned = Bot.new(1, {"type": "scripted", "level": "normal", "tune": {"harass": 3, "target": "economy",
			"tank_ratio": 0.4, "all_in": true, "stage_fwd": 10.0}, "record_prompt": {"rules": true, "advisor": false}}, "hackers")
		var dt: Dictionary = tuned.decide(obs, {"tick": int(obs.get("tick", 0))})
		out["bot/%s/tuned" % name] = _j({"commands": dt.commands, "thinking": dt.thinking, "raw": dt.raw,
			"prompt_meta": dt.prompt_meta})
	return out


static func fixture_observations() -> Dictionary:
	var o := {}
	for n in ["early_game", "mid_game", "under_attack"]:
		o["fx_" + n] = Fixtures.load_fixture(n)
	# More than 30 own units arrive grouped by type (spec §9).
	var g: Dictionary = Fixtures.load_fixture("mid_game")
	g.own["units"] = [
		{"type": "worker", "count": 16, "ids": range(100, 116), "center": [11.1, 7.2], "hp_pct": 100,
			"states": {"gathering": 12, "idle": 3, "building": 1}},
		{"type": "infantry", "count": 15, "ids": range(200, 215), "center": [9.8, 16.0], "hp_pct": 100, "states": {"idle": 15}}]
	o["fx_grouped"] = g
	return o

extends RefCounted
## Ruleset v2 prompts (docs/spec-v2.md): rules-only system prompt generated from game/data/v2, the v2 state text, and
## the LLM controller's ruleset plumbing. v1 prompts are locked separately (test_v1_golden).

const Prompt = preload("res://ai/prompt.gd")
const Rules = preload("res://ai/game_rules.gd")
const Tools = preload("res://ai/tools.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")

const TOKEN_BUDGET := 2500        # docs/depth.md P5, measured as chars/4
const STATE_BUDGET := 1500        # typical mid-game rules user message


func run(t) -> bool:
	# --- ruleset plumbing in game_rules ---------------------------------------------------------------------------
	t.eq(Rules.ruleset_of({}), "v1", "no ruleset key -> v1")
	t.eq(Rules.ruleset_of({"ruleset": "v2"}), "v2", "obs.ruleset v2")
	t.eq(Rules.ruleset_of({"ruleset": "v9"}), "v1", "unknown ruleset -> v1")
	t.eq(Rules.ruleset_of({}, "v2"), "v2", "fallback used without the key")
	t.eq(Rules.cost("infantry", "hackers"), 44, "v1 Cutout cost from data/units.json")
	t.eq(Rules.cost("turret", "suits", "v2"), 125, "v2 Sentry Post cost from data/v2/buildings.json")
	t.eq(Rules.cost("drone", "suits", "v2"), 55, "v2 drone cost")
	t.eq(Rules.footprint("turret", "hackers", "v2"), Vector2i(2, 2), "v2 turret footprint 2x2")
	t.eq(Rules.footprint("hq", "hackers", "v2"), Vector2i(4, 4), "v2 hq footprint 4x4")
	t.eq(Rules.footprint("sensor", "hackers", "v2"), Vector2i(1, 1), "v2 sensor footprint 1x1")
	t.check(Rules.has_type("sensor", "hackers", "v2") and not Rules.has_type("sensor", "suits", "v2"), "sensor is Hackers only")
	t.check(Rules.has_type("drone", "suits", "v2") and not Rules.has_type("drone", "hackers", "v2"), "drone is Suits only")
	t.eq(Rules.pop("siege", "hackers", "v2"), 3, "v2 siege pop")
	t.eq(int(Rules.tech("fortress").get("cost", 0)), 150, "tech.json read")
	t.eq(Array(Rules.entry("lab", "suits", "v2").get("trains", [])), ["drone"], "faction entry overrides lab trains")
	t.eq(Array(Rules.entry("lab", "hackers", "v2").get("trains", [])), [], "Hackers lab trains nothing")
	t.check(Rules.rules_text("suits", "v2").contains("turret 125") and Rules.rules_text("suits", "v2").contains("at most 60"),
		"v2 rules_text: " + Rules.rules_text("suits", "v2"))

	# --- v2 rules-only system prompt ------------------------------------------------------------------------------
	var rs := Prompt.system_prompt_rules(true, false, 12, true, "v2")
	t.eq(rs, Prompt.system_prompt_rules(true, false, 12, true, "v2"), "v2 rules prompt is deterministic")
	t.check(rs != Prompt.system_prompt_rules(true, false, 12, true), "v2 prompt differs from v1")
	var tokens := rs.length() / 4
	t.check(tokens <= TOKEN_BUDGET, "v2 system prompt within %d tokens (%d)" % [TOKEN_BUDGET, tokens])
	for bad in ["ADVISOR", "CHEAT SHEET", "Aim for", "nonstop", "should", "recommend", "best ", "good vs", "strong against",
			"weak against", "counter", "build order", "Win with", "beats", "spotter"]:
		t.check(not rs.to_lower().contains(bad.to_lower()), "v2 rules prompt has no strategy text (%s)" % bad)
	# Every unit and building of both factions, by display name, from the data.
	for f in ["hackers", "suits"]:
		for id in Rules.V2_UNITS + Rules.V2_BUILDINGS:
			if Rules.has_type(id, f, "v2"):
				var nm := String(Rules.entry(id, f, "v2").get("name", ""))
				t.check(nm != "" and rs.contains("%s (%s)" % [id, nm]), "v2 prompt lists %s %s (%s)" % [f, id, nm])
	for want in ["drop-off", "+10 pop", "at most 60", "Only 1 worker at a time", "waiting", "within 8 tiles",
			"rifle 100/50/50", "cannon 100/100/150", "charge 40/200/150", "blast 100/50/250", "bolt 100/75/50", "(min 2.5)",
			"flying", "weapons (Hot-Loaded Rounds, 150 brass, 60 s): army units +15% damage", "one per player per game",
			"drone_wing: drones +25% hp, unlocks drones at the lab", "tanks gain jam", "sweep (Suits hq", "jam (Hackers tank, needs overclock)",
			"Mast victory", "4800 ticks (240 s)", "after 15 s it becomes theirs", "5 brass every 5 s", "1.5 tiles", "at most 4",
			"checked in this order", "minimum range", "expansion sites", "Hackers doctrines: swarm", "Suits doctrines: fortress"]:
		t.check(rs.contains(want), "v2 rules prompt states: " + want)
	t.check(rs.contains("hp 2200, armour 3, 4x4"), "Corporate Tower stats from v2 data")
	t.check(rs.contains("charge 28 every 2.5 s, range 6"), "Liquidator weapon from v2 data")
	t.check(not rs.contains("<tool_call>"), "native tools: no text protocol")
	var rs_text := Prompt.system_prompt_rules(false, false, 12, true, "v2")
	t.check(rs_text.contains("research(building:id, tech:weapons|armor|logistics|mobility|swarm|overclock|fortress|drone_wing)"),
		"text protocol lists the v2 research tool")
	t.check(rs_text.contains("build(unit:id, building:barracks|factory|depot|turret|lab|sensor"), "text protocol: v2 build enum")
	t.check(not Prompt.system_prompt_rules(false, false, 12, true).contains("research("), "v1 text protocol has no research tool")
	var full := Prompt.system_prompt("suits", true, false, "v2")
	t.check(full.contains("JSON observation") and not full.contains("Win with"), "v2 full prompt is rules-only with a JSON turn line")
	t.eq(Prompt.system_prompt("hackers", true, false, "v2"), full, "v2 full prompt is the same for both factions")

	# --- v2 state text --------------------------------------------------------------------------------------------
	var obs: Dictionary = Fixtures.load_fixture("v2_mid_game")
	var ctx := {"tick": 7200, "max_ticks": 72000}
	var um := Prompt.user_message_rules(obs, ctx, ["t7000: did: train"], "hackers", true)
	t.check(um.begins_with("You play the HACKERS. Tick limit 72000."), "v2 user message names the side")
	for want in ["Map district_two, 72x72 tiles.", "Brass 385. Pop 46/45 (max 60).",
			"Tech: doctrine overclock; done weapons; researching overclock at lab 61 (420 ticks left).",
			"lab 61 at (7,17) researching overclock", "depot 73 at (20,6) (under construction 40%, top-left 19,5, no builder)", "turret 70 at (27,18) hp 310/400",
			"Your bases (drop-offs): hq 1 at (10,10): 5 nodes, 3650 brass left, 5 mining, 4 waiting",
			"4 waiting at busy nodes: 110,111,112,113", "Your antiarmor: 4", "Your siege: 1", "jam ready: 134,135,136",
			"hijack ready: 122,123,124,125,126", "1 drone [ids 310]", "lab 210 at (57,54) doctrine drone_wing",
			"5 at (36,22) neutral, you capturing 40%", "contested", "Majority hold: you 0, enemy 0 of 3600 ticks needed; a majority is 3 masts.",
			"third (40,10) 4 nodes 6000 brass free", "natural (45,57) 4 nodes 5800 brass enemy",
			"at depot 58: 27 at (28,16)", "elsewhere: 33 at (41,8)", "2x2 (12,4) (5,12) (24,19)", "building 52: tank,siege",
			"Your workers: 22 [ids 100,"]:
		t.check(um.contains(want), "v2 state shows: " + want)
	t.check(not um.contains("ADVISOR"), "v2 user message has no advisor block")
	var built: Dictionary = obs.duplicate(true)
	for b in built.own.buildings:
		if int(b.id) == 73:
			b["builder"] = 104
	t.check(Prompt.state_text(built).contains("depot 73 at (20,6) (under construction 40%, top-left 19,5, builder 104)"), "an attended site names its builder")
	t.check(rs.contains("Build the same type at its x,y with another worker to resume it at no cost; one worker builds a site at a time."),
		"v2 rules prompt states how to resume a site")
	t.check(um.length() / 4 < STATE_BUDGET, "v2 mid-game user message under %d tokens (%d)" % [STATE_BUDGET, um.length() / 4])
	var seen_lab: Dictionary = obs.duplicate(true)
	seen_lab.visible_enemies.append({"id": 210, "type": "lab", "x": 57.5, "y": 54.5, "hp": 600, "max_hp": 600, "owner": 1,
		"kind": "building", "doctrine": "fortress"})
	t.check(Prompt.state_text(seen_lab).contains("(lab 210 doctrine fortress)"), "visible enemy lab shows its doctrine")
	var res: Dictionary = obs.duplicate(true)
	res.available["research"] = {"61": ["armor", "logistics"]}
	t.check(Prompt.state_text(res).contains("Can research: lab 61: armor,logistics."), "research availability")
	var sweep: Dictionary = obs.duplicate(true)
	sweep.faction = "suits"
	sweep.own.hq["ability"] = "sweep"
	sweep.own.hq["ability_ready_in"] = 120
	t.check(Prompt.state_text(sweep).contains("queue 1, sweep ready in 120 ticks."), "hq sweep readiness")
	# Counts that arrive as id lists still render as numbers.
	var lists: Dictionary = obs.duplicate(true)
	lists.bases[0]["miners"] = [100, 101]
	lists.bases[0]["waiting"] = [110]
	t.check(Prompt.state_text(lists).contains("2 mining, 1 waiting"), "base counts given as id lists")
	# A bare v2 observation (early game, missing optional fields) still renders.
	var bare := {"ruleset": "v2", "tick": 0, "faction": "suits", "map": {"name": "district_two", "w": 72, "h": 72},
		"resources": {"brass": 500, "pop": 4, "pop_cap": 15}, "own": {"hq": {"id": 1, "x": 10, "y": 10, "hp": 2200, "max_hp": 2200, "queue": []},
		"buildings": [], "units": [{"id": 5, "type": "worker", "x": 11, "y": 12, "state": "idle"}]}}
	var bt := Prompt.state_text(bare)
	t.check(bt.contains("Tech: doctrine none; done none.") and bt.contains("Pop 4/15 (max 60)") and bt.contains("Brass nodes none visible"),
		"bare v2 observation renders: " + bt.substr(0, 200))

	# --- LLM controller plumbing ------------------------------------------------------------------------------------
	var Ctl = load("res://ai/llm_controller.gd")
	for opts in [{}, {"rules": true}, {"advisor": true, "advisor_pick": true}]:
		var lm: Dictionary = Ctl.lite_messages(obs, ctx, "hackers", [], opts.merged({"max_commands": 12}))
		t.eq(lm.system, Prompt.system_prompt_rules(true, false, 12, true, "v2"), "v2 lite_messages -> rules prompt %s" % [opts])
		t.check(lm.advice.is_empty() and not String(lm.user).contains("ADVISOR"), "v2 lite_messages: no advisor %s" % [opts])
	var no_key: Dictionary = obs.duplicate(true)
	no_key.erase("ruleset")
	var lm2: Dictionary = Ctl.lite_messages(no_key, ctx, "hackers", [], {"ruleset": "v2", "max_commands": 12})
	t.eq(lm2.system, Prompt.system_prompt_rules(true, false, 12, true, "v2"), "opts.ruleset used when obs has no key")
	var ctl = Ctl.new(0, {"type": "llm", "prompt": "rules", "ruleset": "v2"}, "hackers", null)
	t.eq(ctl.ruleset_for({}), "v2", "controller config ruleset is the fallback")
	t.eq(ctl.ruleset_for({"ruleset": "v1"}), "v1", "obs.ruleset wins over config")
	t.eq(Ctl.new(0, {"type": "llm"}, "hackers", null).ruleset_for({}), "v1", "default v1")
	var calls := [{"name": "research", "arguments": {"building": "lab", "tech": "Armour"}},
		{"name": "use_ability", "arguments": {"unit": 122, "ability": "jam", "target": 215}},
		{"name": "build", "arguments": {"unit": 120, "building": "depot", "x": 41, "y": 11}}]
	var robs: Dictionary = obs.duplicate(true)
	robs.available["research"] = {"61": ["armor"]}
	var cr: Dictionary = Ctl.commands_from_reply("", "PLAN: tech up.", calls, robs, {}, true, 12)
	var cmds: Array = cr.batch.commands
	t.check(cmds.size() == 3 and cmds[0] == {"tool": "research", "building": 61, "tech": "armor"},
		"v2 reply: research repaired + validated: %s %s" % [cmds, cr.batch.rejected])
	t.check(cmds.size() == 3 and int(cmds[1].unit) in [134, 135, 136], "v2 reply: jam caster repaired to a tank: %s" % [cmds])
	t.check(cmds.size() == 3 and cmds[2].x == 40 and cmds[2].y == 10, "v2 reply: depot snapped to the free expansion site: %s" % [cmds])
	var cr1: Dictionary = Ctl.commands_from_reply("", "", calls, Fixtures.load_fixture("mid_game"), {}, true, 12)
	# v1 table: no research tool, no depot; use_ability keeps a free-form ability name (the sim answers no_ability).
	t.check(cr1.batch.rejected.size() == 2 and cr1.batch.commands.size() == 1 and cr1.batch.commands[0].tool == "use_ability",
		"same reply on a v1 observation is validated by the v1 table: %s" % [cr1.batch])
	return true

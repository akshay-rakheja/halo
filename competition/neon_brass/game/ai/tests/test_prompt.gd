extends RefCounted

const Prompt = preload("res://ai/prompt.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")


func run(t) -> bool:
	var sys := Prompt.system_prompt("suits", true)
	t.check(sys.contains(Prompt.THINK_TIME_RULE), "system prompt states think-time rule verbatim")
	t.check(sys.contains("CORPORATE SUITS"), "faction blurb")
	t.check(not sys.contains("<tool_call>"), "no text protocol when native tools")
	var sys2 := Prompt.system_prompt("hackers", false)
	t.check(sys2.contains("<tool_call>") and sys2.contains("attack_move("), "text protocol + tool list for non-native models")

	# Rules-only prompt: identical for every model and faction, rules and stats from game/data, no strategy.
	var rs := Prompt.system_prompt_rules(true, false, 12, true)
	t.eq(rs, Prompt.system_prompt_rules(true, false, 12, true), "rules prompt is deterministic")
	for bad in ["ADVISOR", "CHEAT SHEET", "Aim for", "nonstop", "8 or more", "Win with", "beats about"]:
		t.check(not rs.contains(bad), "rules prompt has no strategy text (%s)" % bad)
	for want in ["Cutout", "Enforcer", "Rattletrap", "Brassback", "Signal Den", "Corporate Tower", "hijack", "armour", "tick limit", "attack_move"]:
		t.check(rs.contains(want), "rules prompt states %s" % want)
	t.check(rs.contains("hp 50, armour 0, damage 6 every 0.8 s, range 5"), "Cutout stats come from units.json")
	var ro: Dictionary = Fixtures.load_fixture("mid_game")
	var ru := Prompt.user_message_rules(ro, {"tick": 3000, "max_ticks": 36000}, [], "suits", true)
	t.check(ru.begins_with("You play the CORPORATE SUITS. Tick limit 36000."), "rules user message names the side and limit")
	t.check(not ru.contains("ADVISOR"), "rules user message has no advisor block")
	t.check(ru.contains("Your workers: ") and ru.contains("[ids "), "rules state lists every worker id")
	var costed := {"tick": 3000, "max_ticks": 36000, "last_cost": {"ms": 3700, "ticks": 74}}
	t.check(not Prompt.user_message_rules(ro, costed, [], "suits", true).contains("Your last decision took"),
		"rules user message has no per-turn cost line (scripted recordings cannot show one)")
	t.check(Prompt.user_message_lite(ro, costed, [], {}, false).contains("Your last decision took "),
		"lite user message keeps the cost line")
	var wl := ""
	for ln in Prompt.state_text(ro).split("\n"):
		if ln.begins_with("Your workers"):
			wl = ln
	t.check(wl != "" and not wl.contains("[ids"), "lite state lists only idle worker ids (unchanged): %s" % wl)
	var Ctl = load("res://ai/llm_controller.gd")
	var lm: Dictionary = Ctl.lite_messages(ro, {"tick": 3000}, "hackers", [], {"rules": true, "max_commands": 12})
	t.check(lm.system == Prompt.system_prompt_rules(true, false, 12, true) and lm.advice.is_empty(), "lite_messages rules opt")
	var lm2: Dictionary = Ctl.lite_messages(ro, {"tick": 3000}, "suits", [], {"rules": true, "max_commands": 12})
	t.eq(lm.system, lm2.system, "same rules system prompt for both factions")

	var obs: Dictionary = Fixtures.load_fixture("mid_game")
	var notes := Prompt.Notes.new()
	for i in 5:
		notes.push(i * 100, "note %d" % i)
	t.eq(notes.get_all().size(), 3, "keeps last 3 notes")
	t.check(notes.get_all()[0].contains("note 2"), "oldest kept is #2")
	var msg := Prompt.user_message(obs, {"tick": 3000, "last_cost": {"ms": 690, "ticks": 14}}, notes.get_all())
	t.check(msg.contains("690 ms = 14 ticks"), "last decision cost stated")
	t.check(msg.contains("note 4"), "notes included")
	var j := msg.substr(msg.find("{"), msg.rfind("}") - msg.find("{") + 1)
	t.check(JSON.parse_string(j) != null, "observation JSON embedded intact")
	# Size budget: spec asks for < ~3k tokens typical.
	t.check(msg.length() / 4 < 3000, "user message under ~3k tokens (%d chars)" % msg.length())
	var s := Prompt.summarize("Long reasoning " .repeat(40), [{"tool": "train"}, {"tool": "gather"}])
	t.check(s.begins_with("did: train,gather") and s.length() <= 200, "summary format")
	# Spec §9: >30 own units arrive grouped ({type,count,ids,center,states}); the lite state and
	# the advisor must still see every unit (an error here used to blank the whole STATE block).
	var go: Dictionary = Fixtures.load_fixture("mid_game").duplicate(true)
	if go.is_empty() or not go.has("own"):
		go = {"tick": 3000, "resources": {"brass": 300, "pop": 31, "pop_cap": 40},
			"own": {"hq": {"id": 1, "type": "hq", "x": 8, "y": 8, "hp": 2000, "max_hp": 2000, "queue": []}, "buildings": []}}
	go.own["units"] = [
		{"type": "worker", "count": 16, "ids": range(100, 116), "center": [11.1, 7.2], "hp_pct": 100, "states": {"gathering": 12, "idle": 3, "building": 1}},
		{"type": "infantry", "count": 15, "ids": range(200, 215), "center": [9.8, 16.0], "hp_pct": 100, "states": {"idle": 15}}]
	var flat := Prompt.own_units(go)
	t.eq(flat.size(), 31, "grouped units expand to one row per id")
	t.eq(flat.filter(func(u): return u.state == "idle" and u.type == "worker").size(), 3, "group state counts kept")
	var st := Prompt.state_text(go)
	t.check(st.contains("Your workers: 16 (3 idle") and st.contains("Your infantry: 15"), "state text renders grouped units: " + st.substr(0, 160))
	var adv: Dictionary = preload("res://ai/advisor.gd").advise(go)
	t.check(not str(adv.get("why", [])).contains("/10 workers"), "advisor counts grouped workers (no 'train a worker' at 16)")
	return true

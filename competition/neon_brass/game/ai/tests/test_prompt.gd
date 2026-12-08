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

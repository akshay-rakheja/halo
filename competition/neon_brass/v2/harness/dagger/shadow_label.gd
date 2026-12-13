extends SceneTree
## Shadow-label a student's games with scripted teachers (DAgger labels, free and local).
##
##   godot --headless --path game --script res://../harness/dagger/shadow_label.gd -- \
##       --traces <dir with *.jsonl> --teachers <teachers.json> --out <labels.jsonl> [--seat 0]
##
## For every game in --traces, each teacher (a scripted level, or a league variant's tune) is built fresh for the
## student's seat and faction and then fed the student's observations in order, exactly as recorded. It keeps its own
## memory across the game (waves sent, last enemy hq seen, raid squad...), so it answers each position as if it had
## been playing this game; nothing it says is executed. One output line per (game, teacher, student turn): the
## student's commands and results, the teacher's commands, its PLAN line and its reasons.
## teachers.json: [{"name": "hard", "config": {"type": "scripted", "level": "hard"}}, {"name": "z006", "config": {...}}]

const Bot = preload("res://ai/scripted_bot.gd")
const RULES_PROMPT := {"rules": true, "native_tools": true, "plan": true, "max_commands": 12, "advisor": false}


func _arg(args: PackedStringArray, key: String, def: String = "") -> String:
	var i := args.find(key)
	return args[i + 1] if i >= 0 and i + 1 < args.size() else def


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var traces := _arg(args, "--traces")
	var out_path := _arg(args, "--out")
	var seat := int(_arg(args, "--seat", "0"))
	var teachers: Array = JSON.parse_string(FileAccess.get_file_as_string(_arg(args, "--teachers")))
	var out := FileAccess.open(out_path, FileAccess.WRITE)
	var files := Array(DirAccess.get_files_at(traces)).filter(func(f): return f.ends_with(".jsonl"))
	files.sort()
	var n_games := 0
	var n_lines := 0
	for f in files:
		var start: Dictionary = {}
		var turns: Array = []
		var fa := FileAccess.open(traces.path_join(f), FileAccess.READ)
		while not fa.eof_reached():
			var line := fa.get_line()
			if line.is_empty():
				continue
			var d: Variant = JSON.parse_string(line)
			if typeof(d) != TYPE_DICTIONARY:
				continue
			if d.get("type") == "match_start":
				start = d
			elif d.get("type") == "decision" and int(d.get("player", -1)) == seat and typeof(d.get("obs")) == TYPE_DICTIONARY:
				turns.append(d)
		if start.is_empty() or turns.is_empty():
			continue
		var faction := String(start.get("factions", ["hackers", "suits"])[seat])
		var max_ticks := int(start.get("config", {}).get("max_ticks", 36000))
		n_games += 1
		for t in teachers:
			var cfg: Dictionary = t.config.duplicate(true)
			cfg["record_prompt"] = RULES_PROMPT
			var bot = Bot.new(seat, cfg, faction)
			for ti in turns.size():
				var d: Dictionary = turns[ti]
				var tick := int(d.get("tick", 0))
				var rd: Dictionary = await bot.decide(d.obs, {"tick": tick, "max_ticks": max_ticks})
				var raw: Dictionary = rd.get("raw", {}) if typeof(rd.get("raw")) == TYPE_DICTIONARY else {}
				out.store_line(JSON.stringify({
					"game": f.get_basename(), "teacher": t.name, "i": ti, "tick": tick, "faction": faction,
					"student_commands": d.get("commands", []), "student_results": d.get("results", []),
					"student_thinking": String(d.get("thinking", "")).substr(0, 300),
					"teacher_commands": rd.get("commands", []), "teacher_plan": raw.get("plan", ""),
					"teacher_reasons": String(rd.get("thinking", "")),
					"res": d.obs.get("resources", {})}))
				n_lines += 1
	out.close()
	print("shadow_label: %d games, %d labels -> %s" % [n_games, n_lines, out_path])
	quit()

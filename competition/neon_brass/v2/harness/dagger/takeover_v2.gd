extends SceneTree
## DAgger by takeover (ruleset v2, #50): restore a student's game at its own decision ticks, hand its seat to a
## scripted teacher there, and record the teacher's turns. Rows come from those turns (harness/dagger/takeover_rows.py).
##
##   godot --headless --path game --script res://../harness/dagger/takeover_v2.gd -- \
##       --trace traces/dagger_v2d_student/<match>.jsonl --teachers harness/dagger/teachers_v2.json \
##       --out-dir traces/dagger_v2d_takeover [--seat 0] [--every 750] [--first 750] [--window 1200] [--tail 300]
##
## Why takeover and not shadow labels (shadow_label.gd): the v2 bot remembers its own orders (pending builds, spots it
## wrote off after BUILD_TIMEOUT, orders it will not repeat for a while, waves sent). Fed a student's observations, it
## believes orders that never ran, and its later answers follow from that. Here every teacher command runs in the sim, so
## each label is the teacher's real play from a state the student reached, with real results.
##
## How a game is restored: the student's seat is played back from its trace (the commands and latency of every recorded
## decision, so each lands at the same tick at the same cost), and the opponent's scripted bot plays live, so its
## memory is rebuilt exactly. The replay's state-hash checkpoints are checked on the way (BranchRunner.advance_to), and
## every playback decision must fall on the recorded tick. At each takeover tick T (the first student decision at or
## after --first, then every --every ticks, while at least --tail ticks of the game remain) the runner is cloned once
## per teacher. In the clone the seat gets a fresh teacher bot whose note list is the student's at T, so its first
## prompt is the one the student saw at T (takeover_rows.py checks this). The clone plays on for --window ticks and
## writes a lean trace: <out-dir>/<match>__t<T>__<teacher>.jsonl. The teacher starts with no memory of the game
## (no waves sent, nothing scouted); its commands are still its real answers to the position.
##
## teachers.json: [{"name": "w328", "config": {"type": "scripted", ..., "record_prompt": {...}}, "factions": ["hackers"]}]
## ("factions" optional: the teacher only takes seats of those factions).

const U := preload("res://runner/rutil.gd")
const BranchRunner := preload("res://runner/branch_runner.gd")
const TraceWriterScript := preload("res://runner/trace_writer.gd")
const Bot := preload("res://ai/scripted_bot.gd")
const BotV2 := preload("res://ai/scripted_bot_v2.gd")
const PromptLib := preload("res://ai/prompt.gd")


## Plays a recorded seat back: each call returns the next recorded decision (commands, latency, thinking, tokens),
## so the runner charges the same cost and applies the commands at the same tick. It keeps the note list the student's
## LlmController kept (one note per decision, llm_controller.gd decide()).
class Playback:
	extends RefCounted
	var recs: Array = []
	var i := 0
	var err := ""
	var notes = PromptLib.Notes.new()

	func decide(obs: Dictionary, ctx: Dictionary) -> Dictionary:
		if i >= recs.size():
			err = "playback ran out of decisions at tick %d" % int(ctx.get("tick", -1))
			return {"commands": [], "latency_ms": 0}
		var r: Dictionary = recs[i]
		i += 1
		if int(r.get("tick", -1)) != int(ctx.get("tick", -2)) and err == "":
			err = "playback decision %d: recorded at tick %d, asked at tick %d" % [i - 1, int(r.get("tick", -1)), int(ctx.get("tick", -2))]
		var cmds: Array = r.get("commands", []).duplicate(true)
		var thinking := String(r.get("thinking", ""))
		var note_texts: Array = []
		for c in cmds:
			if String(c.get("tool", "")) == "note":
				note_texts.append(String(c.get("text", "")))
		# As llm_controller.gd writes a v2 (rules-only) seat's note: wait() left out (since 2026-12-12; student games
		# recorded before that wrote "did: wait" and fail the takeover identity check here).
		var noted: Array = cmds.filter(func(c): return String(c.get("tool", "")) != "wait")
		var note_text: String = note_texts.back() if not note_texts.is_empty() else PromptLib.summarize(thinking, noted)
		notes.push(int(obs.get("tick", ctx.get("tick", 0))), note_text)
		return {"commands": cmds, "latency_ms": int(r.get("latency_ms", 0)), "thinking": thinking,
			"tokens": r.get("tokens", {}) if r.get("tokens") is Dictionary else {}}


func _arg(args: PackedStringArray, key: String, def: String = "") -> String:
	var i := args.find(key)
	return args[i + 1] if i >= 0 and i + 1 < args.size() else def


func _fail(msg: String) -> void:
	printerr("takeover_v2: " + msg)
	print(JSON.stringify({"ok": false, "error": msg}))
	quit(1)


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var trace_path := U.resolve_path(_arg(args, "--trace"))   # relative paths: from the repo root (rutil.gd)
	var out_dir := U.resolve_path(_arg(args, "--out-dir"))
	var seat := int(_arg(args, "--seat", "0"))
	var every := int(_arg(args, "--every", "750"))
	var first := int(_arg(args, "--first", "750"))
	var window := int(_arg(args, "--window", "1200"))
	var tail := int(_arg(args, "--tail", "300"))
	var teachers: Variant = JSON.parse_string(FileAccess.get_file_as_string(U.resolve_path(_arg(args, "--teachers"))))
	if trace_path == "" or out_dir == "" or not (teachers is Array):
		_fail("usage: --trace <student trace> --teachers <json> --out-dir <dir>")
		return
	DirAccess.make_dir_recursive_absolute(out_dir)
	# --- the student's game
	var start: Dictionary = {}
	var recs: Array = []
	var end_tick := -1
	var fa := FileAccess.open(trace_path, FileAccess.READ)
	if fa == null:
		_fail("cannot read " + trace_path)
		return
	while not fa.eof_reached():
		var line := fa.get_line()
		if line.is_empty():
			continue
		var d: Variant = JSON.parse_string(line)
		if not (d is Dictionary):
			continue
		match String(d.get("type", "")):
			"match_start":
				start = d
			"decision":
				if int(d.get("player", -1)) == seat:
					recs.append(d)
			"match_end":
				end_tick = int(d.get("ticks", -1))
	fa.close()
	if start.is_empty() or recs.is_empty() or end_tick < 0:
		_fail("%s: no match_start, no seat-%d decisions or no match_end" % [trace_path, seat])
		return
	var cfg: Dictionary = U.normalize(start.get("config", {})).duplicate(true)
	var seed := int(cfg.get("seed", 0))
	# NB_ALLOW_EVAL_SEEDS=1 is for testing the tool on eval games only; takeover_rows.py and halo_export never turn
	# an eval-seed game into rows.
	if seed >= 900000 and seed <= 909999 and OS.get_environment("NB_ALLOW_EVAL_SEEDS") != "1":
		_fail("seed %d is a held-out eval seed (harness/eval_split.json)" % seed)
		return
	var mid := String(cfg.get("match_id", start.get("match_id", trace_path.get_file().get_basename())))
	var faction := String(start.get("factions", ["hackers", "suits"])[seat])
	var cps: Dictionary = {}
	for cand in [trace_path.get_base_dir().path_join("replays").path_join(mid + ".replay.json"), String(cfg.get("replay_path", ""))]:
		if cand != "" and FileAccess.file_exists(cand):
			var rep: Variant = U.read_json(cand)
			if rep is Dictionary:
				cps = rep.get("checkpoints", {})
				break
	if cps.is_empty():
		_fail("%s: no replay checkpoints found" % mid)
		return
	cfg.erase("trace_path")
	cfg.erase("replay_path")
	# --- takeover ticks: student decision ticks
	var ticks: Array = []
	var want := first
	for d in recs:
		var t := int(d.get("tick", 0))
		if t >= want and t <= end_tick - tail:
			ticks.append(t)
			want = t + every
	# --- restore by playback
	var base: Variant = BranchRunner.new()
	var err: String = base.setup(cfg)
	if err != "":
		_fail("setup: " + err)
		return
	var pb := Playback.new()
	pb.recs = recs
	base.agents[seat]["controller"] = pb
	var ctl_meta: Array = []
	for p in 2:
		var m: Dictionary = (cfg["players"][p].get("controller", {}) as Dictionary).duplicate(true)
		m.erase("api_key")
		ctl_meta.append(m)
	var out_stats := {"ok": true, "match": mid, "seat": seat, "faction": faction, "takeovers": [], "branches": 0}
	for T in ticks:
		var adv: Dictionary = await base.advance_to(T, cps)
		if not adv.ok:
			_fail("%s: %s" % [mid, adv.error])
			return
		if pb.err != "":
			_fail("%s: %s" % [mid, pb.err])
			return
		if int(base.agents[seat]["ready_tick"]) != T:
			_fail("%s: seat %d is not due at takeover tick %d (ready %d)" % [mid, seat, T, int(base.agents[seat]["ready_tick"])])
			return
		var n_here := 0
		for t in teachers:
			var fl: Array = t.get("factions", [])
			if not fl.is_empty() and not fl.has(faction):
				continue
			base.agents[seat]["controller"] = null   # not copied: the clone's seat gets the teacher
			var c: Variant = base.clone()
			base.agents[seat]["controller"] = pb
			var tcfg: Dictionary = (t.config as Dictionary).duplicate(true)
			var bot = Bot.new(seat, tcfg, faction)
			# scripted_bot.gd makes its v2 delegate on the first v2 observation; make it now to hand it the notes.
			bot._v2 = BotV2.new(seat, tcfg, faction)
			bot._v2._teacher_notes.items = pb.notes.get_all()
			var a: Dictionary = c.agents[seat]
			a["controller"] = bot
			a["type"] = "scripted"
			a["scripted"] = true
			a["cfg"] = tcfg
			var bmid := "%s__t%d__%s" % [mid, T, String(t.name)]
			c.match_id = bmid
			c.trace = TraceWriterScript.new()
			c.trace.lean = true
			var tp: String = out_dir.path_join(bmid + ".jsonl")
			if not c.trace.open(tp, bmid):
				_fail("cannot open " + tp)
				return
			var meta: Array = ctl_meta.duplicate(true)
			meta[seat] = tcfg.duplicate(true)
			var bcfg: Dictionary = cfg.duplicate(true)
			bcfg["match_id"] = bmid
			bcfg["players"][seat]["controller"] = tcfg.duplicate(true)
			c.trace.write_start(bcfg, meta, U.git_sha(), {"ruleset": c.ruleset, "map_name": c.map_name,
				"takeover": {"source": mid, "seat": seat, "tick": T, "teacher": String(t.name), "window": window,
					"student_decisions_before": pb.i, "source_end_tick": end_tick}})
			while c.sim.tick < T + window and not c.is_over():
				await c.tick_once()
			c.finish()
			n_here += 1
		out_stats.takeovers.append(T)
		out_stats.branches += n_here
	print(JSON.stringify(out_stats))
	quit(0)

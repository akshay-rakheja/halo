extends SceneTree
## Benchmark-mode prompt identity (docs/orders.md, #51): renders, with no orders, every prompt an LLM seat or a
## scripted teacher (record_prompt) builds for one v1 and one v2 observation, and prints one sha256 per prompt.
## Identical hash lines on two checkouts = identical prompts. harness/prompt_identity.py does the two-commit run and
## the comparison; it runs this file by absolute path against each commit's game/, so older commits work too.
##   godot --headless --path game -s res://ai/dev/prompt_identity.gd [-- --dump=<dir>] [--orders]
## --dump writes every prompt as a text file. --orders (needs ai/orders.gd) also renders strategy and coached seats
## and checks that the system prompt is unchanged and the ORDERS block sits where docs/orders.md says.

const Ctl = preload("res://ai/llm_controller.gd")
const Bot = preload("res://ai/scripted_bot.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")

const NOTES := ["did: train,gather | PLAN: Hold the natural and finish the research.",
	"did: build,attack_move | PLAN: Take the north mast with the infantry."]


class StubClient extends RefCounted:
	var backend := "stub"
	var model := "stub"
	var native_tools := true
	var hybrid_prompt := false
	var extra := {}

	func _init(p_native: bool, p_hybrid: bool) -> void:
		native_tools = p_native
		hybrid_prompt = p_hybrid


var dump_dir := ""
var lines: Array = []
var fails := 0


func _initialize() -> void:
	var a := {}
	for s in OS.get_cmdline_user_args():
		if s.begins_with("--"):
			var kv := s.substr(2).split("=", true, 1)
			a[kv[0]] = kv[1] if kv.size() > 1 else "true"
	dump_dir = String(a.get("dump", ""))
	if dump_dir != "":
		DirAccess.make_dir_recursive_absolute(dump_dir)
	await _benchmark()
	if a.has("orders"):
		await _orders()
	for l in lines:
		print(l)
	print("prompt_identity: %d prompts, %d failed checks" % [lines.size(), fails])
	quit(1 if fails > 0 else 0)


func _sha(s: String) -> String:
	return s.sha256_text()


func _emit(name: String, text: String) -> void:
	lines.append("%s  %s  %d" % [_sha(text), name, text.length()])
	if dump_dir != "":
		var f := FileAccess.open(dump_dir.path_join(name.replace("/", "__") + ".txt"), FileAccess.WRITE)
		f.store_string(text)
		f.close()


func _check(ok: bool, what: String) -> void:
	if not ok:
		fails += 1
	print(("PASS " if ok else "FAIL ") + what)


func _cases() -> Array:
	# [name, fixture, faction, max_ticks]
	return [["v1", "mid_game", "suits", 72000], ["v2", "v2_mid_game", "hackers", 24000]]


func _llm(cfg: Dictionary, faction: String, native: bool, hybrid: bool, notes: Array) -> Object:
	var base := {"type": "llm", "backend": "ollama", "model": "stub"}
	base.merge(cfg, true)
	var c = Ctl.new(0, base, faction, StubClient.new(native, hybrid))
	for i in notes.size():
		c.notes.push(7000 + 100 * i, notes[i])
	return c


func _benchmark() -> void:
	for cs in _cases():
		var rs: String = cs[0]
		var obs: Dictionary = Fixtures.load_fixture(cs[1])
		var ctx := {"tick": int(obs.get("tick", 0)), "max_ticks": int(cs[3])}
		# LLM seats: every prompt style x tool protocol (native / text / hybrid), without and with notes. "rules12" is
		# the eval seat config (prompt rules, max_commands 12): its system prompt is the teacher's.
		for style in [["lite", {"prompt": "lite"}], ["rules", {"prompt": "rules"}], ["full", {"prompt": "full"}],
				["rules12", {"prompt": "rules", "max_commands": 12}]]:
			for proto in [["native", true, false], ["text", false, false], ["hybrid", true, true]]:
				for nn in [["nonotes", []], ["notes", NOTES]]:
					var c = _llm(style[1], cs[2], proto[1], proto[2], nn[1])
					var m: Array = c.build_messages(obs, ctx)
					var tag := "%s/llm/%s/%s/%s" % [rs, style[0], proto[0], nn[0]]
					_emit(tag + "/system", String(m[0].content))
					_emit(tag + "/user", String(m[1].content))
					_emit(tag + "/prompt_meta", JSON.stringify(c.prompt_meta(), "", true))
		# Scripted teachers (the SFT rows): record_prompt in rules style, plus the v1 lite default. Three decisions
		# in a row so the recorded notes (PLAN line + tools) feed the later prompts.
		var teachers := [["rules", {"rules": true}]]
		if rs == "v1":
			teachers.append(["rules_noadv", {"rules": true, "advisor": false}])
			teachers.append(["lite", true])
		else:
			teachers.append(["default", true])
		for tc in teachers:
			for lvl in ["normal", "hard"]:
				var b = Bot.new(0, {"type": "scripted", "level": lvl, "record_prompt": tc[1]}, cs[2])
				for step in 3:
					var o: Dictionary = obs.duplicate(true)
					o["tick"] = int(obs.get("tick", 0)) + 40 * step
					var d: Dictionary = await b.decide(o, {"tick": int(o.tick), "max_ticks": int(cs[3]), "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fast"})
					var pm: Dictionary = d.get("prompt_meta", {})
					var tag := "%s/teacher/%s/%s/d%d" % [rs, tc[0], lvl, step]
					_emit(tag + "/system", String(pm.get("system_prompt", "")))
					_emit(tag + "/user", String(pm.get("user_prompt", "")))
					var rest := pm.duplicate(true)
					rest.erase("system_prompt")
					rest.erase("user_prompt")
					_emit(tag + "/meta", JSON.stringify({"prompt_meta": rest, "plan": d.get("raw", {}).get("plan", ""),
						"commands": d.get("commands", [])}, "", true))


## Orders present (merged tree only): the system prompt is unchanged, and the block sits where docs/orders.md says.
func _orders() -> void:
	var Orders = load("res://ai/orders.gd")
	for cs in _cases():
		var rs: String = cs[0]
		var obs: Dictionary = Fixtures.load_fixture(cs[1])
		var ctx := {"tick": int(obs.get("tick", 0)), "max_ticks": int(cs[3])}
		var strat := {"fields": {"opening": "rush", "army": "infantry", "attack": "early"}, "notes": "Scout at 3:00."}
		for style in ["lite", "rules", "full"]:
			var bench: Array = _llm({"prompt": style}, cs[2], true, false, NOTES).build_messages(obs, ctx)
			for mode in ["strategy", "coached"]:
				var c = _llm({"prompt": style, "mode": mode, "strategy": strat}, cs[2], true, false, NOTES)
				if mode == "coached":
					c.set_order("Pull back to the turrets and defend.", int(obs.get("tick", 0)) - 240)
				var m: Array = c.build_messages(obs, ctx)
				var tag := "%s/llm/%s/%s" % [rs, style, mode]
				var block: String = c._orders_block
				var user := String(m[1].content)
				_emit(tag + "/system", String(m[0].content))
				_emit(tag + "/user", user)
				_check(String(m[0].content) == String(bench[0].content), tag + ": system prompt identical to benchmark")
				_check(block.begins_with(Orders.HEADER) and block.contains("- Strategy: ") and (mode == "strategy") != block.contains("- Latest order"),
					tag + ": block has the strategy" + (" and the order" if mode == "coached" else ""))
				var side_line: bool = style != "full" and (rs == "v2" or style == "rules")
				if side_line:
					var head := String(bench[1].content).get_slice("\n", 0)
					_check(user == head + "\n" + block + String(bench[1].content).substr(head.length()),
						tag + ": block sits after the side line, before the tick; removing it gives the benchmark message")
				else:
					_check(user == block + "\n" + String(bench[1].content), tag + ": block opens the user message; removing it gives the benchmark message")
				if dump_dir == "" and style == "rules":
					print("--- %s user message, first lines ---\n%s" % [tag, "\n".join(user.split("\n").slice(0, 5))])
		# The teacher path takes the same block through record_prompt opts (docs/orders.md, Training): system unchanged.
		var block2: String = Orders.block(Orders.strategy_text(strat, cs[2], rs), "", -1, 0)
		var bt = Bot.new(0, {"type": "scripted", "level": "hard", "record_prompt": {"rules": true}}, cs[2])
		var bo = Bot.new(0, {"type": "scripted", "level": "hard", "record_prompt": {"rules": true, "orders": block2}}, cs[2])
		var tctx := {"tick": int(obs.get("tick", 0)), "max_ticks": int(cs[3]), "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fast"}
		var dt: Dictionary = await bt.decide(obs.duplicate(true), tctx)
		var do: Dictionary = await bo.decide(obs.duplicate(true), tctx)
		_check(String(do.prompt_meta.system_prompt) == String(dt.prompt_meta.system_prompt), rs + "/teacher/rules+orders: system prompt identical")
		var th := String(dt.prompt_meta.user_prompt).get_slice("\n", 0)
		_check(String(do.prompt_meta.user_prompt) == th + "\n" + block2 + String(dt.prompt_meta.user_prompt).substr(th.length()),
			rs + "/teacher/rules+orders: block after the side line; removing it gives the benchmark teacher prompt")

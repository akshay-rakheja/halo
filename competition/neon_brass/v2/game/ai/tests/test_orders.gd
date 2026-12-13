extends RefCounted
## Player orders (docs/orders.md, #51): the strategy form, the ORDERS block, the prompt invariants (the system prompt
## never changes; benchmark prompts are byte-identical to before) and the runner's order delivery and wake-up.

const Orders = preload("res://ai/orders.gd")
const Prompt = preload("res://ai/prompt.gd")
const Ctl = preload("res://ai/llm_controller.gd")
const Factory = preload("res://ai/controller_factory.gd")
const Runner = preload("res://runner/match_runner.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")


## A client that answers instantly: a PLAN line and wait(200). Records the messages it was sent.
class StubClient extends RefCounted:
	var backend := "stub"
	var model := "stub"
	var native_tools := true
	var hybrid_prompt := false
	var extra := {}
	var calls: Array = []

	func probe() -> Dictionary:
		return {"ok": true}

	func chat(messages: Array, _tools: Array, _opts: Dictionary) -> Dictionary:
		calls.append(messages.duplicate(true))
		return {"ok": true, "content": "PLAN: holding.", "thinking": "",
			"tool_calls": [{"name": "wait", "arguments": {"ticks": 200}}], "tokens": {}}


func _ctl(cfg: Dictionary, faction: String = "hackers") -> Object:
	var base := {"type": "llm", "backend": "ollama", "model": "stub"}
	base.merge(cfg, true)
	var c = Ctl.new(0, base, faction, StubClient.new())
	return c


func run(t) -> bool:
	# --- form -> strategy text --------------------------------------------------------------------------------------
	t.eq(Orders.mode_of({}), "benchmark", "no mode -> benchmark")
	t.eq(Orders.mode_of({"mode": "Coached"}), "coached", "mode is case-insensitive")
	t.eq(Orders.mode_of({"mode": "cheat"}), "benchmark", "unknown mode -> benchmark")
	t.eq(Orders.fields_for("v1"), ["opening", "army", "attack"], "v1 form has no doctrine or masts")
	t.eq(Orders.fields_for("v2"), ["opening", "army", "doctrine", "masts", "attack"], "v2 form fields")
	var s := Orders.compile({"opening": "boom", "doctrine": "overclock", "masts": "contest"}, "  Keep two turrets\nat the natural. ", "hackers", "v2")
	t.eq(s, "Expand early: take a second base before building a big army. Research the Overclock doctrine. Contest the masts for their income and vision. Keep two turrets at the natural.",
		"fields in form order, then notes, whitespace collapsed")
	t.eq(Orders.compile({}, "", "hackers", "v2"), "", "empty form -> no strategy")
	t.eq(Orders.compile({"army": "drone", "doctrine": "fortress"}, "", "hackers", "v2"), "", "Suits-only options are dropped for Hackers")
	t.eq(Orders.warnings({"army": "drone"}, "hackers", "v2").size(), 1, "and named by warnings()")
	t.eq(Orders.compile({"masts": "win"}, "", "suits", "v1"), "", "v2-only fields are dropped in v1")
	t.check(Orders.compile({}, "x ".repeat(400), "suits", "v2").length() <= Orders.NOTES_MAX_CHARS, "notes capped")
	var long := Orders.strategy_text("word ".repeat(300), "suits", "v2")
	t.check(long.length() <= Orders.STRATEGY_MAX_CHARS and long.ends_with("…"), "strategy text capped with an ellipsis")
	t.eq(Orders.strategy_text({"fields": {"opening": "rush"}, "notes": ""}, "suits", "v1"),
		"Open aggressively: build an army early and attack before they are set up.", "strategy dict compiled")
	for pz in Orders.presets_for("v2"):
		for f in pz[1]:
			t.check(Orders.options(f, "", "v2").any(func(o): return o[0] == pz[1][f]), "v2 preset %s sets a valid %s" % [pz[0], f])
	for pz in Orders.presets_for("v1"):
		for f in pz[1]:
			t.check(Orders.options(f, "", "v1").any(func(o): return o[0] == pz[1][f]), "v1 preset %s sets a valid %s" % [pz[0], f])
	t.eq(Orders.schedule({"orders": [{"tick": 90, "text": "b"}, {"tick": 10, "text": "a"}, "junk"]}),
		[{"tick": 10, "text": "a"}, {"tick": 90, "text": "b"}], "scheduled orders sorted, junk dropped")

	# --- the ORDERS block -------------------------------------------------------------------------------------------
	t.eq(Orders.block("", "", -1, 100), "", "nothing to say -> no block")
	var b := Orders.block("Rush them.", "Defend the natural.", 6420, 6660)
	t.eq(b, Orders.HEADER + "\n- Strategy: Rush them.\n- Latest order (given at tick 6420, 12 s ago): Defend the natural.", "block format")
	t.check(Orders.block("", "Go.", 0, 1500).contains("1 min 15 s ago"), "order age in minutes")
	t.check(Orders.approx_tokens(Orders.block(Orders.compile({"opening": "boom", "army": "counter", "doctrine": "overclock", "masts": "win", "attack": "big_army"},
		"x".repeat(Orders.NOTES_MAX_CHARS), "hackers", "v2"), "y".repeat(Orders.ORDER_MAX_CHARS), 0, 10)) <= 260, "a full block stays near its ~200 token cap")

	# --- prompt invariants: the system prompt never changes; no orders = byte-identical user message ----------------
	var obs: Dictionary = Fixtures.load_fixture("v2_mid_game")
	var ctx := {"tick": int(obs.get("tick", 0)), "max_ticks": 24000}
	var opts := {"native_tools": true, "plan": true, "ruleset": "v2"}
	var plain: Dictionary = Ctl.lite_messages(obs, ctx, "hackers", [], opts)
	var o2 := opts.duplicate()
	o2["orders"] = ""
	t.eq(Ctl.lite_messages(obs, ctx, "hackers", [], o2).user, plain.user, "empty orders -> user message unchanged")
	o2["orders"] = b
	var with: Dictionary = Ctl.lite_messages(obs, ctx, "hackers", [], o2)
	t.eq(with.system, plain.system, "v2: ORDERS never touch the system prompt")
	var head: String = plain.user.get_slice("\n", 0)
	t.check(head.begins_with("You play the HACKERS."), "v2 user message opens with the side line: " + head)
	t.eq(with.user, head + "\n" + b + plain.user.substr(head.length()), "v2: block sits between the side line and the tick")
	var v1obs: Dictionary = Fixtures.load_fixture("mid_game")
	var r1: Dictionary = Ctl.lite_messages(v1obs, ctx, "suits", [], {"rules": true})
	var r1o: Dictionary = Ctl.lite_messages(v1obs, ctx, "suits", [], {"rules": true, "orders": b})
	t.eq(r1o.system, r1.system, "v1 rules: system prompt unchanged")
	t.check(r1o.user.find(Orders.HEADER) > 0 and r1o.user.find(Orders.HEADER) < r1o.user.find("\nTick "), "v1 rules: block before the tick line")
	var l1: Dictionary = Ctl.lite_messages(v1obs, ctx, "suits", [], {"orders": b})
	t.eq(l1.system, Ctl.lite_messages(v1obs, ctx, "suits", [], {}).system, "v1 lite: system prompt unchanged")
	t.check(l1.user.begins_with(Orders.HEADER), "v1 lite: block opens the user message")

	# --- controller modes ---------------------------------------------------------------------------------------------
	var strat := {"fields": {"opening": "boom", "doctrine": "overclock"}, "notes": "Scout at 3:00."}
	var bench = _ctl({"strategy": strat, "orders": [{"tick": 1, "text": "x"}]})
	var bm: Array = bench.build_messages(obs, ctx)
	t.eq(bm[1].content, Ctl.lite_messages(obs, ctx, "hackers", [], {"native_tools": true, "hybrid_prompt": false, "max_commands": 6,
		"advisor": false, "advisor_pick": false, "plan": true, "rules": false, "ruleset": "v2"}).user, "benchmark ignores a configured strategy")
	t.check(not bench.set_order("Attack.", 10), "benchmark takes no live orders")
	t.check(not bench.prompt_meta().has("orders_mode"), "benchmark prompt_meta unchanged")
	var st = _ctl({"mode": "strategy", "strategy": strat})
	var sm: Array = st.build_messages(obs, ctx)
	t.eq(sm[0].content, bm[0].content, "strategy mode: same system prompt as benchmark")
	t.check(sm[1].content.contains("- Strategy: Expand early") and sm[1].content.contains("Overclock") and sm[1].content.contains("Scout at 3:00."), "strategy in the user message")
	t.check(not st.set_order("Attack.", 10), "strategy mode is locked: no live orders")
	t.eq(st.prompt_meta().get("orders_mode", ""), "strategy", "strategy prompt_meta records the mode")
	var co = _ctl({"mode": "coached", "strategy": "Rush."})
	t.check(co.set_order("  Pull back\nto the turrets. ", int(obs.get("tick", 0)) - 40), "coached takes a live order")
	var cm: Array = co.build_messages(obs, ctx)
	t.eq(cm[0].content, bm[0].content, "coached mode: same system prompt as benchmark")
	t.check(cm[1].content.contains("- Strategy: Rush.\n- Latest order (given at tick %d, 2 s ago): Pull back to the turrets." % (int(obs.get("tick", 0)) - 40)), "order with its age: " + cm[1].content.substr(0, 400))
	var cpm: Dictionary = co.prompt_meta()
	t.eq(cpm.get("order", ""), "Pull back to the turrets.", "prompt_meta records the order")
	t.check(String(cpm.get("orders_block", "")).begins_with(Orders.HEADER), "prompt_meta records the block")
	co.set_order("", 99)
	t.check(not co.build_messages(obs, ctx)[1].content.contains("Latest order"), "empty order clears it")
	var none = _ctl({"mode": "coached"})
	t.eq(none.build_messages(obs, ctx)[1].content, bm[1].content, "coached with no strategy and no order = benchmark prompt")

	# --- runner: scheduled orders wake a waiting seat; prompt_meta carries them ---------------------------------------
	var cfg := {"seed": 7, "ruleset": "v2", "time_mode": "fast", "max_ticks": 400, "trace_path": "", "replay_path": "",
		"players": [
			{"faction": "hackers", "controller": {"type": "llm", "backend": "ollama", "model": "stub", "mode": "coached",
				"strategy": "Rush.", "orders": [{"tick": 50, "text": "Attack now."}]}},
			{"faction": "suits", "controller": {"type": "scripted", "level": "normal"}}]}
	var r = Runner.new()
	t.eq(r.setup(cfg), "", "runner setup with a coached seat")
	var stub := StubClient.new()
	r.agents[0]["controller"].client = stub
	var ticks: Array = []
	r.decision_made.connect(func(p, info) -> void:
		if p == 0:
			ticks.append(int(info.tick)))
	for i in 60:
		await r.tick_once()
	t.eq(ticks, [0, 50], "the order at tick 50 woke the seat out of its wait(200)")
	var last_user: String = stub.calls.back()[1].content if not stub.calls.is_empty() else ""
	t.check(last_user.contains("- Latest order (given at tick 50, 0 s ago): Attack now."), "the woken decision saw the order")
	t.check(not String(stub.calls[0][1].content).contains("Latest order"), "the first decision had no order yet")
	t.eq(String(stub.calls[0][0].content), Prompt.system_prompt_rules(true, false, 6, true, "v2"), "runner seat system prompt = the rules-only prompt")
	t.eq(r.agents[0]["last_rec"]["prompt_meta"].get("order", ""), "Attack now.", "decision record carries the order")
	t.eq(r.submit_order(1, "Attack."), {"ok": false, "error": "not_coached"}, "a scripted seat takes no orders")
	var res: Dictionary = r.submit_order(0, "Defend.")
	t.check(res.get("ok", false) and int(res.get("tick", -1)) == int(r.sim.tick), "live order accepted at the current tick")
	await r.tick_once()
	t.eq(ticks.back(), 60, "a live order wakes the seat on the next tick")
	var summ: Dictionary = r.finish()
	t.eq(summ.players[0].get("orders", -1), 2, "summary counts the coached seat's orders")
	t.check(not summ.players[1].has("orders"), "benchmark seat summary keeps its shape")
	return true

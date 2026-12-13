extends Node
## DEV (#51, docs/orders.md): player orders through the real UI, end to end. main.gd starts a spectate match whose P1 is
## a coached LLM seat (OpenAI-compatible backend) and P2 a scripted bot; this node answers P1 from an in-process mock
## server (ai/tests/mock_llm_server.gd), so no model is needed.
##   godot --path game --resolution 1600x900 -- --spectate --ruleset=v2 --orders-check[=<dir>]
## Checks: the P1 card shows the strategy and the order controls; vision is locked to P1's fog (F2 refuses); a quick
## order wakes the seat out of its wait() and the next request carries the ORDERS block with strategy and order; the
## system message never changes and never holds ORDERS; the card shows the woken decision's PLAN; Enter focuses the order
## box and a typed order reaches the model. Prints {"orders_check": "pass"|"fail", "checks": {...}}, saves
## screenshots to <dir> when given, quits (exit 0 / 1).

const Mock = preload("res://ai/tests/mock_llm_server.gd")
const Orders = preload("res://ai/orders.gd")

var out_dir := ""
var g: GameScreen
var mock: RefCounted
var checks := {}
var notes := {}
var decisions: Array = []   # P1 decision ticks


static func _sse(obj: Dictionary) -> String:
	return "data: " + JSON.stringify(obj) + "\n\n"


func _reply(plan: String) -> Dictionary:
	return {"type": "text/event-stream", "chunks": [
		_sse({"choices": [{"delta": {"content": "PLAN: " + plan}}]}),
		_sse({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "w", "function": {"name": "wait", "arguments": "{\"ticks\": 200}"}}]}}]}),
		_sse({"choices": [], "usage": {"prompt_tokens": 900, "completion_tokens": 20}}),
		"data: [DONE]\n\n"]}


func _ready() -> void:
	mock = Mock.new()
	if not mock.start():
		_finish("mock server could not listen")
		return
	mock.routes["/v1/models"] = {"chunks": [JSON.stringify({"data": [{"id": "mock"}]})]}
	mock.routes["/v1/chat/completions"] = _reply("Expanding to the natural while I scout.")
	var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
	if gs.is_empty():
		_finish("no GameScreen (run with --spectate)")
		return
	g = gs[0]
	# Point P1 at the mock before the first decision (main.gd gave it a placeholder URL).
	var ctl: Object = g.driver.runner.agents[0]["controller"]
	ctl.client.base_url = mock.url() + "/v1"
	g.driver.decision.connect(func(p, info) -> void:
		if p == 0:
			decisions.append(int(info.tick)))
	_run.call_deferred()


func _requests() -> Array:
	return mock.requests.filter(func(r): return str(r.path).ends_with("/chat/completions"))


func _msgs(r: Dictionary) -> Array:
	var j: Variant = JSON.parse_string(str(r.body))
	return j.get("messages", []) if j is Dictionary else []


func _wait_until(cond: Callable, secs: float) -> bool:
	var t0 := Time.get_ticks_msec()
	while not cond.call():
		if Time.get_ticks_msec() - t0 > secs * 1000.0:
			return false
		await get_tree().process_frame
	return true


func _key(kc: Key) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = kc
		e.physical_keycode = kc
		e.pressed = pressed
		Input.parse_input_event(e)
	await get_tree().process_frame
	await get_tree().process_frame


func _shot(name: String) -> void:
	if out_dir == "":
		return
	DirAccess.make_dir_recursive_absolute(out_dir)
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(out_dir.path_join(name))


func _run() -> void:
	var card = g.hud.thinking.cards.get(0)
	checks["coached_card"] = card != null and card.coached and card._order_edit != null
	if not checks.coached_card:
		_finish("P1 card is not coached")
		return
	checks["first_decision"] = await _wait_until(func(): return decisions.size() >= 1 and _requests().size() >= 1, 30.0)
	if not checks.first_decision:
		_finish("no first decision from the mock")
		return
	var sys0: String = str(_msgs(_requests()[0])[0].get("content", ""))
	var user0: String = str(_msgs(_requests()[0])[1].get("content", ""))
	checks["strategy_on_card"] = card._orders_box.get_child(0).text.contains("Expand early")
	checks["strategy_in_first_prompt"] = user0.contains(Orders.HEADER) and user0.contains("- Strategy: Expand early") and not user0.contains("Latest order")
	checks["system_has_no_orders"] = not sys0.contains("ORDERS")
	checks["vision_locked_to_p1"] = g.vision == 0
	await _key(KEY_F2)
	checks["f2_keeps_lock"] = g.vision == 0
	await _shot("orders_1_start.png")

	# Quick order: the "Attack" button on the card.
	mock.routes["/v1/chat/completions"] = _reply("Following the order: all units attack now.")
	var n_req := _requests().size()
	var attack: Button = null
	for b in card.find_children("*", "Button", true, false):
		if b.text == "Attack":
			attack = b
	checks["quick_button"] = attack != null
	if attack == null:
		_finish("no Attack button")
		return
	var t_before := int(g.sim.tick)
	attack.pressed.emit()
	var order_tick: int = card._order_tick
	checks["order_accepted"] = order_tick >= t_before
	checks["order_reached_model"] = await _wait_until(func():
		return _requests().size() > n_req and str(_msgs(_requests().back())[1].get("content", "")).contains("Attack now with your whole army."), 20.0)
	await _wait_until(func(): return decisions.any(func(t): return t >= order_tick), 10.0)
	var woken := decisions.filter(func(t): return t >= order_tick)
	notes["order_tick"] = order_tick
	notes["decision_ticks"] = decisions.duplicate()
	# Without the wake-up the seat would sleep ~200 ticks after its last decision.
	checks["seat_woken"] = not woken.is_empty() and int(woken[0]) - order_tick <= 10
	if checks.order_reached_model:
		var m: Array = _msgs(_requests().back())
		checks["system_unchanged"] = str(m[0].get("content", "")) == sys0
		var u := str(m[1].get("content", ""))
		checks["block_order"] = u.find("- Strategy: Expand early") < u.find("- Latest order (given at tick") and u.find("- Latest order") < u.find("\nTick ")
	checks["card_ack"] = await _wait_until(func(): return card._order_lbl.text.contains("Following the order"), 10.0)
	await _shot("orders_2_ack.png")

	# Enter focuses the order box; a typed order goes out.
	mock.routes["/v1/chat/completions"] = _reply("Holding the north bridge as ordered.")
	await _key(KEY_ENTER)
	checks["enter_focuses_box"] = card._order_edit.has_focus()
	n_req = _requests().size()
	card._order_edit.text = "Hold the north bridge."
	card._order_edit.text_submitted.emit(card._order_edit.text)
	checks["typed_order_reached_model"] = await _wait_until(func():
		return _requests().size() > n_req and str(_msgs(_requests().back())[1].get("content", "")).contains("Hold the north bridge."), 20.0)
	checks["box_released"] = not card._order_edit.has_focus() and card._order_edit.text == ""
	await _wait_until(func(): return card._order_lbl.text.contains("Holding the north bridge"), 10.0)
	await _shot("orders_3_typed.png")
	_finish("")


func _finish(err: String) -> void:
	var ok := err == "" and not checks.is_empty() and checks.values().all(func(v): return v == true)
	var out := {"orders_check": "pass" if ok else "fail", "checks": checks, "notes": notes}
	if err != "":
		out["error"] = err
	if g and g.driver:
		g.driver.end_match()   # complete trace (match_end) for harness/validate_traces.py
		out["trace"] = str(g.driver.runner.trace_path) if g.driver.runner else ""
	print(JSON.stringify(out))
	if mock:
		mock.stop()
	get_tree().quit(0 if ok else 1)

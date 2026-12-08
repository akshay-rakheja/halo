extends SceneTree
## DEV (#27): end-to-end check of the in-game model picker, through the real UI.
## Opens main.tscn, clicks "Spectate AI vs AI", sets Player 1 to Scripted · easy and picks
## a catalog model for Player 2 (Local LLM) with synthetic mouse clicks and keyboard input on the
## dropdowns, presses START MATCH, then watches the match: LLM decisions, accepted
## commands, streamed thinking and the thinking panel text. Saves screenshots and prints
## one JSON summary.
##   godot --path game --resolution 1600x900 -s res://ai/dev/picker_check.gd -- \
##     --out=../docs/screens --model=qwen3:1.7b --watch=240 --speed=2x
## Needs a window (not --headless) for screenshots, and the model served by Ollama.

var out_dir := "user://picker_check"
var want_model := "qwen3:1.7b"
var watch_s := 240.0
var speed_label := "2x"
var shots: Array = []
var steps: Array = []
var problems: Array = []
var decisions: Array = []      # LLM (player 1) decisions
var partials := 0
var max_partial_len := 0
var _main: Node


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			out_dir = a.substr(6)
		elif a.begins_with("--model="):
			want_model = a.substr(8)
		elif a.begins_with("--watch="):
			watch_s = float(a.substr(8))
		elif a.begins_with("--speed="):
			speed_label = a.substr(8)
	if not out_dir.contains("://") and not out_dir.is_absolute_path():
		out_dir = ProjectSettings.globalize_path("res://").path_join(out_dir).simplify_path()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(out_dir) if out_dir.contains("://") else out_dir)
	_run.call_deferred()


# ------------------------------------------------------------------ helpers
func _frames(n: int) -> void:
	for i in n:
		await process_frame


func _wait(sec: float) -> void:
	await create_timer(sec).timeout


func _step(s: String) -> void:
	steps.append(s)
	print("[picker_check] ", s)


func _find(n: Node, pred: Callable) -> Node:
	if pred.call(n):
		return n
	for c in n.get_children():
		var r := _find(c, pred)
		if r:
			return r
	return null


func _find_all(n: Node, pred: Callable, out: Array) -> Array:
	if pred.call(n):
		out.append(n)
	for c in n.get_children():
		_find_all(c, pred, out)
	return out


func _button(text: String) -> Button:
	return _find(root, func(n): return n is Button and not (n is OptionButton) and n.is_visible_in_tree() and String(n.text).strip_edges().begins_with(text)) as Button


## Mouse press (and release unless `press_only`) at the centre of `c`.
## Dropdowns open on press; a long popup is laid over the button, so releasing there would
## pick whatever row lands under the cursor. Open those with press_only and use the keys.
func _click(c: Control, press_only := false) -> void:
	var pos := c.get_global_rect().get_center()
	var mv := InputEventMouseMotion.new()
	mv.position = pos
	mv.global_position = pos
	root.push_input(mv, true)
	await _frames(2)
	for pressed in ([true] if press_only else [true, false]):
		var e := InputEventMouseButton.new()
		e.button_index = MOUSE_BUTTON_LEFT
		e.pressed = pressed
		e.position = pos
		e.global_position = pos
		root.push_input(e, true)
		await _frames(2)


func _key(k: Key) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = k
		e.physical_keycode = k
		e.pressed = pressed
		Input.parse_input_event(e)
		await _frames(2)


## Opens an OptionButton with a click and moves to item `idx` with arrow keys + Enter.
func _choose(ob: OptionButton, idx: int, what: String, force := false, shot := "") -> bool:
	if ob.selected == idx and not force:
		_step("%s already '%s'" % [what, ob.get_item_text(idx)])
		return true
	var popup := ob.get_popup()
	for attempt in 2:
		await _click(ob, true)
		await _frames(6)
		if popup.visible:
			break
	if not popup.visible:
		problems.append("%s: dropdown did not open on click" % what)
	# The popup starts with no item (or the current one) highlighted; walk from there.
	var from := popup.get_focused_item()
	if from < 0:
		await _key(KEY_DOWN)
		from = popup.get_focused_item()
	var delta := idx - from
	for i in absi(delta):
		await _key(KEY_DOWN if delta > 0 else KEY_UP)
	if shot != "":
		await _shot(shot)
	await _key(KEY_ENTER)
	await _frames(6)
	var up := InputEventMouseButton.new()
	up.button_index = MOUSE_BUTTON_LEFT
	up.pressed = false
	up.position = ob.get_global_rect().get_center()
	up.global_position = up.position
	root.push_input(up, true)
	await _frames(2)
	if popup.visible:
		popup.hide()
		await _frames(2)
	if ob.selected != idx:
		problems.append("%s: keyboard selection landed on %d, wanted %d; selecting directly" % [what, ob.selected, idx])
		ob.select(idx)
		ob.item_selected.emit(idx)
		return false
	_step("%s -> '%s' (click + keys)" % [what, ob.get_item_text(idx)])
	return true


func _shot(name: String) -> String:
	await _frames(3)
	var img := root.get_texture().get_image()
	var p := out_dir.path_join(name)
	img.save_png(p)
	shots.append(p)
	_step("screenshot " + p)
	return p


# ------------------------------------------------------------------ the check
func _run() -> void:
	change_scene_to_file("res://main.tscn")
	await _wait(2.0)
	_main = current_scene
	var spec := _button("Spectate AI vs AI")
	if spec == null:
		await _finish("main menu: no 'Spectate AI vs AI' button")
		return
	await _shot("picker_1_menu.png")
	await _click(spec)
	await _wait(0.8)
	var setup: Node = _find(root, func(n): return n is MatchSetup)
	if setup == null:
		await _finish("clicking 'Spectate AI vs AI' did not open match setup")
		return
	_step("match setup open (spectate preset)")
	var slots: Array = setup._slots
	# Player 1: Scripted · easy. Player 2: Local LLM + the wanted model.
	var easy_idx := -1
	var llm_idx := -1
	for i in MatchSetup.CONTROLLERS.size():
		var c: Dictionary = MatchSetup.CONTROLLERS[i][1]
		if c.type == "scripted" and c.get("level", "") == "easy":
			easy_idx = i
		if c.type == "llm":
			llm_idx = i
	await _choose(slots[0].ctrl, easy_idx, "Player 1 controller")
	await _choose(slots[1].ctrl, llm_idx, "Player 2 controller")
	var model_ob: OptionButton = slots[1].model
	var model_idx := -1
	for i in setup._catalog.size():
		var cc: Dictionary = setup._catalog[i].controller
		if String(cc.get("model", "")) == want_model and String(cc.get("backend", "")) == "ollama":
			model_idx = i
			break
	if model_idx < 0:
		await _finish("model picker has no ollama entry for " + want_model)
		return
	var first_label := model_ob.get_item_text(0)
	# Pick another model first, then the wanted one, so the check exercises a real change.
	var detour := -1
	for i in setup._catalog.size():
		if i != model_idx and String(setup._catalog[i].controller.get("backend", "")) == "ollama":
			detour = i
			break
	if detour >= 0:
		await _choose(model_ob, detour, "Player 2 model (detour)")
	await _choose(model_ob, model_idx, "Player 2 model", true, "picker_2a_model_dropdown.png")
	var model_label := model_ob.get_item_text(model_ob.selected)
	var speed_idx := ["0.5x", "1x", "2x", "4x", "8x"].find(speed_label)
	if speed_idx >= 0:
		await _choose(setup._speed, speed_idx, "Speed")
	var note: String = slots[1].note.text
	_step("picker note: " + note.replace("\n", " | "))
	await _shot("picker_2_setup.png")
	var cfg: Dictionary = setup.build_config()
	var c1: Dictionary = cfg.players[1].controller
	if String(c1.get("model", "")) != want_model:
		problems.append("built config has model %s" % c1.get("model", "?"))
	var go := _button("START MATCH")
	if go == null:
		await _finish("no START MATCH button")
		return
	await _click(go)
	await _wait(1.0)
	var g: GameScreen = _find(root, func(n): return n is GameScreen) as GameScreen
	if g == null:
		await _finish("START MATCH did not open the game screen")
		return
	_step("match started: P1 %s vs P2 %s" % [JSON.stringify(g.config.players[0].controller), JSON.stringify(g.config.players[1].controller)])
	g.driver.decision.connect(func(p, info):
		if p == 1:
			decisions.append({"tick": int(info.get("tick", 0)), "latency_ms": int(info.get("latency_ms", 0)),
				"thinking": str(info.get("thinking", "")).substr(0, 200), "n_cmds": (info.get("commands", []) as Array).size()}))
	g.driver.thinking_partial.connect(func(p, text):
		if p == 1:
			partials += 1
			max_partial_len = maxi(max_partial_len, String(text).length()))
	var t0 := Time.get_ticks_msec()
	var shot_at := [20.0, 90.0, watch_s - 2.0]
	var si := 0
	while (Time.get_ticks_msec() - t0) / 1000.0 < watch_s and not g.driver.finished:
		await _wait(0.5)
		if si < shot_at.size() and (Time.get_ticks_msec() - t0) / 1000.0 >= shot_at[si]:
			await _shot("picker_%d_match_%ds.png" % [3 + si, int(shot_at[si])])
			si += 1
	if g.driver.finished:
		await _wait(1.0)
		await _shot("picker_6_game_over.png")
	# what the thinking panel shows for the LLM
	var texts := _find_all(g.hud, func(n): return n is RichTextLabel and n.is_visible_in_tree(), [])
	var panel_texts: Array = []
	for t in texts:
		var s: String = (t as RichTextLabel).get_parsed_text().strip_edges()
		if s != "":
			panel_texts.append(s.substr(0, 160))
	var obs: Dictionary = g.driver.obs_cache[1] if g.driver.obs_cache.size() > 1 else {}
	var own: Dictionary = obs.get("own", {})
	var units: Array = own.get("units", [])
	var army := 0
	var workers := 0
	for u in units:
		var n: int = (u.get("ids", []) as Array).size() if u.has("ids") else 1
		if u.get("type", "") == "worker":
			workers += n
		elif u.get("type", "") in ["infantry", "tank"]:
			army += n
	var rt := {"first_model_in_picker": first_label, "model_label": model_label,
		"llm_decisions": decisions.size(), "llm_commands": decisions.reduce(func(a, d): return a + int(d.n_cmds), 0),
		"avg_latency_ms": (decisions.reduce(func(a, d): return a + int(d.latency_ms), 0) / maxi(1, decisions.size())),
		"thinking_partials": partials, "max_partial_len": max_partial_len,
		"nonempty_thinking": decisions.filter(func(d): return String(d.thinking).strip_edges() != "").size(),
		"sample_thinking": decisions.slice(0, 6).map(func(d): return d.thinking),
		"panel_texts": panel_texts, "tick": int(g.driver.sim.tick) if g.driver.sim else -1,
		"finished": g.driver.finished, "llm_units": {"workers": workers, "army": army,
		"buildings": (own.get("buildings", []) as Array).size()}}
	if decisions.is_empty():
		problems.append("LLM made no decisions")
	_finish("", rt)


func _finish(err: String, extra: Dictionary = {}) -> void:
	if err != "":
		problems.append(err)
		await _shot("picker_error.png")
	var out := {"ok": err == "" and not decisions.is_empty(), "steps": steps, "problems": problems, "screens": shots}
	out.merge(extra)
	print(JSON.stringify(out))
	quit(0 if out.ok else 1)

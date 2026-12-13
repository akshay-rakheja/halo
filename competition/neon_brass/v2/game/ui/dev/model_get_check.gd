extends SceneTree
## DEV (#29): the match-setup "Get model" flow through the real buttons, against the in-process
## mock Ollama (ai/tests/mock_llm_server.gd), so nothing is downloaded:
##   1. installed detection: the tag the mock lists shows "Installed", another shows "Get model"
##   2. Get model -> streamed /api/pull progress on the bar, START is held while it runs,
##      then the slot is ready and the match config uses that tag
##   3. free-space guard: with the margin forced huge the pull is refused before contacting
##      the server, and the error is shown
##   4. Cancel stops a running pull
##   5. against the real local Ollama (if running): an installed tag reads "Installed"
## Prints {"model_get_check": "pass"|"fail", ...}; --out=<dir> saves screenshots.
##   godot --path game --resolution 1600x900 -s res://ui/dev/model_get_check.gd -- --out=/tmp/x

const Mock = preload("res://ai/tests/mock_llm_server.gd")
const HUGE := 1 << 62

var out_dir := ""
var checks := {}
var notes := {}
var _ms: MatchSetup
var _started := 0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			out_dir = a.substr(6)
	_run.call_deferred()


func _frames(n: int) -> void:
	for _i in n:
		await process_frame


func _shot(name: String) -> void:
	if out_dir == "" or DisplayServer.get_name() == "headless":
		return
	await _frames(2)
	DirAccess.make_dir_recursive_absolute(out_dir)
	root.get_texture().get_image().save_png(out_dir.path_join(name + ".png"))


func _choice(tag: String) -> int:
	for i in _ms._catalog.size():
		var ch: Dictionary = _ms._catalog[i]
		if str(ch.backend) == "ollama" and str(ch.entry.get("ollama", "")) == tag:
			return i
	return -1


func _select(slot: int, idx: int) -> void:
	var s: Dictionary = _ms._slots[slot]
	s.ctrl.select(4)          # Local LLM
	s.ctrl.item_selected.emit(4)
	s.model.select(idx)
	s.model.item_selected.emit(idx)


func _wait_state(idx: int, want: Array, max_frames: int = 1200) -> String:
	for _i in max_frames:
		var st := str(_ms.model_state(idx).status)
		if st in want:
			return st
		await process_frame
	return str(_ms.model_state(idx).status)


func _run() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.03, 0.03, 0.07)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_child(bg)
	var m = Mock.new()
	m.start()
	m.routes["/api/version"] = {"status": 200, "chunks": ['{"version":"0.0-mock"}']}
	m.routes["/api/tags"] = {"status": 200, "chunks": ['{"models":[{"name":"qwen3:4b"}]}']}
	var pull: Array = ['{"status":"pulling manifest"}\n']
	for k in 12:
		pull.append('{"status":"pulling 1a2b3c","total":815000000,"completed":%d}\n' % (k * 70000000))
	pull.append('{"status":"verifying sha256 digest"}\n')
	pull.append('{"status":"success"}\n')
	m.routes["/api/pull"] = {"status": 200, "type": "application/x-ndjson", "delay_frames": 6, "chunks": pull}

	_ms = MatchSetup.new()
	_ms.spectate_preset = true
	_ms.ollama_url_override = m.url()
	_ms.start.connect(func(_c): _started += 1)
	root.add_child(_ms)
	# The picker reorders (installed first) once detection finishes; look choices up after that.
	for _i in 600:
		if not _ms._backends.is_empty():
			break
		await process_frame
	var a := _choice("qwen3:4b")
	var b := _choice("gemma3:1b")
	var c := _choice("llama3.2:1b")
	var d := _choice("qwen3.5:0.8b")
	checks["catalog_choices_found"] = a >= 0 and b >= 0 and c >= 0 and d >= 0
	# Every installed choice (● in the list) comes before every one that needs a download.
	var ob: OptionButton = _ms._slots[1].model
	var seen_missing := false
	var order_ok := true
	for i in ob.item_count:
		var inst: bool = _ms._is_installed(_ms._catalog[i])
		order_ok = order_ok and not (inst and seen_missing) and (inst == ob.get_item_text(i).begins_with("●"))
		seen_missing = seen_missing or not inst
	checks["installed_listed_first"] = order_ok and _ms._is_installed(_ms._catalog[a]) and _ms._is_installed(_ms._catalog[0])
	notes["picker_top"] = ob.get_item_text(0) + " | " + ob.get_item_text(1) + " | " + ob.get_item_text(2)
	# 1. detection
	_select(1, a)
	checks["installed_detected"] = await _wait_state(a, ["ready"], 600) == "ready"
	checks["installed_hides_button"] = not _ms._slots[1].get_btn.visible
	_select(1, b)
	checks["missing_detected"] = await _wait_state(b, ["missing"]) == "missing"
	checks["get_button_shown"] = _ms._slots[1].get_btn.visible and _ms._slots[1].get_btn.text == "Get model"
	await _shot("model_get_missing")
	# 2. Get model through the button
	_ms._slots[1].get_btn.pressed.emit()
	var max_bar := 0.0
	var shot_taken := false
	var start_held := false
	for _i in 1500:
		await process_frame
		var st: Dictionary = _ms.model_state(b)
		if str(st.status) != "downloading":
			break
		max_bar = maxf(max_bar, _ms._slots[1].bar.value)
		if not shot_taken and _ms._slots[1].bar.value > 0.4:
			shot_taken = true
			_ms._start()
			start_held = _started == 0
			notes["progress_text"] = _ms._slots[1].get_status.text
			await _shot("model_get_progress")
	checks["progress_bar_moved"] = max_bar > 0.5
	checks["start_held_while_downloading"] = start_held
	checks["pull_ready"] = str(_ms.model_state(b).status) == "ready"
	checks["config_uses_tag"] = str(_ms.build_config().players[1].controller.get("model", "")) == "gemma3:1b"
	await _shot("model_get_done")
	# 3. free-space guard
	var pulls_before: int = m.requests.filter(func(q): return q.path == "/api/pull").size()
	_ms.min_free_override = HUGE
	_select(1, c)
	_ms._slots[1].get_btn.pressed.emit()
	await _wait_state(c, ["error"], 600)
	var err := str(_ms.model_state(c).get("msg", ""))
	notes["space_error"] = err
	checks["space_guard_refuses"] = err.contains("not enough disk space")
	checks["space_guard_no_request"] = m.requests.filter(func(q): return q.path == "/api/pull").size() == pulls_before
	checks["retry_button"] = _ms._slots[1].get_btn.text == "Retry"
	await _shot("model_get_no_space")
	_ms.min_free_override = -1
	# 4. cancel
	_select(1, d)
	_ms._slots[1].get_btn.pressed.emit()
	await _frames(20)
	checks["cancel_label"] = _ms._slots[1].get_btn.text == "Cancel"
	_ms._slots[1].get_btn.pressed.emit()
	var cs := await _wait_state(d, ["error", "ready"], 600)
	notes["cancel_msg"] = str(_ms.model_state(d).get("msg", ""))
	checks["cancel_stops"] = cs == "error" and notes.cancel_msg.begins_with("Cancelled")
	_ms.queue_free()
	m.stop()
	await _frames(4)
	# 5. the real local Ollama (skipped when it is not running)
	var real := MatchSetup.new()
	root.add_child(real)
	_ms = real
	await _wait_state(0, ["ready", "missing", "unavailable"], 600)
	var ol: Dictionary = real._backends.get("ollama", {})
	if ol.get("running", false) and not ol.get("models", []).is_empty():
		var tag := str(ol.models[0])
		var idx := _choice(tag.trim_suffix(":latest"))
		if idx >= 0:
			_select(1, idx)
			checks["real_ollama_installed"] = str(real.model_state(idx).status) == "ready"
			notes["real_ollama_tag"] = tag
	else:
		notes["real_ollama"] = "not running; skipped"
	var ok := true
	for k in checks:
		ok = ok and bool(checks[k])
	print(JSON.stringify({"model_get_check": "pass" if ok else "fail", "checks": checks, "notes": notes}))
	quit(0 if ok else 1)

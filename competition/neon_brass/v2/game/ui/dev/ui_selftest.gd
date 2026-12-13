extends Node
## DEV: drives a live GameScreen with synthetic mouse/keyboard events and checks the
## resulting §5 commands. Run:
##   godot --path game -- --play --ui-selftest[=<screenshot.png>]
## Prints one JSON line {"ui_selftest": "pass"|"fail", "checks": {...}} and quits (exit 0/1).

var g: GameScreen
var out_png := ""
## --ui-e2e: after the input checks, play on (HQ/barracks train via Q, army attack-moves at
## the enemy HQ every 20 s game time) at 16x until the match ends; check end screen + replay/trace on disk.
var e2e := false
var checks := {}
var submitted: Array = []

func _ready() -> void:
	_run.call_deferred()

func _wait(sec: float) -> void:
	await get_tree().create_timer(sec).timeout

func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame

func _mouse(btn: MouseButton, pos: Vector2, pressed: bool, shift := false) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = btn
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	e.shift_pressed = shift
	get_viewport().push_input(e, true)

func _move(pos: Vector2, btn_mask := 0) -> void:
	var e := InputEventMouseMotion.new()
	e.position = pos
	e.global_position = pos
	e.button_mask = btn_mask
	get_viewport().push_input(e, true)
	Input.warp_mouse(pos)

func _click(pos: Vector2, btn := MOUSE_BUTTON_LEFT, shift := false) -> void:
	_move(pos)
	await _frames(1)
	_mouse(btn, pos, true, shift)
	await _frames(1)
	_mouse(btn, pos, false, shift)
	await _frames(2)

func _key(k: Key, ctrl := false) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = k
		e.physical_keycode = k
		e.pressed = pressed
		e.ctrl_pressed = ctrl
		get_viewport().push_input(e, true)
		await _frames(1)

func _own(type: String) -> Array:
	var out: Array = []
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.owner_id == g.local_player and v.type == type:
			out.append(id)
	return out

func _sp(id: int) -> Vector2:
	var v: EntityVisual = g.world.visuals[id]
	return g.world.cam.camera.unproject_position(v.global_position + Vector3(0, 0.3, 0))

func _tools() -> Array:
	return submitted.map(func(s): return str(s.cmd.tool) + (":ok" if s.r.get("ok", false) else ":" + str(s.r.get("error", "?"))))

func _play_to_end() -> void:
	g.driver.set_speed(16.0)
	var enemy_hq := Vector2(56, 56)
	var starts: Array = g.world.map.get("starts", [])
	if starts.size() > 1 - g.local_player:
		enemy_hq = Vector2(float(starts[1 - g.local_player].x), float(starts[1 - g.local_player].y))
	var t_end := Time.get_ticks_msec() + 300000
	var next_push := 0
	var pushes := 0
	while not g._ended and Time.get_ticks_msec() < t_end:
		if int(g.sim.tick) >= next_push:
			next_push = int(g.sim.tick) + 400
			# human macro through the same UI paths: HQ -> Q (worker), army -> attack-move
			var hq := _own("hq")
			if not hq.is_empty():
				g.selection = [hq[0]]
				await _key(KEY_Q)
			var army: Array = []
			for id in g.world.visuals:
				var v: EntityVisual = g.world.visuals[id]
				if v.owner_id == g.local_player and v.kind == "unit" and v.type != "worker":
					army.append(id)
			for b in _own("barracks"):
				g.selection = [b]
				await _key(KEY_Q)
			if not army.is_empty():
				g.selection = army
				g.world.set_selected(army)
				# same submit path the A + click handler uses (target off-screen, so no click)
				g._submit({"tool": "attack_move", "units": army, "x": enemy_hq.x, "y": enemy_hq.y})
				pushes += 1
		await _wait(0.25)
	checks["match_ended"] = g._ended
	checks["end_screen_visible"] = g.hud._end_panel.visible
	var rp: String = g.driver.runner.replay_path
	checks["replay_written"] = FileAccess.file_exists(rp)
	checks["trace_written"] = FileAccess.file_exists(g.driver.runner.trace_path)
	print(JSON.stringify({"ui_e2e": {"winner": int(g.sim.winner()), "ticks": int(g.sim.tick), "army_pushes": pushes, "replay": rp, "trace": g.driver.runner.trace_path}}))
	await _wait(1.0)

func _run() -> void:
	await _wait(1.0)
	g = get_parent().get_children().filter(func(c): return c is GameScreen).front()
	g.driver.human_result.connect(func(cmd, r): submitted.append({"cmd": cmd, "r": r}))
	g.world.cam.edge_scroll = false
	await _key(KEY_HOME)
	await _wait(0.4)
	g.world.cam.dist = 20.0
	g.world.cam._target_dist = 20.0
	await _wait(0.5)
	# 1) box-select workers
	var workers := _own("worker")
	var r := Rect2(_sp(workers[0]), Vector2.ZERO)
	for w in workers:
		r = r.expand(_sp(w))
	r = r.grow(24)
	_move(r.position)
	await _frames(1)
	_mouse(MOUSE_BUTTON_LEFT, r.position, true)
	await _frames(1)
	_move(r.get_center(), MOUSE_BUTTON_MASK_LEFT)
	await _frames(1)
	_move(r.end, MOUSE_BUTTON_MASK_LEFT)
	await _frames(1)
	_mouse(MOUSE_BUTTON_LEFT, r.end, false)
	await _frames(3)
	var sel_ok := g.selection.size() == workers.size() and g.selection.all(func(i): return i in workers)
	checks["box_select_workers"] = sel_ok
	# 2) right-click a brass node -> gather
	var node := -1
	var bd := 1e9
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.kind == "resource":
			var d := v.position.distance_to(g.world.visuals[workers[0]].position)
			if d < bd:
				bd = d
				node = id
	if node >= 0:
		await _click(_sp(node) + Vector2(0, -6), MOUSE_BUTTON_RIGHT)
	checks["right_click_gather"] = submitted.any(func(s): return s.cmd.tool == "gather" and s.r.get("ok", false))
	# 3) control group: ctrl+1, deselect, 1 recalls
	await _key(KEY_1, true)
	var empty := Vector2(300, 500)
	for off in [Vector2(-5, -3), Vector2(-6, 2), Vector2(4, 4), Vector2(-3, 5), Vector2(6, -2)]:
		var sp: Vector2 = g.world.cam.tile_to_screen(g.world.cam.focus_tile() + off)
		if sp.x > 20 and sp.x < 1150 and sp.y > 60 and sp.y < 640 and g.world.entity_at_screen(sp) < 0:
			empty = sp
			break
	await _click(empty)
	var cleared := g.selection.is_empty()
	await _key(KEY_1)
	checks["deselect_click"] = cleared
	checks["control_group_recall"] = g.selection.size() == workers.size()
	checks["group_tool_sent"] = submitted.any(func(s): return s.cmd.tool == "group")
	# 4) build placement ghost: B then click a free spot near HQ
	await _key(KEY_B)
	checks["build_mode_entered"] = g.mode == "build"
	var hq: int = _own("hq")[0]
	var hqv: EntityVisual = g.world.visuals[hq]
	var placed := false
	for off in [Vector2(5, 0), Vector2(0, 5), Vector2(5, 5), Vector2(-5, 0), Vector2(0, -5), Vector2(6, -3)]:
		var t: Vector2 = Vector2(hqv.position.x, hqv.position.z) + off
		var sp := g.world.cam.tile_to_screen(t)
		_move(sp)
		await _frames(2)
		var gt = g._ghost_tile(sp)
		if gt != null and g._placement_ok(gt):
			await _click(sp)
			placed = true
			break
	checks["build_placed"] = placed and submitted.any(func(s): return s.cmd.tool == "build" and s.r.get("ok", false))
	await _wait(1.0)
	checks["building_visible"] = not _own("barracks").is_empty()
	# 5) select HQ by clicking it, Q trains a worker
	await _click(_sp(hq))
	checks["click_select_hq"] = g.selection == [hq]
	await _key(KEY_Q)
	checks["train_hotkey"] = submitted.any(func(s): return s.cmd.tool == "train" and s.r.get("ok", false))
	# 6) right-click ground with building selected -> rally
	await _click(g.world.cam.tile_to_screen(Vector2(hqv.position.x + 3, hqv.position.z + 3)), MOUSE_BUTTON_RIGHT)
	checks["rally"] = submitted.any(func(s): return s.cmd.tool == "set_rally" and s.r.get("ok", false))
	# 7) re-select workers (group 1), A + click = attack_move; S = stop
	await _key(KEY_1)
	await _key(KEY_A)
	checks["amove_mode"] = g.mode == "attack_move"
	await _click(g.world.cam.tile_to_screen(g.world.cam.focus_tile() + Vector2(2, -2)))
	checks["attack_move"] = submitted.any(func(s): return s.cmd.tool == "attack_move" and s.r.get("ok", false))
	await _key(KEY_S)
	checks["stop"] = submitted.any(func(s): return s.cmd.tool == "stop")
	# 8) pause + speed
	var sp0 := g.driver.speed
	await _key(KEY_EQUAL)
	checks["speed_up"] = g.driver.speed > sp0
	await _key(KEY_P)
	var t0 := int(g.sim.tick)
	await _wait(0.5)
	checks["pause_holds_tick"] = int(g.sim.tick) == t0
	await _key(KEY_P)
	await _wait(0.5)
	checks["unpause_advances"] = int(g.sim.tick) > t0
	await _key(KEY_1)
	await _wait(0.3)
	if e2e:
		await _play_to_end()
	if out_png != "":
		get_viewport().get_texture().get_image().save_png(out_png)
	var ok := checks.values().all(func(v): return v)
	print(JSON.stringify({"ui_selftest": "pass" if ok else "fail", "checks": checks, "commands": _tools()}))
	get_tree().quit(0 if ok else 1)

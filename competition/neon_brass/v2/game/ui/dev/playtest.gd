extends Node
## DEV: plays a whole human-vs-scripted match through the real UI: synthetic mouse clicks on
## the world, the command card buttons and the minimap, plus hotkeys. Nothing is submitted
## directly. Saves screenshots of the key moments and prints one JSON summary with every
## failed command and UI problem it noticed. Run:
##   godot --path game -- --play --playtest=<out_dir> [--playtest-speed=4]

var g: GameScreen
var out_dir := ""
var speed := 4.0
var log_lines: Array = []
var problems: Array = []
var results: Array = []
var shots: Array = []
var _shot_n := 0

func _ready() -> void:
	_run.call_deferred()

# ------------------------------------------------------------------ input helpers
func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame

func _wait(sec: float) -> void:
	await get_tree().create_timer(sec).timeout

func _move(pos: Vector2) -> void:
	var e := InputEventMouseMotion.new()
	e.position = pos
	e.global_position = pos
	get_viewport().push_input(e, true)
	Input.warp_mouse(pos)

func _button(btn: MouseButton, pos: Vector2, pressed: bool, shift := false, dbl := false) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = btn
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	e.shift_pressed = shift
	e.double_click = dbl
	get_viewport().push_input(e, true)

func _click(pos: Vector2, btn := MOUSE_BUTTON_LEFT, shift := false) -> void:
	_move(pos)
	await _frames(2)
	_button(btn, pos, true, shift)
	await _frames(1)
	_button(btn, pos, false, shift)
	await _frames(3)

func _key(k: Key, ctrl := false) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = k
		e.physical_keycode = k
		e.pressed = pressed
		e.ctrl_pressed = ctrl
		get_viewport().push_input(e, true)
		await _frames(1)

func _shot(name: String) -> void:
	if out_dir == "":
		return
	await _frames(2)
	_shot_n += 1
	var p := "%s/%02d_%s.png" % [out_dir, _shot_n, name]
	get_viewport().get_texture().get_image().save_png(p)
	shots.append(p)

func _note(t: String) -> void:
	log_lines.append("%s %s" % [g._clock(int(g.sim.tick)), t])

func _problem(t: String) -> void:
	if not t in problems:
		problems.append(t)
		_note("PROBLEM " + t)

# ------------------------------------------------------------------ world helpers
func _own(type: String, done := false) -> Array:
	var out: Array = []
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.owner_id == g.local_player and v.type == type and not v.last_known:
			if done and float(v.data.get("progress", 1.0)) < 1.0:
				continue
			out.append(id)
	return out

func _sp(id: int) -> Vector2:
	var v: EntityVisual = g.world.visuals[id]
	return g.world.cam.camera.unproject_position(v.global_position + Vector3(0, v.height * 0.5, 0))

func _in_world_area(p: Vector2) -> bool:
	# not under the HUD (top bar, bottom panels, thinking panel)
	return p.x > 10 and p.x < 1170 and p.y > 50 and p.y < 655

func _brass() -> int:
	return int(g.driver.obs_cache[g.local_player].get("resources", {}).get("brass", 0))

func _pop() -> Array:
	var r: Dictionary = g.driver.obs_cache[g.local_player].get("resources", {})
	return [int(r.get("pop", 0)), int(r.get("pop_cap", 40))]

## Make sure `id` is on screen (minimap click like a player would), return its screen point.
func _show(id: int) -> Variant:
	if not g.world.visuals.has(id):
		return null
	var p := _sp(id)
	if _in_world_area(p):
		return p
	var v: EntityVisual = g.world.visuals[id]
	await _click(_mini_point(Vector2(v.position.x, v.position.z)))
	await _frames(3)
	if not g.world.visuals.has(id):
		return null
	p = _sp(id)
	if not _in_world_area(p):
		_problem("minimap jump left the target outside the free screen area")
		return null
	return p

func _mini_point(tile: Vector2) -> Vector2:
	var mm := g.hud.minimap
	return mm.get_global_rect().position + tile * mm._scale()

func _cmd_button(label_part: String) -> Button:
	for b in g.hud._cmd_grid.get_children():
		if b is Button and not b.is_queued_for_deletion() and str(b.text).to_lower().contains(label_part.to_lower()):
			return b
	return null

func _press_cmd(label_part: String) -> bool:
	await _frames(2)
	g._update_selection_hud()
	await _frames(2)
	var b := _cmd_button(label_part)
	if b == null:
		return false
	if b.disabled:
		return false
	await _click(b.get_global_rect().get_center())
	return true

func _select(id: int) -> bool:
	var p = await _show(id)
	if p == null:
		return false
	await _click(p)
	if g.selection != [id]:
		# try the base of the model (picking is on the footprint)
		var v: EntityVisual = g.world.visuals.get(id)
		if v:
			await _click(g.world.cam.camera.unproject_position(v.global_position))
	if g.selection != [id]:
		var got: Array = g.selection.map(func(i): return g.world.visuals[i].type if g.world.visuals.has(i) else "?")
		_problem("click on own %s didn't select it (got %s)" % [g.world.visuals[id].type if g.world.visuals.has(id) else "gone", str(got)])
		return false
	return true

func _nearest_brass(from: Vector3) -> int:
	var best := -1
	var bd := 1e9
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.kind == "resource" and int(v.data.get("amount", 1)) > 0:
			var d := v.position.distance_to(from)
			if d < bd:
				bd = d
				best = id
	return best

# ------------------------------------------------------------------ play
func _run() -> void:
	await _wait(1.0)
	g = get_parent().get_children().filter(func(c): return c is GameScreen).front()
	g.driver.human_result.connect(func(cmd, r):
		results.append({"tool": str(cmd.get("tool", "")), "ok": bool(r.get("ok", false)), "error": str(r.get("error", ""))})
		if not bool(r.get("ok", false)):
			_note("command %s failed: %s" % [cmd.get("tool", ""), r.get("error", "")]))
	g.world.cam.edge_scroll = false
	AudioManager.start_meter()
	await _shot("start")
	await _key(KEY_F1)
	await _shot("f1_controls")
	await _key(KEY_F1)
	if g.hud.any_modal_open():
		_problem("F1 didn't close the controls overlay")
	# opening: workers to brass (they start idle?)
	var idle := _own("worker").filter(func(i): return str(g.world.visuals[i].data.get("state", "")) == "idle")
	if not idle.is_empty():
		_note("%d workers idle at start" % idle.size())
	# speed up like a player: + twice
	while g.driver.speed < speed:
		await _key(KEY_EQUAL)
	var t_end := Time.get_ticks_msec() + 420000
	var did_ghost_shot := false
	var did_train_shot := false
	var did_army_shot := false
	var pushes := 0
	var last_push_tick := -10000
	while not g._ended and Time.get_ticks_msec() < t_end:
		# 1) idle workers -> nearest brass ('.' then right-click node)
		for i in 3:
			var idles := _own("worker").filter(func(i2): return str(g.world.visuals[i2].data.get("state", "")) == "idle")
			if idles.is_empty():
				break
			await _key(KEY_PERIOD)
			await _frames(2)
			if g.selection.size() != 1:
				_problem("'.' didn't select an idle worker")
				break
			var w: int = g.selection[0]
			var node := _nearest_brass(g.world.visuals[w].position)
			if node < 0:
				break
			var np = await _show(node)
			if np == null:
				break
			await _click(np, MOUSE_BUTTON_RIGHT)
		# 2) buildings: barracks first, then a factory, then a second barracks
		var want := ""
		var nb := _own("barracks").size()
		var nf := _own("factory").size()
		if nb == 0 and _brass() >= GameData.cost("barracks", g.factions[g.local_player]):
			want = "barracks"
		elif nb >= 1 and nf == 0 and not _own("barracks", true).is_empty() and _brass() >= GameData.cost("factory", g.factions[g.local_player]) + 40:
			want = "factory"
		elif nb == 1 and nf == 1 and _brass() >= GameData.cost("barracks", g.factions[g.local_player]) + 150:
			want = "barracks"
		if want != "":
			var workers := _own("worker")
			if not workers.is_empty() and await _select(workers[0]):
				await _key(KEY_B if want == "barracks" else KEY_F)
				if g.mode != "build":
					_problem("%s hotkey didn't enter build mode" % want)
				else:
					var hq := _own("hq")
					var c := Vector2(g.world.visuals[hq[0]].position.x, g.world.visuals[hq[0]].position.z) if not hq.is_empty() else g.world.cam.focus_tile()
					var placed := false
					for r in [5.5, 7.0, 8.5, 10.0]:
						for a in 12:
							var t: Vector2 = c + Vector2.from_angle(a * TAU / 12.0 + r) * r
							var sp := g.world.cam.tile_to_screen(t)
							if not _in_world_area(sp):
								continue
							_move(sp)
							await _frames(2)
							var gt = g._ghost_tile(sp)
							if gt != null and g._placement_ok(gt):
								if not did_ghost_shot:
									did_ghost_shot = true
									await _shot("build_ghost")
								await _click(sp)
								placed = true
								break
						if placed:
							break
					if not placed:
						_problem("no valid %s spot found on screen near the HQ" % want)
						await _key(KEY_ESCAPE)
					else:
						_note("placed " + want)
		# 3) HQ trains workers up to 16 (click HQ, click the card button)
		var pop := _pop()
		if _own("worker").size() < 16 and _brass() >= 50 and pop[0] < pop[1]:
			var hq := _own("hq")
			if not hq.is_empty() and await _select(hq[0]):
				var q: Array = g._own_building_obs(hq[0]).get("queue", [])
				if q.size() < 2:
					if not await _press_cmd(GameData.display_name("worker", g.factions[g.local_player])):
						_problem("HQ command card had no enabled worker button")
		# 4) barracks / factory train (button), rally toward the HQ front
		for bt in ["barracks", "factory"]:
			for b in _own(bt, true):
				if _brass() < 60 or _pop()[0] >= _pop()[1]:
					break
				var q: Array = g._own_building_obs(b).get("queue", [])
				if q.size() >= 2:
					continue
				if await _select(b):
					var unit := "infantry" if bt == "barracks" else "tank"
					if await _press_cmd(GameData.display_name(unit, g.factions[g.local_player])):
						if not did_train_shot:
							did_train_shot = true
							await _frames(4)
							await _shot("training_" + bt)
		# 5) army: when big enough, double-click one to grab all on screen, A + minimap click on the enemy HQ
		var army := []
		for id in g.world.visuals:
			var v: EntityVisual = g.world.visuals[id]
			if v.owner_id == g.local_player and v.kind == "unit" and v.type != "worker" and not v.last_known:
				army.append(id)
		var need := 8 if pushes == 0 else 5
		if army.size() >= need and int(g.sim.tick) - last_push_tick > 600:
			var lead: int = army[0]
			var p = await _show(lead)
			if p != null:
				await _click(p)
				await _frames(2)
				_move(p)
				await _frames(1)
				_button(MOUSE_BUTTON_LEFT, p, true, false, true)
				await _frames(1)
				_button(MOUSE_BUTTON_LEFT, p, false)
				await _frames(3)
				var got := g._own_units_selected().size()
				if got <= 1:
					_problem("double-click on a unit didn't select others of its type")
				await _key(KEY_A)
				if g.mode != "attack_move":
					_problem("A didn't enter attack-move with army selected")
				var ehq := Vector2(48, 48)
				var starts: Array = g.world.map.get("starts", [])
				if starts.size() > 1:
					ehq = Vector2(float(starts[1 - g.local_player].x), float(starts[1 - g.local_player].y))
				await _click(_mini_point(ehq))
				var ok: bool = results.size() > 0 and results[-1].tool == "attack_move" and results[-1].ok
				if not ok:
					_problem("A + minimap click didn't issue an attack-move")
				pushes += 1
				last_push_tick = int(g.sim.tick)
				_note("attack-move #%d with %d units" % [pushes, got])
				if not did_army_shot:
					did_army_shot = true
					await _shot("army_selected")
		# 6) watch the fight: follow the army via Space (last alert) occasionally
		if pushes > 0 and randf() < 0.3 and not army.is_empty() and g.world.visuals.has(army[0]):
			var v0: EntityVisual = g.world.visuals[army[0]]
			g.look_at_tile(Vector2(v0.position.x, v0.position.z))
			if int(g.sim.tick) % 1200 < 200:
				await _shot("fight_%d" % (int(g.sim.tick) / 20))
		await _wait(0.4)
	await _wait(1.5)
	await _shot("end_screen")
	var fails := results.filter(func(r): return not r.ok)
	var by_tool := {}
	for r in results:
		by_tool[r.tool] = int(by_tool.get(r.tool, 0)) + 1
	print(JSON.stringify({"playtest": {"ended": g._ended, "winner": int(g.sim.winner()), "local": g.local_player,
		"clock": g._clock(int(g.sim.tick)), "end_panel": g.hud._end_panel.visible, "commands": by_tool,
		"failed": fails.map(func(r): return r.tool + ":" + r.error), "problems": problems, "shots": shots, "log": log_lines}}))
	await _wait(2.0)   # let the result music / announcer play into the meter
	print(JSON.stringify({"audio": AudioManager.report(), "audio_driver": AudioServer.get_driver_name() if AudioServer.has_method("get_driver_name") else "", "output_latency": AudioServer.get_output_latency()}))
	get_tree().quit()

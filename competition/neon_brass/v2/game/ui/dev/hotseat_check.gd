extends Node
## DEV (#20): hotseat through real input. Both players human; F4 hands over (screen hidden,
## match paused), Enter takes the seat, then P2 selects its own HQ by clicking it and trains a
## worker with Q, then hands back to P1. Prints {"hotseat_check": "pass"|"fail", ...}, quits.
##   godot --path game -- --play --p1=human --hotseat-check[=<dir for screenshots>]

var out_dir := ""
var checks := {}
var notes := {}
var g: GameScreen
var submitted: Array = []

func _ready() -> void:
	_run.call_deferred()

func _frames(n: int) -> void:
	for _i in n:
		await get_tree().process_frame

func _wait(s: float) -> void:
	await get_tree().create_timer(s).timeout

func _shot(name: String) -> void:
	if out_dir == "":
		return
	await _frames(2)
	DirAccess.make_dir_recursive_absolute(out_dir)
	get_viewport().get_texture().get_image().save_png(out_dir.path_join(name + ".png"))

func _mouse(btn: MouseButton, pos: Vector2, pressed: bool) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = btn
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	get_viewport().push_input(e, true)

func _click(pos: Vector2) -> void:
	var m := InputEventMouseMotion.new()
	m.position = pos
	m.global_position = pos
	get_viewport().push_input(m, true)
	await _frames(1)
	_mouse(MOUSE_BUTTON_LEFT, pos, true)
	await _frames(1)
	_mouse(MOUSE_BUTTON_LEFT, pos, false)
	await _frames(2)

func _key(k: Key) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = k
		e.physical_keycode = k
		e.pressed = pressed
		get_viewport().push_input(e, true)
		await _frames(1)

func _brass(p: int) -> int:
	return int(g.driver.obs_cache[p].get("resources", {}).get("brass", 0))

func _visible_hq(owner: int) -> int:
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.type == "hq" and v.owner_id == owner and not v.last_known:
			return id
	return -1

func _run() -> void:
	while g == null:
		await _frames(1)
		var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
		if not gs.is_empty() and gs[0].world != null:
			g = gs[0]
	g.driver.human_result.connect(func(cmd, r): submitted.append({"cmd": cmd, "r": r}))
	await _wait(2.0)
	checks["hotseat_detected"] = g.hotseat and g.local_player == 0
	checks["p1_sees_own_hq_not_p2"] = _visible_hq(0) >= 0 and _visible_hq(1) < 0
	# both seats' starting workers were sent to brass (P2's from its own view): income for both
	var b0 := [_brass(0), _brass(1)]
	await _wait(12.0)
	var b1 := [_brass(0), _brass(1)]
	notes["brass_p1_p2_at_2s_and_14s"] = [b0, b1]
	checks["p2_economy_started"] = b1[1] > b0[1] and b1[0] > b0[0]
	# hand over
	await _key(KEY_F4)
	checks["handover_shown"] = g.handover_showing()
	checks["paused_during_handover"] = g.driver.paused
	var t0 := int(g.sim.tick)
	await _wait(1.0)
	checks["tick_frozen"] = int(g.sim.tick) == t0
	await _key(KEY_Q)    # ignored while the handover screen is up
	checks["input_blocked"] = g.handover_showing() and g.local_player == 0
	await _shot("hotseat_handover")
	await _key(KEY_ENTER)
	await _frames(3)
	checks["p2_seated"] = g.local_player == 1 and g.world.local_player == 1 and not g.handover_showing() and not g.driver.paused
	checks["p2_sees_own_hq_not_p1"] = _visible_hq(1) >= 0 and _visible_hq(0) < 0
	# P2 plays through the UI: click own HQ, Q trains a worker
	await _wait(0.5)
	var hq := _visible_hq(1)
	if hq >= 0:
		var hv: EntityVisual = g.world.visuals[hq]
		await _click(g.world.cam.tile_to_screen(Vector2(hv.position.x, hv.position.z), hv.height * 0.5))
		checks["p2_selects_own_hq"] = g.selection == [hq]
		await _key(KEY_Q)
		await _frames(3)
		var tr: Array = submitted.filter(func(s): return s.cmd.tool == "train")
		checks["p2_train_accepted"] = not tr.is_empty() and tr[-1].r.get("ok", false)
	await _shot("hotseat_p2")
	# and back to P1, whose camera comes back
	await _key(KEY_F4)
	await _key(KEY_SPACE)
	await _frames(3)
	checks["back_to_p1"] = g.local_player == 0 and _visible_hq(0) >= 0 and _visible_hq(1) < 0 and g.selection.is_empty()
	var ok := true
	for k in checks:
		ok = ok and bool(checks[k])
	print(JSON.stringify({"hotseat_check": "pass" if ok else "fail", "checks": checks, "notes": notes}))
	get_tree().quit()

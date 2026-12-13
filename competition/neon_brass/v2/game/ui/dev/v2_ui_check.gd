extends Node
## DEV (#50): the ruleset v2 HUD through real input against the real v2 sim. Run once per faction:
##   godot --path game --resolution 1600x900 -- --play --ruleset=v2 --v2-ui-check[=<dir>]
##   godot --path game --resolution 1600x900 -- --play --ruleset=v2 --f0=suits --f1=hackers --v2-ui-check[=<dir>]
## The sim's TEST-ONLY helpers (debug_set_brass, debug_spawn) skip the economy: brass, finished
## barracks / factory / lab, a few units. Every command is then given through clicks, hotkeys and
## command-card buttons, so it reaches the sim through GameScreen._submit -> Sim.submit.
## Checks: pop shows "(max N)"; the worker card lists depot / turret / lab (+ sensor for Hackers)
## and says why the turret is disabled; E places a depot; T shows the anchor rings, refuses a spot
## outside them with the reason and places one inside; lab card research start, cancel from the
## queue, doctrine lock, research_done toast; V trains the second unit; pop-cap reason names the
## depot; Hackers: N places a sensor, Overclock unlocks J = jam on the enemy HQ; Suits: X + click
## sweeps, Drone Wing unlocks the drone; a mast is captured (alert) and its selection panel shows.
## Prints {"v2_ui_check": "pass"|"fail", "faction": ..., "checks": {...}, "commands": [...]}, quits.

var out_dir := ""
var g: GameScreen
var p := 0
var fac := "hackers"
var checks := {}
var notes := {}
var submitted: Array = []
var alerts: Array = []
var hud_actions: Array = []

func _ready() -> void:
	_run.call_deferred()

func _process(_delta: float) -> void:
	if g == null or g.hud == null:
		return
	for l in g.hud._alerts.get_children():
		var t := str(l.get("text"))
		if not t in alerts:
			alerts.append(t)

func _wait(sec: float) -> void:
	await get_tree().create_timer(sec).timeout

func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame

func _shot(name: String) -> void:
	if out_dir == "":
		return
	await _frames(2)
	DirAccess.make_dir_recursive_absolute(out_dir)
	get_viewport().get_texture().get_image().save_png(out_dir.path_join("%s_%s.png" % [fac, name]))

func _mouse(btn: MouseButton, pos: Vector2, pressed: bool) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = btn
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	get_viewport().push_input(e, true)

func _move(pos: Vector2) -> void:
	var e := InputEventMouseMotion.new()
	e.position = pos
	e.global_position = pos
	get_viewport().push_input(e, true)
	Input.warp_mouse(pos)

func _click(pos: Vector2, btn := MOUSE_BUTTON_LEFT) -> void:
	_move(pos)
	await _frames(2)
	_mouse(btn, pos, true)
	await _frames(1)
	_mouse(btn, pos, false)
	await _frames(3)

func _key(k: Key) -> void:
	for pressed in [true, false]:
		var e := InputEventKey.new()
		e.keycode = k
		e.physical_keycode = k
		e.pressed = pressed
		get_viewport().push_input(e, true)
		await _frames(1)

func _own(type: String) -> Array:
	var out: Array = []
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.owner_id == p and v.type == type and not v.last_known:
			out.append(id)
	return out

func _tile(id: int) -> Vector2:
	var v: EntityVisual = g.world.visuals[id]
	return Vector2(v.position.x, v.position.z)

func _sp(id: int) -> Vector2:
	var v: EntityVisual = g.world.visuals[id]
	return g.world.cam.camera.unproject_position(v.global_position + Vector3(0, 0.3, 0))

func _look(t: Vector2) -> void:
	g.world.cam.focus(t)
	await _frames(4)

## Look at an entity and click it.
func _select(id: int) -> void:
	await _look(_tile(id))
	await _click(_sp(id))
	await _wait(0.35)   # command card / selection panel refresh

func _obs() -> Dictionary:
	return g.sim.observe(p)

func _brass(v := 8000) -> void:
	g.sim.debug_set_brass(p, v)

## An accepted submit of `tool` whose command has every key/value in `fields`.
func _ok(tool: String, fields := {}) -> bool:
	for s in submitted:
		if str(s.cmd.get("tool", "")) != tool or not bool(s.r.get("ok", false)):
			continue
		var m := true
		for k in fields:
			if str(s.cmd.get(k, "")) != str(fields[k]):
				m = false
		if m:
			return true
	return false

func _cmd(id: String, arg: Variant = null) -> Dictionary:
	for c in g.hud.commands:
		if str(c.get("id", "")) == id and (arg == null or str(c.get("arg", "")) == str(arg)):
			return c
	return {}

## Click the command-card button for (id, arg). False when it isn't on the card.
func _press(id: String, arg: Variant = null) -> bool:
	var i := -1
	for k in g.hud.commands.size():
		var c: Dictionary = g.hud.commands[k]
		if str(c.get("id", "")) == id and (arg == null or str(c.get("arg", "")) == str(arg)):
			i = k
	if i < 0:
		return false
	var live := g.hud._cmd_grid.get_children().filter(func(n): return not n.is_queued_for_deletion())
	if i >= live.size():
		return false
	var b: Button = live[i]
	await _click(b.get_global_rect().get_center())
	await _wait(0.3)
	return true

func _sel_texts() -> String:
	var out := ""
	for n in g.hud._sel_box.find_children("*", "", true, false):
		if n is Label or n is Button:
			out += str(n.text) + " | "
	return out

## The selection panel's queue button whose text starts with `label`.
func _queue_button(label: String) -> Button:
	for n in g.hud._sel_box.find_children("*", "Button", true, false):
		if str(n.text).begins_with(label) and not n.is_queued_for_deletion():
			return n
	return null

## Nearest valid top-left tile for `type` around `near` (centre distance >= rmin).
func _spot(type: String, near: Vector2, rmin := 3.0) -> Vector2i:
	var fp := GameData.footprint(type)
	var best := Vector2i(-1, -1)
	var bd := 1e9
	for dy in range(-14, 15):
		for dx in range(-14, 15):
			var t := Vector2i(int(near.x) + dx, int(near.y) + dy)
			var d := (Vector2(t) + Vector2.ONE * fp * 0.5).distance_to(near)
			if d < rmin or d >= bd:
				continue
			if str(g.sim.placement_error(p, type, t.x, t.y)) == "":
				bd = d
				best = t
	return best

## Open and explored for this player (the sim's own grids).
func _free(t: Vector2i) -> bool:
	var W := int(g.world.W)
	if t.x < 0 or t.y < 0 or t.x >= W or t.y >= int(g.world.H):
		return false
	var k := t.y * W + t.x
	return int(g.sim.block[k]) == 0 and int(g.sim.players[p].explored[k]) != 0

func _spawn_bld(type: String, near: Vector2) -> int:
	var t := _spot(type, near, 5.0)
	if t.x < 0:
		notes["no_spot_" + type] = true
		return -1
	return int(g.sim.debug_spawn(p, type, t.x, t.y))

## Build mode is on: hover the ghost over top-left tile `t`, then click.
func _place(t: Vector2i, type: String) -> bool:
	var fp := GameData.footprint(type)
	var c := Vector2(t) + Vector2.ONE * fp * 0.5
	await _look(c)
	var sp := g.world.cam.tile_to_screen(c)
	_move(sp)
	await _frames(3)
	var gt = g._ghost_tile(sp)
	if gt == null or gt != t:
		notes["ghost_mismatch_" + type] = [str(gt), str(t)]
	await _click(sp)
	await _wait(0.3)
	return gt == t

func _until(cond: Callable, secs: float) -> bool:
	var t_end := Time.get_ticks_msec() + int(secs * 1000)
	while Time.get_ticks_msec() < t_end:
		if cond.call():
			return true
		await _wait(0.1)
	return bool(cond.call())

func _run() -> void:
	while g == null:
		await _frames(1)
		var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
		if not gs.is_empty() and gs[0].world != null:
			g = gs[0]
	await _wait(1.0)
	p = g.local_player
	fac = str(g.factions[p])
	g.driver.human_result.connect(func(cmd, r): submitted.append({"cmd": cmd, "r": r}))
	g.hud.action.connect(func(n, a): hud_actions.append("%s:%s" % [n, a]))
	g.world.cam.edge_scroll = false
	g.world.cam.dist = 24.0
	g.world.cam._target_dist = 24.0
	checks["ruleset_v2"] = GameData.is_v2() and str(g.sim.get("ruleset")) == "v2"
	_brass()
	await _wait(0.6)
	var pmax := int(GameData.rules().get("pop_max", 60))
	checks["pop_shows_max"] = g.hud._res_label.text.contains("max %d" % pmax)
	var hq: int = _own("hq")[0]
	var hqp := _tile(hq)

	# --- worker card: v2 builds with reasons; E = depot
	var w: int = _own("worker")[0]
	await _select(w)
	checks["worker_selected"] = g.selection == [w]
	var builds: Array = g.hud.commands.filter(func(c): return str(c.id) == "build").map(func(c): return str(c.arg))
	var want := ["barracks", "factory", "depot", "turret", "lab"] + (["sensor"] if fac == "hackers" else [])
	checks["worker_card_builds"] = want.all(func(b): return b in builds) and (fac == "hackers") == ("sensor" in builds)
	var tur := _cmd("build", "turret")
	checks["turret_needs_barracks"] = not tur.is_empty() and not bool(tur.get("enabled", true)) and str(tur.get("tooltip", "")).contains("Requires")
	notes["worker_card"] = g.hud.commands.map(func(c): return "%s:%s:%s" % [c.id, c.get("arg", ""), "on" if c.get("enabled", true) else "off"])
	await _shot("worker_card")
	await _key(KEY_E)
	checks["depot_mode"] = g.mode == "build" and g.build_type == "depot"
	await _place(_spot("depot", hqp, 5.0), "depot")
	checks["depot_build_ok"] = _ok("build", {"building": "depot"})
	if fac == "hackers":
		await _select(w)
		await _key(KEY_N)
		checks["sensor_mode"] = g.mode == "build" and g.build_type == "sensor"
		await _place(_spot("sensor", hqp, 6.0), "sensor")
		checks["sensor_build_ok"] = _ok("build", {"building": "sensor"})

	# --- right-click with a worker on an own unfinished building resumes it (test-only site with no builder)
	var rt := _spot("barracks", hqp, 6.0)
	if rt.x >= 0:
		var site: int = g.sim._spawn_building(p, "barracks", rt.x, rt.y, false).id
		await _wait(0.6)
		var w2: int = _own("worker")[1]
		await _select(w2)
		await _look(_tile(site))
		await _click(_sp(site), MOUSE_BUTTON_RIGHT)
		await _wait(0.4)
		checks["right_click_resumes_site"] = _ok("build", {"unit": w2, "building": "barracks", "x": rt.x, "y": rt.y}) \
				and int(g.sim.debug_ent(w2).site) == site
	else:
		notes["no_spot_resume"] = true

	# --- finished barracks / factory / lab (test-only spawn), then T = turret with anchor rings
	await _wait(0.5)
	var bar := _spawn_bld("barracks", hqp)
	var fct := _spawn_bld("factory", hqp)
	var lab := _spawn_bld("lab", hqp)
	_brass()
	await _wait(0.6)
	await _select(w)
	await _key(KEY_T)
	checks["turret_mode"] = g.mode == "build" and g.build_type == "turret"
	var r := GameData.anchor_radius("turret")
	var far := Vector2i(-1, -1)
	var to_centre := (Vector2(g.world.W, g.world.H) * 0.5 - hqp).normalized()
	for k in range(0, 24):
		var dir := to_centre.rotated(k * TAU / 24.0)
		var c := hqp + dir * (r + 2.0)
		var t := Vector2i(int(floor(c.x - 1.0)), int(floor(c.y - 1.0)))
		# open, explored 2x2 that is refused: the anchor rule is the only reason left
		if str(g.sim.placement_error(p, "turret", t.x, t.y)) == "bad_placement" and _free(t) and _free(t + Vector2i(1, 0)) \
				and _free(t + Vector2i(0, 1)) and _free(t + Vector2i(1, 1)):
			far = t
			break
	if far.x >= 0:
		await _place(far, "turret")
		checks["turret_outside_rings_refused"] = not _ok("build", {"building": "turret"}) and alerts.any(func(a): return str(a).contains("within %d tiles" % int(r)))
		if g.mode != "build":
			await _select(w)
			await _key(KEY_T)
	else:
		notes["no_far_turret_tile"] = true
	var ts := _spot("turret", hqp, 3.0)
	await _look(Vector2(ts) + Vector2.ONE)
	_move(g.world.cam.tile_to_screen(Vector2(ts) + Vector2.ONE))
	await _frames(4)
	checks["anchor_rings_shown"] = g._rings_on
	await _shot("turret_rings")
	await _place(ts, "turret")
	checks["turret_build_ok"] = _ok("build", {"building": "turret"})

	# --- lab: research start, cancel from the queue, doctrine lock, research_done toast
	_brass()
	await _wait(0.4)
	await _select(lab)
	checks["lab_selected"] = g.selection == [lab]
	var techs: Array = GameData.researches("lab", fac)
	checks["lab_card_research"] = not techs.is_empty() and techs.all(func(t): return not _cmd("research", "%d:%s" % [lab, t]).is_empty())
	checks["lab_research_enabled"] = techs.all(func(t): return bool(_cmd("research", "%d:%s" % [lab, t]).get("enabled", false)))
	await _shot("lab_card")
	await _press("research", "%d:weapons" % lab)
	checks["research_ok"] = _ok("research", {"building": lab, "tech": "weapons"})
	await _wait(0.5)
	var busy := _cmd("research", "%d:armor" % lab)
	checks["lab_busy_reason"] = not busy.is_empty() and not bool(busy.get("enabled", true)) and str(busy.get("tooltip", "")).contains("researching")
	var qb := _queue_button("Research: " + GameData.tech_name("weapons"))
	checks["research_in_queue_panel"] = qb != null
	notes["fps_at_queue_click"] = Engine.get_frames_per_second()
	await _shot("lab_researching")
	if qb != null:
		await _click(qb.get_global_rect().get_center())
		await _wait(0.5)
	checks["research_cancel_ok"] = _ok("cancel", {"building": lab, "index": 0})
	checks["research_cancelled"] = await _until(func(): return _obs().get("tech", {}).get("researching", []).is_empty(), 2.0)
	var doctrines: Array = techs.filter(func(t): return bool(GameData.tech(str(t)).get("doctrine", false)))
	var pick := "overclock" if fac == "hackers" else "drone_wing"
	var other := ""
	for d in doctrines:
		if str(d) != pick:
			other = str(d)
	_brass()
	await _wait(0.4)
	await _press("research", "%d:%s" % [lab, pick])
	checks["doctrine_research_ok"] = _ok("research", {"building": lab, "tech": pick})
	await _wait(0.5)
	var oc := _cmd("research", "%d:%s" % [lab, other])
	checks["other_doctrine_locked"] = other != "" and not bool(oc.get("enabled", true)) and str(oc.get("tooltip", "")).contains("Doctrine already chosen")
	notes["other_doctrine_tooltip"] = str(oc.get("tooltip", ""))
	if fac == "suits":
		var dr := _cmd("train", "drone")
		checks["drone_needs_wing"] = not dr.is_empty() and not bool(dr.get("enabled", true))
	g.driver.set_speed(16.0)
	checks["doctrine_done"] = await _until(func(): return pick in _obs().get("tech", {}).get("done", []), 25.0)
	g.driver.set_speed(1.0)
	await _wait(0.4)
	checks["research_done_toast"] = alerts.any(func(a): return str(a).contains(GameData.tech_name(pick)))

	# --- V = second unit at barracks and factory; Suits lab trains the drone after Drone Wing
	_brass()
	await _wait(0.3)
	var second_b: Array = GameData.trains("barracks", fac)
	var second_f: Array = GameData.trains("factory", fac)
	await _select(bar)
	await _key(KEY_V)
	checks["train_second_barracks"] = second_b.size() > 1 and _ok("train", {"building": bar, "unit": second_b[1]})
	await _select(fct)
	await _key(KEY_V)
	checks["train_second_factory"] = second_f.size() > 1 and _ok("train", {"building": fct, "unit": second_f[1]})
	if fac == "suits":
		await _select(lab)
		var dr2 := _cmd("train", "drone")
		checks["drone_unlocked"] = bool(dr2.get("enabled", false))
		await _key(KEY_Q)
		checks["train_drone_ok"] = _ok("train", {"building": lab, "unit": "drone"})

	# --- Suits: X = sweep, click the map
	if fac == "suits":
		_brass()
		await _select(hq)
		checks["sweep_on_card"] = bool(_cmd("sweep").get("enabled", false))
		await _key(KEY_X)
		checks["sweep_mode"] = g.mode == "sweep"
		var spot := hqp + (Vector2(g.world.W, g.world.H) * 0.5 - hqp) * 0.6
		await _look(spot)
		var ssp := g.world.cam.tile_to_screen(spot)
		_move(ssp)
		await _frames(4)
		checks["sweep_ring_shown"] = g._rings_on
		await _shot("sweep_aim")
		await _click(ssp)
		checks["sweep_ok"] = _ok("use_ability", {"ability": "sweep", "unit": hq})
		checks["sweep_visual"] = await _until(func(): return not g.world._sweeps.is_empty(), 3.0)
		await _wait(0.4)
		await _shot("sweep")
		await _wait(0.5)
		await _select(hq)
		var sw := _cmd("sweep")
		checks["sweep_cooldown_reason"] = not bool(sw.get("enabled", true)) and str(sw.get("tooltip", "")).contains("recharging")

	# --- Hackers: Overclock unlocks J = jam; click the enemy HQ
	if fac == "hackers":
		var starts: Array = g.world.map.get("starts", [])
		var ehq_t := Vector2(float(starts[1 - p].x), float(starts[1 - p].y))
		var dir := (hqp - ehq_t).normalized()
		var tank := int(g.sim.debug_spawn(p, "tank", ehq_t.x + dir.x * 5.5, ehq_t.y + dir.y * 5.5))
		await _wait(0.6)
		await _select(tank)
		checks["jam_on_card"] = bool(_cmd("jam").get("enabled", false))
		await _key(KEY_J)
		checks["jam_mode"] = g.mode == "jam"
		var ehq := -1
		for id in g.world.visuals:
			var v: EntityVisual = g.world.visuals[id]
			if v.type == "hq" and v.owner_id == 1 - p and not v.last_known:
				ehq = id
		checks["enemy_hq_visible"] = ehq >= 0
		if ehq >= 0:
			await _click(_sp(ehq))
			checks["jam_ok"] = _ok("use_ability", {"ability": "jam", "target": ehq})
			checks["enemy_hq_jammed_visual"] = await _until(func(): return g.world.visuals.has(ehq) and g.world.visuals[ehq].jammed, 3.0)
			await _wait(0.3)
			await _shot("jam")

	# --- pop cap: fill to the cap (test-only spawn), the barracks card names the depot
	var res: Dictionary = _obs().get("resources", {})
	var need := int(res.get("pop_cap", 15)) - int(res.get("pop", 0)) + 1
	for i in maxi(0, need):
		g.sim.debug_spawn(p, "worker", hqp.x + 2.5, hqp.y + 2.5)
	_brass()
	await _wait(0.6)
	await _select(bar)
	var inf := _cmd("train", second_b[0] if not second_b.is_empty() else "infantry")
	notes["pop_tooltip"] = str(inf.get("tooltip", ""))
	checks["pop_cap_reason"] = not bool(inf.get("enabled", true)) and str(inf.get("tooltip", "")).contains("Population") \
		and str(inf.get("tooltip", "")).contains(GameData.display_name("depot", fac))
	await _shot("pop_cap")

	# --- masts: three infantry next to the nearest mast capture it; click the mast
	var mast := -1
	var md := 1e9
	for id in g.world.visuals:
		var v: EntityVisual = g.world.visuals[id]
		if v.kind == "mast" and _tile(id).distance_to(hqp) < md:
			md = _tile(id).distance_to(hqp)
			mast = id
	checks["mast_visual"] = mast >= 0
	if mast >= 0:
		var mt := _tile(mast)
		for off in [Vector2(1.2, 0), Vector2(-1.2, 0), Vector2(0, 1.2)]:
			g.sim.debug_spawn(p, "infantry", mt.x + off.x, mt.y + off.y)
		g.driver.set_speed(16.0)
		checks["mast_captured"] = await _until(func(): return _obs().get("masts", []).any(func(m): return int(m.id) == mast and str(m.owner) == "you"), 20.0)
		g.driver.set_speed(1.0)
		await _wait(0.5)
		checks["mast_capture_alert"] = alerts.any(func(a): return str(a).contains("Neon Mast captured"))
		await _select(mast)
		checks["mast_selected"] = g.selection == [mast]
		notes["mast_panel"] = _sel_texts()
		checks["mast_panel_text"] = _sel_texts().contains("Held by you") and _sel_texts().contains("capture it")
		await _shot("mast")

	var ok := checks.values().all(func(v): return v)
	var cmds := submitted.map(func(s): return str(s.cmd.tool) + (":ok" if s.r.get("ok", false) else ":" + str(s.r.get("error", "?"))))
	notes["hud_actions"] = hud_actions
	print(JSON.stringify({"v2_ui_check": "pass" if ok else "fail", "faction": fac, "checks": checks, "notes": notes, "commands": cmds}))
	get_tree().quit(0 if ok else 1)

extends Node
## Entry point (spec §7). Headless/CLI matches and replay verification belong to the
## HARNESS lane's Runner; everything rendered (menu, play, spectate, rendered replay)
## is handled here.
##
## UI flags (after `--`):
##   (none)                    main menu
##   --play                    quick battle: human (P1 hackers) vs scripted suits
##   --spectate                AI vs AI (scripted vs scripted unless --p0/--p1 given)
##   --match=<cfg.json>        rendered match when the config has "headless": false
##   --replay=<replay.json>    rendered replay playback (thinking from the sidecar)
##   --seed= --p0= --p1= --f0= --f1= --speed=   overrides (same syntax as runner/cli.gd)
##   --ruleset=v2              --play / --spectate under ruleset v2 (docs/spec-v2.md); the map
##                             defaults to rules.default_map (district_two); --map=<name|path|pool>
##                             picks another. v1 (no flag) is unchanged.
##   --ui-selftest[=<png>]    DEV: drive the UI with synthetic input, print pass/fail JSON
##   --playtest=<dir> [--playtest-speed=4]   DEV: play a full match through the UI, screenshots + JSON
##   --perf[=<secs>] [--perf-label=x] [--perf-exp=a,b]  DEV: frame-time profile, one JSON line
##                                    (toggles and scenarios: ui/dev/perf_run.gd)
##   --hotseat-check[=dir]            DEV: --play --p1=human, F4 handover through real input (#20)
##   --v2-ui-check[=dir]              DEV: --play --ruleset=v2 [--f0=suits]: v2 HUD through real input
##   --panel-fit[=png]                DEV: thinking cards stay on screen with worst-case text (#28)
##   --orders-check[=dir]             DEV: --spectate [--ruleset=v2]: P1 is a coached LLM (mock server); player
##                                    orders through the real UI (#51, docs/orders.md)
##   --perf-census                    DEV: count meshes/casters/lights per entity type
##   --screenshot=<png> [--shot-after=<sec>] [--cam=x,y[,dist]]  save a frame and quit (verification)
##   --look-off=<a,b|all>      A/B the look-dev pass (#49): value, lightmap, ink, mist, grade,
##                             vignette, grain, discs, detail, marks, debris (render/look.gd)
##   --movie                   video capture mode for --replay / --spectate (see docs/video.md):
##        [--movie-cam=follow|overview|x,y[,dist]] [--movie-speed=4] [--movie-duration=<sec>]
##        [--movie-start=auto|<tick>] [--intro=3] [--outro=3] [--title=<text>]
##        [--movie-hud=cinematic|full|none]   combine with Godot --write-movie <out.avi>

var _screen: Node
var _args: PackedStringArray
var _shot_path := ""
var _shot_after := 3.0
var _shot_t := 0.0
var _cam_override: Variant = null

func _ready() -> void:
	if Runner.run_from_args(OS.get_cmdline_user_args()):
		return
	_args = OS.get_cmdline_user_args()
	AudioManager.install(get_tree().root)
	Settings.apply()
	_set_cursor()
	get_window().title = "Neon Brass"
	var opts := _opts()
	_fit_window(opts)
	get_window().size_changed.connect(Settings.apply_render_scale)
	Settings.apply_render_scale()
	if opts.has("screenshot"):
		_shot_path = str(opts.screenshot)
		_shot_after = float(opts.get("shot-after", 3.0))
	if opts.has("cam"):
		var p := str(opts.cam).split(",")
		_cam_override = [float(p[0]), float(p[1]), float(p[2]) if p.size() > 2 else -1.0]
	if opts.has("replay"):
		_start_replay(str(opts.replay))
	elif opts.has("match"):
		_start_match({}, _args)
	elif opts.has("spectate"):
		var c0: Dictionary = {"type": "scripted", "level": "normal"}
		var c1: Dictionary = {"type": "scripted", "level": "hard"}
		if opts.has("orders-check"):
			# ui/dev/orders_check.gd points this seat at its mock server before the first decision.
			c0 = {"type": "llm", "backend": "openai_compat", "model": "mock", "base_url": "http://127.0.0.1:9/v1",
				"max_think_ms": 8000, "mode": "coached",
				"strategy": {"fields": {"opening": "boom", "masts": "contest"}, "notes": "Scout at 3:00."}}
			c1 = {"type": "scripted", "level": "normal"}
		_start_match(_ruleset_cfg(MatchSetup.quick_config(str(opts.get("f0", "hackers")), str(opts.get("f1", "suits")), c0, c1), opts), _args)
	elif opts.has("play"):
		_start_match(_ruleset_cfg(MatchSetup.quick_config(str(opts.get("f0", "hackers")), str(opts.get("f1", "suits"))), opts), _args)
	else:
		_show_menu()
	if opts.has("movie") and _screen is GameScreen:
		var mm := MovieMode.new()
		_screen.add_child(mm)
		mm.setup(_screen, {
			"cam": str(opts.get("movie-cam", "follow")), "speed": float(opts.get("movie-speed", 4.0)),
			"duration": float(opts.get("movie-duration", 0.0)), "start": str(opts.get("movie-start", "auto")),
			"intro": float(opts.get("intro", 3.0)), "outro": float(opts.get("outro", 3.0)),
			"title": str(opts.get("title", "")) if opts.has("title") else "",
			"hud": str(opts.get("movie-hud", "cinematic"))})
	if opts.has("debug") and _screen is GameScreen:
		(_screen as GameScreen).hud.toggle_debug()
	if opts.has("playtest") and _screen is GameScreen:
		var pt: Node = load("res://ui/dev/playtest.gd").new()
		pt.out_dir = str(opts.playtest) if str(opts.playtest) != "true" else ""
		pt.speed = float(opts.get("playtest-speed", 4.0))
		add_child(pt)
	if opts.has("perf"):
		var pr: Node = load("res://ui/dev/perf_run.gd").new()
		pr.secs = float(opts.perf) if str(opts.perf) != "true" else 20.0
		pr.label = str(opts.get("perf-label", ""))
		pr.exp = str(opts.get("perf-exp", ""))
		add_child(pr)
	if opts.has("hotseat-check"):
		var hc: Node = load("res://ui/dev/hotseat_check.gd").new()
		if str(opts["hotseat-check"]) != "true":
			hc.out_dir = str(opts["hotseat-check"])
		add_child(hc)
	if opts.has("v2-ui-check"):
		var vc: Node = load("res://ui/dev/v2_ui_check.gd").new()
		if str(opts["v2-ui-check"]) != "true":
			vc.out_dir = str(opts["v2-ui-check"])
		add_child(vc)
	if opts.has("panel-fit"):
		var pf: Node = load("res://ui/dev/panel_fit.gd").new()
		if str(opts["panel-fit"]) != "true":
			pf.out_png = str(opts["panel-fit"])
		add_child(pf)
	if opts.has("orders-check"):
		var oc: Node = load("res://ui/dev/orders_check.gd").new()
		if str(opts["orders-check"]) != "true":
			oc.out_dir = str(opts["orders-check"])
		add_child(oc)
	if opts.has("perf-census"):
		add_child(load("res://ui/dev/perf_census.gd").new())
	if opts.has("ui-selftest"):
		var t: Node = load("res://ui/dev/ui_selftest.gd").new()
		if str(opts["ui-selftest"]) != "true":
			t.out_png = str(opts["ui-selftest"])
		t.e2e = opts.has("ui-e2e")
		add_child(t)

## HiDPI (#33): project.godot's 1600x900 is in physical pixels, so on a 2x Retina display the
## window would open at a quarter of the screen with half-size text. Interactive runs open at
## 1600x900 x screen scale, shrunk to fit the usable screen. Dev/capture runs keep 1600x900.
const DEV_FLAGS := ["movie", "screenshot", "playtest", "ui-selftest", "panel-fit", "hotseat-check", "perf", "perf-census", "v2-ui-check", "orders-check"]

func _fit_window(opts: Dictionary) -> void:
	for f in DEV_FLAGS:
		if opts.has(f):
			return
	for a in OS.get_cmdline_args():
		if a.begins_with("--write-movie") or a == "--resolution" or a.begins_with("--fullscreen") or a.begins_with("--maximized"):
			return
	var w := get_window()
	var sc := DisplayServer.screen_get_scale(w.current_screen)
	if DisplayServer.get_name() == "headless" or sc <= 1.0 or w.mode != Window.MODE_WINDOWED:
		return
	var usable := DisplayServer.screen_get_usable_rect(w.current_screen)
	var want := Vector2(1600, 900) * sc
	var k := minf(1.0, minf(usable.size.x * 0.96 / want.x, usable.size.y * 0.92 / want.y))
	w.size = Vector2i(want * k)
	w.position = usable.position + (usable.size - w.size) / 2

func _opts() -> Dictionary:
	var o := {}
	for a in _args:
		if not a.begins_with("--"):
			continue
		var body := a.substr(2)
		var eq := body.find("=")
		if eq < 0:
			o[body] = true
		else:
			o[body.substr(0, eq)] = body.substr(eq + 1)
	return o

## --ruleset=v2: switch a quick config to v2 with the v2 default map (a --map= flag still
## overrides it in Runner.prepare_match). Without the flag (or with v1) the config is untouched.
func _ruleset_cfg(cfg: Dictionary, opts: Dictionary) -> Dictionary:
	if str(opts.get("ruleset", "v1")) != "v2":
		return cfg
	return MatchSetup.as_v2(cfg, str(opts.map) if opts.has("map") else "")

func _set_cursor() -> void:
	UiTheme.set_cursor("ui.cursor.default")

func _clear() -> void:
	if _screen:
		_screen.queue_free()
		_screen = null

func _show_menu() -> void:
	_clear()
	var m := MainMenu.new()
	m.start.connect(func(cfg): _start_match(cfg, PackedStringArray(["--ui"])))
	m.quit.connect(func(): get_tree().quit())
	add_child(m)
	_screen = m

func _start_match(cfg: Dictionary, args: PackedStringArray) -> void:
	_clear()
	var g := GameScreen.new()
	add_child(g)
	g.start(cfg, args)
	g.exit_requested.connect(func(to_menu): _show_menu() if to_menu else get_tree().quit())
	g.rematch_requested.connect(_rematch)
	_screen = g
	_apply_cam()

func _start_replay(path: String) -> void:
	_clear()
	var g := GameScreen.new()
	add_child(g)
	g.start_replay(path)
	g.exit_requested.connect(func(to_menu): _show_menu() if to_menu else get_tree().quit())
	_screen = g
	_apply_cam()

func _rematch(cfg: Dictionary) -> void:
	var c := cfg.duplicate(true)
	var fresh := MatchSetup.quick_config("hackers", "suits")
	c.erase("match_id")
	c["trace_path"] = fresh.trace_path
	c["replay_path"] = fresh.replay_path
	_start_match(c, PackedStringArray(["--ui"]))

func _apply_cam() -> void:
	if _cam_override == null or not (_screen is GameScreen):
		return
	var g := _screen as GameScreen
	g.world.cam.focus(Vector2(_cam_override[0], _cam_override[1]))
	if _cam_override[2] > 0:
		g.world.cam.dist = _cam_override[2]
		g.world.cam._target_dist = _cam_override[2]

## llama-server processes started by the model picker's "Get model" (#29) die with the game.
func _exit_tree() -> void:
	for pid in MatchSetup.spawned_pids:
		if OS.is_process_running(int(pid)):
			OS.kill(int(pid))

func _process(delta: float) -> void:
	if _shot_path == "":
		return
	_shot_t += delta
	if _shot_t >= _shot_after:
		var img := get_viewport().get_texture().get_image()
		img.save_png(_shot_path)
		print("[ui] screenshot saved ", _shot_path)
		_shot_path = ""
		get_tree().quit()

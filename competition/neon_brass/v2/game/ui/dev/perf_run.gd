extends Node
## DEV: frame-time profile of the rendered game (#18). vsync and the FPS cap are switched off,
## warm-up frames are skipped, then every frame records its delta, draw calls, unit/effect
## counts, renderer CPU/GPU time (GPU is 0 on gl_compatibility) and the Perf sections (sim
## steps, sim view, view sync, fog, events -> VFX per event type / audio, world interpolation,
## HUD, minimap, overlay, all_process = every script's _process). Prints one JSON line, quits.
## "spikes" lists frames over 60 ms (or with >30 ms of script) with their sections.
##
## Stress scenario: ui/dev/perf_stress.json (seed 7, 12k brass, 20 workers, 100 pop each) ->
##   godot --headless --path game -s res://runner/cli_main.gd -- --match=game/ui/dev/perf_stress.json
## then (repo root; ~100 units fighting at t=4100):
##   godot --path game -- --replay=recordings/perf_stress.replay.json --movie --movie-start=4100 \
##       --movie-speed=1 --intro=0 --outro=0 --movie-hud=full --perf=8 [--perf-label=x] [--perf-exp=a,b]
## Renderer A/B: put --rendering-method mobile|forward_plus before --path.
## --perf-exp toggles (comma-separated): noshadow (moon), unitnoshadow, norim, noomni, noglow,
##   fxhide (effects invisible), nofx (effects off), nocull (no off-screen effect culling),
##   nounits, nohud, noworld, lowres / lowres75 (3D render scale 0.5 / 0.75),
##   fullres (3D scale 1.0), nomsaa, msaa2x, shadow2 / shadow1 (2 PSSM splits / orthogonal moon shadow), nodetail (no ambientCG textures), nofade (#33).
## Look-dev pass (#49) A/B: add --look-off=<feature,...|all> (features: render/look.gd).

var secs := 20.0
var warmup := 2.0
var label := ""
var exp := ""   # A/B toggles, see header
var _t := 0.0
var _all: Array = []      # [t_s, dt_ms] for every frame from the first GameScreen frame (hitches, #25)
var _frames: Array = []   # [dt_ms, process_ms, draw_calls, units, fx, {sections}, render_cpu_ms, render_gpu_ms]
var _g: GameScreen
var _first := _First.new()   # runs before every other _process; perf_run runs after all

class _First extends Node:
	var start_us := 0
	func _process(_d: float) -> void:
		start_us = Time.get_ticks_usec()

func _ready() -> void:
	Perf.enabled = true
	process_priority = 100000
	_first.process_priority = -100000
	add_child(_first)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)

func _process(delta: float) -> void:
	_t += delta
	var sec := Perf.take()
	sec["all_process"] = Time.get_ticks_usec() - _first.start_us
	if _g == null:
		var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
		if gs.is_empty():
			return
		_g = gs[0]
	if exp != "" and Engine.get_process_frames() % 15 == 0:
		_apply_exp()
	_all.append([snappedf(_t, 0.01), delta * 1000.0])
	if _t < warmup:
		return
	var units := 0
	for id in _g.world.visuals:
		if _g.world.visuals[id].kind == "unit":
			units += 1
	_frames.append([delta * 1000.0, Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
		int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)), units, _g.world.vfx.get_child_count(), sec,
		RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()),
		RenderingServer.viewport_get_measured_render_time_gpu(get_viewport().get_viewport_rid())])
	if _t >= warmup + secs:
		_report()

func _apply_exp() -> void:
	for n in _g.world.find_children("*", "DirectionalLight3D", true, false):
		if "noshadow" in exp:
			(n as DirectionalLight3D).shadow_enabled = false
	if "fxhide" in exp:
		_g.world.vfx.visible = false            # GPU cost of effects (still processed)
	if "nofx" in exp:
		_g.world.vfx.visible = false
		_g.world.vfx.process_mode = Node.PROCESS_MODE_DISABLED   # + their per-node _process
		for c in _g.world.vfx.get_children():
			c.queue_free()
	if "noglow" in exp:
		for we in _g.world.find_children("*", "WorldEnvironment", true, false):
			(we as WorldEnvironment).environment.glow_enabled = false
	if "nocull" in exp:
		_g.world.cull_fx = false
	if "noomni" in exp:
		for l in _g.world.find_children("*", "OmniLight3D", true, false):
			(l as OmniLight3D).visible = false
	if "unitnoshadow" in exp:
		for v in _g.world.visuals.values():
			if v.kind == "unit":
				for gi in (v as Node).find_children("*", "GeometryInstance3D", true, false):
					(gi as GeometryInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if "nounits" in exp:
		for v in _g.world.visuals.values():
			if v.kind == "unit":
				(v as Node3D).visible = false
	if "lowres" in exp:
		get_viewport().scaling_3d_scale = 0.75 if "lowres75" in exp else 0.5
	for n in _g.world.find_children("*", "DirectionalLight3D", true, false):
		if "shadow2" in exp:
			(n as DirectionalLight3D).directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
		elif "shadow1" in exp:
			(n as DirectionalLight3D).directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	if "nomsaa" in exp:
		get_viewport().msaa_3d = Viewport.MSAA_DISABLED
	if "msaa2x" in exp:
		get_viewport().msaa_3d = Viewport.MSAA_2X
	if "fullres" in exp:
		get_viewport().scaling_3d_scale = 1.0
	if "nodetail" in exp:
		for m in _g.world._fog_mats:
			m.set_shader_parameter("detail", 0.0)
	if "nofade" in exp:
		_g.world.fade_towers = false
	if "nohud" in exp:
		for c in _g.find_children("*", "CanvasLayer", true, false):
			(c as CanvasLayer).visible = false
	if "noworld" in exp:
		_g.world.visible = false
	if "norim" in exp:
		for v in _g.world.visuals.values():
			for mi in (v as Node).find_children("*", "MeshInstance3D", true, false):
				(mi as MeshInstance3D).material_overlay = null

## First-use hitches (#25): every frame since the match screen appeared, warm-up included.
## The first frame (scene build) is reported apart as load_ms.
func _hitch() -> Dictionary:
	var rest := _all.slice(1)
	var worst := rest.duplicate()
	worst.sort_custom(func(a, b): return a[1] > b[1])
	var warm: Array = rest.filter(func(f): return f[0] < warmup).map(func(f): return f[1])
	return {"load_ms": snappedf(_all[0][1], 0.1) if not _all.is_empty() else 0.0,
		"warmup_max_ms": snappedf(_pct(warm, 1.0), 0.1),
		"over_33ms": rest.filter(func(f): return f[1] > 33.3).size(),
		"over_50ms": rest.filter(func(f): return f[1] > 50.0).size(),
		"over_100ms": rest.filter(func(f): return f[1] > 100.0).size(),
		"worst": worst.slice(0, 8).map(func(f): return [f[0], snappedf(f[1], 0.1)])}

## Largest Perf section of one frame: "name:ms".
static func _top(sec: Dictionary) -> String:
	var best := ""
	var bv := 0
	for k in sec:
		if k != "all_process" and int(sec[k]) > bv:
			bv = int(sec[k])
			best = k
	return "%s:%.0f" % [best, bv / 1000.0]

static func _pct(a: Array, q: float) -> float:
	if a.is_empty():
		return 0.0
	var s := a.duplicate()
	s.sort()
	return float(s[clampi(int(q * (s.size() - 1)), 0, s.size() - 1)])

func _report() -> void:
	set_process(false)
	var dts: Array = _frames.map(func(f): return f[0])
	var total := 0.0
	for d in dts:
		total += d
	var sections := {}
	for f in _frames:
		for k in f[5]:
			if not sections.has(k):
				sections[k] = []
	for k in sections:
		var vals: Array = _frames.map(func(f): return float(f[5].get(k, 0)) / 1000.0)
		var sum := 0.0
		for v in vals:
			sum += v
		sections[k] = {"avg_ms": snappedf(sum / maxf(vals.size(), 1), 0.01), "p95_ms": snappedf(_pct(vals, 0.95), 0.01), "max_ms": snappedf(_pct(vals, 1.0), 0.01)}
	var out := {
		"label": label, "frames": _frames.size(), "seconds": snappedf(total / 1000.0, 0.1),
		"fps_avg": snappedf(_frames.size() / maxf(total / 1000.0, 0.001), 0.1),
		"frame_ms": {"p50": snappedf(_pct(dts, 0.5), 0.01), "p95": snappedf(_pct(dts, 0.95), 0.01), "p99": snappedf(_pct(dts, 0.99), 0.01), "max": snappedf(_pct(dts, 1.0), 0.01)},
		"process_ms_p50": snappedf(_pct(_frames.map(func(f): return f[1]), 0.5), 0.01),
		"render_cpu_ms_p50": snappedf(_pct(_frames.map(func(f): return f[6]), 0.5), 0.01),
		"render_gpu_ms_p50": snappedf(_pct(_frames.map(func(f): return f[7]), 0.5), 0.01),
		"render_gpu_ms_p95": snappedf(_pct(_frames.map(func(f): return f[7]), 0.95), 0.01),
		"process_ms_p95": snappedf(_pct(_frames.map(func(f): return f[1]), 0.95), 0.01),
		"draw_calls": {"p50": _pct(_frames.map(func(f): return f[2]), 0.5), "max": _pct(_frames.map(func(f): return f[2]), 1.0)},
		"units": {"min": _pct(_frames.map(func(f): return f[3]), 0.0), "max": _pct(_frames.map(func(f): return f[3]), 1.0)},
		"fx_nodes_max": _pct(_frames.map(func(f): return f[4]), 1.0),
		"speed": _g.driver.speed, "cam_dist": snappedf(_g.world.cam.dist, 0.1),
		"sections": sections,
		"spikes": _frames.filter(func(f): return f[0] > 60.0 or int(f[5].get("all_process", 0)) > 30000).map(func(f): return [snappedf(f[0], 0.1), f[5]]).slice(0, 12),
		"renderer": RenderingServer.get_current_rendering_method(), "gpu": RenderingServer.get_video_adapter_name(),
		"window": [get_window().size.x, get_window().size.y],
		"msaa": get_viewport().msaa_3d, "scale3d": snappedf(get_viewport().scaling_3d_scale, 0.01),
		"hitch": _hitch(),
	}
	print(JSON.stringify({"perf": out}))
	get_tree().quit()

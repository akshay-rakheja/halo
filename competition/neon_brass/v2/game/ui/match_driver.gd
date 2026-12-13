class_name MatchDriver
extends Node
## Rendered match loop used by GameScreen.
##  * Live play/spectate: the HARNESS lane's MatchRunner (Runner.prepare_match) owns the
##    Sim, controllers, §8 think-time scheduling, traces and replays; we call
##    advance_realtime(delta) each frame (20 Hz * speed) and forward its signals.
##  * Replay (spec §13): rebuild Sim(config) via runner/factory.gd, re-submit recorded
##    actions at their tick, and re-emit the sidecar thinking (+ the commands that decision
##    produced) so the thinking panels play back too.
## GameScreen only listens to the signals below.

signal ticked(tick: int)
signal events(evts: Array)
signal decision(player: int, result: Dictionary)
signal thinking_started(player: int, tick: int)
signal thinking_partial(player: int, text: String)
signal human_result(cmd: Dictionary, result: Dictionary)
signal game_over(winner: int)

const TICK_HZ := 20.0
const TICK_MS := 50
const MAX_STEPS_PER_FRAME := 200
const RUNNER_PATH := "res://runner/runner.gd"
const U := preload("res://runner/rutil.gd")
const Factory := preload("res://runner/factory.gd")

var sim: Object
var runner: Object = null           # MatchRunner (live matches)
var config: Dictionary
var speed := 1.0
var paused := false
var alpha := 0.0                    # interpolation fraction for rendering
var obs_cache: Array = [{}, {}]
var finished := false
var error := ""

var _last_event_tick := 0
var _last_obs_tick := -1
var _advancing := false

# replay playback state
var replay_mode := false
var replay_info: Dictionary = {}
var replay_path := ""
var _acc := 0.0
var _actions: Array = []
var _ai := 0
var _thoughts: Array = []
var _ti := 0
var _end_tick := 0

## args: CLI user args passed to Runner.prepare_match (overrides); config: §6 dict.
## Returns false (and sets `error`) when the runner could not set the match up.
func start(p_config: Dictionary, args: PackedStringArray = PackedStringArray(["--ui"])) -> bool:
	config = p_config.duplicate(true)
	if not config.is_empty():
		config["time_mode"] = "realtime"   # rendered play is realtime; speed scales the clock
		config["headless"] = false
	var R: GDScript = load(RUNNER_PATH)
	var r: Dictionary = R.prepare_match(args, config)
	if r.get("runner") == null:
		error = str(r.get("error", "runner setup failed"))
		push_error("[ui] Runner.prepare_match failed: %s" % error)
		return false
	runner = r.runner
	sim = runner.sim
	config = runner.config
	speed = float(runner.speed)
	runner.decision_started.connect(func(p, t): thinking_started.emit(p, t))
	runner.decision_made.connect(func(p, info): decision.emit(p, info))
	for a in runner.agents:
		var ctl: Object = a.get("controller")
		if ctl and ctl.has_signal("thinking_partial"):
			ctl.thinking_partial.connect(func(p, text): thinking_partial.emit(p, text))
	_last_event_tick = int(sim.tick)
	_refresh_obs()
	return true

## Rendered replay (spec §13). Returns false when the file can't be read.
func start_replay(path: String) -> bool:
	replay_mode = true
	replay_path = U.resolve_path(path)
	var d = U.read_json(replay_path)
	if not (d is Dictionary) or not d.has("config"):
		error = "cannot read replay " + replay_path
		push_error(error)
		return false
	replay_info = d
	config = d.get("config", {})
	sim = Factory.make_sim(config)
	_actions = d.get("actions", [])
	_end_tick = int(d.get("ticks", int(config.get("max_ticks", 72000))))
	_load_sidecar(load("res://runner/replay_io.gd").sidecar_path(replay_path))
	_last_event_tick = int(sim.tick)
	_refresh_obs()
	return true

func _load_sidecar(side: String) -> void:
	if not FileAccess.file_exists(side):
		return
	for line in FileAccess.get_file_as_string(side).split("\n"):
		var j = JSON.parse_string(line) if line.strip_edges() != "" else null
		if j is Dictionary:
			_thoughts.append(j)
	_thoughts.sort_custom(func(a, b): return int(a.get("tick", 0)) < int(b.get("tick", 0)))
	# Attach to each decision the commands it produced: same player's actions recorded from
	# its apply_tick up to (not incl.) that player's next decision's apply_tick.
	var by_p := [[], []]
	for th in _thoughts:
		by_p[clampi(int(th.get("player", 0)), 0, 1)].append(th)
	for p in 2:
		var list: Array = by_p[p]
		for i in list.size():
			var a0 := int(list[i].get("apply_tick", list[i].get("tick", 0)))
			var a1: int = int(list[i + 1].get("apply_tick", 1 << 30)) if i + 1 < list.size() else (1 << 30)
			var cmds: Array = []
			for act in _actions:
				var at := int(act.get("tick", 0))
				if int(act.get("player", -1)) == p and at >= a0 and at < a1:
					cmds.append(act.get("cmd", {}))
				if at >= a1:
					break
			list[i]["commands"] = cmds

func _replay_process(delta: float) -> void:
	_acc += delta * TICK_HZ * speed
	var steps := 0
	while _acc >= 1.0 and steps < MAX_STEPS_PER_FRAME:
		_acc -= 1.0
		steps += 1
		var t := int(sim.tick)
		while _ti < _thoughts.size() and int(_thoughts[_ti].get("tick", 0)) <= t:
			var th: Dictionary = _thoughts[_ti]
			var p := int(th.get("player", 0))
			var at := int(th.get("apply_tick", th.get("tick", 0)))
			thinking_started.emit(p, int(th.get("tick", 0)))
			decision.emit(p, {"tick": int(th.get("tick", 0)), "apply_tick": at, "thinking": str(th.get("thinking", "")),
				"commands": th.get("commands", []), "latency_ms": (at - int(th.get("tick", 0))) * TICK_MS,
				"cost_ticks": at - int(th.get("tick", 0)), "replay": true})
			_ti += 1
		while _ai < _actions.size() and int(_actions[_ai].get("tick", 0)) <= t:
			var a: Dictionary = _actions[_ai]
			sim.submit(int(a.get("player", 0)), U.canon_cmd(a.get("cmd", {})), -1)
			_ai += 1
		sim.step()
		if int(sim.winner()) != -1 or int(sim.tick) >= _end_tick:
			finished = true
			_after_steps()
			var w := int(sim.winner())
			game_over.emit(w if w != -1 else int(replay_info.get("winner", 2)))
			return
	if steps >= MAX_STEPS_PER_FRAME:
		_acc = minf(_acc, 2.0)
	alpha = clampf(_acc, 0.0, 1.0)
	if steps > 0:
		_after_steps()

## Replay only: fast-forward to `tick` without rendering events (the latest decision per
## player is re-emitted so the thinking panels aren't empty).
func seek(tick: int) -> void:
	if not replay_mode:
		return
	var last := {}
	tick = mini(tick, _end_tick - 1)
	while int(sim.tick) < tick and int(sim.winner()) == -1:
		var t := int(sim.tick)
		while _ti < _thoughts.size() and int(_thoughts[_ti].get("tick", 0)) <= t:
			last[int(_thoughts[_ti].get("player", 0))] = _thoughts[_ti]
			_ti += 1
		while _ai < _actions.size() and int(_actions[_ai].get("tick", 0)) <= t:
			var a: Dictionary = _actions[_ai]
			sim.submit(int(a.get("player", 0)), U.canon_cmd(a.get("cmd", {})), -1)
			_ai += 1
		sim.step()
	_last_event_tick = int(sim.tick)
	_refresh_obs()
	for p in last:
		var th: Dictionary = last[p]
		var at := int(th.get("apply_tick", th.get("tick", 0)))
		decision.emit(p, {"tick": int(th.get("tick", 0)), "apply_tick": at, "thinking": str(th.get("thinking", "")),
			"commands": th.get("commands", []), "latency_ms": (at - int(th.get("tick", 0))) * TICK_MS,
			"cost_ticks": at - int(th.get("tick", 0)), "replay": true})
	ticked.emit(int(sim.tick))

## Replay only: first tick with combat (a shot/death between armies), or -1. Runs a
## separate Sim, so it doesn't disturb playback.
func first_combat_tick() -> int:
	if not replay_mode:
		return -1
	var s: Object = Factory.make_sim(config)
	var i := 0
	var seen := 0
	while int(s.tick) < _end_tick and int(s.winner()) == -1:
		var t := int(s.tick)
		while i < _actions.size() and int(_actions[i].get("tick", 0)) <= t:
			s.submit(int(_actions[i].get("player", 0)), U.canon_cmd(_actions[i].get("cmd", {})), -1)
			i += 1
		s.step()
		for ev in s.events_since(seen):
			var ty := str(ev.get("type", ""))
			if ty == "death" or (ty == "shot" and str(ev.get("unit_type", "")) in ["infantry", "tank"]):
				return int(ev.get("tick", t))
		seen = int(s.tick)
	return -1

## true / false / null (unknown) — final state hash vs the recorded one.
func replay_hash_matches() -> Variant:
	var want := str(replay_info.get("final_hash_hex", ""))
	if want == "":
		return null
	return U.hex64(int(sim.state_hash())) == want

func using_runner() -> bool:
	return runner != null

func is_human(p: int) -> bool:
	if p < 0 or p > 1 or replay_mode or runner == null:
		return false
	return not bool(runner.agents[p].get("is_ai", true))

func set_speed(s: float) -> void:
	speed = clampf(s, 0.25, 16.0)
	if runner:
		runner.speed = speed

func toggle_pause() -> void:
	paused = not paused

## Human UI action -> MatchRunner.submit_human (same §5 tool schema as AIs; traced).
func submit_human(player: int, cmd: Dictionary) -> Dictionary:
	if finished or runner == null:
		return {"ok": false, "error": "match_over"}
	var r: Dictionary = runner.submit_human(player, cmd)
	human_result.emit(cmd, r)
	return r

## Player orders (docs/orders.md): a live order to a coached LLM seat ("" clears it) -> MatchRunner.submit_order.
func submit_order(player: int, text: String) -> Dictionary:
	if finished or runner == null:
		return {"ok": false, "error": "match_over"}
	return runner.submit_order(player, text)

## Orders mode of a seat ("benchmark" | "strategy" | "coached"); replays and humans are "benchmark".
func orders_mode(p: int) -> String:
	if p < 0 or p > 1 or replay_mode or runner == null:
		return "benchmark"
	return str(runner.agents[p].get("orders_mode", "benchmark"))

## Stop the match early (quit/surrender): writes trace end + replay.
func end_match() -> void:
	if runner and not runner.finished:
		runner.finish()
	finished = true

func _process(delta: float) -> void:
	if sim == null or finished or paused:
		return
	if replay_mode:
		var pt := Perf.t0()
		_replay_process(delta)
		Perf.add("sim_steps", pt)
		return
	if _advancing:
		return
	var t0 := int(sim.tick)
	_advancing = true
	runner.speed = speed
	var pt := Perf.t0()
	await runner.advance_realtime(delta)
	Perf.add("sim_steps", pt)
	_advancing = false
	if not is_instance_valid(self):
		return
	alpha = clampf(float(runner._rt_accum) / TICK_MS, 0.0, 1.0)
	if int(sim.tick) != t0:
		_after_steps()
	if runner.is_over() and not finished:
		finished = true
		runner.finish()
		var w := int(sim.winner())
		game_over.emit(w if w != -1 else 2)

func _after_steps() -> void:
	ticked.emit(int(sim.tick))
	if int(sim.tick) - _last_obs_tick >= 5:
		_refresh_obs()
	var evs: Array = sim.events_since(_last_event_tick)
	_last_event_tick = int(sim.tick)
	if not evs.is_empty():
		events.emit(evs)

func _refresh_obs() -> void:
	_last_obs_tick = int(sim.tick)
	for p in 2:
		obs_cache[p] = sim.observe(p)

class_name MatchRunner
extends RefCounted
# Authoritative match scheduler (spec §8). Owns the Sim, the controllers, think-time
# accounting, trace + replay writing.
#
# Per tick X (sim.tick == X before step):
#   1. submit pending commands whose apply_tick <= X           (results recorded)
#   2. for each AI agent with ready_tick <= X and no call in flight: observe + decide
#        fast/fixed: awaited (sim paused); realtime: started, not awaited
#   3. submit pending commands that became due (cost 0)
#   4. sim.step(); collect events (value destroyed/lost for reward shaping)
# Cost:   scripted -> 0;  fixed -> fixed_latency_ticks;  fast/realtime -> ceil(latency_ms/50)
#         timeout (max_think_ms) -> cost of max_think_ms, commands []
# Apply:  fast/fixed: T + cost.  realtime: max(T + cost, tick when the answer arrived).
# Next:   ready_tick = max(apply_tick, T + 1) + wait_ticks; scripted bots at least T + 10.
#
# Headless:   `await runner.run_headless()` loops as fast as possible (no frame limit; it only
#             yields to the engine while an async controller call is in flight).
# Rendered:   UI calls `await runner.advance_realtime(delta)` from _process (realtime mode) or
#             `await runner.tick_once()`; human input goes through `submit_human(player, cmd)`.

signal decision_started(player: int, tick: int)
signal decision_made(player: int, info: Dictionary)   # info: thinking, commands, results(pending), cost_ticks, latency_ms, tick, apply_tick
signal match_finished(summary: Dictionary)

const U := preload("res://runner/rutil.gd")
const Factory := preload("res://runner/factory.gd")
const TraceWriterScript := preload("res://runner/trace_writer.gd")
const ReplayIOScript := preload("res://runner/replay_io.gd")

const MAX_COMMANDS := 12
const SCRIPTED_MIN_INTERVAL := 10
const WAIT_MIN := 1
const WAIT_MAX := 200
const DEFAULT_MAX_THINK_MS := 20000
const NOTES_KEEP := 3
const NOTE_MAX_CHARS := 200
const DEFAULT_VALUES := {"worker": 50, "infantry": 100, "tank": 300, "hq": 400, "barracks": 150, "factory": 200}

var config: Dictionary
var sim: Variant
var agents: Array = []           # per player Dictionary, see _make_agent
var time_mode: String = "fast"
var speed: float = 1.0
var max_ticks: int = 72000
var fixed_latency_ticks: int = 0
var match_id: String = ""
var trace: TraceWriter
var replay: ReplayIO
var trace_path: String = ""
var replay_path: String = ""
var finished: bool = false
var summary: Dictionary = {}

var _pending: Array = []         # [{apply_tick, seq, player, cmds:[{idx, cmd}], rec}]
var _seq: int = 0
var _value_lost: Array = [0, 0]  # value of own entities that died, per player
var _last_event_tick: int = -1
var _values: Dictionary = {}
var _wall0: int = 0
var _rt_accum: float = 0.0
var _stepping: bool = false


## Returns "" on success or an error message.
func setup(cfg: Dictionary) -> String:
	config = U.normalize(cfg)
	time_mode = str(config.get("time_mode", "fast"))
	if not time_mode in ["realtime", "fast", "fixed"]:
		return "bad time_mode '%s'" % time_mode
	speed = float(config.get("speed", 1.0))
	max_ticks = int(config.get("max_ticks", 72000))
	fixed_latency_ticks = int(config.get("fixed_latency_ticks", 0))
	var players: Array = config.get("players", [])
	if players.size() != 2:
		return "config.players must have 2 entries"
	trace_path = U.resolve_path(str(config.get("trace_path", "")))
	replay_path = U.resolve_path(str(config.get("replay_path", "")))
	match_id = str(config.get("match_id", ""))
	if match_id == "":
		match_id = trace_path.get_file().get_basename() if trace_path != "" else "seed%d_%d" % [int(config.get("seed", 0)), Time.get_unix_time_from_system()]
		config["match_id"] = match_id
	_load_values()
	sim = Factory.make_sim(config)
	if sim == null:
		return "could not create sim"
	var ctl_meta: Array = []
	for p in range(2):
		var ccfg: Dictionary = players[p].get("controller", {"type": "scripted"})
		var made := Factory.make_controller(ccfg, p, config)
		if made["error"] != "":
			return "player %d: %s" % [p, made["error"]]
		agents.append(_make_agent(p, ccfg, made["controller"]))
		var meta := ccfg.duplicate()
		meta.erase("api_key")  # never trace secrets (keys belong in env vars anyway)
		meta["impl"] = made["impl"]
		ctl_meta.append(meta)
	trace = TraceWriterScript.new()
	trace.lean = bool(config.get("trace_lean", false))
	if not trace.open(trace_path, match_id):
		return "cannot open trace %s" % trace_path
	trace.write_start(config, ctl_meta, U.git_sha())
	replay = ReplayIOScript.new()
	replay.open(replay_path)
	_wall0 = Time.get_ticks_msec()
	return ""


func _make_agent(p: int, ccfg: Dictionary, ctl: Variant) -> Dictionary:
	var type := str(ccfg.get("type", "scripted"))
	return {
		"player": p, "type": type, "cfg": ccfg, "controller": ctl,
		"is_ai": ctl != null, "scripted": Factory.is_scripted(ccfg),
		"ready_tick": 0, "in_flight": false, "gen": 0,
		"max_think_ms": int(ccfg.get("max_think_ms", DEFAULT_MAX_THINK_MS)),
		"last_cost": {"ms": 0, "ticks": 0}, "last_thinking_tokens": 0, "notes": [], "last_rec": {},
		"n_decisions": 0, "n_timeouts": 0, "n_errors": 0, "sum_latency_ms": 0, "sum_cost_ticks": 0,
		"n_commands": 0, "n_rejected": 0, "n_dropped": 0,
	}


func _load_values() -> void:
	_values = DEFAULT_VALUES.duplicate()
	for path in ["res://data/units.json", "res://data/buildings.json"]:
		var d: Variant = U.read_json(path)
		if d is Dictionary:
			var entries: Dictionary = d.get("units", d.get("buildings", d))
			for k in entries:
				var c := _extract_cost(entries[k])
				if c > 0:
					_values[k] = c
		elif d is Array:
			for e in d:
				if e is Dictionary and e.has("id"):
					var c2 := _extract_cost(e)
					if c2 > 0:
						_values[str(e["id"])] = c2


static func _extract_cost(e: Variant) -> int:
	if not (e is Dictionary):
		return 0
	if not e.has("cost"):
		# per-faction blocks, e.g. {"hackers": {"cost": 50}, "suits": {"cost": 55}} -> average
		var tot2 := 0
		var n2 := 0
		for k in e:
			if e[k] is Dictionary and (e[k].get("cost") is int or e[k].get("cost") is float):
				tot2 += int(e[k]["cost"])
				n2 += 1
		return tot2 / n2 if n2 > 0 else 0
	var c: Variant = e.get("cost", 0)
	if c is Dictionary:
		if c.has("brass"):
			return int(c["brass"])
		# per-faction costs: average them
		var tot := 0
		var n := 0
		for k in c:
			var v: Variant = c[k]
			if v is Dictionary:
				v = v.get("brass", 0)
			if v is int or v is float:
				tot += int(v)
				n += 1
		return tot / n if n > 0 else 0
	if c is int or c is float:
		return int(c)
	return 0


# ------------------------------------------------------------------ main loops
func is_over() -> bool:
	return finished or sim.winner() != -1 or sim.tick >= max_ticks


## Headless: run to completion as fast as possible. Returns the summary dict.
func run_headless() -> Dictionary:
	if time_mode == "realtime":
		var tree := Engine.get_main_loop() as SceneTree
		var last := Time.get_ticks_usec()
		while not is_over():
			var now := Time.get_ticks_usec()
			await advance_realtime((now - last) / 1000000.0)
			last = now
			await tree.process_frame
	else:
		while not is_over():
			await tick_once()
	return finish()


## One sim tick. In fast/fixed mode decisions due this tick are awaited (sim paused).
func tick_once() -> void:
	if is_over() or _stepping:
		return
	_stepping = true
	var x: int = sim.tick
	_flush_pending()
	for a in agents:
		if a["is_ai"] and not a["in_flight"] and a["ready_tick"] <= x:
			if time_mode == "realtime":
				_decide(a, x)   # not awaited: game keeps ticking while the model thinks
			else:
				await _decide(a, x)
	_flush_pending()
	sim.step()
	_collect_events()
	replay.checkpoint(sim.tick, sim.state_hash() if sim.tick % ReplayIOScript.CHECKPOINT_EVERY == 0 else 0)
	_stepping = false


## Realtime: advance by wall-clock `delta_sec` scaled by `speed`.
func advance_realtime(delta_sec: float) -> void:
	_rt_accum += delta_sec * speed * 1000.0
	var budget := 200  # avoid spiral of death after a long hitch
	while _rt_accum >= U.TICK_MS and budget > 0 and not is_over():
		_rt_accum -= U.TICK_MS
		budget -= 1
		await tick_once()
	if budget == 0:
		_rt_accum = 0.0


# ------------------------------------------------------------------ decisions
func _snapshot(p: int) -> Dictionary:
	var st := _player_stats(p)
	var snap := {
		"tick": int(sim.tick),
		"brass_gathered": int(st.get("resources_gathered", 0)),
		"enemy_value_destroyed": _value_lost[1 - p],
		"own_value_lost": _value_lost[p],
	}
	# Prefer the sim's own value accounting when it provides it (it knows per-faction costs,
	# hijacks, buildings); fall back to death events x unit cost table.
	var ost := _player_stats(1 - p)
	if st.has("value_lost") and ost.has("value_lost"):
		snap["own_value_lost"] = int(st["value_lost"])
		snap["enemy_value_destroyed"] = int(ost["value_lost"])
	return snap


func _player_stats(p: int) -> Dictionary:
	var st: Variant = sim.stats()
	if st is Dictionary:
		if st.has(str(p)):
			return st[str(p)]
		if st.has(p):
			return st[p]
		if st.has("players") and st["players"] is Array and st["players"].size() > p:
			return st["players"][p]
	elif st is Array and st.size() > p and st[p] is Dictionary:
		return st[p]
	return {}


func _decide(a: Dictionary, t: int) -> void:
	var p: int = a["player"]
	a["in_flight"] = true
	a["gen"] += 1
	var gen: int = a["gen"]
	var obs: Dictionary = sim.observe(p)
	obs["last_decision"] = {"cost_ticks": a["last_cost"]["ticks"], "cost_ms": a["last_cost"]["ms"], "thinking_tokens": a["last_thinking_tokens"]}
	var ctx := {
		"tick": t, "last_cost": a["last_cost"].duplicate(), "time_mode": time_mode, "player": p,
		"notes": a["notes"].duplicate(), "max_think_ms": a["max_think_ms"], "match_id": match_id,
		"last_results": _last_results(a), "max_ticks": max_ticks,
	}
	var snap := _snapshot(p)
	decision_started.emit(p, t)
	var t0 := Time.get_ticks_msec()
	var res: Dictionary = await _call_with_timeout(a, obs, ctx)
	if gen != a["gen"] or finished:
		return  # superseded (match ended)
	var measured := Time.get_ticks_msec() - t0
	var timed_out: bool = res.get("_timeout", false)
	var result: Dictionary = res.get("result", {}) if res.get("result") is Dictionary else {}
	var latency := int(result.get("latency_ms", measured)) if result.has("latency_ms") else measured
	if timed_out:
		latency = a["max_think_ms"]
		a["n_timeouts"] += 1
	var cost := 0
	if a["scripted"]:
		cost = 0
	elif time_mode == "fixed":
		cost = fixed_latency_ticks
	else:
		cost = U.cost_ticks_for(latency)
	var apply_tick := t + cost
	if time_mode == "realtime":
		apply_tick = maxi(apply_tick, int(sim.tick))
	# --- split commands
	var raw_cmds: Array = [] if timed_out else result.get("commands", [])
	if not (raw_cmds is Array):
		raw_cmds = []
	var commands: Array = []
	var results: Array = []
	var sim_cmds: Array = []
	var wait_ticks := 0
	for i in range(raw_cmds.size()):
		var c := U.canon_cmd(raw_cmds[i])
		commands.append(c)
		var tool := str(c.get("tool", ""))
		if i >= MAX_COMMANDS:
			results.append({"ok": false, "error": "dropped_over_limit"})
			a["n_dropped"] += 1
		elif tool == "wait":
			wait_ticks = clampi(int(c.get("ticks", WAIT_MIN)), WAIT_MIN, WAIT_MAX)
			results.append({"ok": true, "local": true})
		elif tool == "note":
			var txt := str(c.get("text", "")).left(NOTE_MAX_CHARS)
			a["notes"].append(txt)
			while a["notes"].size() > NOTES_KEEP:
				a["notes"].pop_front()
			results.append({"ok": true, "local": true})
		else:
			results.append({"ok": false, "error": "pending"})
			sim_cmds.append({"idx": i, "cmd": c})
	var next_ready := maxi(apply_tick, t + 1) + wait_ticks
	if a["scripted"]:
		next_ready = maxi(next_ready, t + SCRIPTED_MIN_INTERVAL)
	a["ready_tick"] = next_ready
	var thinking := str(result.get("thinking", ""))
	var tokens: Variant = result.get("tokens", {})
	if not (tokens is Dictionary):
		tokens = {}
	var pm: Dictionary = {}
	if result.get("prompt_meta") is Dictionary:
		pm = result["prompt_meta"].duplicate()
	if a["controller"] != null and a["controller"].has_method("prompt_meta"):
		pm.merge(a["controller"].prompt_meta(), false)
	pm.merge({"model": str(a["cfg"].get("model", a["type"])), "backend": str(a["cfg"].get("backend", a["type"])), "system_hash": ""}, false)
	var rec := {
		"type": "decision", "player": p, "tick": t, "apply_tick": apply_tick, "obs": obs,
		"prompt_meta": pm, "thinking": thinking, "commands": commands, "results": results,
		"latency_ms": latency, "cost_ticks": cost, "tokens": tokens,
		"controller": a["type"], "time_mode": time_mode, "timed_out": timed_out,
		"next_ready_tick": next_ready, "notes": ctx["notes"],
	}
	if result.has("raw"):
		rec["raw"] = result["raw"]
	a["last_cost"] = {"ms": latency, "ticks": cost}
	a["last_rec"] = rec
	a["last_thinking_tokens"] = int(tokens.get("reasoning", 0))
	a["n_decisions"] += 1
	a["sum_latency_ms"] += latency
	a["sum_cost_ticks"] += cost
	# The reward interval of this decision starts at T (snapshot taken before the call).
	trace.begin_decision(p, rec, snap)
	replay.record_thinking(t, apply_tick, p, thinking)
	_pending.append({"apply_tick": apply_tick, "seq": _seq, "player": p, "cmds": sim_cmds, "rec": rec})
	_seq += 1
	a["in_flight"] = false
	# LLM failures (missing key, HTTP 4xx/5xx, refusals) live in raw.error; pass them on so the
	# thinking panel can say why a controller produced no commands instead of looking idle.
	var err := ""
	if result.get("raw") is Dictionary:
		err = str(result["raw"].get("error", ""))
	if err != "":
		a["n_errors"] += 1
	decision_made.emit(p, {"tick": t, "apply_tick": apply_tick, "thinking": thinking, "commands": commands,
		"latency_ms": latency, "cost_ticks": cost, "timed_out": timed_out, "tokens": tokens, "error": err})


## Runs controller.decide with a max_think_ms guard. Returns {"result": Dictionary, "_timeout": bool}.
func _call_with_timeout(a: Dictionary, obs: Dictionary, ctx: Dictionary) -> Dictionary:
	var box := {"done": false, "result": null}
	_run_into(box, a["controller"], obs, ctx)
	if box["done"]:
		return {"result": box["result"], "_timeout": false}
	var limit: int = a["max_think_ms"]
	var t0 := Time.get_ticks_msec()
	var tree := Engine.get_main_loop() as SceneTree
	while not box["done"]:
		if limit > 0 and Time.get_ticks_msec() - t0 > limit:
			if a["controller"].has_method("cancel"):
				a["controller"].cancel()
			return {"result": {}, "_timeout": true}
		await tree.process_frame
	return {"result": box["result"], "_timeout": false}


func _run_into(box: Dictionary, ctl: Object, obs: Dictionary, ctx: Dictionary) -> void:
	var r: Variant = await ctl.decide(obs, ctx)
	box["result"] = r if r is Dictionary else {}
	box["done"] = true


func _flush_pending() -> void:
	if _pending.is_empty():
		return
	var x: int = sim.tick
	var due: Array = []
	var rest: Array = []
	for e in _pending:
		if e["apply_tick"] <= x:
			due.append(e)
		else:
			rest.append(e)
	if due.is_empty():
		return
	_pending = rest
	due.sort_custom(func(l, r): return l["apply_tick"] < r["apply_tick"] or (l["apply_tick"] == r["apply_tick"] and l["seq"] < r["seq"]))
	for e in due:
		var p: int = e["player"]
		for sc in e["cmds"]:
			var r := _submit(p, sc["cmd"])
			e["rec"]["results"][sc["idx"]] = r
		e["rec"]["applied_tick"] = x


## ctx.last_results: [{"cmd", "result"}] for the controller's previous decision (results are
## filled in place when its commands are applied; "pending" if not applied yet).
func _last_results(a: Dictionary) -> Array:
	var rec: Dictionary = a.get("last_rec", {})
	var out: Array = []
	var cmds: Array = rec.get("commands", [])
	var res: Array = rec.get("results", [])
	for i in range(mini(cmds.size(), res.size())):
		out.append({"cmd": cmds[i].duplicate(true), "result": res[i].duplicate(true)})
	return out


func _submit(p: int, cmd: Dictionary) -> Dictionary:
	var r: Variant = sim.submit(p, cmd, -1)
	var res: Dictionary = U.normalize(r) if r is Dictionary else {"ok": false, "error": "bad_result"}
	replay.record(int(sim.tick), p, cmd)
	agents[p]["n_commands"] += 1
	if not res.get("ok", false):
		agents[p]["n_rejected"] += 1
	return res


## UI path for human players: submit now (applied next step) and trace it.
func submit_human(p: int, cmd: Dictionary) -> Dictionary:
	var c := U.canon_cmd(cmd)
	var r := _submit(p, c)
	trace.write_human({"type": "decision", "player": p, "tick": int(sim.tick), "apply_tick": int(sim.tick),
		"obs": {}, "prompt_meta": {"model": "human", "backend": "human", "system_hash": ""}, "thinking": "",
		"commands": [c], "results": [r], "latency_ms": 0, "cost_ticks": 0, "tokens": {}, "controller": "human"})
	return r


func _collect_events() -> void:
	var evs: Variant = sim.events_since(_last_event_tick)
	if not (evs is Array):
		return
	var mx := _last_event_tick
	for e in evs:
		var et := int(e.get("tick", 0))
		if et <= _last_event_tick:
			continue
		mx = maxi(mx, et)
		if str(e.get("type", "")) == "death":
			var owner := int(e.get("owner", -1))
			if owner == 0 or owner == 1:
				_value_lost[owner] += int(_values.get(str(e.get("unit_type", "")), 0))
	_last_event_tick = mx


# ------------------------------------------------------------------ end
func finish() -> Dictionary:
	if finished:
		return summary
	finished = true
	for a in agents:
		a["gen"] += 1  # drop any in-flight realtime answers
	for e in _pending:
		for sc in e["cmds"]:
			e["rec"]["results"][sc["idx"]] = {"ok": false, "error": "not_applied"}
	_pending.clear()
	var w: int = sim.winner()
	if w == -1:
		w = 2  # stopped at max_ticks without the sim deciding: draw
	var ticks: int = sim.tick
	var wall := Time.get_ticks_msec() - _wall0
	var h: int = sim.state_hash()
	var per_player: Array = []
	for a in agents:
		var n: int = maxi(1, a["n_decisions"])
		per_player.append({
			"controller": a["type"], "decisions": a["n_decisions"], "timeouts": a["n_timeouts"], "errors": a["n_errors"],
			"avg_latency_ms": float(a["sum_latency_ms"]) / n, "avg_cost_ticks": float(a["sum_cost_ticks"]) / n,
			"total_cost_ticks": a["sum_cost_ticks"], "commands": a["n_commands"],
			"rejected": a["n_rejected"], "dropped": a["n_dropped"],
		})
	var st: Variant = sim.stats()
	trace.write_end(w, ticks, U.normalize(st) if st is Dictionary else {"raw": st}, wall,
		[_snapshot(0), _snapshot(1)], {"final_hash": h, "final_hash_hex": U.hex64(h), "players": per_player, "value_lost": _value_lost})
	trace.close()
	replay.finish(config, h, ticks, w)
	summary = {
		"winner": w, "ticks": ticks, "wall_ms": wall, "trace": trace_path, "replay": replay_path,
		"match_id": match_id, "final_hash_hex": U.hex64(h), "returns": trace.returns,
		"time_mode": time_mode, "players": per_player, "fake_sim": Factory.uses_fake_sim(config),
	}
	match_finished.emit(summary)
	return summary

extends SceneTree
## Determinism checks for the GRPO branch server (runner/branch_core.gd, branch_runner.gd).
##   godot --headless --path game -s res://runner/branch_selftest.gd
## Plays a short scripted hard-vs-normal source match (writes user://branch_selftest/), then checks:
##  - restoring to tick T by replay gives the original run's state hash at T (and checkpoints verify)
##  - a clone has the same hash and stays in lockstep with its original for 1500 ticks
##  - baseline branch with latency 0 reproduces the source continuation exactly (hash at T+H)
##  - the same request twice, and replay vs clone restore, give identical D
##  - reply parsing: a <tool_call> train is accepted, a bogus call is rejected at validation
##  - K re-seeded continuations, multiple horizons, eval-seed refusal
## Exit 0 = pass.

const U := preload("res://runner/rutil.gd")
const MatchRunnerScript := preload("res://runner/match_runner.gd")
const Core := preload("res://runner/branch_core.gd")

const SEED := 4242
const T := 2500
const H := 600

var passed := 0
var failed := 0


func check(cond: bool, msg: String) -> void:
	if cond:
		passed += 1
	else:
		failed += 1
		print("  FAIL ", msg)


func _initialize() -> void:
	OS.set_environment("NB_GIT_SHA", "branch_selftest")
	_run.call_deferred()


func _source_config(replay_path: String, seed: int) -> Dictionary:
	return {"map": "res://data/maps/district_one.json", "max_ticks": 6000, "time_mode": "fast", "seed": seed,
		"match_id": "branch_selftest", "replay_path": replay_path, "trace_path": "",
		"players": [{"faction": "hackers", "controller": {"type": "scripted", "level": "hard", "record_prompt": true}},
			{"faction": "suits", "controller": {"type": "scripted", "level": "normal"}}]}


func _run() -> void:
	var t0 := Time.get_ticks_msec()
	var rp := ProjectSettings.globalize_path("user://branch_selftest/src.replay.json")
	# 1. source match, recording the state hash at T and T+H
	var src: Variant = MatchRunnerScript.new()
	var err: String = src.setup(_source_config(rp, SEED))
	check(err == "", "source setup: " + err)
	var hashes := {}
	while not src.is_over() and src.sim.tick < T + H + 1:
		if src.sim.tick == T or src.sim.tick == T + H:
			hashes[src.sim.tick] = src.sim.state_hash()
		await src.tick_once()
	while not src.is_over():
		await src.tick_once()
	src.finish()
	check(hashes.has(T) and hashes.has(T + H), "source match reached T+H (ended at %d)" % src.sim.tick)

	var core: Variant = Core.new()
	var s: Dictionary = core.load_source(rp)
	check(not s.has("error"), "load_source: %s" % s.get("error", ""))

	# 2. restore by replay: hash at T, checkpoints verified
	var rr: Dictionary = await core.restore(s, T, "replay")
	check(not rr.has("error"), "replay restore: %s" % rr.get("error", ""))
	var a: Variant = rr.runner
	check(a.sim.state_hash() == hashes[T], "replay-restored hash at T equals the source run's")
	check(rr.verified == [1000, 2000], "checkpoints 1000, 2000 verified (got %s)" % str(rr.verified))

	# 3. clone: same hash, lockstep for 1500 ticks (bots and scheduler included)
	var tc := Time.get_ticks_usec()
	var b: Variant = a.clone()
	var clone_ms := (Time.get_ticks_usec() - tc) / 1000.0
	check(b.sim.state_hash() == a.sim.state_hash(), "clone hash equals original")
	var lockstep := true
	for i in 15:
		await a.advance_to(T + 100 * (i + 1))
		await b.advance_to(T + 100 * (i + 1))
		if a.sim.state_hash() != b.sim.state_hash() or a.sim.tick != b.sim.tick:
			lockstep = false
			print("  clone diverged by tick ", a.sim.tick)
			break
	check(lockstep, "clone stays in lockstep with the original for 1500 ticks")
	# the original is untouched by the clone's play
	var c: Variant = (await core.restore(s, T, "replay")).runner
	var c2: Variant = c.clone()
	await c2.advance_to(T + 300)
	check(c.sim.tick == T and c.sim.state_hash() == hashes[T], "advancing a clone leaves the original at T")

	# 4. baseline, latency 0: exactly the source continuation
	var req := {"id": 1, "match": rp, "tick": T, "player": 0, "baseline": true, "horizon": H}
	var r1: Dictionary = await core.handle(req)
	check(not r1.has("error"), "baseline request: %s" % r1.get("error", ""))
	var r_again: Dictionary = await core.handle(req)
	check(r_again.get("restore") == "cache_hit", "second request is a snapshot cache hit")
	check(r1.get("D") == r_again.get("D") and r1.get("D_parts") == r_again.get("D_parts"), "same request twice gives identical D")
	var req_rep := req.duplicate()
	req_rep["restore"] = "replay"
	var r_rep: Dictionary = await core.handle(req_rep)
	check(r_rep.get("D") == r1.get("D"), "replay restore and clone restore give identical D")
	# hash check of the baseline continuation itself
	var base: Variant = (await core.restore(s, T, "clone")).runner
	base.override = {"player": 0, "tick": T, "mode": "baseline", "latency_ticks": 0}
	await base.advance_to(T + H)
	check(base.sim.state_hash() == hashes[T + H], "baseline branch (latency 0) reproduces the source hash at T+H")

	# 5. reply path
	# an own building that can train something at T
	var at_t: Variant = (await core.restore(s, T, "clone")).runner
	var o: Dictionary = at_t.sim.observe(0)
	var bid := -1
	var unit := ""
	for k in o.get("available", {}).get("train", {}):
		if o.available.train[k].size() > 0 and str(k) != str(o.own.hq.id):
			bid = int(k)
			unit = str(o.available.train[k][0])
			break
	if bid == -1:
		bid = int(o.own.hq.id)
		unit = "worker"
	var reply := "PLAN: build up.\n<tool_call>{\"name\": \"train\", \"arguments\": {\"building\": %d, \"unit\": \"%s\"}}</tool_call>\n<tool_call>{\"name\": \"fly\", \"arguments\": {}}</tool_call>" % [bid, unit]
	var r2: Dictionary = await core.handle({"id": 2, "match": rp, "tick": T, "player": 0, "reply": reply, "latency_ticks": 40, "horizon": H})
	check(not r2.has("error"), "reply request: %s" % r2.get("error", ""))
	check(r2.get("parsed") == true and r2.get("n_calls") == 2, "reply parsed into 2 calls (got %s)" % str(r2.get("n_calls")))
	check(r2.get("accepted", []).size() == 1 and str(r2.accepted[0].get("tool")) == "train", "train accepted: %s" % str(r2.get("accepted")))
	check(r2.get("rejected", []).size() == 1 and r2.rejected[0].get("stage") == "validate", "bogus call rejected at validation: %s" % str(r2.get("rejected")))
	var r2b: Dictionary = await core.handle({"id": 3, "match": rp, "tick": T, "player": 0, "reply": reply, "latency_ticks": 40, "horizon": H})
	check(r2b.get("D") == r2.get("D"), "same reply twice gives identical D")
	var r3: Dictionary = await core.handle({"id": 4, "match": rp, "tick": T, "player": 0, "reply": "no idea", "horizon": H})
	check(r3.get("parsed") == false and r3.get("n_calls") == 0, "prose-only reply: parsed false")
	# native calls (as a server-side parser would deliver them)
	var r4: Dictionary = await core.handle({"id": 5, "match": rp, "tick": T, "player": 0, "reply": "PLAN: x",
		"native_calls": [{"name": "train", "arguments": {"building": bid, "unit": unit}}], "latency_ticks": 40, "horizon": H})
	check(r4.get("parser") == "native" and r4.get("accepted", []).size() == 1, "native call accepted: %s" % JSON.stringify(r4))

	# 6. K re-seeded continuations and horizons
	var r5: Dictionary = await core.handle({"id": 6, "match": rp, "tick": T, "player": 0, "baseline": true, "horizons": [200, H], "k": 3})
	check(r5.get("D_k", []).size() == 3 and r5.D_k[0] == r1.D, "K=3: first continuation (salt 0) equals the K=1 result")
	check(r5.get("D_h", {}).has("200") and r5.D_h.has(str(H)), "D_h has both horizons")
	var r6: Dictionary = await core.handle({"id": 7, "match": rp, "tick": T, "player": 0, "baseline": true, "horizon": H, "salt": 5})
	check(not r6.has("error"), "salted request ok")

	# 7. eval seeds are refused
	var rp_eval := ProjectSettings.globalize_path("user://branch_selftest/eval.replay.json")
	U.write_json(rp_eval, {"config": _source_config("", 900123), "checkpoints": {}})
	var r7: Dictionary = await core.handle({"id": 8, "match": rp_eval, "tick": 100, "player": 0, "baseline": true})
	check(str(r7.get("error", "")).contains("eval seed"), "eval seed refused: %s" % str(r7.get("error", "")))

	print("branch selftest: clone %.1f ms, restore-by-replay to %d ticks %.0f ms, rollout %d ticks %.0f ms" % [
		clone_ms, T, r_rep.ms_restore, H, r1.ms - r1.ms_restore])
	print("branch selftest: %d passed, %d failed (%.1f s)" % [passed, failed, (Time.get_ticks_msec() - t0) / 1000.0])
	quit(0 if failed == 0 else 1)

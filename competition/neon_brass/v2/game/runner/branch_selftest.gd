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
## Ruleset v2 (docs/spec-v2.md; _run_v2): a hard Overclock Hackers vs hard Drone Wing Suits match on a v2
## map, recording the rules-only prompt like the pool's sources, played past several restore points T.
## At each T, with deep digests (BranchRunner.runner_digest: every script variable of the sim, both bots
## and the scheduler, SHA-256) as well as the sim's state hash:
##  - a replay restore equals the source run at T, and stays equal to it for 1500 ticks
##  - a clone equals its original and stays in lockstep with it (and the source) for 1500 ticks
##  - a restore advanced from an earlier cached snapshot, and a snapshot cache hit, equal the source
##  - baseline (latency 0) reproduces the source at T+H
##  - the windows cover the v2 state: research in progress and done, doctrines, masts owned / being
##    captured / held, sensors, drones, unit and building ability cooldowns, the shared ability
##    cooldown, slows, jams, sweeps, expansions (depots), workers waiting at busy nodes
##  - a `research` reply (the 14th tool) is accepted, v2 D_parts carry tech, repeat / replay-vs-clone D
## Exit 0 = pass. `-- --only=v1` or `-- --only=v2` runs one part.

const U := preload("res://runner/rutil.gd")
const MatchRunnerScript := preload("res://runner/match_runner.gd")
const BranchRunnerScript := preload("res://runner/branch_runner.gd")
const Core := preload("res://runner/branch_core.gd")

const SEED := 4242
const T := 2500
const H := 600

const V2_SEED := 4371
const V2_TS := [3000, 6000, 8400]   # restore points (ascending; the second restores from the first's snapshot)
const V2_LOCK := 1500               # lockstep window after each T
const V2_STEP := 100                # digest compare every V2_STEP ticks inside a window
const V2_FEATURES := ["research", "tech_done", "doctrine", "masts_owned", "mast_capturing", "mast_hold", "sensors",
	"drones", "unit_ability_cd", "bld_ability_cd", "player_ability_cd", "slowed", "jammed", "reveals", "depots",
	"waiting"]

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
	_main.call_deferred()


func _main() -> void:
	var t0 := Time.get_ticks_msec()
	var only := ""
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--only="):
			only = a.trim_prefix("--only=")
	if only != "v2":
		await _run()
		print("branch selftest v1: %d passed, %d failed so far" % [passed, failed])
	if only != "v1":
		await _run_v2()
	print("branch selftest: %d passed, %d failed (%.1f s)" % [passed, failed, (Time.get_ticks_msec() - t0) / 1000.0])
	quit(0 if failed == 0 else 1)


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
	print("branch selftest v1: %.1f s" % ((Time.get_ticks_msec() - t0) / 1000.0))


# ------------------------------------------------------------------ ruleset v2

## The recording seat's prompt options, as the v2 league records them (rules-only, native tools, PLAN).
const V2_RECORD := {"rules": true, "native_tools": true, "plan": true, "max_commands": 12, "advisor": false, "ruleset": "v2"}


func _v2_config(replay_path: String, seed: int) -> Dictionary:
	# Overclock Hackers (tank jam + slows, hijack, sensors, masts, adaptive) vs Drone Wing Suits (drones, sweeps,
	# masts, turrets). Knobs go through "tune" (scripted_bot_v2 config_for), so the bot's tables are untouched.
	return {"ruleset": "v2", "map": "district_two", "max_ticks": 14000, "time_mode": "fast", "seed": seed,
		"match_id": "branch_selftest_v2", "replay_path": replay_path, "trace_path": "",
		"players": [
			{"faction": "hackers", "controller": {"type": "scripted", "level": "hard", "preset": "overclock",
				"record_prompt": V2_RECORD.duplicate(),
				"tune": {"every": 60, "sensors": 2, "jam": true, "hijack": true, "mast_squad": 3, "mast_at": 1800,
					"adaptive": true, "expand_at": 2400, "lab_at": 1800, "doctrine_at": 2400}}},
			{"faction": "suits", "controller": {"type": "scripted", "level": "hard", "preset": "drone_wing",
				"tune": {"sweeps": true, "mast_squad": 3, "mast_at": 1800, "turrets": 1, "turret_at": 2400,
					"expand_at": 2400, "lab_at": 1800, "doctrine_at": 2400}}}]}


## How much of each v2 mechanic is live in a sim right now (V2_FEATURES).
static func _census(sim: Variant) -> Dictionary:
	var c := {}
	for k in V2_FEATURES:
		c[k] = 0
	var t: int = sim.tick
	for e in sim._order:
		if not e.alive:
			continue
		if e.kind == 1:
			c.research += 1 if e.rtech != "" else 0
			c.doctrine += 1 if e.doctrine != "" else 0
			c.sensors += 1 if e.type == "sensor" else 0
			c.depots += 1 if e.type == "depot" else 0
			c.jammed += 1 if e.jammed_until > t else 0
			c.bld_ability_cd += 1 if e.ab_ready > t else 0
		elif e.kind == 0:
			c.drones += 1 if e.type == "drone" else 0
			c.slowed += 1 if e.slowed_until > t else 0
			c.unit_ability_cd += 1 if e.ab_ready > t else 0
			c.waiting += 1 if e.waiting else 0
	for pl in sim.players:
		c.tech_done += pl.tech_done.size()
		c.reveals += pl.reveals.size()
		c.mast_hold = maxi(c.mast_hold, pl.mast_hold)
		c.player_ability_cd += 1 if pl.ability_ready > t else 0
	for m in sim.masts:
		c.masts_owned += 1 if m.owner >= 0 else 0
		c.mast_capturing += 1 if m.capturer >= 0 else 0
	return c


func _same(a: Dictionary, b: Dictionary) -> String:
	var bad: Array = []
	for k in ["sim", "bot0", "bot1", "sched"]:
		if str(a.get(k)) != str(b.get(k)):
			bad.append(k)
	return ",".join(bad)


func _run_v2() -> void:
	var t0 := Time.get_ticks_msec()
	var rp := ProjectSettings.globalize_path("user://branch_selftest/src_v2.replay.json")
	var lock_ticks := {}   # ticks with a stored source digest
	var ts: Array = []     # restore points: seat 0's first decision tick at or after each of V2_TS
	# 1. source match: deep digests, hashes and the v2 census inside every window
	var src: Variant = MatchRunnerScript.new()
	var err: String = src.setup(_v2_config(rp, V2_SEED))
	check(err == "", "v2 source setup: " + err)
	check(src.ruleset == "v2" and src.sim.get("v2") == true, "v2 source runs ruleset v2")
	var dig := {}
	var hashes := {}
	var cover := {}
	for k in V2_FEATURES:
		cover[k] = 0
	var dig_ms := 0.0
	var n_dig := 0
	var last_t: int = V2_TS[-1] + 600 + V2_LOCK
	while not src.is_over() and src.sim.tick <= last_t:
		var x: int = src.sim.tick
		if ts.size() < V2_TS.size() and x >= int(V2_TS[ts.size()]) and int(src.agents[0]["ready_tick"]) <= x:
			ts.append(x)
			for i in range(V2_LOCK / V2_STEP + 1):
				lock_ticks[x + i * V2_STEP] = true
			if ts.size() == V2_TS.size():
				last_t = x + V2_LOCK
		if lock_ticks.has(x):
			var td := Time.get_ticks_usec()
			dig[x] = BranchRunnerScript.runner_digest(src)
			dig_ms += (Time.get_ticks_usec() - td) / 1000.0
			n_dig += 1
			hashes[x] = src.sim.state_hash()
			var c := _census(src.sim)
			for k in V2_FEATURES:
				cover[k] += 1 if int(c[k]) > 0 else 0
		await src.tick_once()
	while not src.is_over():
		await src.tick_once()
	src.finish()
	var src_ms := Time.get_ticks_msec() - t0
	check(dig.has(last_t), "v2 source reached tick %d (ended at %d, winner %d)" % [last_t, src.sim.tick, src.sim.winner()])
	var missing: Array = []
	for k in V2_FEATURES:
		if int(cover[k]) == 0:
			missing.append(k)
	check(missing.is_empty(), "the windows cover every v2 mechanic; never live: %s (census %s)" % [str(missing), str(cover)])
	print("branch selftest v2: source %d ticks in %d ms, %d digests %.1f ms each, restore points %s; window ticks with each mechanic live: %s" % [
		src.sim.tick, src_ms, n_dig, dig_ms / maxf(1, n_dig), str(ts), JSON.stringify(cover)])
	check(ts.size() == V2_TS.size(), "v2: seat 0 decides at or after each of %s (got %s)" % [str(V2_TS), str(ts)])
	if ts.size() != V2_TS.size() or not dig.has(last_t):
		return

	var core: Variant = Core.new()
	var s: Dictionary = core.load_source(rp)
	check(not s.has("error") and s.get("ruleset") == "v2", "v2 load_source: %s %s" % [s.get("error", ""), s.get("ruleset")])
	check(not bool(s.config.players[0].controller.has("record_prompt")), "record_prompt dropped from the restored config")

	# 2. per T: replay restore == source; clone == original == source over the window
	var clone_ms := 0.0
	var replay_ms := 0.0
	for t in ts:
		var tr := Time.get_ticks_msec()
		var rr: Dictionary = await core.restore(s, t, "replay")
		replay_ms = Time.get_ticks_msec() - tr
		check(not rr.has("error"), "v2 replay restore to %d: %s" % [t, rr.get("error", "")])
		if rr.has("error"):
			continue
		var a: Variant = rr.runner
		var want_cps: Array = []
		for cp in range(1000, t + 1, 1000):
			want_cps.append(cp)
		check(rr.verified == want_cps, "v2 T=%d: checkpoints %s verified (got %s)" % [t, str(want_cps), str(rr.verified)])
		check(a.sim.state_hash() == hashes[t], "v2 T=%d: replay-restored hash equals the source's" % t)
		var da: Dictionary = a.deep_digest()
		var diff := _same(da, dig[t])
		check(diff == "", "v2 T=%d: replay-restored deep digest equals the source's (differs: %s)" % [t, diff])
		var tc := Time.get_ticks_usec()
		var b: Variant = a.clone()
		clone_ms = (Time.get_ticks_usec() - tc) / 1000.0
		diff = _same(b.deep_digest(), da)
		check(diff == "", "v2 T=%d: clone deep digest equals its original's (differs: %s)" % [t, diff])
		var lock_ok := true
		var at: int = t
		for i in range(1, V2_LOCK / V2_STEP + 1):
			at = t + i * V2_STEP
			await a.advance_to(at)
			await b.advance_to(at)
			var d1: Dictionary = a.deep_digest()
			var d2: Dictionary = b.deep_digest()
			var e1 := _same(d1, dig.get(at, {}))
			var e2 := _same(d2, dig.get(at, {}))
			if e1 != "" or e2 != "" or a.sim.tick != at or b.sim.tick != at:
				lock_ok = false
				print("  v2 T=%d diverged by tick %d: replay vs source [%s], clone vs source [%s]" % [t, at, e1, e2])
				break
		check(lock_ok, "v2 T=%d: replay restore and its clone stay bit-identical to the source for %d ticks (digest every %d)" % [
			t, V2_LOCK, V2_STEP])

	# 3. snapshot cache: restore T0 (stored), then T1 advanced from T0's snapshot, then T1 again (cache hit)
	core.clear_cache()
	var c0: Dictionary = await core.restore(s, ts[0], "clone")
	check(c0.get("how") == "advance" and c0.get("from_tick") == 0, "v2: first restore advances from tick 0")
	var c1: Dictionary = await core.restore(s, ts[1], "clone")
	check(c1.get("how") == "advance" and c1.get("from_tick") == ts[0], "v2: second restore advances from the T0 snapshot (%s from %s)" % [
		c1.get("how"), c1.get("from_tick")])
	var diff1 := _same(c1.runner.deep_digest(), dig[ts[1]])
	check(diff1 == "", "v2: restore advanced from a snapshot equals the source (differs: %s)" % diff1)
	var c2: Dictionary = await core.restore(s, ts[1], "clone")
	check(c2.get("how") == "cache_hit", "v2: third restore is a snapshot cache hit")
	var diff2 := _same(c2.runner.deep_digest(), dig[ts[1]])
	check(diff2 == "", "v2: snapshot cache hit equals the source (differs: %s)" % diff2)

	# 4. baseline at latency 0 reproduces the source at T+H
	for t in ts:
		var base: Variant = (await core.restore(s, t, "clone")).runner
		base.override = {"player": 0, "tick": t, "mode": "baseline", "latency_ticks": 0}
		await base.advance_to(t + H)
		check(base.branch_info.has("rec"), "v2 T=%d: the baseline override fired (T is a decision tick of seat 0)" % t)
		var db := _same(base.deep_digest(), dig[t + H])
		check(db == "" and base.sim.state_hash() == hashes[t + H], "v2 T=%d: baseline (latency 0) reproduces the source at T+H (differs: %s)" % [t, db])

	# 5. requests: research reply accepted, repeat / replay-vs-clone give the same D, tech in D_parts
	var cands: Array = []   # [affordable, t, p, building, tech]; an affordable one first
	for t in ts:
		var rt: Variant = (await core.restore(s, t, "clone")).runner
		for p in 2:
			var o: Dictionary = rt.sim.observe(p)
			var avail: Dictionary = o.get("available", {}).get("research", {})
			for k in avail:
				for tech in avail[k]:
					var ok: bool = int(o.resources.brass) >= int(rt.sim.tdata[tech].get("cost", 0))
					cands.append([ok, t, p, int(k), str(tech)])
	cands.sort_custom(func(x, y): return x[0] and not y[0])
	var done_research := false
	for cand in cands.slice(0, 1):
		if true:
			var affordable: bool = cand[0]
			var t: int = cand[1]
			var p: int = cand[2]
			var bid: int = cand[3]
			var tech: String = cand[4]
			var reply := "PLAN: research.\n<tool_call>{\"name\": \"research\", \"arguments\": {\"building\": %d, \"tech\": \"%s\"}}</tool_call>" % [bid, tech]
			var rq := {"id": 20, "match": rp, "tick": t, "player": p, "reply": reply, "latency_ticks": 0, "horizon": H}
			var r1: Dictionary = await core.handle(rq)
			check(not r1.has("error") and r1.get("ruleset") == "v2", "v2 research request: %s" % r1.get("error", ""))
			var val_rej: Array = r1.get("rejected", []).filter(func(x): return x.get("stage") == "validate")
			check(r1.get("n_calls") == 1 and val_rej.is_empty(), "v2: research passes the v2 tool table (%s)" % JSON.stringify(r1.get("rejected")))
			if affordable:
				check(r1.get("accepted", []).size() == 1 and str(r1.accepted[0].get("tool")) == "research", "v2: affordable research accepted by the sim: %s" % JSON.stringify(r1.get("accepted")))
			check(r1.get("D_parts", {}).get("me", {}).has("tech"), "v2 D_parts carry the tech value")
			var r2: Dictionary = await core.handle(rq)
			check(r2.get("D") == r1.get("D") and r2.get("restore") == "cache_hit", "v2: the same reply twice gives identical D")
			var rq3 := rq.duplicate()
			rq3["restore"] = "replay"
			var r3: Dictionary = await core.handle(rq3)
			check(r3.get("D") == r1.get("D"), "v2: replay restore and clone restore give identical D")
			print("branch selftest v2: research %s at %d (seat %d, T=%d, affordable %s) D=%.1f, rollout %d ticks %.0f ms" % [
				tech, bid, p, t, affordable, r1.D, H, r1.ms - r1.ms_restore])
			done_research = true
	check(done_research, "v2: some restore point has a lab with research available")
	print("branch selftest v2: clone %.1f ms, restore-by-replay to %d ticks %.0f ms (%.1f s)" % [
		clone_ms, ts[-1], replay_ms, (Time.get_ticks_msec() - t0) / 1000.0])

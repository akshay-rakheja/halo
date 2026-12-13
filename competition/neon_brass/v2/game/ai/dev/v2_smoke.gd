extends SceneTree
## Dev CLI: the v2 scripted bot over whole games, for crashes, stuck states and rejected commands.
##   godot --headless --path game -s res://ai/dev/v2_smoke.gd -- [--map=district_two] [--p0=hard] [--p1=normal]
##       [--preset0=] [--preset1=] [--f0=hackers --f1=suits] [--ticks=24000] [--seed=1] [--verbose] [--native]
## With a v2 sim (rules.json of the match says "ruleset": "v2"), the match runs as v2. --native forces that.
## Without one, it runs the v1 sim on the v2 map and tags each observation "ruleset": "v2" (plus the v2 keys the
## bot reads), so v2-only commands come back rejected: that mode tests robustness only, not strength.

const BotV2 = preload("res://ai/scripted_bot_v2.gd")


func _initialize() -> void:
	_main.call_deferred()


static func args() -> Dictionary:
	var out := {}
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--"):
			var kv := a.substr(2).split("=", true, 1)
			out[kv[0]] = kv[1] if kv.size() > 1 else "true"
	return out


func _main() -> void:
	var a := args()
	var f := [String(a.get("f0", "hackers")), String(a.get("f1", "suits"))]
	var Sim: Variant = load("res://sim/sim.gd")
	var native := a.has("native")
	var cfg := {"seed": int(a.get("seed", "1")), "map": String(a.get("map", "district_two")),
		"max_ticks": int(a.get("ticks", "24000")),
		"players": [{"faction": f[0], "controller": {"type": "scripted"}}, {"faction": f[1], "controller": {"type": "scripted"}}]}
	if native:
		cfg["ruleset"] = "v2"
	var world: Object = Sim.new(cfg)
	var o0: Dictionary = world.observe(0)
	native = native or String(o0.get("ruleset", "")) == "v2"
	var bots: Array = []
	for p in 2:
		var c := {"type": "scripted", "level": String(a.get("p%d" % p, "normal"))}
		if String(a.get("preset%d" % p, "")) != "":
			c["preset"] = String(a.get("preset%d" % p))
		bots.append(BotV2.new(p, c, f[p]))
	var max_ticks := int(a.get("ticks", "24000"))
	var ready := [0, 0]
	var last: Array = [[], []]
	var stats := [{}, {}]
	var errs := [{}, {}]
	var n_cmd := [0, 0]
	var n_rej := [0, 0]
	var n_dec := [0, 0]
	var verbose := a.has("verbose")
	var t0 := Time.get_ticks_msec()
	while world.tick < max_ticks and world.winner() < 0:
		for p in 2:
			if world.tick < ready[p]:
				continue
			var obs: Dictionary = world.observe(p)
			if not native:
				obs["ruleset"] = "v2"
				obs.resources["pop_max"] = int(obs.resources.get("pop_cap", 40))
				obs["masts"] = []
				obs["mast_hold"] = {"you": 0, "enemy": 0, "need": 3600, "majority": 0}
				obs["tech"] = {"done": [], "researching": [], "doctrine": null}
			var d: Dictionary = bots[p].decide(obs, {"tick": world.tick, "last_results": last[p]})
			n_dec[p] += 1
			var res: Array = []
			var wait := 1
			for c in d.commands:
				if c.tool == "wait":
					wait = int(c.ticks)
					continue
				n_cmd[p] += 1
				var r: Dictionary = world.submit(p, c, -1)
				res.append({"cmd": c, "result": r})
				var key := String(c.tool) + ("." + String(c.get("building", c.get("ability", c.get("tech", "")))) if c.tool in ["build", "use_ability", "research"] else "")
				stats[p][key] = int(stats[p].get(key, 0)) + 1
				if not r.get("ok", false):
					n_rej[p] += 1
					var ek := key + ":" + String(r.get("error", "?"))
					errs[p][ek] = int(errs[p].get(ek, 0)) + 1
			last[p] = res
			if verbose:
				print("p%d t=%d %s" % [p, obs.tick, d.thinking])
			ready[p] = world.tick + maxi(10, wait)
		world.step()
	var out := {"native_v2": native, "map": cfg.map, "winner": world.winner(), "ticks": world.tick,
		"wall_ms": Time.get_ticks_msec() - t0, "decisions": n_dec, "commands": n_cmd, "rejected": n_rej,
		"rej_pct": [snappedf(100.0 * n_rej[0] / maxi(1, n_cmd[0]), 0.1), snappedf(100.0 * n_rej[1] / maxi(1, n_cmd[1]), 0.1)],
		"errors": errs, "tools": stats}
	if world.has_method("win_reason"):
		out["end_reason"] = world.win_reason()
	for p in 2:
		var o: Dictionary = world.observe(p)
		var counts := {}
		for u in o.own.units:
			counts[u.type] = int(counts.get(u.type, 0)) + int(u.get("count", 1))
		var bs := {}
		for b in o.own.buildings:
			bs[b.type] = int(bs.get(b.type, 0)) + 1
		out["final_p%d" % p] = {"brass": o.resources.brass, "pop": o.resources.pop, "units": counts, "buildings": bs}
	print(JSON.stringify(out))
	quit(0)

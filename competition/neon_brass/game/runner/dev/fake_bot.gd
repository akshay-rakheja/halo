extends RefCounted
# DEV ONLY. Minimal Controller (spec §8) that reads only spec §9 observation fields, so it can
# drive both the dev fake sim and (as a smoke bot) the real Sim. AI lane owns the real bots.
# Set `latency_ms` > 0 to emulate an LLM: decide() then awaits a timer of that length and
# reports thinking text + token counts, which exercises fast/realtime think-cost accounting.

var player: int = 0
var latency_ms: int = 0
var jitter_ms: int = 0
var label: String = "dev_bot"
var _n: int = 0


func _init(p: int = 0, cfg: Dictionary = {}) -> void:
	player = p
	latency_ms = int(cfg.get("latency_ms", 0))
	jitter_ms = int(cfg.get("jitter_ms", 0))
	label = str(cfg.get("type", "dev_bot"))


func decide(obs: Dictionary, ctx: Dictionary) -> Dictionary:
	var t0 := Time.get_ticks_msec()
	if latency_ms > 0:
		var ms := latency_ms + (_n * 37) % (jitter_ms + 1)
		var tree := Engine.get_main_loop() as SceneTree
		await tree.create_timer(ms / 1000.0, true, false, true).timeout
	_n += 1
	var cmds := plan(obs)
	var thinking := ""
	if latency_ms > 0:
		thinking = "tick %d: brass %d, %d units. last decision cost %d ticks. Plan: %s" % [
			int(obs.get("tick", 0)), int(obs.get("resources", {}).get("brass", 0)),
			obs.get("own", {}).get("units", []).size(), int(ctx.get("last_cost", {}).get("ticks", 0)),
			", ".join(cmds.map(func(c): return str(c.get("tool"))))]
		cmds.append({"tool": "note", "text": "keep economy rolling"})
	cmds.append({"tool": "wait", "ticks": 10})
	var out := {"commands": cmds, "thinking": thinking, "latency_ms": (Time.get_ticks_msec() - t0) if latency_ms > 0 else 0}
	if latency_ms > 0:
		out["tokens"] = {"prompt": 900, "completion": 60, "reasoning": thinking.length() / 4}
		out["prompt_meta"] = {"system_hash": "dev", "model": "dev-fake-llm", "backend": "dev"}
	return out


func plan(obs: Dictionary) -> Array:
	var cmds: Array = []
	var own: Dictionary = obs.get("own", {})
	var hq: Dictionary = own.get("hq", {})
	var units: Array = own.get("units", [])
	var res: Array = obs.get("visible_resources", [])
	var brass: int = int(obs.get("resources", {}).get("brass", 0))
	var workers := 0
	var army: Array = []
	for u in units:
		if u.get("type") == "worker":
			workers += 1
		elif u.get("state") == "idle":
			army.append(int(u["id"]))
	# idle workers -> nearest node
	var idle: Array = obs.get("summary", {}).get("idle_workers", [])
	if not idle.is_empty() and not res.is_empty() and not hq.is_empty():
		var best: Dictionary = res[0]
		var bd := INF
		for r in res:
			var d := Vector2(float(r["x"]) - float(hq["x"]), float(r["y"]) - float(hq["y"])).length()
			if d < bd:
				bd = d
				best = r
		cmds.append({"tool": "gather", "units": idle.map(func(i): return int(i)), "node": int(best["id"])})
	var train_av: Dictionary = obs.get("available", {}).get("train", {})
	# production: any building that can train infantry does so; HQ makes workers (or infantry
	# on sims where the HQ can train it)
	var has_barracks := false
	var barracks_ids: Array = []
	for b in own.get("buildings", []):
		if b.get("type") == "barracks":
			has_barracks = true
			if b.get("done", true) and b.get("queue", []).size() < 2:
				barracks_ids.append(int(b["id"]))
	for bid in barracks_ids:
		if "infantry" in train_av.get(str(bid), []) and brass >= 70:
			cmds.append({"tool": "train", "building": bid, "unit": "infantry", "count": 1})
			brass -= 70
	if not hq.is_empty() and hq.get("queue", []).size() < 2:
		var want := "worker" if workers < 8 else "infantry"
		var avail: Array = train_av.get(str(int(hq["id"])), [])
		if want in avail and brass >= (50 if want == "worker" else 100):
			cmds.append({"tool": "train", "building": int(hq["id"]), "unit": want, "count": 1})
			brass -= 50
	# one barracks once the economy runs, placed toward the map centre (cycle spots on failure)
	if not has_barracks and workers >= 6 and brass >= 150 and "barracks" in obs.get("available", {}).get("build", []) and not hq.is_empty():
		var builder := -1
		for u in units:
			if u.get("type") == "worker":
				builder = int(u["id"])
		var d := 1 if float(hq["x"]) < 32.0 else -1
		var spots := [Vector2i(5, 1), Vector2i(1, 5), Vector2i(6, 4), Vector2i(4, 6), Vector2i(7, 0), Vector2i(0, 7)]
		var s: Vector2i = spots[_n % spots.size()]
		if builder != -1:
			cmds.append({"tool": "build", "unit": builder, "building": "barracks",
				"x": int(float(hq["x"])) + d * s.x, "y": int(float(hq["y"])) + d * s.y})
	# attack when we have a squad: known enemy HQ, else map.enemy_start, else mirror of own HQ
	if army.size() >= 5 and not hq.is_empty():
		var tx := 63.0 - float(hq["x"])
		var ty := 63.0 - float(hq["y"])
		var es: Variant = obs.get("map", {}).get("enemy_start")
		if es is Array and es.size() == 2:
			tx = float(es[0])
			ty = float(es[1])
		var known: Array = obs.get("known_enemy_buildings", [])
		if not known.is_empty():
			tx = float(known[0]["x"])
			ty = float(known[0]["y"])
		cmds.append({"tool": "attack_move", "units": army, "x": tx, "y": ty})
	return cmds

extends SceneTree
## Dev CLI: scripted bot vs scripted bot.
##   godot --headless --path game -s res://ai/dev/bot_match.gd -- --p0=hard --p1=normal [--f0=hackers --f1=suits] [--ticks=36000] [--world=fake|sim] [--seed=1] [--verbose]
## --world=sim uses res://sim/sim.gd (SIM lane) when present, else falls back to the fake world.

const Bot = preload("res://ai/scripted_bot.gd")
const FakeWorld = preload("res://ai/dev/fake_world.gd")
const Driver = preload("res://ai/dev/match_driver.gd")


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
	var f0 := String(a.get("f0", "hackers"))
	var f1 := String(a.get("f1", "suits"))
	var world: Object = null
	var wname := String(a.get("world", "fake"))
	if wname == "sim" and ResourceLoader.exists("res://sim/sim.gd"):
		var Sim: Variant = load("res://sim/sim.gd")
		var cfg := {"seed": int(a.get("seed", "1")), "map": String(a.get("map", "res://data/maps/district_one.json")),
			"max_ticks": int(a.get("ticks", "36000")),
			"players": [{"faction": f0, "controller": {"type": "scripted", "level": a.get("p0", "normal")}},
				{"faction": f1, "controller": {"type": "scripted", "level": a.get("p1", "normal")}}]}
		world = Sim.new(cfg)
	else:
		wname = "fake"
		world = FakeWorld.new([f0, f1])
	var cs := [Bot.new(0, {"type": "scripted", "level": a.get("p0", "normal")}, f0),
		Bot.new(1, {"type": "scripted", "level": a.get("p1", "normal")}, f1)]
	var verbose := a.has("verbose")
	var last_print := [-1]
	var on_dec := func(p: int, obs: Dictionary, d: Dictionary) -> void:
		var minute := int(obs.tick) / 1200
		if p == 1 and minute != last_print[0]:
			last_print[0] = minute
			print("  ", _line(world, 0), " | ", _line(world, 1))
		if verbose:
			print("  p%d t=%d %s" % [p, obs.tick, d.thinking])
	var t0 := Time.get_ticks_msec()
	var r: Dictionary = await Driver.run(world, cs, int(a.get("ticks", "36000")), on_dec)
	r["wall_ms"] = Time.get_ticks_msec() - t0
	r["world"] = wname
	r["p0"] = "%s/%s" % [a.get("p0", "normal"), f0]
	r["p1"] = "%s/%s" % [a.get("p1", "normal"), f1]
	print(JSON.stringify(r))
	quit(0)


static func _line(world: Object, p: int) -> String:
	var o: Dictionary = world.observe(p)
	var counts := {}
	for u in o.own.units:
		counts[u.type] = int(counts.get(u.type, 0)) + int(u.get("count", 1))
	var bs := PackedStringArray()
	for b in o.own.buildings:
		bs.append(String(b.type).substr(0, 1) + ("" if b.done else "*"))
	return "t=%5d p%d brass=%4d w=%2d i=%2d k=%2d [%s] hq=%s" % [o.tick, p, o.resources.brass, counts.get("worker", 0),
		counts.get("infantry", 0), counts.get("tank", 0), ",".join(bs), str(o.own.hq.hp) if o.own.hq != null else "-"]

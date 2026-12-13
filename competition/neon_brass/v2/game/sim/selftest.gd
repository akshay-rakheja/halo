extends SceneTree
## Sim self-test. Run:
##   godot --headless --path game -s res://sim/selftest.gd            (unit checks + determinism + smoke + perf)
##   godot --headless --path game -s res://sim/selftest.gd -- --balance   (also a multi-seed balance sweep)
## Exit code 0 = all checks passed.

const SimScript := preload("res://sim/sim.gd")
const SMALL := "res://data/maps/test_small.json"
const D1 := "res://data/maps/district_one.json"

var fails := 0
var checks := 0


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var t0 := Time.get_ticks_msec()
	test_commands()
	test_stale_ids()
	test_economy()
	test_placement_and_build()
	test_training()
	test_combat()
	test_fog()
	test_hijack()
	test_observe_view()
	test_determinism_and_replay()
	test_smoke_match()
	test_perf()
	if "--balance" in args:
		balance_sweep(int(_arg(args, "--seeds", "6")))
	print("")
	print("SELFTEST %s: %d checks, %d failed (%.1fs)" % ["PASS" if fails == 0 else "FAIL", checks, fails, (Time.get_ticks_msec() - t0) / 1000.0])
	quit(0 if fails == 0 else 1)


func _arg(args: PackedStringArray, key: String, def: String) -> String:
	for a in args:
		if a.begins_with(key + "="):
			return a.substr(key.length() + 1)
	return def


func check(cond: bool, what: String) -> void:
	checks += 1
	if not cond:
		fails += 1
		print("  FAIL: ", what)


func section(name: String) -> void:
	print("[%s]" % name)


func small(seed := 1, f0 := "hackers", f1 := "suits") -> SimScript:
	return SimScript.new({"seed": seed, "map": SMALL, "players": [{"faction": f0}, {"faction": f1}]})


func run(s: SimScript, n: int) -> void:
	for i in n:
		s.step()


func ids_of(s: SimScript, p: int, type: String) -> Array:
	var out: Array = []
	for e in s._order:
		if e.alive and e.owner == p and e.type == type:
			out.append(e.id)
	return out


func first_of(s: SimScript, p: int, type: String) -> int:
	var a := ids_of(s, p, type)
	return a[0] if not a.is_empty() else -1


func nodes(s: SimScript) -> Array:
	var out: Array = []
	for e in s._order:
		if e.alive and e.kind == SimScript.K_RESOURCE:
			out.append(e.id)
	return out


# ------------------------------------------------------------------ unit checks

func test_commands() -> void:
	section("commands / error codes")
	var s := small()
	var w0 := first_of(s, 0, "worker")
	var w1 := first_of(s, 1, "worker")
	var hq0 := first_of(s, 0, "hq")
	check(s.submit(0, {"tool": "dance"}).get("error", "ok") == "bad_tool", "bad_tool")
	check(s.submit(0, {"tool": "move", "units": [w0]}).get("error", "ok") == "bad_args", "move without x,y -> bad_args")
	check(s.submit(0, {"tool": "move", "units": [w0], "x": 99, "y": 1}).get("error", "ok") == "bad_args", "off-map move -> bad_args")
	check(s.submit(0, {"tool": "move", "units": [w1], "x": 5, "y": 5}).get("error", "ok") == "not_owner", "not_owner")
	check(s.submit(0, {"tool": "move", "units": [9999], "x": 5, "y": 5}).get("error", "ok") == "no_such_entity", "no_such_entity")
	check(s.submit(0, {"tool": "train", "building": hq0, "unit": "tank"}).get("error", "ok") == "bad_args", "hq cannot train tank")
	check(s.submit(0, {"tool": "train", "building": hq0, "unit": "worker", "count": 3})["ok"], "train 3 workers ok")
	check(s.submit(0, {"tool": "train", "building": hq0, "unit": "worker", "count": 3}).get("error", "ok") == "queue_full", "pending commands reserve queue slots")
	check(s.submit(0, {"tool": "train", "building": hq0, "unit": "worker", "count": 2})["ok"], "fill queue to 5")
	s.step()
	check(s.submit(0, {"tool": "train", "building": hq0, "unit": "worker", "count": 1}).get("error", "ok") == "queue_full", "queue_full after 5 queued")
	check(s.submit(0, {"tool": "wait", "ticks": 10})["ok"], "wait accepted (not queued)")
	check(s.submit(1, {"tool": "use_ability", "unit": w1, "ability": "hijack", "target": w0}).get("error", "ok") == "no_ability", "suits worker has no_ability")
	# string ids and float ids (LLM-style) are accepted
	check(s.submit(0, {"tool": "move", "units": [str(w0)], "x": 6.0, "y": 12.0})["ok"], "string ids accepted")
	var h_before := s.state_hash()
	var r := s.submit(0, {"tool": "build", "unit": w0, "building": "barracks", "x": 29, "y": 29})
	check(not r["ok"], "invalid build rejected")
	check(s.state_hash() == h_before, "rejected command does not mutate state")
	var s2 := small()
	var w2a := first_of(s2, 0, "worker")
	s2.debug_set_brass(0, 200)
	check(s2.submit(0, {"tool": "build", "unit": w2a, "building": "barracks", "x": 10, "y": 8})["ok"], "first build ok")
	check(s2.submit(0, {"tool": "build", "unit": w2a, "building": "barracks", "x": 10, "y": 12}).get("error", "ok") == "cant_afford", "pending build reserves brass")
	s2.debug_set_brass(0, 1000)
	check(s2.submit(0, {"tool": "build", "unit": w2a, "building": "barracks", "x": 11, "y": 9}).get("error", "ok") == "bad_placement", "pending build reserves footprint")
	var g := s.submit(0, {"tool": "group", "op": "set", "slot": 1, "units": [w0]})
	check(g["ok"], "group set")
	var rc := s.submit(0, {"tool": "group", "op": "recall", "slot": 1})
	check(rc["ok"] and rc["units"] == [w0], "group recall returns ids")
	run(s, 5)
	# kill a worker via debug to check 'dead'
	var e = s.debug_ent(w1)
	e.hp = 0
	e.alive = false
	s._dead.append(e)
	s._cleanup()
	check(s.submit(1, {"tool": "stop", "units": [w1]}).get("error", "ok") == "dead", "dead entity -> dead")
	var log := s.action_log()
	check(log.size() >= 2, "action log records applied commands")


func _kill(s: SimScript, id: int) -> void:
	var e = s.debug_ent(id)
	e.hp = 0
	e.alive = false
	s._dead.append(e)
	s._cleanup()


## Issue #24: stale ids in multi-unit commands are skipped, not fatal.
func test_stale_ids() -> void:
	section("multi-unit commands skip dead/unknown ids")
	var s := small()
	var a := s.debug_spawn(0, "infantry", 6, 6)
	var b := s.debug_spawn(0, "infantry", 7, 6)
	var c := s.debug_spawn(0, "infantry", 8, 6)
	var e1 := first_of(s, 1, "worker")
	run(s, 2)
	_kill(s, a)
	var r := s.submit(0, {"tool": "move", "units": [a, b], "x": 10, "y": 10})
	check(r["ok"] and r.get("skipped", []) == [a], "move with one dead id: ok, skipped=[dead] (%s)" % [r])
	check(not r.has("units"), "move result does not expose the internal unit list")
	r = s.submit(0, {"tool": "stop", "units": [9999, b]})
	check(r["ok"] and r.get("skipped", []) == [9999], "unknown id skipped (%s)" % [r])
	check(s.submit(0, {"tool": "move", "units": [a], "x": 10, "y": 10}).get("error", "ok") == "dead", "only dead ids -> dead")
	var r2 := s.submit(0, {"tool": "move", "units": [9999, a], "x": 10, "y": 10})
	check(r2.get("error", "ok") == "dead", "no live ids -> error of the lowest id (ids are sorted) (%s)" % [r2])
	check(s.submit(0, {"tool": "move", "units": [a, e1], "x": 10, "y": 10}).get("error", "ok") == "not_owner", "live enemy id still -> not_owner")
	check(s.submit(0, {"tool": "move", "units": [b], "x": 10, "y": 10}).get("skipped", null) == null, "no skips -> no skipped key")
	r = s.submit(0, {"tool": "build", "unit": b, "building": "barracks", "x": 3, "y": 3})
	check(not r.has("units") and not r.has("skipped"), "single-unit command result unchanged (%s)" % [r])
	# apply-time: units alive at submit, one dies before the command applies
	run(s, 1)
	r = s.submit(0, {"tool": "attack_move", "units": [b, c], "x": 12, "y": 12}, s.tick + 20)
	check(r["ok"] and not r.has("skipped"), "delayed attack_move accepted")
	_kill(s, b)
	run(s, 25)
	var uc = s.debug_ent(c)
	check(uc.order == SimScript.O_AMOVE, "delayed command still applied to the survivor (order %d)" % uc.order)
	var noted := false
	for nt in s.players[0].notes:
		if String(nt[1]).begins_with("attack_move applied without 1"):
			noted = true
	check(noted, "apply-time skip leaves a note for the controller")


func test_economy() -> void:
	section("economy")
	var s := small()
	var ws := ids_of(s, 0, "worker")
	var nd := nodes(s)
	# nearest node to p0 HQ
	var best := -1
	var bd := 1 << 40
	var hq = s.debug_ent(first_of(s, 0, "hq"))
	for id in nd:
		var n = s.debug_ent(id)
		var d: int = (n.x - hq.x) * (n.x - hq.x) + (n.y - hq.y) * (n.y - hq.y)
		if d < bd:
			bd = d
			best = id
	var b0: int = s.players[0].brass
	check(s.submit(0, {"tool": "gather", "units": ws, "node": best})["ok"], "gather accepted")
	run(s, 1200)
	var gained: int = s.players[0].brass - b0
	print("  4 hacker workers, 60 s: +%d brass" % gained)
	check(gained >= 120 and gained <= 600, "income in plausible range (got %d)" % gained)
	check(s.stats()[0]["resources_gathered"] == gained, "stats.resources_gathered tracks deposits")
	var nd_e = s.debug_ent(best)
	check(nd_e.amount == 1500 - gained - _carried(s, ws) or nd_e.amount < 1500, "node depletes")
	# suits workers carry more
	var s2 := small(1, "suits", "hackers")
	var ws2 := ids_of(s2, 0, "worker")
	s2.submit(0, {"tool": "gather", "units": ws2, "node": best})
	run(s2, 1200)
	var g2: int = s2.players[0].brass - 500
	print("  4 suits workers, 60 s: +%d brass" % g2)
	check(g2 > gained, "suits income > hackers income per worker")
	# pop cap
	var s3 := small()
	s3.debug_set_brass(0, 100000)
	for i in 36:
		s3.debug_spawn(0, "worker", 3.5, 12.5)
	var hq3 := first_of(s3, 0, "hq")
	check(s3.submit(0, {"tool": "train", "building": hq3, "unit": "worker", "count": 1}).get("error", "ok") == "pop_cap", "pop_cap at 40")
	var s4 := small()
	s4.debug_set_brass(0, 10)
	check(s4.submit(0, {"tool": "train", "building": first_of(s4, 0, "hq"), "unit": "worker"}).get("error", "ok") == "cant_afford", "cant_afford")


func _carried(s: SimScript, ws: Array) -> int:
	var c := 0
	for id in ws:
		c += s.debug_ent(id).carrying
	return c


func test_placement_and_build() -> void:
	section("placement / construction")
	var s := small()
	var w := first_of(s, 0, "worker")
	check(s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 15, "y": 12}).get("error", "ok") == "bad_placement", "blocked terrain -> bad_placement")
	check(s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 5, "y": 5}).get("error", "ok") == "bad_placement", "overlapping HQ -> bad_placement")
	check(s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 30, "y": 30}).get("error", "ok") == "bad_placement", "off-map/unexplored -> bad_placement")
	check(s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 8, "y": 2}).get("error", "ok") == "bad_placement", "on brass node -> bad_placement")
	check(s.submit(0, {"tool": "build", "unit": w, "building": "factory", "x": 10, "y": 8}).get("error", "ok") == "requires_building", "factory needs barracks")
	s.debug_set_brass(0, 50)
	check(s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 10, "y": 8}).get("error", "ok") == "cant_afford", "barracks cant_afford")
	s.debug_set_brass(0, 500)
	var r := s.submit(0, {"tool": "build", "unit": w, "building": "barracks", "x": 10, "y": 8})
	check(r["ok"], "valid barracks placement ok: %s" % [r])
	s.step()
	check(s.players[0].brass == 500 - 140, "cost charged at placement")
	var b := first_of(s, 0, "barracks")
	check(b != -1, "construction site exists")
	check(not s.debug_ent(b).done, "site not done yet")
	check(s.submit(0, {"tool": "train", "building": b, "unit": "infantry"}).get("error", "ok") == "requires_building", "cannot train in unfinished building")
	run(s, 700)
	check(s.debug_ent(b).done, "worker finished barracks")
	check(s.debug_ent(b).hp == s.debug_ent(b).max_hp, "finished building at full hp")
	check(s.stats()[0]["buildings_built"] == 1, "stats.buildings_built")
	var w2: int = ids_of(s, 0, "worker")[1]
	check(s.submit(0, {"tool": "build", "unit": w2, "building": "factory", "x": 10, "y": 12})["ok"], "factory allowed after barracks")


func test_training() -> void:
	section("training queue / rally / cancel")
	var s := small()
	var hq := first_of(s, 0, "hq")
	var nd: int = nodes(s)[0]
	check(s.submit(0, {"tool": "set_rally", "building": hq, "node": nd})["ok"], "rally on node")
	check(s.submit(0, {"tool": "train", "building": hq, "unit": "worker", "count": 2})["ok"], "train 2")
	s.step()
	var wc: int = s.udata["worker"]["hackers"]["cost"]
	check(s.players[0].brass == 500 - 2 * wc, "charged 2x worker cost")
	check(s.submit(0, {"tool": "cancel", "building": hq, "index": 1})["ok"], "cancel slot 1")
	s.step()
	check(s.players[0].brass == 500 - wc, "refund on cancel")
	run(s, 260)
	var ws := ids_of(s, 0, "worker")
	check(ws.size() == 5, "worker trained (have %d)" % ws.size())
	var nw = s.debug_ent(ws[ws.size() - 1])
	check(nw.order == SimScript.O_GATHER, "rally-to-node worker auto-gathers")
	check(s.stats()[0]["units_built"] == 1, "stats.units_built")


func test_combat() -> void:
	section("combat")
	var s := small()
	var a := s.debug_spawn(0, "infantry", 12.5, 24.5)
	var b := s.debug_spawn(1, "infantry", 15.5, 24.5)
	run(s, 400)
	var ea = s.debug_ent(a)
	var eb = s.debug_ent(b)
	var dead_a: bool = ea == null
	var dead_b: bool = eb == null
	check(dead_a != dead_b, "1v1 infantry: exactly one dies (a dead=%s b dead=%s)" % [dead_a, dead_b])
	var st := s.stats()
	check(st[0]["kills"] + st[1]["kills"] == 1, "kill credited")
	check(st[0]["units_lost"] + st[1]["units_lost"] == 1, "loss counted")
	var evs := s.events_since(0)
	var shots := 0
	var deaths := 0
	for e in evs:
		if e["type"] == "shot":
			shots += 1
		if e["type"] == "death":
			deaths += 1
	check(shots > 3 and deaths == 1, "shot + death events (%d shots)" % shots)
	# attack-move continues to its goal after killing something on the way
	var sa := small()
	var am := sa.debug_spawn(0, "tank", 11.5, 26.5)
	var victim := sa.debug_spawn(1, "worker", 8.5, 27.5)
	sa.submit(0, {"tool": "attack_move", "units": [am], "x": 2.5, "y": 29.5})
	run(sa, 600)
	var ame = sa.debug_ent(am)
	check(sa.debug_ent(victim) == null, "attack_move kills target en route")
	check(ame != null and absi(ame.x - 2500) <= 1500 and absi(ame.y - 29500) <= 1500, "attack_move resumes to its goal after a kill (at %s,%s)" % [ame.x if ame else -1, ame.y if ame else -1])
	# tank splash hits a clump
	var s2 := small()
	var t := s2.debug_spawn(1, "tank", 24.5, 25.5)
	var clump: Array = []
	for i in 4:
		clump.append(s2.debug_spawn(0, "worker", 20.5 + (i % 2) * 0.4, 25.5 + (i / 2) * 0.4))
	run(s2, 120)
	var hurt := 0
	for id in clump:
		var e = s2.debug_ent(id)
		if e == null or e.hp < e.max_hp:
			hurt += 1
	check(hurt >= 2, "tank splash damages several units (%d hurt)" % hurt)
	# attack command on a visible building; tanks get building bonus
	var s3 := small()
	var tk := s3.debug_spawn(0, "tank", 11.5, 26.5)
	var hq1 := first_of(s3, 1, "hq")
	check(s3.submit(0, {"tool": "attack", "units": [tk], "target": hq1}).get("error", "ok") == "not_visible", "attack on fogged HQ -> not_visible")
	s3.submit(0, {"tool": "move", "units": [tk], "x": 20.5, "y": 25.5})
	run(s3, 100)
	check(s3.submit(0, {"tool": "attack", "units": [tk], "target": hq1})["ok"], "attack visible HQ")
	var hp0: int = s3.debug_ent(hq1).hp
	run(s3, 300)
	check(s3.debug_ent(hq1).hp < hp0, "HQ took damage")
	# hq kill decides the game
	var s4 := small()
	var h1 = s4.debug_ent(first_of(s4, 1, "hq"))
	h1.hp = 5
	var k := s4.debug_spawn(0, "infantry", 24.0, 26.0)
	check(s4.win_reason() == "", "win_reason empty while running")
	s4.submit(0, {"tool": "attack", "units": [k], "target": h1.id})
	run(s4, 200)
	check(s4.winner() == 0, "destroying enemy HQ wins (winner=%d)" % s4.winner())
	check(s4.win_reason() == "hq", "win_reason hq (%s)" % s4.win_reason())
	# tick cap -> winner by HQ hp %
	var s5 := SimScript.new({"seed": 3, "map": SMALL, "max_ticks": 50})
	s5.debug_ent(first_of(s5, 0, "hq")).hp -= 100
	run(s5, 60)
	check(s5.winner() == 1 and s5.tick == 50, "tick cap: higher HQ hp%% wins (winner=%d tick=%d)" % [s5.winner(), s5.tick])
	check(s5.win_reason() == "tick_cap", "win_reason tick_cap (%s)" % s5.win_reason())


func test_fog() -> void:
	section("fog of war")
	var s := small()
	var o := s.observe(0)
	check(o["visible_enemies"].is_empty(), "no enemies visible at start")
	check(o["known_enemy_buildings"].is_empty(), "enemy HQ unknown at start")
	var sc := s.debug_spawn(0, "infantry", 22.5, 21.5)
	var e1 := s.debug_spawn(1, "worker", 22.5, 28.5)
	run(s, 10)
	var vis_ids: Array = []
	for e in s.observe(0)["visible_enemies"]:
		vis_ids.append(e["id"])
	check(vis_ids.has(e1) or s.debug_ent(e1) == null, "enemy near scout becomes visible")
	check(s.observe(0)["known_enemy_buildings"].size() >= 1, "enemy HQ remembered once seen")
	s.submit(0, {"tool": "move", "units": [sc], "x": 3.5, "y": 25.5})
	run(s, 200)
	var o2 := s.observe(0)
	var hq_vis := false
	for e in o2["visible_enemies"]:
		if e["type"] == "hq":
			hq_vis = true
	check(not hq_vis, "HQ not in visible_enemies after scout leaves")
	check(o2["known_enemy_buildings"].size() >= 1, "HQ still in known_enemy_buildings (last-known)")
	var v := s.view(0)
	var ghost := false
	for e in v["entities"]:
		if e.get("ghost", false):
			ghost = true
	check(ghost, "view() shows last-known ghost building")
	check(s.view(-1)["entities"].size() > v["entities"].size() - 1, "omniscient view")


func test_hijack() -> void:
	section("hijack ability")
	var s := small()
	var cut := s.debug_spawn(0, "infantry", 18.5, 24.5)
	var wk := s.debug_spawn(1, "worker", 21.5, 24.5)
	run(s, 5)
	var r := s.submit(0, {"tool": "use_ability", "unit": cut, "ability": "hijack", "target": wk})
	check(r["ok"], "hijack accepted %s" % [r])
	run(s, 3)
	check(s.debug_ent(wk).owner == 0, "worker converted to hackers")
	var wk2 := s.debug_spawn(1, "worker", 19.5, 25.5)
	run(s, 5)
	check(s.submit(0, {"tool": "use_ability", "unit": cut, "ability": "hijack", "target": wk2}).get("error", "ok") == "on_cooldown", "on_cooldown after use")
	check(s.submit(0, {"tool": "use_ability", "unit": cut, "ability": "overclock", "target": wk2}).get("error", "ok") == "no_ability", "unknown ability -> no_ability")
	var cut2 := s.debug_spawn(0, "infantry", 18.5, 25.5)
	run(s, 5)
	check(s.submit(0, {"tool": "use_ability", "unit": cut2, "ability": "hijack", "target": wk2}).get("error", "ok") == "on_cooldown", "hijack cooldown is shared player-wide")
	var sinf := s.debug_spawn(1, "infantry", 22.5, 22.5)
	check(s.submit(1, {"tool": "use_ability", "unit": sinf, "ability": "hijack", "target": cut}).get("error", "ok") == "no_ability", "suits infantry: no_ability")


func test_observe_view() -> void:
	section("observe / view shape")
	var s := SimScript.new({"seed": 5, "map": D1})
	var o := s.observe(0)
	for k in ["tick", "clock", "you", "faction", "map", "resources", "last_decision", "own", "visible_enemies", "visible_resources", "known_enemy_buildings", "summary", "available", "events"]:
		check(o.has(k), "observe has '%s'" % k)
	check(o["own"]["hq"] != null and o["own"]["units"].size() == 4, "4 workers + HQ")
	check(o["visible_resources"].size() >= 3, "home brass nodes visible (%d)" % o["visible_resources"].size())
	check(o["available"]["build_spots"]["3x3"].size() > 0, "build spots suggested")
	var spot: Array = o["available"]["build_spots"]["3x3"][0]
	check(s.placement_error(0, "barracks", spot[0], spot[1]) == "", "suggested spot is valid")
	var js := JSON.stringify(o)
	check(JSON.parse_string(js) is Dictionary, "observe is JSON-safe")
	print("  observe json chars at start: %d (~%d tokens)" % [js.length(), js.length() / 4])
	var v := s.view(0)
	check(v["visible"] is PackedByteArray and v["visible"].size() == 64 * 64, "view visible bytes")
	var e0: Dictionary = v["entities"][0]
	for k in ["id", "owner", "kind", "type", "x", "y", "hp", "max_hp", "facing", "state", "target", "progress", "carrying"]:
		check(e0.has(k), "view entity has '%s'" % k)
	var hq1 := first_of(s, 1, "hq")
	var seen := false
	for e in v["entities"]:
		if e["id"] == hq1:
			seen = true
	check(not seen, "enemy HQ hidden in fogged view")


# ------------------------------------------------------------------ scripted bot (trivial inline command script)

class Bot:
	var p := 0
	var attack_value := 900
	var waves := 0
	var last_attack := -10000
	var workers_target := 12
	var spots_used := {}
	var max_barracks := 2
	var later_value := 600
	var inf_queue := 2
	var tank_queue := 1

	## variant >= 0 draws a strategy (attack thresholds, worker count, barracks count, unit mix)
	## from a seeded RNG, so balance sweeps test many "mirror-ish" strategies, not one knife edge.
	func _init(player: int, variant: int = -1) -> void:
		p = player
		if variant >= 0:
			var r := RandomNumberGenerator.new()
			r.seed = variant
			attack_value = 650 + r.randi_range(0, 600)
			later_value = 400 + r.randi_range(0, 400)
			workers_target = 10 + r.randi_range(0, 5)
			max_barracks = 1 + r.randi_range(0, 2)
			inf_queue = 1 + r.randi_range(0, 1)
			tank_queue = r.randi_range(0, 1) + (1 if max_barracks == 1 else 0)

	func act(s) -> void:
		var o: Dictionary = s.observe(p)
		var brass: int = o["resources"]["brass"]
		var hq = o["own"]["hq"]
		if hq == null:
			return
		var workers: Array = []
		var army: Array = []
		var infantry: Array = []
		for u in o["own"]["units"]:
			if u.has("count"):
				for id in u["ids"]:
					if u["type"] == "worker":
						workers.append({"id": id, "state": "?", "orders": "gather"})
					else:
						army.append({"id": id, "type": u["type"], "orders": "?"})
				continue
			if u["type"] == "worker":
				workers.append(u)
			else:
				army.append(u)
				if u["type"] == "infantry":
					infantry.append(u)
		var res: Array = o["visible_resources"]
		var hx: float = hq["x"]
		var hy: float = hq["y"]
		res.sort_custom(func(a, b): return (a["x"] - hx) ** 2 + (a["y"] - hy) ** 2 < (b["x"] - hx) ** 2 + (b["y"] - hy) ** 2)
		# idle workers -> nearest nodes, round robin over the closest 3
		var k := 0
		for wid in o["summary"]["idle_workers"]:
			if res.is_empty():
				break
			s.submit(p, {"tool": "gather", "units": [wid], "node": res[k % mini(3, res.size())]["id"]})
			k += 1
		var barracks: Array = []
		var factory: Array = []
		for b in o["own"]["buildings"]:
			if b["type"] == "barracks":
				barracks.append(b)
			elif b["type"] == "factory":
				factory.append(b)
		# economy
		if workers.size() < workers_target and hq["queue"].size() < 2 and brass >= 55:
			if s.submit(p, {"tool": "train", "building": hq["id"], "unit": "worker"})["ok"]:
				brass -= 55
		var spots: Array = o["available"]["build_spots"].get("3x3", [])
		var builder := -1
		for wu in workers:
			if wu.get("orders", "") == "gather" and wu.get("carrying", 0) == 0:
				builder = wu["id"]
		if builder == -1 and not workers.is_empty():
			builder = workers[0]["id"]
		var bcost := 160
		if (barracks.size() == 0 and workers.size() >= 6 or barracks.size() == 1 and factory.size() == 1 and brass >= 350 and barracks.size() < max_barracks) and brass >= bcost and not spots.is_empty() and builder != -1:
			if s.submit(p, {"tool": "build", "unit": builder, "building": "barracks", "x": spots[0][0], "y": spots[0][1]})["ok"]:
				brass -= bcost
		elif barracks.size() > 0 and barracks[0]["done"] and factory.is_empty() and brass >= 250 and not spots.is_empty() and builder != -1:
			if s.submit(p, {"tool": "build", "unit": builder, "building": "factory", "x": spots[0][0], "y": spots[0][1]})["ok"]:
				brass -= 250
		# army production
		var ci: int = s.udata["infantry"][o["faction"]]["cost"]
		var ct: int = s.udata["tank"][o["faction"]]["cost"]
		for f in factory:
			if f["done"] and f["queue"].size() < tank_queue and brass >= ct:
				if s.submit(p, {"tool": "train", "building": f["id"], "unit": "tank"})["ok"]:
					brass -= ct
		for b in barracks:
			if b["done"] and b["queue"].size() < inf_queue and brass >= ci:
				if s.submit(p, {"tool": "train", "building": b["id"], "unit": "infantry"})["ok"]:
					brass -= ci
		# hijack opportunistically
		for inf in infantry:
			if inf.get("ability_ready_in", 1) == 0:
				for en in o["visible_enemies"]:
					if en["type"] == "worker" and (en["x"] - inf["x"]) ** 2 + (en["y"] - inf["y"]) ** 2 <= 16.0:
						s.submit(p, {"tool": "use_ability", "unit": inf["id"], "ability": "hijack", "target": en["id"]})
						break
		# production rallies to a staging point in front of the base; attack by army value (not
		# supply, which would make the cheap faction attack first and trickle in)
		var ys: Array = o["map"]["your_start"]
		var es: Array = o["map"]["enemy_start"]
		var stx: float = ys[0] + (es[0] - ys[0]) * 0.22
		var sty: float = ys[1] + (es[1] - ys[1]) * 0.22
		for b in barracks + factory:
			if b["done"] and not b.has("rally"):
				s.submit(p, {"tool": "set_rally", "building": b["id"], "x": stx, "y": sty})
		var t: int = o["tick"]
		var home: Array = []
		var value := 0
		for u in army:
			if u.get("orders", "?") != "attack_move":
				home.append(u["id"])
				value += int(s.udata[u["type"]][o["faction"]]["cost"])
		if o["summary"]["threats_near_hq"] >= 2 and not home.is_empty():
			s.submit(p, {"tool": "attack_move", "units": home, "x": hx, "y": hy})
		elif t - last_attack >= 100 and value >= attack_value:
			s.submit(p, {"tool": "attack_move", "units": home, "x": es[0], "y": es[1]})
			last_attack = t
			waves += 1
			attack_value = later_value


static func play(cfg: Dictionary, max_ticks: int, hashes: Array = [], vary: bool = false) -> SimScript:
	var s := SimScript.new(cfg)
	var sd := int(cfg.get("seed", 0))
	var bots := [Bot.new(0, sd * 7919 + 1 if vary else -1), Bot.new(1, sd * 7919 + 2 if vary else -1)]
	while s.tick < max_ticks and s.winner() == -1:
		if s.tick % 10 == 0:
			bots[0].act(s)
			bots[1].act(s)
		s.step()
		if s.tick % 100 == 0:
			hashes.append(s.state_hash())
	return s


func test_determinism_and_replay() -> void:
	section("determinism / replay")
	var cfg := {"seed": 42, "map": D1, "players": [{"faction": "hackers"}, {"faction": "suits"}]}
	var h1: Array = []
	var h2: Array = []
	var s1 := play(cfg, 4000, h1)
	var s2 := play(cfg, 4000, h2)
	check(h1.size() == 40 and h1 == h2, "same seed + same commands -> identical state_hash every 100 ticks (%d samples)" % h1.size())
	var fh := SimScript.replay_hash(cfg, s1.action_log(), s1.tick)
	check(fh == s1.state_hash(), "replay from action_log reproduces final hash (%d vs %d)" % [fh, s1.state_hash()])
	# JSON round trip of the action log (as replay files do)
	var js := JSON.stringify(s1.action_log())
	var back: Array = JSON.parse_string(js)
	var fh2 := SimScript.replay_hash(cfg, back, s1.tick)
	check(fh2 == s1.state_hash(), "replay survives JSON round trip")
	var h3: Array = []
	var cfg2 := cfg.duplicate()
	cfg2["seed"] = 43
	play(cfg2, 4000, h3)
	check(h3 != h1, "different seed -> different trajectory")
	print("  log entries: %d, final hash %d" % [s1.action_log().size(), s1.state_hash()])


func test_smoke_match() -> void:
	section("smoke match (scripted bot vs scripted bot)")
	var cfg := {"seed": 7, "map": D1, "players": [{"faction": "hackers"}, {"faction": "suits"}]}
	var t0 := Time.get_ticks_usec()
	var s := play(cfg, 72000)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	var st := s.stats()
	print("  winner=%d after %d ticks (%s game time), wall %.0f ms" % [s.winner(), s.tick, s._clock(s.tick), ms])
	print("  p0 %s" % [st[0]])
	print("  p1 %s" % [st[1]])
	check(s.winner() == 0 or s.winner() == 1, "match reaches a decisive winner")
	check(s.win_reason() == "hq" or s.win_reason() == "elimination", "win_reason hq or elimination (%s)" % s.win_reason())
	check(st[0]["units_built"] > 5 and st[1]["units_built"] > 5, "both sides trained units")
	check(st[0]["kills"] > 0 and st[1]["kills"] > 0, "both sides fought")
	var evs := s.events_since(s.tick - 600)
	var types := {}
	for e in evs:
		types[e["type"]] = true
	check(types.has("hq_destroyed") or types.has("alert"), "game-ending event emitted")


func test_perf() -> void:
	section("performance")
	# a mid-game-like state: ~100 entities with two armies fighting and economies running
	var s := SimScript.new({"seed": 9, "map": D1})
	var bots := [Bot.new(0), Bot.new(1)]
	while s.tick < 4800:
		if s.tick % 10 == 0:
			bots[0].act(s)
			bots[1].act(s)
		s.step()
	for p in 2:
		for i in 30:
			var x := 28.5 + (i % 6) + (p * 8 - 4)
			var y := 26.5 + (i / 6) + p * 4
			s.debug_spawn(p, "infantry" if i % 3 else "tank", x, y)
	var units := 0
	for e in s._order:
		if e.alive:
			units += 1
	var n := 2000
	var t0 := Time.get_ticks_usec()
	for i in n:
		if s.winner() != -1:
			break
		s.step()
	var us := Time.get_ticks_usec() - t0
	var tps := n * 1000000.0 / maxf(1.0, us)
	print("  %d entities, %d ticks in %.1f ms -> %.0f ticks/s (headless, sim only)" % [units, n, us / 1000.0, tps])
	check(units >= 90, "bench has ~100 entities (%d)" % units)
	check(tps >= 2000.0, "headless sim >= 2000 ticks/s (got %.0f)" % tps)


func balance_sweep(seeds: int) -> void:
	section("balance sweep (%d seeds per pairing)" % seeds)
	for pair in [["hackers", "suits"], ["suits", "hackers"], ["hackers", "hackers"], ["suits", "suits"]]:
		var wins := [0, 0, 0]
		var mins: Array = []
		for sd in seeds:
			var cfg := {"seed": 100 + sd, "map": D1, "players": [{"faction": pair[0]}, {"faction": pair[1]}]}
			var s := play(cfg, 72000, [], true)
			var w := s.winner()
			wins[w if w >= 0 else 2] += 1
			mins.append(snappedf(s.tick / 1200.0, 0.1))
		print("  %s vs %s: p0 wins %d, p1 wins %d, draws %d; minutes %s" % [pair[0], pair[1], wins[0], wins[1], wins[2], mins])

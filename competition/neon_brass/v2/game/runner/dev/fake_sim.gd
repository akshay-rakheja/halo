extends RefCounted
# DEV ONLY. A tiny deterministic stand-in for the SIM lane's `Sim` (spec §2), used by the
# HARNESS lane to test scheduling, traces and replays before the real sim lands.
# Same public API as Sim. No class_name on purpose (the real one owns `Sim`).
# Rules are deliberately crude: HQ trains workers and infantry, barracks trains infantry,
# infantry shoots, workers gather brass. Integer math, milli-tiles, seeded RNG, id order.

const TICK_MS := 50
const MT := 1000  # milli-tiles per tile

const STATS := {
	"worker":   {"hp": 40,   "cost": 50,  "speed": 90,  "range": 1000, "dmg": 3,  "cd": 20, "vision": 6000, "train": 100},
	"infantry": {"hp": 60,   "cost": 100, "speed": 110, "range": 4000, "dmg": 8,  "cd": 16, "vision": 8000, "train": 160},
	"tank":     {"hp": 200,  "cost": 300, "speed": 70,  "range": 5000, "dmg": 25, "cd": 40, "vision": 8000, "train": 300},
	"hq":       {"hp": 1500, "cost": 400, "vision": 9000},
	"barracks": {"hp": 400,  "cost": 150, "vision": 6000, "build": 300},
	"factory":  {"hp": 600,  "cost": 200, "vision": 6000, "build": 400},
}
const TRAINS := {"hq": ["worker", "infantry"], "barracks": ["infantry"], "factory": ["tank"]}

var tick: int = 0
var config: Dictionary
var rng := RandomNumberGenerator.new()
var ents: Dictionary = {}          # id -> entity dict
var next_id: int = 1
var brass: Array = [500, 500]
var gathered: Array = [0, 0]
var built: Array = [0, 0]
var lost: Array = [0, 0]
var kills: Array = [0, 0]
var bbuilt: Array = [0, 0]
var groups: Array = [{}, {}]
var queue: Array = []              # [{apply_tick, seq, player, cmd}]
var _seq: int = 0
var _log: Array = []
var _events: Array = []
var _winner: int = -1
var max_ticks: int = 72000
var factions: Array = ["hackers", "suits"]
var starts: Array = [Vector2i(8000, 8000), Vector2i(55000, 55000)]
# spec-v2 stand-ins (the world itself is the same in both rulesets): obs.ruleset, a map "pool" resolved by
# seed like the real sim (rules.map_pool[seed % len]), win_reason() and the unfogged observe_full().
const FAKE_POOL := ["dev_pool_a", "dev_pool_b", "dev_pool_c"]
var ruleset: String = "v1"
var map_name: String = "dev_fake"
var _win_reason: String = ""
var _omni: bool = false


func _init(cfg: Dictionary = {}) -> void:
	config = cfg
	rng.seed = int(cfg.get("seed", 1))
	max_ticks = int(cfg.get("max_ticks", 72000))
	ruleset = str(cfg.get("ruleset", "v1"))
	if str(cfg.get("map", "")) == "pool":
		map_name = FAKE_POOL[posmod(int(cfg.get("seed", 1)), FAKE_POOL.size())]
	var ps: Array = cfg.get("players", [])
	for i in range(min(2, ps.size())):
		factions[i] = str(ps[i].get("faction", factions[i]))
	_spawn_world()


func _spawn_world() -> void:
	for p in range(2):
		var s: Vector2i = starts[p]
		_add("building", "hq", p, s.x, s.y)
		for k in range(4):
			_add("unit", "worker", p, s.x + 2000 + k * 600, s.y + 2000)
		var d := 1 if p == 0 else -1
		for k in range(3):
			var r := _add("resource", "brass_node", -1, s.x + d * (5000 + k * 1500), s.y + d * (1000 - k * 2500))
			r["amount"] = 3000
	for k in range(2):
		var r2 := _add("resource", "brass_node", -1, 30000 + k * 4000, 34000 - k * 4000)
		r2["amount"] = 3000


func _add(kind: String, type: String, owner: int, x: int, y: int) -> Dictionary:
	var st: Dictionary = STATS.get(type, {"hp": 1})
	var e := {
		"id": next_id, "owner": owner, "kind": kind, "type": type, "x": x, "y": y,
		"hp": int(st.get("hp", 1)), "max_hp": int(st.get("hp", 1)), "state": "idle", "target": -1,
		"carrying": 0, "cd": 0, "order": "", "tx": x, "ty": y, "queue": [], "progress": 1000,
		"rally": null, "amount": 0, "gather_node": -1, "phase": 0,
	}
	ents[next_id] = e
	next_id += 1
	return e


# ---------------------------------------------------------------- commands
func submit(player: int, cmd: Dictionary, apply_tick: int = -1) -> Dictionary:
	var err := _validate(player, cmd)
	if err != "":
		return {"ok": false, "error": err}
	var at := apply_tick if apply_tick >= 0 else tick + 1
	if at <= tick:
		at = tick + 1
	queue.append({"apply_tick": at, "seq": _seq, "player": player, "cmd": cmd.duplicate(true)})
	_seq += 1
	return {"ok": true}


func _own_alive(player: int, id) -> String:
	var i := int(id)
	if not ents.has(i):
		return "no_such_entity"
	if ents[i]["owner"] != player:
		return "not_owner"
	return ""


func _validate(player: int, cmd: Dictionary) -> String:
	var tool := str(cmd.get("tool", ""))
	match tool:
		"move", "attack_move", "stop", "attack", "gather":
			if not (cmd.get("units") is Array) or cmd["units"].is_empty():
				return "bad_args"
			for u in cmd["units"]:
				var e := _own_alive(player, u)
				if e != "":
					return e
			if tool == "attack":
				if not ents.has(int(cmd.get("target", -1))):
					return "no_such_entity"
			if tool == "gather":
				var n := int(cmd.get("node", -1))
				if not ents.has(n) or ents[n]["kind"] != "resource":
					return "no_such_entity"
			if tool in ["move", "attack_move"] and (not cmd.has("x") or not cmd.has("y")):
				return "bad_args"
			return ""
		"train":
			var b := _own_alive(player, cmd.get("building", -1))
			if b != "":
				return b
			var bt: String = ents[int(cmd["building"])]["type"]
			var u: String = str(cmd.get("unit", ""))
			if not TRAINS.get(bt, []).has(u):
				return "bad_args"
			var n2 := int(cmd.get("count", 1))
			if ents[int(cmd["building"])]["queue"].size() + n2 > 5:
				return "queue_full"
			if brass[player] < int(STATS[u]["cost"]) * n2:
				return "cant_afford"
			return ""
		"build":
			var w := _own_alive(player, cmd.get("unit", -1))
			if w != "":
				return w
			var bname := str(cmd.get("building", ""))
			if not bname in ["barracks", "factory"]:
				return "bad_args"
			if brass[player] < int(STATS[bname]["cost"]):
				return "cant_afford"
			var x := int(cmd.get("x", -1))
			var y := int(cmd.get("y", -1))
			if x < 0 or y < 0 or x > 62 or y > 62:
				return "bad_placement"
			return ""
		"set_rally", "cancel":
			return _own_alive(player, cmd.get("building", -1))
		"use_ability":
			return "no_ability"
		"group":
			return ""
	return "bad_tool"


func _apply(player: int, cmd: Dictionary) -> void:
	var tool := str(cmd["tool"])
	match tool:
		"move", "attack_move":
			for u in cmd["units"]:
				var e: Dictionary = ents.get(int(u), {})
				if e.is_empty():
					continue
				e["order"] = tool
				e["tx"] = int(float(cmd["x"]) * MT)
				e["ty"] = int(float(cmd["y"]) * MT)
				e["target"] = -1
				e["state"] = "moving"
		"stop":
			for u in cmd["units"]:
				var e: Dictionary = ents.get(int(u), {})
				if not e.is_empty():
					e["order"] = ""
					e["state"] = "idle"
					e["target"] = -1
		"attack":
			for u in cmd["units"]:
				var e: Dictionary = ents.get(int(u), {})
				if not e.is_empty():
					e["order"] = "attack"
					e["target"] = int(cmd["target"])
		"gather":
			for u in cmd["units"]:
				var e: Dictionary = ents.get(int(u), {})
				if not e.is_empty() and e["type"] == "worker":
					e["order"] = "gather"
					e["gather_node"] = int(cmd["node"])
					e["phase"] = 0
		"train":
			var b: Dictionary = ents[int(cmd["building"])]
			for k in range(int(cmd.get("count", 1))):
				var u2 := str(cmd["unit"])
				if brass[player] >= int(STATS[u2]["cost"]) and b["queue"].size() < 5:
					brass[player] -= int(STATS[u2]["cost"])
					b["queue"].append({"unit": u2, "left": int(STATS[u2]["train"])})
		"build":
			var bname := str(cmd["building"])
			if brass[player] >= int(STATS[bname]["cost"]):
				brass[player] -= int(STATS[bname]["cost"])
				var nb := _add("building", bname, player, int(cmd["x"]) * MT, int(cmd["y"]) * MT)
				nb["progress"] = 0
				nb["hp"] = 1
				nb["state"] = "constructing"
				_event("build_start", nb)
		"set_rally":
			var b2: Dictionary = ents[int(cmd["building"])]
			b2["rally"] = [int(float(cmd.get("x", 0)) * MT), int(float(cmd.get("y", 0)) * MT)]
		"cancel":
			var b3: Dictionary = ents[int(cmd["building"])]
			var idx := int(cmd.get("index", 0))
			if idx >= 0 and idx < b3["queue"].size():
				brass[player] += int(STATS[b3["queue"][idx]["unit"]]["cost"])
				b3["queue"].remove_at(idx)
		"group":
			if str(cmd.get("op", "")) == "set":
				groups[player][int(cmd.get("slot", 0))] = cmd.get("units", [])
	_log.append({"tick": tick, "player": player, "cmd": cmd})


# ---------------------------------------------------------------- simulation
func step() -> void:
	if _winner != -1:
		return
	tick += 1
	var due: Array = []
	var rest: Array = []
	for q in queue:
		if q["apply_tick"] <= tick:
			due.append(q)
		else:
			rest.append(q)
	queue = rest
	due.sort_custom(func(a, b): return a["seq"] < b["seq"])
	for q in due:
		if _validate(q["player"], q["cmd"]) == "":
			_apply(q["player"], q["cmd"])
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		if not ents.has(id):
			continue
		var e: Dictionary = ents[id]
		if e["kind"] == "building":
			_tick_building(e)
		elif e["kind"] == "unit":
			_tick_unit(e)
	_reap()
	if _winner == -1 and tick >= max_ticks:
		var a := _hq_frac(0)
		var b := _hq_frac(1)
		_winner = 0 if a > b else (1 if b > a else 2)
		_win_reason = "tick_cap"


func _hq_frac(p: int) -> int:
	for id in ents:
		var e: Dictionary = ents[id]
		if e["owner"] == p and e["type"] == "hq":
			return e["hp"] * 1000 / e["max_hp"]
	return 0


func _tick_building(b: Dictionary) -> void:
	if b["progress"] < 1000:
		b["progress"] += 1000 / int(STATS[b["type"]]["build"]) + 1
		b["hp"] = max(1, b["max_hp"] * min(b["progress"], 1000) / 1000)
		if b["progress"] >= 1000:
			b["progress"] = 1000
			b["state"] = "idle"
			bbuilt[b["owner"]] += 1
			_event("build_done", b)
		return
	if b["queue"].is_empty():
		b["state"] = "idle"
		return
	b["state"] = "training"
	var q: Dictionary = b["queue"][0]
	q["left"] -= 1
	if q["left"] <= 0:
		b["queue"].remove_at(0)
		var off := 2500 if b["owner"] == 0 else -2500
		var u := _add("unit", q["unit"], b["owner"], b["x"] + off, b["y"] + off + rng.randi_range(-800, 800))
		built[b["owner"]] += 1
		_event("train_done", u)
		if b["rally"] != null:
			u["order"] = "move"
			u["tx"] = b["rally"][0]
			u["ty"] = b["rally"][1]


func _dist(a: Dictionary, b: Dictionary) -> int:
	return _isqrt((a["x"] - b["x"]) * (a["x"] - b["x"]) + (a["y"] - b["y"]) * (a["y"] - b["y"]))


static func _isqrt(n: int) -> int:
	if n <= 0:
		return 0
	var x := n
	var y := (x + 1) / 2
	while y < x:
		x = y
		y = (x + n / x) / 2
	return x


func _move_toward(e: Dictionary, tx: int, ty: int) -> bool:
	var dx: int = tx - e["x"]
	var dy: int = ty - e["y"]
	var d := _isqrt(dx * dx + dy * dy)
	var sp: int = STATS[e["type"]]["speed"]
	if d <= sp:
		e["x"] = tx
		e["y"] = ty
		return true
	e["x"] += dx * sp / d
	e["y"] += dy * sp / d
	return false


func _nearest_enemy(e: Dictionary, radius: int) -> int:
	var best := -1
	var bd := radius + 1
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		var o: Dictionary = ents[id]
		if o["owner"] < 0 or o["owner"] == e["owner"] or o["hp"] <= 0:
			continue
		var d := _dist(e, o)
		if d < bd:
			bd = d
			best = id
	return best


func _shoot(e: Dictionary, t: Dictionary) -> void:
	if e["cd"] > 0:
		return
	var st: Dictionary = STATS[e["type"]]
	var dmg: int = int(st["dmg"]) + rng.randi_range(0, 2)
	e["cd"] = int(st["cd"])
	t["hp"] -= dmg
	_events.append({"tick": tick, "type": "shot", "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "from": e["id"], "to": t["id"], "owner": e["owner"], "damage": dmg})
	if t["hp"] <= 0 and e["owner"] >= 0:
		kills[e["owner"]] += 1


func _tick_unit(e: Dictionary) -> void:
	if e["cd"] > 0:
		e["cd"] -= 1
	var st: Dictionary = STATS[e["type"]]
	match e["order"]:
		"move":
			if _move_toward(e, e["tx"], e["ty"]):
				e["order"] = ""
				e["state"] = "idle"
		"attack", "attack_move", "":
			var tid: int = e["target"]
			if e["order"] != "attack" and e["type"] != "worker":
				tid = _nearest_enemy(e, int(st["vision"]))
			if tid != -1 and ents.has(tid) and ents[tid]["hp"] > 0:
				e["target"] = tid
				var t: Dictionary = ents[tid]
				if _dist(e, t) <= int(st["range"]):
					e["state"] = "attacking"
					_shoot(e, t)
				else:
					e["state"] = "moving"
					_move_toward(e, t["x"], t["y"])
			elif e["order"] == "attack_move":
				e["target"] = -1
				e["state"] = "moving"
				if _move_toward(e, e["tx"], e["ty"]):
					e["order"] = ""
					e["state"] = "idle"
			else:
				e["target"] = -1
				if e["order"] == "attack":
					e["order"] = ""
				e["state"] = "idle"
		"gather":
			_tick_gather(e)


func _tick_gather(e: Dictionary) -> void:
	e["state"] = "gathering"
	var nid: int = e["gather_node"]
	if e["phase"] == 0:
		if not ents.has(nid) or ents[nid]["amount"] <= 0:
			e["order"] = ""
			e["state"] = "idle"
			return
		var n: Dictionary = ents[nid]
		e["target"] = nid
		if _dist(e, n) <= 1200:
			e["phase"] = 1
			e["cd"] = 20
		else:
			_move_toward(e, n["x"], n["y"])
	elif e["phase"] == 1:
		if e["cd"] <= 0:
			var n2: Dictionary = ents.get(nid, {})
			var amt := 10 if factions[e["owner"]] == "hackers" else 14
			if not n2.is_empty():
				amt = min(amt, n2["amount"])
				n2["amount"] -= amt
			e["carrying"] = amt
			e["phase"] = 2
			_events.append({"tick": tick, "type": "gather", "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "from": e["id"], "owner": e["owner"]})
	else:
		var hq := _own_hq(e["owner"])
		if hq.is_empty():
			e["order"] = ""
			return
		if _dist(e, hq) <= 2000 or _move_toward(e, hq["x"], hq["y"]):
			brass[e["owner"]] += e["carrying"]
			gathered[e["owner"]] += e["carrying"]
			e["carrying"] = 0
			e["phase"] = 0
			_events.append({"tick": tick, "type": "deposit", "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "from": e["id"], "owner": e["owner"]})


func _own_hq(p: int) -> Dictionary:
	for id in ents:
		var e: Dictionary = ents[id]
		if e["owner"] == p and e["type"] == "hq":
			return e
	return {}


func _reap() -> void:
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		var e: Dictionary = ents[id]
		if e["kind"] == "resource":
			if e["amount"] <= 0:
				ents.erase(id)
			continue
		if e["hp"] <= 0:
			lost[e["owner"]] += 1
			_events.append({"tick": tick, "type": "death", "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "to": id, "unit_type": e["type"], "owner": e["owner"]})
			ents.erase(id)
			if e["type"] == "hq" and _winner == -1:
				_events.append({"tick": tick, "type": "hq_destroyed", "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "owner": e["owner"]})
				_winner = 1 - int(e["owner"])
				_win_reason = "hq"


func _event(type: String, e: Dictionary) -> void:
	_events.append({"tick": tick, "type": type, "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "from": e["id"], "unit_type": e["type"], "owner": e["owner"]})


# ---------------------------------------------------------------- queries
func _visible_to(p: int, o: Dictionary) -> bool:
	for id in ents:
		var e: Dictionary = ents[id]
		if e["owner"] == p and _dist(e, o) <= int(STATS[e["type"]].get("vision", 6000)):
			return true
	return false


func _r1(v: int) -> float:
	return roundi(v / 100.0) / 10.0


func observe(p: int) -> Dictionary:
	var own_units: Array = []
	var own_buildings: Array = []
	var hq_d := {}
	var enemies: Array = []
	var res: Array = []
	var idle: Array = []
	var idle_b: Array = []
	var pop := 0
	var army := 0
	var ids := ents.keys()
	ids.sort()
	var train_av := {}
	for id in ids:
		var e: Dictionary = ents[id]
		if e["owner"] == p:
			if e["kind"] == "unit":
				pop += 1
				if e["type"] != "worker":
					army += 1
				if e["state"] == "idle" and e["type"] == "worker":
					idle.append(id)
				own_units.append({"id": id, "type": e["type"], "x": _r1(e["x"]), "y": _r1(e["y"]), "hp": e["hp"], "max_hp": e["max_hp"], "state": e["state"], "target": e["target"], "carrying": e["carrying"], "orders": e["order"]})
			else:
				var qd: Array = []
				for q in e["queue"]:
					qd.append({"unit": q["unit"], "left_ticks": q["left"]})
				var bd := {"id": id, "type": e["type"], "x": e["x"] / MT, "y": e["y"] / MT, "hp": e["hp"], "max_hp": e["max_hp"], "done": e["progress"] >= 1000, "queue": qd}
				if e["progress"] >= 1000:
					train_av[str(id)] = TRAINS.get(e["type"], [])
					if e["queue"].is_empty():
						idle_b.append(id)
				if e["type"] == "hq":
					hq_d = bd
				else:
					own_buildings.append(bd)
		elif e["owner"] >= 0:
			if _omni or _visible_to(p, e):
				enemies.append({"id": id, "type": e["type"], "x": _r1(e["x"]), "y": _r1(e["y"]), "hp": e["hp"], "max_hp": e["max_hp"], "owner": e["owner"]})
		elif e["kind"] == "resource" and (_omni or _visible_to(p, e)):
			res.append({"id": id, "type": "brass_node", "x": e["x"] / MT, "y": e["y"] / MT, "amount": e["amount"]})
	var ev: Array = []
	for x in events_since(tick - 20):
		if x["type"] in ["death", "build_done", "train_done"] and x.get("owner", -1) == p:
			ev.append("%s %s %s" % [x.get("unit_type", "?"), str(x.get("to", x.get("from", -1))), x["type"]])
	var o := {
		"tick": tick, "clock": "%02d:%02d" % [tick / 1200, (tick / 20) % 60], "you": p, "faction": factions[p],
		"map": {"name": map_name, "w": 64, "h": 64},
		"resources": {"brass": brass[p], "pop": pop, "pop_cap": 40},
		"own": {"hq": hq_d, "buildings": own_buildings, "units": own_units},
		"visible_enemies": enemies, "visible_resources": res, "known_enemy_buildings": [],
		"summary": {"own_army_supply": army, "idle_workers": idle, "idle_buildings": idle_b, "threats_near_hq": 0},
		"available": {"train": train_av, "build": ["barracks", "factory"]},
		"events": ev,
	}
	if ruleset != "v1":
		o["ruleset"] = ruleset   # spec-v2 §1: the key is left out in v1
	return o


## spec-v2 §10: the same observation without fog (every enemy and resource listed).
func observe_full(p: int) -> Dictionary:
	_omni = true
	var o := observe(p)
	_omni = false
	return o


## spec-v2 §9: "hq" | "tick_cap" | "" while running (the fake has no elimination or masts).
func win_reason() -> String:
	return _win_reason


func view(p: int) -> Dictionary:
	var out: Array = []
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		var e: Dictionary = ents[id]
		if p == -1 or e["owner"] == p or _visible_to(p, e):
			out.append({"id": id, "owner": e["owner"], "kind": e["kind"], "type": e["type"], "x": e["x"] / 1000.0, "y": e["y"] / 1000.0, "hp": e["hp"], "max_hp": e["max_hp"], "facing": 0.0, "state": e["state"], "target": e["target"], "progress": e["progress"] / 1000.0, "carrying": e["carrying"]})
	return {"entities": out, "visible": PackedByteArray(), "explored": PackedByteArray()}


func events_since(t: int) -> Array:
	var out: Array = []
	for e in _events:
		if e["tick"] > t:
			out.append(e)
	if _events.size() > 4000:
		_events = _events.slice(_events.size() - 2000)
	return out


func winner() -> int:
	return _winner


func state_hash() -> int:
	var ids := ents.keys()
	ids.sort()
	var parts: PackedStringArray = [str(tick), str(brass), str(gathered), str(rng.state)]
	for id in ids:
		var e: Dictionary = ents[id]
		parts.append("%d:%d:%s:%d:%d:%d:%s:%d:%d" % [id, e["owner"], e["type"], e["x"], e["y"], e["hp"], e["order"], e["amount"], e["queue"].size()])
	var s := ",".join(parts)
	# 2x32-bit hashes combined into one non-negative 62-bit int
	return ((s.hash() & 0x7fffffff) << 31) | (s.md5_text().hash() & 0x7fffffff)


func action_log() -> Array:
	return _log


func stats() -> Dictionary:
	var out := {}
	for p in range(2):
		var hq := _own_hq(p)
		out[str(p)] = {"resources_gathered": gathered[p], "units_built": built[p], "units_lost": lost[p], "kills": kills[p], "buildings_built": bbuilt[p], "hq_hp": hq.get("hp", 0)}
	return out

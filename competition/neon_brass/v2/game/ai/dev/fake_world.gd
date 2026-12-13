extends RefCounted
## A deliberately small stand-in for the SIM lane's Sim, used only by AI-lane tests
## and dev tools until the real sim lands. Implements the parts of the §2 API the
## AI needs: submit(), step(), observe() (fog-filtered §9 shape), winner().
## Floats, simplified movement/combat; NOT the game's rules of record.

const Tools = preload("res://ai/tools.gd")
const Rules = preload("res://ai/game_rules.gd")

const W := 64
const H := 64
const VISION := 8.0
const SPEED := {"worker": 0.14, "infantry": 0.15, "tank": 0.11}
const HP := {"worker": 40, "infantry": 45, "tank": 200, "hq": 1500, "barracks": 400, "factory": 500}
const DMG := {"worker": 3, "infantry": 6, "tank": 22}
const RANGE := {"worker": 1.2, "infantry": 4.0, "tank": 5.0}
const COOLDOWN := {"worker": 20, "infantry": 12, "tank": 30}
const TRAIN_T := {"worker": 200, "infantry": 240, "tank": 400}
const BUILD_T := {"barracks": 500, "factory": 700}
const POP_CAP := 40

var tick := 0
var ents: Dictionary = {}   # id -> dict
var next_id := 1
var brass := [500, 500]
var factions := ["hackers", "suits"]
var log_errors: Array = []
var stats := [{"rejected": 0, "applied": 0}, {"rejected": 0, "applied": 0}]


func _init(p_factions: Array = ["hackers", "suits"]) -> void:
	factions = p_factions
	var starts := [Vector2(8, 8), Vector2(52, 52)]  # top-left; HQ centres (9.5,9.5) and (53.5,53.5) mirror on 63
	for p in 2:
		var s: Vector2 = starts[p]
		_spawn_building(p, "hq", s, true)
		for i in 4:
			var c := s + Vector2(1.5, 1.5)
			_spawn_unit(p, "worker", c + Vector2(2 + i * 0.5, 1.5) * (1 if p == 0 else -1))
	for n in [[12, 5], [5, 13], [14, 14], [51, 58], [58, 50], [49, 49], [30, 34], [34, 30]]:
		var id := next_id
		next_id += 1
		ents[id] = {"id": id, "kind": "resource", "type": "brass_node", "owner": -1, "pos": Vector2(n[0], n[1]), "amount": 3000}


func _spawn_unit(p: int, t: String, pos: Vector2) -> int:
	var id := next_id
	next_id += 1
	var hp: int = HP[t]
	if t != "worker":
		hp = int(hp * (0.8 if factions[p] == "hackers" else 1.2))
	ents[id] = {"id": id, "kind": "unit", "type": t, "owner": p, "pos": pos, "hp": hp, "max_hp": hp,
		"order": "idle", "dest": pos, "target": -1, "carrying": 0, "cd": 0, "work": 0, "node": -1, "site": {}}
	return id


func _spawn_building(p: int, t: String, tl: Vector2, done: bool) -> int:
	var id := next_id
	next_id += 1
	ents[id] = {"id": id, "kind": "building", "type": t, "owner": p, "pos": tl + Vector2(1.5, 1.5),
		"tl": tl, "hp": HP[t] if done else HP[t] / 10, "max_hp": HP[t], "done": done, "progress": 1.0 if done else 0.0,
		"queue": [], "rally": tl + Vector2(1.5, 4.5), "rally_node": -1}
	return id


func _owned(p: int, t: String = "") -> Array:
	var out: Array = []
	for id in ents:
		var e: Dictionary = ents[id]
		if e.owner == p and (t == "" or e.type == t):
			out.append(e)
	return out


func _pop(p: int) -> int:
	var n := 0
	for e in _owned(p):
		if e.kind == "unit":
			n += Rules.pop(e.type, factions[p])
		elif e.kind == "building":
			for q in e.queue:
				n += Rules.pop(q.unit, factions[p])
	return n


func visible_to(p: int, pos: Vector2) -> bool:
	for e in _owned(p):
		if e.pos.distance_to(pos) <= VISION:
			return true
	return false


func submit(p: int, raw: Dictionary) -> Dictionary:
	var v := Tools.validate(raw)
	if not v.ok:
		return _rej(p, v.error)
	var c: Dictionary = v.cmd
	var own_ok := func(id: int) -> String:
		if not ents.has(id):
			return "no_such_entity"
		if ents[id].owner != p:
			return "not_owner"
		return ""
	match c.tool:
		"wait":
			return {"ok": true}
		"move", "attack_move", "stop", "attack", "gather":
			for id in c.units:
				var e: String = own_ok.call(id)
				if e != "":
					return _rej(p, e)
			if c.tool == "attack":
				if not ents.has(c.target):
					return _rej(p, "no_such_entity")
				if not visible_to(p, ents[c.target].pos):
					return _rej(p, "not_visible")
			if c.tool == "gather" and (not ents.has(c.node) or ents[c.node].type != "brass_node"):
				return _rej(p, "no_such_entity")
			for id in c.units:
				var u: Dictionary = ents[id]
				if u.kind != "unit":
					continue
				match c.tool:
					"move", "attack_move":
						u.order = c.tool
						u.dest = Vector2(c.x, c.y)
						u.target = -1
					"stop":
						u.order = "idle"
						u.dest = u.pos
					"attack":
						u.order = "attack"
						u.target = c.target
					"gather":
						if u.type == "worker":
							u.order = "gather"
							u.node = c.node
		"build":
			var e2: String = own_ok.call(c.unit)
			if e2 != "":
				return _rej(p, e2)
			if ents[c.unit].type != "worker":
				return _rej(p, "bad_args")
			if c.building == "factory" and not _owned(p, "barracks").any(func(b): return b.done):
				return _rej(p, "requires_building")
			var cost := Rules.cost(c.building, factions[p])
			if brass[p] < cost:
				return _rej(p, "cant_afford")
			var tl := Vector2(c.x, c.y)
			if c.x < 1 or c.y < 1 or c.x + 3 > W - 1 or c.y + 3 > H - 1:
				return _rej(p, "bad_placement")
			for id in ents:
				var o: Dictionary = ents[id]
				if (o.kind == "building" or o.kind == "resource") and o.pos.distance_to(tl + Vector2(1.5, 1.5)) < 3.5:
					return _rej(p, "bad_placement")
			brass[p] -= cost
			var bid := _spawn_building(p, c.building, tl, false)
			var w: Dictionary = ents[c.unit]
			w.order = "build"
			w.target = bid
		"train":
			var e3: String = own_ok.call(c.building)
			if e3 != "":
				return _rej(p, e3)
			var b: Dictionary = ents[c.building]
			var ok_t := {"hq": "worker", "barracks": "infantry", "factory": "tank"}
			if ok_t.get(b.type, "") != c.unit or not b.done:
				return _rej(p, "bad_args")
			for i in c.count:
				if b.queue.size() >= 5:
					return _rej(p, "queue_full")
				var cost2 := Rules.cost(c.unit, factions[p])
				if brass[p] < cost2:
					return _rej(p, "cant_afford")
				if _pop(p) + Rules.pop(c.unit, factions[p]) > POP_CAP:
					return _rej(p, "pop_cap")
				brass[p] -= cost2
				b.queue.append({"unit": c.unit, "left": TRAIN_T[c.unit]})
		"set_rally":
			var e4: String = own_ok.call(c.building)
			if e4 != "":
				return _rej(p, e4)
			ents[c.building].rally = Vector2(c.x, c.y)
			ents[c.building].rally_node = int(c.get("node", -1))
		"use_ability":
			if factions[p] != "hackers":
				return _rej(p, "no_ability")
			var e5: String = own_ok.call(c.unit)
			if e5 != "":
				return _rej(p, e5)
			if c.has("target") and ents.has(c.target) and ents[c.target].type == "worker" \
					and ents[c.target].owner != p and ents[c.unit].pos.distance_to(ents[c.target].pos) <= 5.0:
				ents[c.target].owner = p
				ents[c.target].order = "idle"
			else:
				return _rej(p, "bad_args")
		_:
			pass
	stats[p].applied += 1
	return {"ok": true}


func _rej(p: int, code: String) -> Dictionary:
	stats[p].rejected += 1
	log_errors.append({"tick": tick, "player": p, "error": code})
	return {"ok": false, "error": code}


func _hq(p: int) -> Dictionary:
	var hs := _owned(p, "hq")
	return hs[0] if not hs.is_empty() else {}


func _step_to(u: Dictionary, dest: Vector2) -> bool:
	var d: Vector2 = dest - u.pos
	var sp: float = SPEED.get(u.type, 0.12)
	if d.length() <= sp:
		u.pos = dest
		return true
	u.pos += d.normalized() * sp
	return false


func _nearest_enemy(u: Dictionary, radius: float) -> Dictionary:
	var best: Dictionary = {}
	var bd := radius
	for id in ents:
		var e: Dictionary = ents[id]
		if e.owner < 0 or e.owner == u.owner:
			continue
		var d: float = e.pos.distance_to(u.pos)
		# Prefer units over buildings.
		if e.kind == "building":
			d += 3.0
		if d <= bd:
			bd = d
			best = e
	return best


func step() -> void:
	tick += 1
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		if not ents.has(id):
			continue
		var e: Dictionary = ents[id]
		if e.kind == "building":
			_step_building(e)
		elif e.kind == "unit":
			_step_unit(e)
	for id in ids:
		if ents.has(id) and ents[id].kind != "resource" and ents[id].hp <= 0:
			ents.erase(id)


func _step_building(b: Dictionary) -> void:
	if not b.done or b.queue.is_empty():
		return
	b.queue[0].left -= 1
	if b.queue[0].left <= 0:
		var q: Dictionary = b.queue.pop_front()
		var uid := _spawn_unit(b.owner, q.unit, b.pos + Vector2(0, 2.5))
		var u: Dictionary = ents[uid]
		if q.unit == "worker" and b.rally_node >= 0 and ents.has(b.rally_node):
			u.order = "gather"
			u.node = b.rally_node
		else:
			u.order = "move"
			u.dest = b.rally


func _step_unit(u: Dictionary) -> void:
	u.cd = max(0, u.cd - 1)
	var p: int = u.owner
	match u.order:
		"move":
			if _step_to(u, u.dest):
				u.order = "idle"
		"attack":
			if not ents.has(u.target):
				u.order = "idle"
			else:
				_engage(u, ents[u.target])
		"attack_move", "idle":
			if u.type == "worker" and u.order == "idle":
				return
			var en := _nearest_enemy(u, VISION if u.order == "attack_move" else RANGE[u.type] + 1.5)
			if not en.is_empty():
				_engage(u, en)
			elif u.order == "attack_move" and _step_to(u, u.dest):
				u.order = "idle"
		"gather":
			if not ents.has(u.node) or ents[u.node].amount <= 0:
				u.order = "idle"
				return
			var hq := _hq(p)
			if hq.is_empty():
				u.order = "idle"
				return
			var cap := 10 if factions[p] == "suits" else 8
			if u.carrying >= cap:
				if u.pos.distance_to(hq.pos) <= 2.2 or _step_to(u, hq.pos) or u.pos.distance_to(hq.pos) <= 2.2:
					brass[p] += u.carrying
					u.carrying = 0
			else:
				var node: Dictionary = ents[u.node]
				if u.pos.distance_to(node.pos) <= 1.2 or _step_to(u, node.pos):
					u.work += 1
					if u.work >= 40:
						u.work = 0
						var amt: int = min(cap, node.amount)
						node.amount -= amt
						u.carrying = amt
		"build":
			if not ents.has(u.target):
				u.order = "idle"
				return
			var b: Dictionary = ents[u.target]
			if u.pos.distance_to(b.pos) <= 2.5 or _step_to(u, b.pos):
				b.progress += 1.0 / BUILD_T[b.type]
				b.hp = min(b.max_hp, b.hp + b.max_hp / float(BUILD_T[b.type]))
				if b.progress >= 1.0:
					b.done = true
					b.hp = b.max_hp
					u.order = "idle"


func _engage(u: Dictionary, t: Dictionary) -> void:
	if u.pos.distance_to(t.pos) > RANGE[u.type] + (1.5 if t.kind == "building" else 0.0):
		_step_to(u, t.pos)
		return
	if u.cd == 0:
		t.hp -= DMG[u.type] * (0.5 if factions[u.owner] == "hackers" and u.type == "tank" else 1.0)
		u.cd = COOLDOWN[u.type]


func winner() -> int:
	var a := _hq(0).is_empty()
	var b := _hq(1).is_empty()
	if a and b:
		return 2
	if a:
		return 1
	if b:
		return 0
	return -1


func _r(v: float) -> float:
	return snappedf(v, 0.1)


func observe(p: int) -> Dictionary:
	var own := {"hq": null, "buildings": [], "units": []}
	var enemies: Array = []
	var res: Array = []
	var known: Array = []
	var idle_workers: Array = []
	var idle_buildings: Array = []
	var army := 0
	var ids := ents.keys()
	ids.sort()
	for id in ids:
		var e: Dictionary = ents[id]
		if e.owner == p:
			if e.kind == "building":
				var q: Array = []
				for qq in e.queue:
					q.append({"unit": qq.unit, "left_ticks": qq.left})
				var bd := {"id": id, "type": e.type, "x": int(e.tl.x), "y": int(e.tl.y), "hp": int(e.hp), "max_hp": e.max_hp,
					"done": e.done, "queue": q, "rally": {"x": _r(e.rally.x), "y": _r(e.rally.y)}}
				if e.type == "hq":
					own.hq = bd
				else:
					own.buildings.append(bd)
				if e.done and q.is_empty():
					idle_buildings.append(id)
			else:
				var st: String = {"idle": "idle", "move": "moving", "attack": "attacking", "attack_move": "moving",
					"gather": "gathering", "build": "building"}.get(e.order, "idle")
				own.units.append({"id": id, "type": e.type, "x": _r(e.pos.x), "y": _r(e.pos.y), "hp": int(e.hp),
					"max_hp": e.max_hp, "state": st, "target": e.node if e.order == "gather" else e.target,
					"carrying": e.carrying, "orders": e.order})
				if e.type == "worker" and e.order == "idle":
					idle_workers.append(id)
				if e.type != "worker":
					army += Rules.pop(e.type, factions[p])
		elif e.kind == "resource":
			if visible_to(p, e.pos) and e.amount > 0:
				res.append({"id": id, "type": "brass_node", "x": int(e.pos.x), "y": int(e.pos.y), "amount": e.amount})
		elif visible_to(p, e.pos):
			var ed := {"id": id, "type": e.type, "x": _r(e.pos.x), "y": _r(e.pos.y), "hp": int(e.hp), "max_hp": e.max_hp, "owner": e.owner}
			enemies.append(ed)
			if e.kind == "building":
				known.append({"id": id, "type": e.type, "x": int(e.pos.x), "y": int(e.pos.y), "last_seen_tick": tick})
	var hq := _hq(p)
	var threats := 0
	if not hq.is_empty():
		for en in enemies:
			if Vector2(en.x, en.y).distance_to(hq.pos) < 12.0:
				threats += 1
	var avail_build := ["barracks"]
	if _owned(p, "barracks").any(func(b): return b.done):
		avail_build.append("factory")
	return {"tick": tick, "clock": "%02d:%02d" % [tick / 1200, (tick / 20) % 60], "you": p, "faction": factions[p],
		"map": {"name": "fake", "w": W, "h": H},
		"resources": {"brass": brass[p], "pop": _pop(p), "pop_cap": POP_CAP},
		"own": own, "visible_enemies": enemies, "visible_resources": res, "known_enemy_buildings": known,
		"summary": {"own_army_supply": army, "idle_workers": idle_workers, "idle_buildings": idle_buildings, "threats_near_hq": threats},
		"available": {"build": avail_build}, "events": []}

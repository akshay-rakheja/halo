extends RefCounted
## Observation-aware repair of common small-model tool-call mistakes, applied
## before §5 validation. Every repair is reported (goes to the trace "raw.repairs"),
## so training data can tell repaired calls apart. Disable with config "repair": false.
##   train   building:"barracks" (a type)   -> id of own done building of that type with shortest queue
##   build   missing/invalid unit            -> an own worker (idle first)
##   gather  missing node                    -> visible brass node nearest to the units
##   gather/attack/move: unit ids that are not ours are dropped (if any remain)
##   attack  target:"hq"/"enemy hq"          -> visible or last-known enemy hq id
##   train   building that cannot train unit -> a building whose available.train lists it
##   build   x,y not in available.build_spots -> nearest suggested spot of that footprint

const _Rules = preload("res://ai/game_rules.gd")


static func _own_units(obs: Dictionary) -> Array:
	var out: Array = []
	for u in obs.get("own", {}).get("units", []):
		if u.has("ids"):
			for id in u.ids:
				out.append({"id": int(id), "type": u.get("type", ""), "x": float(u.center[0]), "y": float(u.center[1]), "state": "unknown"})
		else:
			out.append(u)
	return out


static func _own_buildings(obs: Dictionary) -> Array:
	var own: Dictionary = obs.get("own", {})
	var out: Array = []
	if typeof(own.get("hq")) == TYPE_DICTIONARY:
		var h: Dictionary = own.hq.duplicate()
		h["type"] = "hq"
		out.append(h)
	out.append_array(own.get("buildings", []))
	return out


static func _num(v: Variant) -> bool:
	return typeof(v) in [TYPE_INT, TYPE_FLOAT] or (typeof(v) == TYPE_STRING and String(v).is_valid_float())


## call: {"name", "arguments"} or {"tool", ...}. Returns {"call": fixed, "repairs": [String]}.
static func repair(call: Variant, obs: Dictionary) -> Dictionary:
	if typeof(call) != TYPE_DICTIONARY:
		return {"call": call, "repairs": []}
	var c: Dictionary = call.duplicate(true)
	var args: Dictionary
	var name := ""
	var wrapped := false
	if c.has("tool"):
		name = String(c.tool)
		args = c
	else:
		var f: Dictionary = c.get("function", c) if typeof(c.get("function")) == TYPE_DICTIONARY else c
		name = String(f.get("name", ""))
		for k in ["tool_call", "function", "action", "command", "tool_name"]:
			if name == "" and typeof(f.get(k)) == TYPE_STRING:
				name = String(f[k])
		var a: Variant = f.get("arguments", f.get("parameters", null))
		if a == null:
			a = {}   # flat form: the arguments sit beside the name
			for k in f:
				if not (k in ["name", "tool_call", "function", "action", "command", "tool_name"]):
					a[k] = f[k]
		if typeof(a) == TYPE_STRING:
			var j := JSON.new()
			a = j.data if j.parse(a) == OK else {}
		if typeof(a) != TYPE_DICTIONARY:
			return {"call": call, "repairs": []}
		args = a
		wrapped = true
	var reps: Array = []
	var units := _own_units(obs)
	var own_ids := {}
	for u in units:
		own_ids[int(u.id)] = u
	var buildings := _own_buildings(obs)
	match name:
		"train":
			var b: Variant = args.get("building", null)
			if typeof(b) == TYPE_STRING and not String(b).is_valid_int():
				var want := String(b).to_lower().strip_edges()
				var best: Dictionary = {}
				for bd in buildings:
					if String(bd.get("type", "")) == want and bd.get("done", true):
						if best.is_empty() or bd.get("queue", []).size() < best.get("queue", []).size():
							best = bd
				if not best.is_empty():
					args["building"] = int(best.id)
					reps.append("train.building '%s' -> %d" % [want, int(best.id)])
			_fix_train_building(args, obs, buildings, reps)
		"build":
			_snap_build_spot(args, obs, reps)
			var u: Variant = args.get("unit", args.get("worker", null))
			if u == null or not (_num(u) and own_ids.has(int(float(u))) and own_ids[int(float(u))].get("type", "") == "worker"):
				var pick := -1
				for w in units:
					if w.get("type", "") == "worker" and (pick < 0 or w.get("state", "") == "idle"):
						pick = int(w.id)
						if w.get("state", "") == "idle":
							break
				if pick >= 0:
					args.erase("worker")
					args["unit"] = pick
					reps.append("build.unit -> worker %d" % pick)
		"gather":
			if not args.has("node") and not args.has("node_id"):
				var c0 := Vector2.ZERO
				var n := 0
				for id in args.get("units", []):
					if _num(id) and own_ids.has(int(float(id))):
						var uu: Dictionary = own_ids[int(float(id))]
						c0 += Vector2(float(uu.x), float(uu.y))
						n += 1
				if n > 0:
					c0 /= n
					var best_id := -1
					var bd2 := INF
					for r in obs.get("visible_resources", []):
						var d := Vector2(float(r.x), float(r.y)).distance_to(c0)
						if int(r.get("amount", 1)) > 0 and d < bd2:
							bd2 = d
							best_id = int(r.id)
					if best_id >= 0:
						args["node"] = best_id
						reps.append("gather.node -> nearest %d" % best_id)
			# only workers gather
			var us: Variant = args.get("units", null)
			if typeof(us) == TYPE_ARRAY:
				var ws: Array = us.filter(func(id): return _num(id) and own_ids.has(int(float(id))) and own_ids[int(float(id))].get("type", "") == "worker")
				if not ws.is_empty() and ws.size() < us.size():
					args["units"] = ws
					reps.append("gather.units: dropped %d non-workers" % (us.size() - ws.size()))
		"attack":
			var t: Variant = args.get("target", null)
			if typeof(t) == TYPE_STRING and not String(t).is_valid_int() and String(t).to_lower().contains("hq"):
				for e in obs.get("visible_enemies", []):
					if String(e.get("type", "")) == "hq":
						args["target"] = int(e.id)
				if typeof(args.target) == TYPE_STRING:
					for kb in obs.get("known_enemy_buildings", []):
						if String(kb.get("type", "")) == "hq":
							args["target"] = int(kb.id)
				if typeof(args.target) != TYPE_STRING:
					reps.append("attack.target '%s' -> %d" % [t, int(args.target)])
	# Drop foreign ids from unit lists (keep the call if any own id remains).
	if args.has("units") and typeof(args.units) == TYPE_ARRAY and name in ["move", "attack", "attack_move", "stop", "gather"]:
		var mine: Array = args.units.filter(func(id): return _num(id) and own_ids.has(int(float(id))))
		if not mine.is_empty() and mine.size() < args.units.size():
			reps.append("%s.units: dropped %d unknown ids" % [name, args.units.size() - mine.size()])
			args["units"] = mine
	if wrapped:
		c = {"name": name, "arguments": args}
	else:
		c = args
	return {"call": c, "repairs": reps}


## train at a building that cannot make that unit (e.g. worker at a barracks) ->
## the building whose obs.available.train lists the unit (shortest queue).
static func _fix_train_building(args: Dictionary, obs: Dictionary, buildings: Array, reps: Array) -> void:
	var avail: Variant = obs.get("available", {}).get("train", null)
	var b: Variant = args.get("building", null)
	var unit := String(args.get("unit", args.get("type", "")))
	if typeof(avail) != TYPE_DICTIONARY or avail.is_empty() or not _num(b) or unit == "":
		return
	var bid := int(float(b))
	var lst: Variant = avail.get(str(bid), null)
	if typeof(lst) == TYPE_ARRAY and lst.has(unit):
		return
	var known := false
	for bd in buildings:
		if int(bd.get("id", -1)) == bid:
			known = true
	if not known:
		return
	var best := -1
	var best_q := 1 << 30
	for k in avail:
		if typeof(avail[k]) == TYPE_ARRAY and avail[k].has(unit):
			var q := 0
			for bd in buildings:
				if int(bd.get("id", -1)) == int(k):
					q = bd.get("queue", []).size()
			if q < best_q:
				best_q = q
				best = int(k)
	if best >= 0 and best != bid:
		args["building"] = best
		reps.append("train.building %d cannot train %s -> %d" % [bid, unit, best])


## build at x,y that the sim did not suggest -> nearest obs.available.build_spots entry
## for that footprint (only when spots are given; otherwise the call is left alone).
static func _snap_build_spot(args: Dictionary, obs: Dictionary, reps: Array) -> void:
	var spots: Variant = obs.get("available", {}).get("build_spots", null)
	var bt := String(args.get("building", ""))
	if typeof(spots) != TYPE_DICTIONARY or bt == "" or not _num(args.get("x")) or not _num(args.get("y")):
		return
	var fp := _Rules.footprint(bt, String(obs.get("faction", "hackers")))
	var lst: Variant = spots.get("%dx%d" % [fp.x, fp.y], null)
	if typeof(lst) != TYPE_ARRAY or lst.is_empty():
		return
	var x := int(float(args.x))
	var y := int(float(args.y))
	var best: Array = []
	var bd := INF
	for s in lst:
		if typeof(s) != TYPE_ARRAY or s.size() < 2:
			continue
		if int(s[0]) == x and int(s[1]) == y:
			return
		var d := Vector2(x, y).distance_to(Vector2(float(s[0]), float(s[1])))
		if d < bd:
			bd = d
			best = s
	if not best.is_empty():
		args["x"] = int(best[0])
		args["y"] = int(best[1])
		reps.append("build (%d,%d) -> suggested spot (%d,%d)" % [x, y, int(best[0]), int(best[1])])

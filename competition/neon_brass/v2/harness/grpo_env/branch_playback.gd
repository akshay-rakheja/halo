extends "res://runner/branch_core.gd"
## GRPO branch scoring from the model's OWN games (#50): restores a match in which one seat was an LLM, by playing that
## seat back from its trace, so GRPO trains on states the model actually reaches. Scripted-vs-scripted sources go to
## runner/branch_core.gd unchanged (this file only adds the playback kind). Served by branch_server_pb.gd.
##
## How a playback source restores (the same mechanism as harness/dagger/takeover_v2.gd, which restored all 60
## dagger_v2e_student games with every hash checkpoint passing): the LLM seat is played back from its recorded
## decisions (commands and latency of each decision, so every command lands on the recorded tick at the recorded
## cost), and the opponent's scripted bot plays live, so its memory is rebuilt exactly. The source replay's hash
## checkpoints are checked on the way (BranchRunner.advance_to), every playback decision must fall on its recorded tick,
## and the seat must be due at the requested tick (a real decision tick of the recorded seat).
##
## At the decision tick T the seat is handed to a fresh scripted teacher (the source's playback.teacher config, by
## default {"type": "scripted", "level": "hard"}; record_prompt dropped: it never changes play). Then the request runs
## as for a scripted source: the reply (or, for the baseline, the teacher's own decision at T) applies at T + latency
## and the teacher takes over takeover_ticks later. The teacher has no memory of the game before T (no waves sent,
## nothing scouted), as in the DAgger takeovers; its commands are still its real answers to the position.
##
## Playback source (pool sources/<match_id>.source.json, written by build_pool_pb.py):
##   {"v": 1, "match_id", "seed", "ruleset", "config" (the recorded match config, LLM seat included), "checkpoints",
##    "playback": {"seat": p, "teacher": {controller config}, "recs": [{"tick", "commands", "latency_ms", "tokens"}]}}
##
## Extra request {"cmd": "state", "match", "tick", "player"} (build_pool_pb.py): restores to T and returns the seat's
## v2 placement set at T (as halo_task/placements.gd computes it, with its "check": brass and own building ids) and the
## teacher's decision at T (commands and the sim's results, applied at latency 0), the item's reference.

const Factory := preload("res://runner/factory.gd")
const K_BUILDING := 1
const DEFAULT_TEACHER := {"type": "scripted", "level": "hard"}


## Plays a recorded seat back: each call returns the next recorded decision. The recorded list lives in `config`,
## which state_clone.gd shares between clones instead of copying (SHARED_PROPS: read-only data), so a clone costs
## nothing extra; `i` and `err` are copied.
class Playback:
	extends RefCounted
	var config: Dictionary = {}   # {"recs": [...]}: read-only
	var i := 0
	var err := ""

	func decide(_obs: Dictionary, ctx: Dictionary) -> Dictionary:
		var recs: Array = config.get("recs", [])
		if i >= recs.size():
			if err == "":
				err = "playback ran out of decisions at tick %d" % int(ctx.get("tick", -1))
			return {"commands": [], "latency_ms": 0}
		var r: Dictionary = recs[i]
		i += 1
		if int(r.get("tick", -1)) != int(ctx.get("tick", -2)) and err == "":
			err = "playback decision %d: recorded at tick %d, asked at tick %d" % [i - 1, int(r.get("tick", -1)), int(ctx.get("tick", -2))]
		var tokens: Variant = r.get("tokens", {})
		return {"commands": (r.get("commands", []) as Array).duplicate(true), "latency_ms": int(r.get("latency_ms", 0)),
			"tokens": tokens if tokens is Dictionary else {}}


func load_source(path: String) -> Dictionary:
	var rp := U.resolve_path(path)
	if _sources.has(rp):
		return _sources[rp]
	if not rp.ends_with(".json") or not FileAccess.file_exists(rp):
		return super.load_source(path)
	var raw: Variant = U.read_json(rp)
	if not (raw is Dictionary) or not (raw as Dictionary).has("playback"):
		return super.load_source(path)
	var pb: Dictionary = raw["playback"]
	var config: Dictionary = U.normalize(raw.get("config", {}))
	var seed := int(config.get("seed", raw.get("seed", 0)))
	if seed >= EVAL_SEED_MIN and seed <= EVAL_SEED_MAX and OS.get_environment("NB_ALLOW_EVAL_SEEDS") != "1":
		return {"error": "seed %d is a held-out eval seed (harness/eval_split.json); refusing to branch from it" % seed}
	var players: Array = config.get("players", [])
	if players.size() != 2:
		return {"error": "config.players must have 2 entries"}
	var seat := int(pb.get("seat", -1))
	if seat != 0 and seat != 1:
		return {"error": "%s: playback.seat must be 0 or 1" % rp}
	var recs: Array = pb.get("recs", [])
	if recs.is_empty():
		return {"error": "%s: playback has no recorded decisions" % rp}
	var cfg := config.duplicate(true)
	cfg.erase("trace_path")
	cfg.erase("replay_path")
	cfg["time_mode"] = "fast"
	cfg["headless"] = true
	var opp: Variant = cfg["players"][1 - seat].get("controller", {"type": "scripted"})
	if not (opp is Dictionary) or str(opp.get("type", "scripted")) != "scripted":
		return {"error": "player %d (the opponent of the played-back seat) is not scripted; it must play live to restore" % (1 - seat)}
	opp.erase("record_prompt")
	cfg["players"][1 - seat]["controller"] = opp
	var teacher: Dictionary = (pb.get("teacher", DEFAULT_TEACHER) as Dictionary).duplicate(true)
	teacher.erase("record_prompt")
	if not Factory.is_scripted(teacher):
		return {"error": "%s: playback.teacher must be a scripted controller" % rp}
	var src := {"config": cfg, "checkpoints": raw.get("checkpoints", {}), "match_id": str(cfg.get("match_id", raw.get("match_id", ""))),
		"seed": seed, "path": rp, "ruleset": U.ruleset_of(cfg),
		"playback": {"seat": seat, "teacher": teacher, "recs": recs}}
	_sources[rp] = src
	return src


func _new_runner(src: Dictionary) -> Variant:
	var r: Variant = super._new_runner(src)
	if r is String or not src.has("playback"):
		return r
	var pb := Playback.new()
	pb.config = {"recs": src.playback.recs}
	r.agents[int(src.playback.seat)]["controller"] = pb   # the seat stays a model seat (charged its recorded latency)
	return r


## As branch_core.restore, then for a playback source: check the playback, check that the seat is due at T, and hand
## the seat to a fresh teacher in the returned runner (cached snapshots keep the playback, so later ticks advance).
func restore(src: Dictionary, t: int, method: String = "clone") -> Dictionary:
	var rs: Dictionary = await super.restore(src, t, method)
	if rs.has("error") or not src.has("playback"):
		return rs
	var r: Variant = rs.runner
	var seat := int(src.playback.seat)
	var a: Dictionary = r.agents[seat]
	var pb: Variant = a["controller"]
	if pb != null and "err" in pb and str(pb.err) != "":
		return {"error": "%s: %s" % [src.match_id, pb.err]}
	if int(a["ready_tick"]) != t or bool(a["in_flight"]):
		return {"error": "%s: seat %d is not due at tick %d (ready %d): not a recorded decision tick of the played-back seat" % [src.match_id, seat, t, int(a["ready_tick"])]}
	var tcfg: Dictionary = (src.playback.teacher as Dictionary).duplicate(true)
	var made: Dictionary = Factory.make_controller(tcfg, seat, src.config)
	if made.get("controller") == null:
		return {"error": "teacher controller: %s" % made.get("error", "?")}
	a["controller"] = made.controller
	a["type"] = "scripted"
	a["scripted"] = true
	a["cfg"] = tcfg
	return rs


func handle(req: Dictionary) -> Dictionary:
	var src := load_source(str(req.get("match", "")))
	if src.has("playback") and int(req.get("player", -1)) != int(src.playback.seat):
		return {"id": req.get("id"), "error": "%s: only the played-back seat %d branches (asked for %d)" % [src.match_id, int(src.playback.seat), int(req.get("player", -1))]}
	if str(req.get("cmd", "")) == "state":
		return await state(req, src)
	return await super.handle(req)


## The pool builder's request: placement set and the teacher's decision at T (see the header).
func state(req: Dictionary, src: Dictionary) -> Dictionary:
	var out := {"id": req.get("id")}
	if src.has("error"):
		out["error"] = src.error
		return out
	var t := int(req.get("tick", -1))
	var p := int(req.get("player", -1))
	var rs := await restore(src, t, str(req.get("restore", "clone")))
	if rs.has("error"):
		out["error"] = rs.error
		return out
	var r: Variant = rs.runner
	if not r.sim.v2:
		out["error"] = "not a ruleset v2 match"
		return out
	out["placement"] = _masks(r.sim, p)
	if int(r.agents[p]["ready_tick"]) != t:
		out["error"] = "seat %d is not due at tick %d" % [p, t]
		return out
	await r.tick_once()   # the teacher decides at T (scripted: cost 0, its commands apply within this tick)
	var rec: Dictionary = r.agents[p]["last_rec"]
	if int(rec.get("tick", -1)) != t:
		out["error"] = "the teacher did not decide at tick %d" % t
		return out
	out["teacher"] = {"commands": rec.get("commands", []), "results": rec.get("results", []),
		"next_ready_tick": int(rec.get("next_ready_tick", -1))}
	out["restore"] = rs.how
	out["verified_ticks"] = rs.verified
	return out


## halo_task/placements.gd _masks, verbatim in substance: the seat's valid top-left tiles per buildable class.
static func _masks(sim: Variant, p: int) -> Dictionary:
	var w: int = sim.W
	var h: int = sim.H
	var types := {}
	var masks := {}
	for bt in sim._can_build_v2(p):
		var bd: Dictionary = sim.bdata[bt]
		var cls := "%dx%d" % [int(bd["w"]), int(bd["h"])]
		if int(bd.get("anchor_radius", 0)) > 0:
			cls += ":" + String(bt)
		types[bt] = cls
		if masks.has(cls):
			continue
		var bits := PackedByteArray()
		bits.resize((w * h + 7) / 8)
		for ty in h:
			for tx in w:
				if sim.placement_error(p, bt, tx, ty) == "":
					var k := ty * w + tx
					bits[k >> 3] |= 1 << (k & 7)
		masks[cls] = Marshalls.raw_to_base64(bits)
	var ids: Array = []
	for e in sim._order:
		if e.alive and e.owner == p and e.kind == K_BUILDING:
			ids.append(e.id)
	ids.sort()
	return {"w": w, "h": h, "types": types, "masks": masks, "check": {"brass": int(sim.players[p].brass), "buildings": ids}}

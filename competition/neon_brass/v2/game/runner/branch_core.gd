extends RefCounted
## GRPO branch scoring: restore a scripted-vs-scripted match to a decision point, apply one move
## for seat p (an LLM reply or the seat's own scripted decision), play on, score the position.
## Used by runner/branch_server.gd (JSON lines on stdin/stdout) and runner/branch_selftest.gd.
## Contract and numbers: docs/grpo_env.md.

const U := preload("res://runner/rutil.gd")
const BranchRunner := preload("res://runner/branch_runner.gd")

const EVAL_SEED_MIN := 900000   # harness/eval_split.json: never branch from held-out games
const EVAL_SEED_MAX := 909999
const DEFAULT_H := 1200
const MAX_K := 16
## Ticks after the decision tick before the seat's scripted bot may decide again (at least the
## runner's own next-ready tick: latency + wait). 10 = the bot's normal decision interval.
const DEFAULT_TAKEOVER := 10

## Snapshot cache: path -> [{"tick", "runner"}]; at most max_snapshots in total (LRU by use).
var max_snapshots := 24
var _snaps: Dictionary = {}
var _lru: Array = []            # [path, tick] most recent last
var _sources: Dictionary = {}   # path -> source dict
var stats := {"requests": 0, "restores_replay": 0, "restores_cache_hit": 0, "restores_advance": 0,
	"ticks_replayed": 0, "clones": 0}


## Source match from a replay (.replay.json) or a trace (.jsonl, match_start line; hash checkpoints
## from the sibling replays/<match_id>.replay.json when present).
## Returns {"config", "checkpoints", "match_id", "seed", "path"} or {"error"}.
func load_source(path: String) -> Dictionary:
	var rp := U.resolve_path(path)
	if _sources.has(rp):
		return _sources[rp]
	if not FileAccess.file_exists(rp):
		return {"error": "no such match file: %s" % rp}
	var config: Dictionary = {}
	var cps: Dictionary = {}
	if rp.ends_with(".jsonl") or rp.ends_with(".jsonl.gz"):
		var first: Variant = JSON.parse_string(_first_line(rp))
		if not (first is Dictionary) or str(first.get("type", "")) != "match_start":
			return {"error": "%s: first line is not a match_start record" % rp}
		config = U.normalize(first.get("config", {}))
		if not config.has("ruleset") and first.has("ruleset"):
			config["ruleset"] = first["ruleset"]
		var mid := str(config.get("match_id", first.get("match_id", "")))
		for cand in [rp.get_base_dir().path_join("replays").path_join(mid + ".replay.json"),
				rp.get_base_dir().path_join(mid + ".replay.json"), str(config.get("replay_path", ""))]:
			if cand != "" and FileAccess.file_exists(cand):
				var rep: Variant = U.read_json(cand)
				if rep is Dictionary:
					cps = rep.get("checkpoints", {})
					break
	else:
		var rep2: Variant = U.read_json(rp)
		if not (rep2 is Dictionary) or not rep2.has("config"):
			return {"error": "%s: not a replay (no config)" % rp}
		config = rep2["config"]
		cps = rep2.get("checkpoints", {})
	var seed := int(config.get("seed", 0))
	if seed >= EVAL_SEED_MIN and seed <= EVAL_SEED_MAX and OS.get_environment("NB_ALLOW_EVAL_SEEDS") != "1":
		return {"error": "seed %d is a held-out eval seed (harness/eval_split.json); refusing to branch from it" % seed}
	var players: Array = config.get("players", [])
	if players.size() != 2:
		return {"error": "config.players must have 2 entries"}
	var cfg := config.duplicate(true)
	cfg.erase("trace_path")
	cfg.erase("replay_path")
	cfg["time_mode"] = "fast"
	cfg["headless"] = true
	for p in 2:
		var cc: Variant = cfg["players"][p].get("controller", {"type": "scripted"})
		if not (cc is Dictionary) or str(cc.get("type", "scripted")) != "scripted":
			return {"error": "player %d is not a scripted controller; only scripted-vs-scripted matches restore deterministically" % p}
		# The teacher prompt recording does not change play (same hashes); skip its cost.
		cc.erase("record_prompt")
		cfg["players"][p]["controller"] = cc
	var src := {"config": cfg, "checkpoints": cps, "match_id": str(cfg.get("match_id", "")), "seed": seed, "path": rp,
		"ruleset": U.ruleset_of(cfg)}
	_sources[rp] = src
	return src


## First line of a trace, plain .jsonl or gzipped .jsonl.gz (finished league traces are kept compressed).
static func _first_line(path: String) -> String:
	if path.ends_with(".gz"):
		var raw := FileAccess.get_file_as_bytes(path)
		var text := raw.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
		var nl := text.find("\n")
		return text if nl < 0 else text.left(nl)
	var f := FileAccess.open(path, FileAccess.READ)
	var line := f.get_line()
	f.close()
	return line


func _new_runner(src: Dictionary) -> Variant:
	var r: Variant = BranchRunner.new()
	var err: String = r.setup(src["config"].duplicate(true))
	if err != "":
		return err
	return r


## Runner at sim.tick == T (decisions at T not taken yet). method "clone" (default) forks a cached
## snapshot at T, or the nearest earlier one advanced to T; "replay" re-runs from tick 0.
## Returns {"runner", "how", "verified": [ticks], "from_tick"} or {"error"}.
func restore(src: Dictionary, t: int, method: String = "clone") -> Dictionary:
	var path: String = src["path"]
	var cps: Dictionary = src["checkpoints"]
	if method == "replay":
		var r0: Variant = _new_runner(src)
		if r0 is String:
			return {"error": r0}
		var res0: Dictionary = await r0.advance_to(t, cps)
		stats.restores_replay += 1
		stats.ticks_replayed += t
		if not res0.ok:
			return {"error": res0.error}
		return {"runner": r0, "how": "replay", "verified": res0.verified, "from_tick": 0}
	var best: Variant = null
	for s in _snaps.get(path, []):
		if s.tick <= t and (best == null or s.tick > best.tick):
			best = s
	_touch(path, t if best != null and best.tick == t else -1)
	if best != null and best.tick == t:
		stats.restores_cache_hit += 1
		stats.clones += 1
		return {"runner": best.runner.clone(), "how": "cache_hit", "verified": [], "from_tick": t}
	var r: Variant
	var from := 0
	if best != null:
		r = best.runner.clone()
		stats.clones += 1
		from = best.tick
	else:
		r = _new_runner(src)
		if r is String:
			return {"error": r}
	var res: Dictionary = await r.advance_to(t, cps)
	stats.restores_advance += 1
	stats.ticks_replayed += t - from
	if not res.ok:
		return {"error": res.error}
	_store(path, t, r.clone())
	stats.clones += 1
	return {"runner": r, "how": "advance", "verified": res.verified, "from_tick": from}


func _store(path: String, t: int, runner: Variant) -> void:
	if not _snaps.has(path):
		_snaps[path] = []
	_snaps[path].append({"tick": t, "runner": runner})
	_touch(path, t)
	while _lru.size() > max_snapshots:
		var old: Array = _lru.pop_front()
		var lst: Array = _snaps.get(old[0], [])
		for i in range(lst.size() - 1, -1, -1):
			if lst[i].tick == old[1]:
				lst.remove_at(i)
		if lst.is_empty():
			_snaps.erase(old[0])


func _touch(path: String, t: int) -> void:
	if t < 0:
		return
	for i in range(_lru.size() - 1, -1, -1):
		if _lru[i][0] == path and _lru[i][1] == t:
			_lru.remove_at(i)
	_lru.append([path, t])


func clear_cache() -> void:
	_snaps.clear()
	_lru.clear()


## One request (see docs/grpo_env.md). Returns the response dict.
func handle(req: Dictionary) -> Dictionary:
	var t_start := Time.get_ticks_usec()
	stats.requests += 1
	var out := {"id": req.get("id")}
	var src := load_source(str(req.get("match", "")))
	if src.has("error"):
		out["error"] = src.error
		return out
	var t := int(req.get("tick", -1))
	var p := int(req.get("player", -1))
	if t < 0 or (p != 0 and p != 1):
		out["error"] = "need tick >= 0 and player 0|1"
		return out
	var lat := maxi(0, int(req.get("latency_ticks", 0)))
	var hs: Array = []
	var hz_req: Variant = req.get("horizons", [req.get("horizon", DEFAULT_H)])
	for x in (hz_req if hz_req is Array else [hz_req]):
		if not hs.has(maxi(1, int(x))):
			hs.append(maxi(1, int(x)))
	hs.sort()
	var h: int = hs[-1]
	var k_n := clampi(int(req.get("k", 1)), 1, MAX_K)
	var salt := int(req.get("salt", 0))
	var baseline := bool(req.get("baseline", false))
	var native: Variant = req.get("native_calls", req.get("calls", []))
	if not (native is Array):
		native = []
	var ov := {"player": p, "tick": t, "mode": "baseline" if baseline else "reply", "latency_ticks": lat,
		"takeover_ticks": int(req.get("takeover_ticks", DEFAULT_TAKEOVER)),
		"content": str(req.get("reply", req.get("content", ""))), "thinking": str(req.get("thinking", "")),
		"native_calls": native, "advisor_pick": bool(req.get("advisor_pick", false)),
		"repair": bool(req.get("repair", true)), "max_commands": int(req.get("max_commands", 12))}
	var rs := await restore(src, t, str(req.get("restore", "clone")))
	if rs.has("error"):
		out["error"] = rs.error
		return out
	var t_restored := Time.get_ticks_usec()
	var base: Variant = rs.runner
	var ds: Array = []          # per k: D at the longest horizon
	var dh: Dictionary = {}     # horizon -> [D per k]
	for hz in hs:
		dh[hz] = []
	var first: Dictionary = {}
	for k in k_n:
		var r: Variant = base if k == k_n - 1 else base.clone()
		r.override = ov.duplicate(true)
		r.branch_info = {}
		r.reseed(salt + k)
		var forced := false
		if int(r.agents[p]["ready_tick"]) > t:
			r.agents[p]["ready_tick"] = t   # not a decision tick of this seat in the source: force one
			forced = true
		var sc: Dictionary = {}
		for hz in hs:
			await r.advance_to(t + hz)
			sc = r.score(p)
			dh[hz].append(sc.D)
		ds.append(sc.D)
		if k == 0:
			first = {"score": sc, "info": r.branch_info, "forced": forced, "end_tick": int(r.sim.tick)}
	var d_h := {}
	var d_hk := {}
	for hz in hs:
		d_h[str(hz)] = _mean(dh[hz])
		d_hk[str(hz)] = dh[hz]
	var info: Dictionary = first.info
	var parse: Dictionary = info.get("parse", {})
	var rec: Dictionary = info.get("rec", {})
	var accepted: Array = []
	var rejected: Array = []
	for rj in parse.get("rejected", []):
		rejected.append({"stage": "validate", "call": rj.get("raw"), "error": rj.get("error", ""), "detail": rj.get("detail", "")})
	var n_ok := 0
	var cmds: Array = rec.get("commands", [])
	var res: Array = rec.get("results", [])
	for i in cmds.size():
		var rr: Dictionary = res[i] if i < res.size() and res[i] is Dictionary else {}
		if rr.get("ok", false):
			n_ok += 1
			if not rr.get("local", false):
				accepted.append(cmds[i])
		else:
			rejected.append({"stage": "sim", "cmd": cmds[i], "error": rr.get("error", ""), "detail": rr.get("detail", "")})
	var n_calls := int(parse.get("n_calls", 0))
	var mean := _mean(ds)
	var var_sum := 0.0
	for d in ds:
		var_sum += (d - mean) * (d - mean)
	out.merge({
		"D": mean, "D_k": ds, "D_h": d_h, "D_hk": d_hk, "horizon": h, "D_std": sqrt(var_sum / ds.size()) if ds.size() > 1 else 0.0,
		"D_parts": first.score.parts, "winner": first.score.winner, "end_tick": first.end_tick,
		"parsed": bool(parse.get("parsed", false)), "n_calls": n_calls,
		"accepted": accepted, "rejected": rejected, "dropped": int(parse.get("dropped", 0)),
		"accepted_frac": minf(1.0, float(n_ok) / float(maxi(1, n_calls))) if not baseline else 1.0,
		"repairs": parse.get("repairs", []), "parser": parse.get("parser", ""),
		"forced_decision": first.forced, "baseline": baseline, "ruleset": src.ruleset,
		"restore": rs.how, "restore_from_tick": rs.from_tick, "verified_ticks": rs.verified,
		"ms_restore": (t_restored - t_start) / 1000.0,
		"ms": (Time.get_ticks_usec() - t_start) / 1000.0,
	})
	return out


static func _mean(xs: Array) -> float:
	var m := 0.0
	for x in xs:
		m += float(x)
	return m / maxf(1.0, xs.size())

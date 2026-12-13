extends "res://runner/match_runner.gd"
## MatchRunner for GRPO branching (runner/branch_server.gd).
##
## - Restores a scripted-vs-scripted match to tick T by re-running it: both seats are deterministic
##   scripted bots, so their internal memory is restored exactly along with the sim.
## - `clone()` forks the whole state in memory (sim + both bots + scheduler), so a group of G
##   completions for one state pays for one restore.
## - `override` replaces ONE decision (seat p at tick T) with an LLM reply (parsed, repaired and
##   validated by LlmController.commands_from_reply, the in-game path) or with the seat's own
##   scripted decision (baseline). The commands are applied at T + latency_ticks through the normal
##   scheduler, then the seat's bot takes over again.
## - `value(p)` is the position value used for the branch score.
## - Ruleset v2 (docs/spec-v2.md) restores the same way: tech, research in progress, doctrines, masts,
##   sensors, abilities and cooldowns, bases, slows and jams, drones and the v2 bot's memory are all
##   script state that clone() copies (state_clone.gd); `deep_digest()` hashes all of it for the selftest.
##
## No trace or replay file is written. Runs in `fast` time mode only.

const Clone := preload("res://runner/state_clone.gd")
const LlmCtl := preload("res://ai/llm_controller.gd")
const AdvisorLib := preload("res://ai/advisor.gd")

const WIN_BONUS := 3000.0
const BRASS_W := 0.75

## One-shot decision override: {"player", "tick", "mode": "reply"|"baseline", "latency_ticks",
## "takeover_ticks", "content", "thinking", "native_calls", "advisor_pick", "repair", "max_commands"}. Cleared once used.
var override: Dictionary = {}
## Filled when the override fires: {"rec", "parse": {...}, "forced": bool}.
var branch_info: Dictionary = {}


## A controller that answers one decision with precomputed logic, so the override goes through
## MatchRunner._decide (cost, apply tick, wait, notes, pending queue, trace record) unchanged.
class OneShot:
	extends RefCounted
	var ov: Dictionary
	var bot: Object
	var info: Dictionary

	func decide(obs: Dictionary, ctx: Dictionary) -> Dictionary:
		var lat_ms := int(ov.get("latency_ticks", 0)) * 50
		if str(ov.get("mode", "reply")) == "baseline":
			var r: Dictionary = bot.decide(obs, ctx)
			info["parse"] = {"parsed": true, "n_calls": r.get("commands", []).size(), "rejected": [], "dropped": 0,
				"repairs": [], "parser": "scripted"}
			return {"commands": r.get("commands", []), "latency_ms": lat_ms, "raw": {"baseline": true}}
		var advice: Dictionary = {}
		if bool(ov.get("advisor_pick", false)):
			advice = AdvisorLib.advise(obs)
		var cr: Dictionary = LlmCtl.commands_from_reply(str(ov.get("thinking", "")), str(ov.get("content", "")),
			ov.get("native_calls", []), obs, advice, bool(ov.get("repair", true)), int(ov.get("max_commands", 12)))
		info["parse"] = {"parsed": not cr.ex.calls.is_empty() or not cr.used.is_empty(),
			"n_calls": cr.ex.calls.size() + cr.used.size(), "rejected": cr.batch.rejected, "dropped": cr.batch.dropped,
			"repairs": cr.repairs, "parser": cr.ex.parser, "advisor_used": cr.used}
		return {"commands": cr.batch.commands, "latency_ms": lat_ms, "raw": {"branch": true}}


func _decide(a: Dictionary, t: int) -> void:
	if override.is_empty() or int(a["player"]) != int(override["player"]) or t != int(override["tick"]):
		await super._decide(a, t)
		return
	var ov := override
	override = {}
	var shot := OneShot.new()
	shot.ov = ov
	shot.bot = a["controller"]
	shot.info = branch_info
	a["controller"] = shot
	a["scripted"] = false   # cost = latency_ticks (fast mode: ceil(latency_ms / 50))
	await super._decide(a, t)
	a["controller"] = shot.bot
	a["scripted"] = true
	# The seat's bot takes over no earlier than T + takeover_ticks (default 10, a scripted bot's
	# normal interval), so it cannot overwrite the branch move on the very next tick. Larger values
	# stand in for the LLM's own next decision coming later (latency + wait).
	a["ready_tick"] = maxi(int(a["ready_tick"]), t + maxi(SCRIPTED_MIN_INTERVAL, int(ov.get("takeover_ticks", SCRIPTED_MIN_INTERVAL))))
	branch_info["rec"] = a["last_rec"]


## Advance to sim.tick == target (decisions at `target` not yet taken). Checks the source replay's
## hash checkpoints on the way. Returns {"ok", "error"?, "verified": [ticks]}.
func advance_to(target: int, checkpoints: Dictionary = {}) -> Dictionary:
	var verified: Array = []
	while sim.tick < target and not is_over():
		await tick_once()
		var key := str(sim.tick)
		if sim.tick % 1000 == 0 and checkpoints.has(key):
			var got := U.hex64(sim.state_hash())
			if got != str(checkpoints[key]):
				return {"ok": false, "error": "replay diverged at tick %d (got %s, want %s): game code differs from the source match's" % [sim.tick, got, checkpoints[key]], "verified": verified}
			verified.append(sim.tick)
	if sim.tick < target:
		return {"ok": false, "error": "match ended at tick %d before tick %d" % [sim.tick, target], "verified": verified}
	return {"ok": true, "verified": verified}


## Fork: an independent runner in the same state (sim, bots, scheduler). The copy's trace and
## replay writers are fresh and disabled.
func clone() -> Variant:
	var memo := {}
	var r: Variant = get_script().new()
	r.config = config
	r.time_mode = time_mode
	r.speed = speed
	r.max_ticks = max_ticks
	r.fixed_latency_ticks = fixed_latency_ticks
	r.match_id = match_id
	r.finished = finished
	r.ruleset = ruleset
	r.map_name = map_name
	r.sim = Clone.copy(sim, memo)
	r.trace = TraceWriterScript.new()
	r.trace.open("", match_id)
	r.replay = ReplayIOScript.new()
	r.replay.open("")
	# Pending decisions: their `rec` is shared with agents[p].last_rec (results are filled in place
	# and read back as ctx.last_results), so keep that link in the copy.
	var rec_pairs: Array = []   # [orig_rec, copy_rec]
	var pend: Array = []
	for e in _pending:
		var e2: Dictionary = e.duplicate(false)
		e2["cmds"] = e["cmds"].duplicate(true)
		e2["rec"] = _copy_rec(e["rec"])
		rec_pairs.append([e["rec"], e2["rec"]])
		pend.append(e2)
	r._pending = pend
	r.agents = []
	for a in agents:
		var a2: Dictionary = a.duplicate(false)
		a2["controller"] = Clone.copy(a["controller"], memo)
		a2["notes"] = a["notes"].duplicate(true)
		a2["last_cost"] = a["last_cost"].duplicate(true)
		var lr: Dictionary = a["last_rec"]
		var mapped: Variant = null
		for pr in rec_pairs:
			if is_same(pr[0], lr):
				mapped = pr[1]
		a2["last_rec"] = mapped if mapped != null else _copy_rec(lr)
		r.agents.append(a2)
	r._seq = _seq
	r._value_lost = _value_lost.duplicate()
	r._last_event_tick = _last_event_tick
	r._values = _values
	r._wall0 = _wall0
	return r


static func _copy_rec(rec: Dictionary) -> Dictionary:
	var c := rec.duplicate(false)   # obs / prompt_meta are read-only after the decision
	if rec.has("results"):
		c["results"] = rec["results"].duplicate(true)
	if rec.has("commands"):
		c["commands"] = rec["commands"].duplicate(true)
	return c


## Reseed the sim's only RNG (damage jitter) for a re-seeded continuation. salt 0 keeps the
## source match's RNG stream.
func reseed(salt: int) -> void:
	if salt == 0:
		return
	sim.rng.seed = hash([int(sim.seed_value), int(sim.tick), salt])


## Position value of player p: 0.75 * banked brass + cost of living units + cost of buildings
## (finished or under construction) + cost of queued production + (v2) cost of research done or in
## progress. Research is priced like production: brass turned into a tech is not lost value, and a
## research in progress is refunded on cancel like a queued unit. Masts are reported, not valued: their
## income lands in brass and a mast win in the win bonus. v1 values are unchanged (no tech in v1).
func value(p: int) -> Dictionary:
	var pl: Variant = sim.players[p]
	var units := 0
	var blds := 0
	var queued := 0
	var tech := 0
	var n_units := 0
	var hq_hp := 0
	var hq_max := 1
	var v2: bool = sim.get("v2") == true
	for e in sim._order:
		if not e.alive or e.owner != p:
			continue
		if e.kind == 0:
			units += e.cost
			n_units += 1
		elif e.kind == 1:
			blds += e.cost
			if e.type == "hq":
				hq_hp = e.hp
				hq_max = maxi(1, e.max_hp)
			for ut in e.queue:
				queued += int(sim.udata[ut][e.faction].get("cost", 0))
			if v2 and e.rtech != "":
				tech += int(sim.tdata[e.rtech].get("cost", 0))
	var out := {"brass": int(pl.brass), "units": units, "buildings": blds, "queued": queued,
		"n_units": n_units, "hq_hp_pct": snappedf(100.0 * hq_hp / hq_max, 0.1)}
	if v2:
		for t in pl.tech_done:
			tech += int(sim.tdata[t].get("cost", 0))
		var masts := 0
		for m in sim.masts:
			masts += 1 if m.owner == p else 0
		out.merge({"tech": tech, "masts": masts, "mast_hold": int(pl.mast_hold)})
	out["V"] = BRASS_W * float(pl.brass) + units + blds + queued + tech
	return out


## D = V(p) - V(1-p), +-WIN_BONUS if the match is decided (2 = draw adds nothing).
func score(p: int) -> Dictionary:
	var me := value(p)
	var en := value(1 - p)
	var w: int = sim.winner()
	var bonus := 0.0
	if w == p:
		bonus = WIN_BONUS
	elif w == 1 - p:
		bonus = -WIN_BONUS
	return {"D": me.V - en.V + bonus, "parts": {"me": me, "enemy": en, "win_bonus": bonus}, "winner": w}


## Deep digest of the whole branch state (state_clone.digest): the sim, each seat's controller and the
## scheduler (pending commands, per-seat readiness, notes, last decision). Two runners with equal
## digests are bit-identical in everything that decides the rest of the match. Test-only (slow).
func deep_digest() -> Dictionary:
	return runner_digest(self)


## deep_digest() of any MatchRunner (the selftest's source match is a plain one).
static func runner_digest(r: Variant) -> Dictionary:
	var sched := {"seq": r._seq, "value_lost": r._value_lost, "last_event_tick": r._last_event_tick,
		"pending": [], "agents": []}
	for e in r._pending:
		sched.pending.append([e["apply_tick"], e["seq"], e["player"], e["cmds"], e["rec"].get("commands", []),
			e["rec"].get("results", [])])
	for a in r.agents:
		var lr: Dictionary = a["last_rec"]
		sched.agents.append([a["ready_tick"], a["in_flight"], a["gen"], a["scripted"], a["notes"], a["last_cost"],
			a["last_thinking_tokens"], a["n_decisions"], lr.get("tick", -1), lr.get("commands", []), lr.get("results", [])])
	return {"sim": Clone.digest(r.sim), "bot0": Clone.digest(r.agents[0]["controller"]),
		"bot1": Clone.digest(r.agents[1]["controller"]), "sched": Clone.digest(sched)}

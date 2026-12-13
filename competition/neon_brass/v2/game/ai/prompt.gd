class_name AiPrompt
extends RefCounted
## Spec §8/§9/§10 prompt building: system prompt (with the think-time rule),
## observation -> user message, and rolling notes (last 3 decisions).

const _Tools = preload("res://ai/tools.gd")
const _Rules = preload("res://ai/game_rules.gd")

## Verbatim from spec §8 (authoritative).
const THINK_TIME_RULE := "The game keeps running while you think. Each second of thinking = 20 ticks that your units act without new orders. Think briefly when under pressure."

const FACTION_BLURB := {
	"hackers": "You lead the HACKERS: cheap, fast, fragile units. Your infantry (Cutouts) can use_ability 'hijack' to convert an enemy worker in range (long cooldown). Your tanks (Rattletraps) are fast, fragile and slow enemies with EMP shots. Win with speed, harassment and numbers.",
	"suits": "You lead the CORPORATE SUITS: expensive, tough, armoured units and a stronger economy (your workers carry more brass). Your infantry (Enforcers) are sturdy; your tanks (Brassbacks) are slow and heavily armoured. Win with economy and overwhelming armour.",
}

const NOTES_KEPT := 3


## System prompt. `native_tools` = the backend accepts an OpenAI `tools` list.
## v2 (docs/spec-v2.md): rules only, like every v2 prompt (the rules-only system prompt with a JSON-observation turn
## line); no strategy text.
static func system_prompt(faction: String, native_tools: bool = true, text_protocol: bool = false, ruleset: String = "v1") -> String:
	if ruleset == "v2":
		return system_prompt_rules(native_tools, text_protocol, _Tools.MAX_COMMANDS, false, "v2", true)
	var lines := PackedStringArray()
	lines.append("You are the AI commander in NEON BRASS, a 1v1 real-time strategy game set in a steampunk city lit by neon. Hackers fight Corporate Suits.")
	lines.append(FACTION_BLURB.get(faction, FACTION_BLURB.hackers))
	lines.append("")
	lines.append("RULES")
	lines.append("- Win by destroying the enemy hq. Map is 64x64 tiles; coordinates are tiles (x right, y down).")
	lines.append("- One resource: brass, mined by workers from brass_node entities and returned to your hq.")
	lines.append("- hq trains worker; barracks trains infantry; factory trains tank. Workers build barracks/factory.")
	lines.append("- " + _Rules.rules_text(faction))
	lines.append("- Fog of war: you only see enemies near your units/buildings. known_enemy_buildings are last-known positions.")
	lines.append("- " + THINK_TIME_RULE)
	lines.append("")
	lines.append("HOW TO ACT")
	lines.append("- Each turn you get a JSON observation. Start with ONE short sentence of reasoning (spectators read it), then make tool calls (at most %d per turn). Use only ids that appear in the observation." % _Tools.MAX_COMMANDS)
	lines.append("- available.train lists, per building id, the unit types it can train right now; available.build lists buildable structures.")
	lines.append("- available.build_spots gives valid top-left x,y for a building of that size (\"3x3\"); build there. Workers train at the hq, infantry at a barracks.")
	lines.append("- Keep workers gathering (summary.idle_workers), keep buildings producing (summary.idle_buildings), expand the army, defend the hq, then attack_move toward the enemy hq.")
	lines.append("- Use wait(ticks) to be called again later; use note(text) to leave a short plan for your next turn.")
	lines.append("- Your last decision's cost is in last_decision (cost_ticks/cost_ms): keep reasoning short.")
	if not native_tools or text_protocol:
		lines.append("")
		lines.append("TOOLS" if not native_tools else "TOOLS (if you cannot call tools natively, use the text format below)")
		lines.append(_Tools.tool_list_text())
		lines.append("")
		lines.append("OUTPUT FORMAT: first at most 2 short sentences of reasoning, then one block per command exactly like:")
		lines.append("<tool_call>{\"name\": \"gather\", \"arguments\": {\"units\": [21, 22], \"node\": 55}}</tool_call>")
		lines.append("Output nothing after the last </tool_call>.")
	return "\n".join(lines)


## Compact observation -> user message. `notes` = Array[String] newest last.
static func user_message(obs: Dictionary, ctx: Dictionary, notes: Array) -> String:
	var lines := PackedStringArray()
	var tick: int = int(obs.get("tick", ctx.get("tick", 0)))
	lines.append("Tick %d (%s)." % [tick, String(obs.get("clock", _clock(tick)))])
	var ld: Dictionary = obs.get("last_decision", {})
	var lc: Dictionary = ctx.get("last_cost", {})
	var c_ms: int = int(ld.get("cost_ms", lc.get("ms", 0)))
	var c_ticks: int = int(ld.get("cost_ticks", lc.get("ticks", 0)))
	if c_ms > 0 or c_ticks > 0:
		lines.append("Your last decision took %d ms = %d ticks of game time during which your units had no new orders." % [c_ms, c_ticks])
	if not notes.is_empty():
		lines.append("Your notes from recent turns (oldest first):")
		for n in notes:
			lines.append("- " + String(n))
	var lr := results_text(ctx.get("last_results", []))
	if lr != "":
		lines.append(lr)
	lines.append("Observation:")
	lines.append(JSON.stringify(compact_obs(obs)))
	lines.append("Issue your commands now.")
	return "\n".join(lines)


## Prompt-side compaction (lossless for decisions): drops default-valued fields
## (max_hp when hp is full, target -1, carrying 0, empty orders/queues) and
## last_decision (stated in prose). Ids and positions are never removed.
static func compact_obs(obs: Dictionary) -> Dictionary:
	var o: Dictionary = obs.duplicate(true)
	o.erase("last_decision")
	var own: Dictionary = o.get("own", {})
	var strip := func(e: Dictionary) -> void:
		if e.has("max_hp") and e.get("hp") == e.max_hp:
			e.erase("max_hp")
		if int(e.get("target", 0)) == -1:
			e.erase("target")
		if int(e.get("carrying", 1)) == 0:
			e.erase("carrying")
		if String(e.get("orders", "x")) == "" or String(e.get("orders", "")) == String(e.get("state", "-")).trim_suffix("ing"):
			e.erase("orders")
		if typeof(e.get("queue", null)) == TYPE_ARRAY and e.queue.is_empty():
			e.erase("queue")
		if e.get("done", false) == true:
			e.erase("done")
	for k in ["units", "buildings"]:
		for e in own.get(k, []):
			strip.call(e)
	if typeof(own.get("hq")) == TYPE_DICTIONARY:
		strip.call(own.hq)
	for e in o.get("visible_enemies", []):
		strip.call(e)
	if typeof(o.get("events")) == TYPE_ARRAY and o.events.is_empty():
		o.erase("events")
	return o


## One line about the previous decision's submit results (ctx.last_results), "" if none.
static func results_text(last_results: Variant, max_items: int = 4) -> String:
	if typeof(last_results) != TYPE_ARRAY or last_results.is_empty():
		return ""
	var ok := 0
	var bad := PackedStringArray()
	for r in last_results:
		if typeof(r) != TYPE_DICTIONARY:
			continue
		var c: Dictionary = r.get("cmd", {})
		var res: Dictionary = r.get("result", {})
		var tool := String(c.get("tool", ""))
		if tool in ["wait", "note"] or res.get("error", "") == "pending":
			continue
		if res.get("ok", false):
			ok += 1
		elif bad.size() < max_items:
			var a := c.duplicate()
			a.erase("tool")
			bad.append("%s %s -> %s%s" % [tool, JSON.stringify(a), String(res.get("error", "?")),
				(" (" + String(res.detail) + ")") if String(res.get("detail", "")) != "" else ""])
	if ok == 0 and bad.is_empty():
		return ""
	var s := "Last turn: %d command(s) accepted" % ok
	if not bad.is_empty():
		s += "; REJECTED: " + "; ".join(bad) + ". Do not repeat these mistakes."
	return s + "."


# ---------------------------------------------------------------------------
# Lite prompt (default for LLM controllers): short system prompt with a build-order
# cheat sheet, a plain-text state summary instead of JSON, and an advisor block.
# ---------------------------------------------------------------------------

const PLAN_RULE := "Start with one line PLAN: 1-2 short sentences on your strategy right now (economy, army, attack or defend) and why. Spectators read it."
const PLAN_EXAMPLE := "PLAN: Their 6 fighters are at my base and I have 9 infantry, so I defend with everything and keep both barracks training."

## Faction-specific army advice for the lite cheat sheet. Suits units cost about twice as much, so
## a unit-count rule ("attack with 8 infantry") sends them in late and outnumbered.
const LITE_TACTICS := {
	"hackers": ["Attack: with 8 or more infantry, attack_move all army units to the enemy hq (or the enemy start position)."],
	"suits": [
		"Compare armies by brass value, not unit count: one Enforcer (105 hp, armour 1) beats about two Cutouts, and its armour cuts each Cutout hit from 6 to 5 damage.",
		"Hackers attack early with 12-18 Cutouts and hijack workers. Build a 2nd barracks right after the first, keep the army at home near your workers, and beat their first wave there, where reinforcements arrive.",
		"Attack: after you beat a wave, or when your army is worth clearly more brass than the enemy army you have seen, attack_move all army units together to the enemy hq. Add Brassbacks from a factory for the push.",
		# Suits only: with this line the Hackers prompt lost 10 of 15 games vs scripted hard (5 of 6 won without it).
		"move ignores enemies, so units on a move order die without shooting back. Fight with attack_move; to fall back, attack_move toward your hq.",
	],
}

static func system_prompt_lite(faction: String, native_tools: bool, text_protocol: bool, max_cmds: int, pick: bool = false, plan: bool = false) -> String:
	var f := faction if faction in ["hackers", "suits"] else "hackers"
	var lines := PackedStringArray()
	lines.append("You command the %s in NEON BRASS, a 1v1 real-time strategy game. Win by destroying the enemy hq." % f.to_upper())
	lines.append(FACTION_BLURB.get(f, FACTION_BLURB.hackers))
	lines.append("")
	lines.append("CHEAT SHEET")
	lines.append("- %s" % _Rules.rules_text(f))
	lines.append("- Economy: the hq trains workers. Keep every worker gathering brass (gather units + node). Aim for 10 workers.")
	lines.append("- At about 6 workers, build a barracks with one worker at a listed valid spot. Then train infantry nonstop. Build a 2nd barracks when brass piles up.")
	lines.append("- Workers train only at the hq; infantry only at a barracks. Use only ids and spots that appear in the state.")
	lines.append("- Defend: if enemy fighters are near your base, attack_move all army units onto them.")
	for t in LITE_TACTICS.get(f, LITE_TACTICS.hackers):
		lines.append("- " + t)
	lines.append("- " + THINK_TIME_RULE + " Your units idle while you think, so answer fast.")
	lines.append("")
	lines.append("EACH TURN")
	if pick:
		lines.append("- You get the state and numbered ADVISOR suggestions that are valid right now. To issue suggestions, write USE and their numbers, e.g. USE 1,3 (this is the fastest way to act). Add your own tool calls only when you want something different.")
		if plan:
			lines.append("- " + PLAN_RULE)
			lines.append("- Then the USE line and/or at most %d tool calls. No other text. Example:" % max_cmds)
			lines.append(PLAN_EXAMPLE)
			lines.append("USE 1,2")
		else:
			lines.append("- Reply with ONE short sentence, then the USE line and/or at most %d tool calls. No other text." % max_cmds)
	elif plan:
		lines.append("- You get the state and an ADVISOR list of commands that are valid right now. Usually issue them; change them only with a clear reason.")
		lines.append("- " + PLAN_RULE)
		lines.append("- Then at most %d tool calls. No other text." % max_cmds)
	else:
		lines.append("- You get the state and an ADVISOR list of commands that are valid right now. Usually issue them; change them only with a clear reason.")
		lines.append("- Reply with ONE short sentence, then at most %d tool calls. No other text." % max_cmds)
	lines.append("- If nothing needs doing, call wait with ticks between 60 and 150.")
	if not native_tools or text_protocol:
		lines.append("")
		lines.append("TOOLS")
		lines.append(_Tools.tool_list_text())
		lines.append("")
		lines.append("OUTPUT FORMAT: %s, then one block per command exactly like:" % ("the PLAN line" if plan else "one short sentence"))
		lines.append("<tool_call>{\"name\": \"gather\", \"arguments\": {\"units\": [21, 22], \"node\": 55}}</tool_call>")
		lines.append("Output nothing after the last </tool_call>.")
	return "\n".join(lines)


# ---------------------------------------------------------------------------
# Rules-only prompt (prompt: "rules"): the same system prompt for every model and both factions.
# The rules of the game and every unit's stats, generated from game/data; no strategy, no build
# order, no advisor. The user message says which side the model plays.
# ---------------------------------------------------------------------------

static func system_prompt_rules(native_tools: bool, text_protocol: bool, max_cmds: int, plan: bool = true,
		ruleset: String = "v1", json_obs: bool = false) -> String:
	if ruleset == "v2":
		return _system_prompt_rules_v2(native_tools, text_protocol, max_cmds, plan, json_obs)
	var lines := PackedStringArray()
	lines.append("You command one side in NEON BRASS, a 1v1 real-time strategy game: the Hackers against the Corporate Suits. The state tells you which side you play.")
	lines.append("")
	lines.append("HOW A MATCH ENDS")
	lines.append("- Destroy the enemy hq to win.")
	lines.append("- A player with no units, nothing in production and too little brass to train any unit loses.")
	lines.append("- If both hqs stand at the tick limit, the player whose hq has more of its hp left (as a percentage) wins; equal is a draw.")
	lines.append("")
	lines.append("TIME, MAP, FOG")
	lines.append("- 20 ticks = 1 second. The map is 64x64 tiles; x grows to the right, y grows down.")
	lines.append("- You see only what is within vision of your units and buildings. Known enemy buildings are where you last saw them.")
	lines.append("- " + THINK_TIME_RULE + " Meanwhile your units keep following their last orders.")
	lines.append("")
	lines.append_array(_Rules.rules_reference())
	lines.append("")
	lines.append("EACH TURN")
	lines.append("- You get the state. Use only the ids, build spots and brass nodes it lists.")
	if plan:
		lines.append("- Start with one line PLAN: 1-2 short sentences on what you are doing now and why. Spectators read it.")
		lines.append("- Then at most %d tool calls. No other text." % max_cmds)
	else:
		lines.append("- Reply with ONE short sentence, then at most %d tool calls. No other text." % max_cmds)
	lines.append("- wait(ticks) asks to be called again after that many ticks.")
	if not native_tools or text_protocol:
		lines.append("")
		lines.append("TOOLS")
		lines.append(_Tools.tool_list_text())
		lines.append("")
		lines.append("OUTPUT FORMAT: %s, then one block per command exactly like:" % ("the PLAN line" if plan else "one short sentence"))
		lines.append("<tool_call>{\"name\": \"gather\", \"arguments\": {\"units\": [21, 22], \"node\": 55}}</tool_call>")
		lines.append("Output nothing after the last </tool_call>.")
	return "\n".join(lines)


## Rules-only user message: which side the model plays, then the lite state, no advisor block.
## `orders` (AiOrders.block, docs/orders.md): the player's ORDERS block, placed after the side line and before the
## tick so it stays in the prompt prefix that repeats every turn. "" (benchmark mode) leaves the message unchanged.
static func user_message_rules(obs: Dictionary, ctx: Dictionary, notes: Array, faction: String, plan: bool = true, orders: String = "") -> String:
	var f := faction if faction in ["hackers", "suits"] else String(obs.get("faction", "hackers"))
	var head := "You play the %s." % ("CORPORATE SUITS" if f == "suits" else "HACKERS")
	var mt: int = int(ctx.get("max_ticks", 0))
	if mt > 0:
		head += " Tick limit %d." % mt
	if orders != "":
		head += "\n" + orders
	# No per-turn cost line: scripted recordings take 0 ms, so training prompts could never show it (the system
	# prompt states that thinking time is game time).
	return head + "\n" + user_message_lite(obs, ctx, notes, {}, false, plan, true, false)


# ---------------------------------------------------------------------------
# Ruleset v2 (docs/spec-v2.md): rules-only system prompt and state text. Rules and state only: no strategy, no build
# order, no advisor. Every number in the system prompt comes from game/data/v2 (AiGameRules._reference_v2).
# ---------------------------------------------------------------------------

static func _system_prompt_rules_v2(native_tools: bool, text_protocol: bool, max_cmds: int, plan: bool, json_obs: bool) -> String:
	var rd := _Rules.rules("v2")
	var m: Dictionary = rd.get("mast", {})
	var lines := PackedStringArray()
	lines.append("You command one side in NEON BRASS, a 1v1 real-time strategy game: the Hackers against the Corporate Suits. The state tells you which side you play.")
	lines.append("")
	lines.append("HOW A MATCH ENDS (checked in this order)")
	lines.append("- Destroy the enemy hq to win.")
	lines.append("- A player with no units, nothing in production and too little brass to train any unit loses.")
	if int(m.get("victory_ticks", 0)) > 0:
		lines.append("- Mast victory: a player who owns more than half of the masts for %d ticks (%s s) in a row wins. Losing the majority resets that player's count to 0." % [
			int(m.victory_ticks), _Rules._secs(float(m.victory_ticks))])
	lines.append("- If both hqs stand at the tick limit, the player whose hq has more of its hp left (as a percentage) wins; equal is a draw.")
	lines.append("")
	lines.append("TIME, MAP, FOG")
	lines.append("- 20 ticks = 1 second. The state gives the map size in tiles; x grows to the right, y grows down.")
	lines.append("- You see only what is within vision of your units, buildings and masts. Known enemy buildings are where you last saw them.")
	lines.append("- " + THINK_TIME_RULE + " Meanwhile your units keep following their last orders.")
	lines.append("")
	lines.append_array(_Rules.rules_reference("v2"))
	lines.append("")
	lines.append("EACH TURN")
	if json_obs:
		lines.append("- You get the state as a JSON observation. Use only the ids and brass nodes it lists; build where the placement rule allows.")
	else:
		lines.append("- You get the state. Use only the ids and brass nodes it lists; build where the placement rule allows.")
	if plan:
		lines.append("- Start with one line PLAN: 1-2 short sentences on what you are doing now and why. Spectators read it.")
		lines.append("- Then at most %d tool calls. No other text." % max_cmds)
	else:
		lines.append("- Reply with ONE short sentence, then at most %d tool calls. No other text." % max_cmds)
	lines.append("- wait(ticks) asks to be called again after that many ticks.")
	if not native_tools or text_protocol:
		lines.append("")
		lines.append("TOOLS")
		lines.append(_Tools.tool_list_text("v2"))
		lines.append("")
		lines.append("OUTPUT FORMAT: %s, then one block per command exactly like:" % ("the PLAN line" if plan else "one short sentence"))
		lines.append("<tool_call>{\"name\": \"gather\", \"arguments\": {\"units\": [21, 22], \"node\": 55}}</tool_call>")
		lines.append("Output nothing after the last </tool_call>.")
	return "\n".join(lines)


static func _pt(x: Variant, y: Variant) -> String:
	return "(%d,%d)" % [int(float(x)), int(float(y))]


static func _ids_list(v: Variant) -> Array:
	return v if typeof(v) == TYPE_ARRAY else []


## v2 state for the rules-only user message (spec-v2 §7): resources and pop, tech and doctrine, own hq/buildings (queues,
## research, jammed, sweep), bases and saturation, workers (idle, waiting), army by type with ability readiness, enemies
## (labs with their doctrine), masts and the mast-victory clocks, expansion sites, brass nodes by base, and what can be
## trained, researched and built where. Facts only.
static func state_text_v2(obs: Dictionary) -> String:
	var L := PackedStringArray()
	var res: Dictionary = obs.get("resources", {})
	var own: Dictionary = obs.get("own", {})
	var map: Dictionary = obs.get("map", {})
	var base_r := float(_Rules.rules("v2").get("base_radius_tiles", 10))
	L.append("Map %s, %dx%d tiles." % [String(map.get("name", "?")), int(map.get("w", 64)), int(map.get("h", 64))])
	L.append("Brass %d. Pop %d/%d (max %d)." % [int(res.get("brass", 0)), int(res.get("pop", 0)), int(res.get("pop_cap", 0)),
		int(res.get("pop_max", _Rules.rules("v2").get("pop_max", 60)))])
	# Tech and doctrine.
	var tech: Dictionary = obs.get("tech", {}) if typeof(obs.get("tech")) == TYPE_DICTIONARY else {}
	var tp := PackedStringArray()
	var doc: Variant = tech.get("doctrine", null)
	tp.append("doctrine %s" % (String(doc) if doc != null and String(doc) != "" else "none"))
	var done: Array = _ids_list(tech.get("done", []))
	tp.append("done %s" % (", ".join(PackedStringArray(done)) if not done.is_empty() else "none"))
	for r in _ids_list(tech.get("researching", [])):
		tp.append("researching %s at lab %d (%d ticks left)" % [String(r.get("tech", "?")), int(r.get("building", -1)), int(r.get("left_ticks", 0))])
	L.append("Tech: " + "; ".join(tp) + ".")
	# HQ.
	var hq: Variant = own.get("hq")
	var hq_pos := Vector2.ZERO
	if typeof(hq) == TYPE_DICTIONARY and not hq.is_empty():
		hq_pos = Vector2(float(hq.get("x", 0)), float(hq.get("y", 0)))
		var s := "Your hq: id %d at %s, hp %d/%d, queue %d" % [int(hq.id), _pos(hq), int(hq.get("hp", 0)), int(hq.get("max_hp", hq.get("hp", 0))), hq.get("queue", []).size()]
		s += _ability_text(hq) + (", jammed" if hq.get("jammed", false) else "")
		L.append(s + ".")
	else:
		L.append("Your hq is destroyed.")
	# Other buildings.
	var bl := PackedStringArray()
	for b in own.get("buildings", []):
		var s := "%s %d at %s" % [String(b.get("type", "?")), int(b.id), _pos(b)]
		if not b.get("done", true):
			# top-left and builder: a site without a builder is resumed with build <type> at that x,y
			var cs := "under construction" + ((" %d%%" % int(b.progress)) if b.has("progress") else "")
			var tl: Variant = b.get("tile")
			if typeof(tl) == TYPE_ARRAY and tl.size() == 2:
				cs += ", top-left %d,%d" % [int(tl[0]), int(tl[1])]
			if b.has("builder"):
				cs += (", builder %d" % int(b.builder)) if b.builder != null else ", no builder"
			s += " (%s)" % cs
		var q: Array = b.get("queue", [])
		if not q.is_empty() or String(b.get("type", "")) in ["barracks", "factory"]:
			s += " queue %d" % q.size()
		if typeof(b.get("researching")) == TYPE_DICTIONARY:
			s += " researching %s (%d ticks left)" % [String(b.researching.get("tech", "?")), int(b.researching.get("left_ticks", 0))]
		if int(b.get("hp", 0)) < int(b.get("max_hp", b.get("hp", 0))):
			s += " hp %d/%d" % [int(b.hp), int(b.max_hp)]
		if b.get("jammed", false):
			s += " jammed"
		bl.append(s + _ability_text(b))
	L.append("Your buildings: " + ("; ".join(bl) if not bl.is_empty() else "none besides the hq") + ".")
	# Bases (finished drop-offs) and their saturation.
	var bases: Array = _ids_list(obs.get("bases", []))
	if not bases.is_empty():
		var bp := PackedStringArray()
		for b in bases:
			bp.append("%s %d at %s: %d nodes, %d brass left, %d mining, %d waiting" % [String(b.get("type", "?")), int(b.get("id", -1)),
				_pt(b.get("x", 0), b.get("y", 0)), _count(b.get("nodes", 0)), int(b.get("brass_left", 0)), _count(b.get("miners", 0)),
				_count(b.get("waiting", 0))])
		L.append("Your bases (drop-offs): " + "; ".join(bp) + ".")
	# Units.
	var units: Array = own_units(obs)
	var workers: Array = units.filter(func(u): return String(u.get("type", "")) == "worker")
	var idle: Array = workers.filter(func(u): return String(u.get("state", "")) == "idle")
	var waiting: Array = workers.filter(func(u): return bool(u.get("waiting", false)))
	var wl := "Your workers: %d" % workers.size()
	if not workers.is_empty():
		wl += " [ids %s]" % _ids_text(workers, 40)
	wl += " (%d idle%s" % [idle.size(), (": " + _ids_text(idle)) if not idle.is_empty() else ""]
	var nwait := waiting.size()
	var sw: Variant = obs.get("summary", {}).get("waiting_workers", null)
	if waiting.is_empty() and sw != null:
		nwait = _count(sw)
	if nwait > 0:
		wl += ", %d waiting at busy nodes%s" % [nwait, (": " + _ids_text(waiting, 12)) if not waiting.is_empty() else ""]
	L.append(wl + ").")
	for t in ["infantry", "antiarmor", "tank", "siege", "drone"]:
		var g: Array = units.filter(func(u): return String(u.get("type", "")) == t)
		if g.is_empty():
			continue
		var c := Vector2.ZERO
		for u in g:
			c += Vector2(float(u.x), float(u.y))
		c /= g.size()
		var s := "Your %s: %d [ids %s] around (%d,%d)" % [t, g.size(), _ids_text(g), int(c.x), int(c.y)]
		var ab := ""
		var ready: Array = []
		var later: Array = []
		for u in g:
			if String(u.get("ability", "")) != "":
				ab = String(u.ability)
				if int(u.get("ability_ready_in", 0)) <= 0:
					ready.append(u)
				else:
					later.append(int(u.ability_ready_in))
		if ab != "":
			s += "; %s ready: %s" % [ab, _ids_text(ready, 8) if not ready.is_empty() else "none"]
			if ready.is_empty() and not later.is_empty():
				later.sort()
				s += " (next in %d ticks)" % later[0]
		L.append(s + ".")
	# Enemies.
	var en: Array = obs.get("visible_enemies", [])
	if en.is_empty():
		L.append("Visible enemies: none.")
	else:
		var by_t := {}
		var order: Array = []
		for e in en:
			var t := String(e.get("type", "?"))
			if not by_t.has(t):
				by_t[t] = []
				order.append(t)
			by_t[t].append(e)
		var parts := PackedStringArray()
		for t in order:
			var g: Array = by_t[t]
			var s := "%d %s [ids %s] near %s" % [g.size(), t, _ids_text(g, 8), _pos(g[0])]
			for e in g:
				if e.get("doctrine", null) != null and String(e.doctrine) != "":
					s += " (lab %d doctrine %s)" % [int(e.id), String(e.doctrine)]
			parts.append(s)
		L.append("Visible enemies: " + "; ".join(parts) + ".")
	var kb := PackedStringArray()
	for k in obs.get("known_enemy_buildings", []):
		var s := "%s %d at %s" % [String(k.get("type", "?")), int(k.id), _pos(k)]
		if k.get("doctrine", null) != null and String(k.doctrine) != "":
			s += " doctrine %s" % String(k.doctrine)
		kb.append(s)
	if not kb.is_empty():
		L.append("Known enemy buildings: " + "; ".join(kb) + ".")
	var es: Variant = map.get("enemy_start", null)
	if typeof(es) == TYPE_ARRAY and es.size() >= 2:
		L.append("Enemy start position (their hq unless seen elsewhere): (%d,%d)." % [int(es[0]), int(es[1])])
	# Masts.
	var masts: Array = _ids_list(obs.get("masts", []))
	if not masts.is_empty():
		var mp := PackedStringArray()
		for m in masts:
			var s := "%d at %s %s" % [int(m.get("id", -1)), _pt(m.get("x", 0), m.get("y", 0)), _who(m.get("owner", "none"))]
			var cap: Variant = m.get("capturing", null)
			if cap != null and String(cap) != "" and int(m.get("progress", 0)) > 0:
				s += ", %s capturing %d%%" % ["you" if String(cap) == "you" else "enemy", int(m.progress)]
			if m.get("contested", false):
				s += ", contested"
			mp.append(s)
		var mh: Dictionary = obs.get("mast_hold", {}) if typeof(obs.get("mast_hold")) == TYPE_DICTIONARY else {}
		var hold := ""
		if not mh.is_empty():
			hold = " Majority hold: you %d, enemy %d of %d ticks needed; a majority is %d masts." % [int(mh.get("you", 0)),
				int(mh.get("enemy", 0)), int(mh.get("need", _Rules.rules("v2").get("mast", {}).get("victory_ticks", 0))),
				int(mh.get("majority", masts.size() / 2 + 1))]
		L.append("Masts: " + "; ".join(mp) + "." + hold)
	# Expansion sites.
	var av: Dictionary = obs.get("available", {})
	var ex: Array = _ids_list(av.get("expansions", []))
	if not ex.is_empty():
		var xp := PackedStringArray()
		for x in ex:
			var tk: Variant = x.get("taken", null)
			xp.append("%s %s %d nodes %d brass %s" % [String(x.get("kind", "site")), _pt(x.get("x", 0), x.get("y", 0)),
				_count(x.get("nodes", 0)), int(x.get("brass_left", 0)), "free" if tk == null or String(tk) == "" else ("yours" if String(tk) == "you" else "enemy")])
		L.append("Expansion sites (depot top-left x,y): " + "; ".join(xp) + ".")
	# Brass nodes, grouped by the base they belong to (within the base radius), nearest first.
	var nodes: Array = obs.get("visible_resources", []).filter(func(r): return int(r.get("amount", 1)) > 0)
	var anchors: Array = []
	for b in bases:
		anchors.append({"label": "%s %d" % [String(b.get("type", "?")), int(b.get("id", -1))], "p": Vector2(float(b.get("x", 0)), float(b.get("y", 0)))})
	if anchors.is_empty() and typeof(hq) == TYPE_DICTIONARY and not hq.is_empty():
		anchors.append({"label": "hq %d" % int(hq.id), "p": hq_pos})
	var used := {}
	var np := PackedStringArray()
	for a in anchors:
		var near: Array = nodes.filter(func(n): return not used.has(int(n.id)) and Vector2(float(n.x), float(n.y)).distance_to(a.p) <= base_r)
		near.sort_custom(func(p, q): return Vector2(float(p.x), float(p.y)).distance_to(a.p) < Vector2(float(q.x), float(q.y)).distance_to(a.p))
		var nl := PackedStringArray()
		for n in near.slice(0, 6):
			used[int(n.id)] = true
			nl.append("%d at %s %d left" % [int(n.id), _pos(n), int(n.get("amount", 0))])
		if not nl.is_empty():
			np.append("at %s: %s" % [a.label, ", ".join(nl)])
	var other: Array = nodes.filter(func(n): return not used.has(int(n.id)))
	if not other.is_empty():
		var ref := hq_pos if typeof(hq) == TYPE_DICTIONARY and not hq.is_empty() else Vector2.ZERO
		other.sort_custom(func(p, q): return Vector2(float(p.x), float(p.y)).distance_to(ref) < Vector2(float(q.x), float(q.y)).distance_to(ref))
		var ol := PackedStringArray()
		for n in other.slice(0, 6):
			ol.append("%d at %s %d left" % [int(n.id), _pos(n), int(n.get("amount", 0))])
		np.append("elsewhere: %s%s" % [", ".join(ol), (" (+%d more)" % (other.size() - 6)) if other.size() > 6 else ""])
	L.append("Brass nodes " + ("; ".join(np) if not np.is_empty() else "none visible") + ".")
	# What can be done now.
	var tl := PackedStringArray()
	var tr: Variant = av.get("train", {})
	if typeof(tr) == TYPE_DICTIONARY:
		for k in tr:
			tl.append("building %s: %s" % [k, ",".join(PackedStringArray(tr[k]))])
	if not tl.is_empty():
		L.append("Can train: " + "; ".join(tl) + ".")
	var rl := PackedStringArray()
	var rs: Variant = av.get("research", {})
	if typeof(rs) == TYPE_DICTIONARY:
		for k in rs:
			if typeof(rs[k]) == TYPE_ARRAY and not rs[k].is_empty():
				rl.append("lab %s: %s" % [k, ",".join(PackedStringArray(rs[k]))])
	if not rl.is_empty():
		L.append("Can research: " + "; ".join(rl) + ".")
	var bb: Array = av.get("build", [])
	if not bb.is_empty():
		var bs: Variant = av.get("build_spots", {})
		var sp := PackedStringArray()
		if typeof(bs) == TYPE_DICTIONARY:
			for k in bs:
				var pts := PackedStringArray()
				for s in bs[k]:
					pts.append("(%d,%d)" % [int(s[0]), int(s[1])])
				sp.append("%s %s" % [k, " ".join(pts) if not pts.is_empty() else "none"])
		L.append("Can build: %s; valid spots (top-left x,y): %s." % [", ".join(PackedStringArray(bb)), "; ".join(sp) if not sp.is_empty() else "none right now"])
	var evs: Array = obs.get("events", [])
	if not evs.is_empty():
		L.append("Recent events: " + "; ".join(PackedStringArray(evs.slice(maxi(0, evs.size() - 5)))) + ".")
	return "\n".join(L)


## ", sweep ready" / ", sweep ready in 120 ticks" for a building with an ability (spec-v2 §7).
static func _ability_text(b: Dictionary) -> String:
	if String(b.get("ability", "")) == "":
		return ""
	var t := int(b.get("ability_ready_in", 0))
	return ", %s ready" % String(b.ability) if t <= 0 else ", %s ready in %d ticks" % [String(b.ability), t]


static func _who(o: Variant) -> String:
	var s := String(o) if o != null else "none"
	return "yours" if s == "you" else ("enemy" if s == "enemy" else "neutral")


## A count field that may arrive as an int or as a list of ids.
static func _count(v: Variant) -> int:
	if typeof(v) == TYPE_ARRAY:
		return v.size()
	if typeof(v) in [TYPE_INT, TYPE_FLOAT]:
		return int(v)
	return 0


static func _call_text(c: Dictionary, text_protocol: bool) -> String:
	var a := c.duplicate()
	var name := String(a.get("tool", ""))
	a.erase("tool")
	var j := JSON.stringify({"name": name, "arguments": a}, "", false)
	return "<tool_call>%s</tool_call>" % j


static func _ids_text(es: Array, cap: int = 24) -> String:
	var ids := PackedStringArray()
	for e in es.slice(0, cap):
		ids.append(str(int(e.id)))
	return ",".join(ids) + (",..." if es.size() > cap else "")


## Own units as one row per unit. The sim groups own units by type when a side has more than
## 30 (spec §9: {type, count, ids, center, hp_pct, states}); those expand to one row per id at
## the group's center, with the group's state counts handed out over its ids (counts exact,
## which id has which state is not known).
static func own_units(obs: Dictionary) -> Array:
	var out: Array = []
	for u in obs.get("own", {}).get("units", []):
		if typeof(u) != TYPE_DICTIONARY:
			continue
		if not u.has("ids"):
			out.append(u)
			continue
		var c: Array = u.get("center", [0, 0]) if typeof(u.get("center")) == TYPE_ARRAY else [0, 0]
		var states: Array = []
		var st: Variant = u.get("states", {})
		if typeof(st) == TYPE_DICTIONARY:
			for k in st:
				for _i in int(st[k]):
					states.append(String(k))
		var ids: Array = u.ids
		for i in ids.size():
			out.append({"id": int(ids[i]), "type": String(u.get("type", "")),
				"x": float(c[0]) if c.size() > 0 else 0.0, "y": float(c[1]) if c.size() > 1 else 0.0,
				"state": states[i] if i < states.size() else "unknown", "hp_pct": u.get("hp_pct", 100), "grouped": true})
	return out


static func _pos(e: Dictionary) -> String:
	return "(%d,%d)" % [int(float(e.get("x", 0))), int(float(e.get("y", 0)))]


## all_worker_ids (rules prompt): list every worker id, not only idle ones, so a model without the
## advisor can pick a worker to build or move.
static func state_text(obs: Dictionary, all_worker_ids: bool = false) -> String:
	if _Rules.ruleset_of(obs) == "v2":
		return state_text_v2(obs)
	var L := PackedStringArray()
	var res: Dictionary = obs.get("resources", {})
	var own: Dictionary = obs.get("own", {})
	L.append("Brass %d. Pop %d/%d." % [int(res.get("brass", 0)), int(res.get("pop", 0)), int(res.get("pop_cap", 40))])
	var hq: Variant = own.get("hq")
	if typeof(hq) == TYPE_DICTIONARY and not hq.is_empty():
		L.append("Your hq: id %d at %s, hp %d/%d, queue %d." % [int(hq.id), _pos(hq), int(hq.get("hp", 0)), int(hq.get("max_hp", hq.get("hp", 0))), hq.get("queue", []).size()])
	else:
		L.append("Your hq is destroyed.")
	var bl := PackedStringArray()
	for b in own.get("buildings", []):
		bl.append("%s %d at %s%s queue %d" % [b.type, int(b.id), _pos(b), "" if b.get("done", true) else " (under construction)", b.get("queue", []).size()])
	L.append("Your buildings: " + ("; ".join(bl) if not bl.is_empty() else "none besides the hq") + ".")
	var units: Array = own_units(obs)
	var workers: Array = units.filter(func(u): return String(u.get("type", "")) == "worker")
	var idle: Array = workers.filter(func(u): return String(u.get("state", "")) == "idle")
	if all_worker_ids and not workers.is_empty():
		L.append("Your workers: %d [ids %s] (%d idle%s)." % [workers.size(), _ids_text(workers, 40), idle.size(), (": " + _ids_text(idle)) if not idle.is_empty() else ""])
	else:
		L.append("Your workers: %d (%d idle%s)." % [workers.size(), idle.size(), (": " + _ids_text(idle)) if not idle.is_empty() else ""])
	for t in ["infantry", "tank"]:
		var g: Array = units.filter(func(u): return String(u.get("type", "")) == t)
		if not g.is_empty():
			var c := Vector2.ZERO
			for u in g:
				c += Vector2(float(u.x), float(u.y))
			c /= g.size()
			L.append("Your %s: %d [ids %s] around (%d,%d)." % [t, g.size(), _ids_text(g), int(c.x), int(c.y)])
	var en: Array = obs.get("visible_enemies", [])
	if en.is_empty():
		L.append("Visible enemies: none.")
	else:
		var by_t := {}
		for e in en:
			var t := String(e.get("type", "?"))
			if not by_t.has(t):
				by_t[t] = []
			by_t[t].append(e)
		var parts := PackedStringArray()
		for t in by_t:
			var g: Array = by_t[t]
			parts.append("%d %s [ids %s] near %s" % [g.size(), t, _ids_text(g, 8), _pos(g[0])])
		L.append("Visible enemies: " + "; ".join(parts) + ".")
	var kb := PackedStringArray()
	for k in obs.get("known_enemy_buildings", []):
		kb.append("%s %d at %s" % [k.type, int(k.id), _pos(k)])
	if not kb.is_empty():
		L.append("Known enemy buildings: " + "; ".join(kb) + ".")
	var es: Variant = obs.get("map", {}).get("enemy_start", null)
	if typeof(es) == TYPE_ARRAY and es.size() >= 2:
		L.append("Enemy start position (their hq unless seen elsewhere): (%d,%d)." % [int(es[0]), int(es[1])])
	var nodes: Array = obs.get("visible_resources", []).filter(func(r): return int(r.get("amount", 1)) > 0)
	if typeof(hq) == TYPE_DICTIONARY and not hq.is_empty():
		var hp := Vector2(float(hq.x), float(hq.y))
		nodes.sort_custom(func(a, b): return Vector2(float(a.x), float(a.y)).distance_to(hp) < Vector2(float(b.x), float(b.y)).distance_to(hp))
	var nl := PackedStringArray()
	for n in nodes.slice(0, 4):
		nl.append("%d at %s (%d left)" % [int(n.id), _pos(n), int(n.get("amount", 0))])
	L.append("Brass nodes near you: " + (", ".join(nl) if not nl.is_empty() else "none visible") + ".")
	var av: Dictionary = obs.get("available", {})
	var tl := PackedStringArray()
	var tr: Variant = av.get("train", {})
	if typeof(tr) == TYPE_DICTIONARY:
		for k in tr:
			tl.append("building %s: %s" % [k, ",".join(PackedStringArray(tr[k]))])
	if not tl.is_empty():
		L.append("Can train: " + "; ".join(tl) + ".")
	var bb: Array = av.get("build", [])
	if not bb.is_empty():
		var sp := PackedStringArray()
		var bs: Variant = av.get("build_spots", {})
		if typeof(bs) == TYPE_DICTIONARY:
			for k in bs:
				for s in bs[k]:
					sp.append("(%d,%d)" % [int(s[0]), int(s[1])])
		L.append("Can build: %s; valid 3x3 spots (top-left x,y): %s." % [", ".join(PackedStringArray(bb)), " ".join(sp) if not sp.is_empty() else "none right now"])
	var evs: Array = obs.get("events", [])
	if not evs.is_empty():
		L.append("Recent events: " + "; ".join(PackedStringArray(evs.slice(maxi(0, evs.size() - 5)))) + ".")
	return "\n".join(L)


static func user_message_lite(obs: Dictionary, ctx: Dictionary, notes: Array, advice: Dictionary, text_protocol: bool, plan: bool = false, all_worker_ids: bool = false, show_cost: bool = true) -> String:
	var lines := PackedStringArray()
	var tick: int = int(obs.get("tick", ctx.get("tick", 0)))
	lines.append("Tick %d (%s)." % [tick, String(obs.get("clock", _clock(tick)))])
	var ld: Dictionary = obs.get("last_decision", {})
	var lc: Dictionary = ctx.get("last_cost", {})
	var c_ms: int = int(ld.get("cost_ms", lc.get("ms", 0)))
	var c_ticks: int = int(ld.get("cost_ticks", lc.get("ticks", 0)))
	if show_cost and (c_ms > 0 or c_ticks > 0):
		lines.append("Your last decision took %d ms = %d ticks of game time." % [c_ms, c_ticks])
	var lr := results_text(ctx.get("last_results", []))
	if lr != "":
		lines.append(lr)
	if not notes.is_empty():
		lines.append("Your recent notes: " + " | ".join(PackedStringArray(notes)))
	lines.append("STATE")
	lines.append(state_text(obs, all_worker_ids))
	var pick: bool = bool(advice.get("pick", false))
	if not advice.is_empty() and not advice.get("calls", []).is_empty():
		lines.append("ADVISOR (valid now; reasons: %s):" % "; ".join(PackedStringArray(advice.get("why", []))))
		var i := 1
		for c in advice.calls:
			lines.append(("[%d] " % i if pick else "") + _call_text(c, text_protocol))
			i += 1
	if pick:
		lines.append("Your move: %s, then USE with the numbers of the suggestions to issue (e.g. USE 1,2), and/or your own tool calls." % ("PLAN: <1-2 sentences of strategy>" if plan else "one short sentence"))
	else:
		lines.append("Your move: %s, then tool calls." % ("PLAN: <1-2 sentences of strategy>" if plan else "one short sentence"))
	return "\n".join(lines)


static func _clock(tick: int) -> String:
	var s := tick / 20
	return "%02d:%02d" % [s / 60, s % 60]


## One-line summary of a decision for the rolling notes when the model gave no note.
static func summarize(thinking: String, commands: Array) -> String:
	var t := thinking.strip_edges().replace("\n", " ")
	var re := RegEx.create_from_string("\\s+")
	t = re.sub(t, " ", true)
	if t.length() > 140:
		t = "…" + t.substr(t.length() - 139)
	var tools := PackedStringArray()
	for c in commands:
		if typeof(c) == TYPE_DICTIONARY and c.has("tool"):
			tools.append(String(c.tool))
	var s := ("did: " + ",".join(tools)) if not tools.is_empty() else "did: nothing"
	return (s + (" | " + t if t != "" else "")).substr(0, _Tools.NOTE_MAX_CHARS)


## Rolling note memory (per controller).
class Notes:
	var items: Array = []

	func push(tick: int, text: String) -> void:
		items.append("t%d: %s" % [tick, text.substr(0, 200)])
		while items.size() > NOTES_KEPT:
			items.pop_front()

	func get_all() -> Array:
		return items.duplicate()


## The model's PLAN line ("PLAN: ..."), or "" when it wrote none.
static func extract_plan(text: String) -> String:
	var re := RegEx.create_from_string("(?im)^[ \\t>*#\\-]*\\**plan\\**\\s*:\\s*\\**\\s*(.+)$")
	var m := re.search(text)
	if m == null:
		return ""
	var t := m.get_string(1).strip_edges()
	var cut := t.find("<tool_call>")
	if cut >= 0:
		t = t.substr(0, cut).strip_edges()
	return t.substr(0, 300)


## Text to stream into the thinking panel from a partial reply: the prose before the first
## tool-call block or JSON object.
static func stream_prose(text: String) -> String:
	var t := text
	for marker in ["<tool_call>", "<function_call>", "{\"name\""]:
		var i := t.find(marker)
		if i >= 0:
			t = t.substr(0, i)
	return t.strip_edges()

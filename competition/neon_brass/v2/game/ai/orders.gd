class_name AiOrders
extends RefCounted
## Player orders (docs/orders.md, issue #51): the user's own strategy and live orders for an LLM seat.
##
## An LLM seat gets four things: the rules (the system prompt, identical for every model, never touched here), the
## model, the player's orders (this file) and the state. Orders go in one ORDERS block at the top of the user
## message, and only when the seat's mode allows them:
##   benchmark (default)  no block, ever: today's prompts byte for byte (Halo, evals, the headline rating)
##   strategy             the pre-match strategy, fixed for the whole match
##   coached              the strategy plus one live order from the player, shown with its age
##
## Controller config keys (LlmController reads them; MatchRunner reads "orders"):
##   "mode": "benchmark" | "strategy" | "coached"
##   "strategy": "free text"  or  {"fields": {"opening": "boom", ...}, "notes": "free text"}  (compiled by compile())
##   "orders": [{"tick": 1200, "text": "..."}, ...]   coached only: orders given at those ticks (headless tests,
##            adherence runs); the UI sends live orders through MatchRunner.submit_order().

const MODES := ["benchmark", "strategy", "coached"]
const DEFAULT_MODE := "benchmark"

## Caps keep both seats on an equal footing (about 150 tokens of strategy, 50 of order) and keep the prompt fast:
## in fast mode thinking time is game time.
const STRATEGY_MAX_CHARS := 600
const NOTES_MAX_CHARS := 300
const ORDER_MAX_CHARS := 200

const HEADER := "ORDERS FROM YOUR PLAYER (follow them when the rules allow; if one cannot be done or looks risky, say why in PLAN)"

## The strategy form. Each field: label, then options [value, menu text, prompt sentence, rulesets, factions].
## Empty rulesets / factions = all. The "" option (model decides) adds nothing to the prompt.
const FIELD_ORDER := ["opening", "army", "doctrine", "masts", "attack"]
const FIELDS := {
	"opening": {"label": "Opening", "options": [
		["", "Model decides", "", [], []],
		["rush", "Rush", "Open aggressively: build an army early and attack before they are set up.", [], []],
		["timing", "Timing attack", "Build up to one strong, well-timed attack.", [], []],
		["boom", "Fast expand", "Expand early: take a second base before building a big army.", ["v2"], []],
		["turtle", "Turtle and tech", "Defend first with turrets and research, then attack late.", ["v2"], []],
		["eco", "Economy first", "Build workers and economy first, then a big army.", ["v1"], []],
	]},
	"army": {"label": "Army", "options": [
		["", "Model decides", "", [], []],
		["infantry", "Mostly infantry", "Make your army mostly infantry.", [], []],
		["antiarmor", "Antiarmor", "Lean on antiarmor units.", ["v2"], []],
		["tank", "Tank heavy", "Make your army tank heavy.", [], []],
		["siege", "Siege", "Bring siege to break defences.", ["v2"], []],
		["drone", "Drones", "Build drones (they need the Drone Wing doctrine).", ["v2"], ["suits"]],
		["counter", "Counter what I scout", "Scout, then change your army mix to beat the units they make.", [], []],
	]},
	"doctrine": {"label": "Doctrine", "options": [
		["", "Model decides", "", ["v2"], []],
		["swarm", "Swarm", "Research the Swarm doctrine.", ["v2"], ["hackers"]],
		["overclock", "Overclock", "Research the Overclock doctrine.", ["v2"], ["hackers"]],
		["fortress", "Fortress", "Research the Fortress doctrine.", ["v2"], ["suits"]],
		["drone_wing", "Drone Wing", "Research the Drone Wing doctrine.", ["v2"], ["suits"]],
		["none", "No doctrine", "Do not research a doctrine.", ["v2"], []],
	]},
	"masts": {"label": "Masts", "options": [
		["", "Model decides", "", ["v2"], []],
		["ignore", "Ignore", "Ignore the masts.", ["v2"], []],
		["contest", "Contest", "Contest the masts for their income and vision.", ["v2"], []],
		["win", "Play for mast victory", "Play for mast victory: take most of the masts and hold them.", ["v2"], []],
	]},
	"attack": {"label": "Attack", "options": [
		["", "Model decides", "", [], []],
		["early", "Early pressure", "Pressure early and keep attacking.", [], []],
		["big_army", "With a big army", "Attack their hq only with a big army (about 20 or more units).", [], []],
		["defend", "Defend and counter", "Defend and counterattack; push their hq only when clearly ahead.", [], []],
	]},
}

## Presets fill the form. Their names follow the v2 league archetypes (harness/variant_league.py), so league games
## can later supply training rows for each one (docs/orders.md, Training).
const PRESETS := [
	["Custom", {}, "", []],
	["Rush", {"opening": "rush", "army": "infantry", "attack": "early"}, "", []],
	["Timing attack", {"opening": "timing", "army": "counter", "attack": "big_army"}, "", []],
	["Fast expand", {"opening": "boom", "army": "counter", "attack": "big_army"}, "", ["v2"]],
	["Turtle and tech", {"opening": "turtle", "army": "siege", "attack": "defend"}, "", ["v2"]],
	["Mast control", {"opening": "boom", "masts": "win", "attack": "defend"}, "", ["v2"]],
	["Economy first", {"opening": "eco", "army": "tank", "attack": "big_army"}, "", ["v1"]],
]


## One-click live orders on the coached seat's card: [button, order text, rulesets].
const QUICK_ORDERS := [
	["Defend", "Defend your base with everything you have; stop attacking for now.", []],
	["Attack", "Attack now with your whole army.", []],
	["Expand", "Take your next expansion now and protect it.", ["v2"]],
	["Economy", "Build more workers and grow your economy now.", ["v1"]],
	["Masts", "Take the nearest masts and hold them.", ["v2"]],
	["Tech", "Build a lab and start research now.", ["v2"]],
	["Scout", "Scout the enemy base now and adapt to what you see.", []],
]


static func quick_orders(ruleset: String) -> Array:
	return QUICK_ORDERS.filter(func(q): return _allowed(q[2], ruleset))


static func mode_of(cfg: Dictionary) -> String:
	var m := String(cfg.get("mode", DEFAULT_MODE)).strip_edges().to_lower()
	return m if m in MODES else DEFAULT_MODE


## Options of one field valid for this faction and ruleset (faction "" = either side).
static func options(field: String, faction: String, ruleset: String) -> Array:
	var out: Array = []
	for o in FIELDS.get(field, {}).get("options", []):
		if _allowed(o[3], ruleset) and (faction == "" or _allowed(o[4], faction)):
			out.append(o)
	return out


## Fields that exist in this ruleset (doctrine and masts are v2 only).
static func fields_for(ruleset: String) -> Array:
	var out: Array = []
	for f in FIELD_ORDER:
		if not options(f, "", ruleset).is_empty():
			out.append(f)
	return out


static func presets_for(ruleset: String) -> Array:
	return PRESETS.filter(func(p): return _allowed(p[3], ruleset))


## The strategy sentences for a form: fields in FIELD_ORDER, then the notes. Options that do not exist for this
## faction or ruleset are skipped (warnings() names them). Capped at STRATEGY_MAX_CHARS.
static func compile(fields: Dictionary, notes: String, faction: String, ruleset: String) -> String:
	var parts := PackedStringArray()
	for f in FIELD_ORDER:
		var o: Variant = _option(f, String(fields.get(f, "")), faction, ruleset)
		if o != null and String(o[2]) != "":
			parts.append(String(o[2]))
	var n := clean(notes, NOTES_MAX_CHARS)
	if n != "":
		parts.append(n)
	return clean(" ".join(parts), STRATEGY_MAX_CHARS)


## What the form sets that this faction or ruleset cannot use.
static func warnings(fields: Dictionary, faction: String, ruleset: String) -> Array:
	var out: Array = []
	for f in fields:
		var v := String(fields[f])
		if v == "":
			continue
		if not FIELDS.has(f):
			out.append("unknown field '%s'" % f)
		elif _option(f, v, faction, ruleset) == null:
			out.append("%s '%s' is not available to %s in %s" % [FIELDS[f].label, v, faction if faction != "" else "this side", ruleset])
	return out


## Config "strategy" (String or {fields, notes}) -> the strategy text for this seat.
static func strategy_text(strategy: Variant, faction: String, ruleset: String) -> String:
	if typeof(strategy) == TYPE_STRING:
		return clean(strategy, STRATEGY_MAX_CHARS)
	if typeof(strategy) == TYPE_DICTIONARY:
		var fields: Variant = strategy.get("fields", {})
		return compile(fields if typeof(fields) == TYPE_DICTIONARY else {}, String(strategy.get("notes", "")), faction, ruleset)
	return ""


## The ORDERS block, or "" when there is nothing to say. `order_tick` < 0 = no live order.
static func block(strategy: String, order: String, order_tick: int, now_tick: int) -> String:
	var s := clean(strategy, STRATEGY_MAX_CHARS)
	var o := clean(order, ORDER_MAX_CHARS)
	if s == "" and o == "":
		return ""
	var lines := PackedStringArray([HEADER])
	if s != "":
		lines.append("- Strategy: " + s)
	if o != "":
		var age := maxi(0, now_tick - order_tick) / 20 if order_tick >= 0 else 0
		lines.append("- Latest order (given at tick %d, %s ago): %s" % [maxi(order_tick, 0), _age(age), o])
	return "\n".join(lines)


## One line of user text: whitespace collapsed, capped at `max_chars` (cut at a word boundary with an ellipsis).
static func clean(text: Variant, max_chars: int) -> String:
	var t := str(text) if text != null else ""
	t = RegEx.create_from_string("\\s+").sub(t, " ", true).strip_edges()
	if t.length() <= max_chars:
		return t
	var cut := t.substr(0, max_chars - 1)
	var sp := cut.rfind(" ")
	if sp > max_chars / 2:
		cut = cut.substr(0, sp)
	return cut + "…"


## Scheduled orders from config "orders": [{tick, text}] sorted by tick (bad entries dropped).
static func schedule(cfg: Dictionary) -> Array:
	var out: Array = []
	var raw: Variant = cfg.get("orders", [])
	if typeof(raw) != TYPE_ARRAY:
		return out
	for e in raw:
		if typeof(e) == TYPE_DICTIONARY and e.has("tick"):
			out.append({"tick": maxi(0, int(e.tick)), "text": clean(e.get("text", ""), ORDER_MAX_CHARS)})
	out.sort_custom(func(a, b): return int(a.tick) < int(b.tick))
	return out


## Rough token count for UI previews (the repo's budgets use chars / 4).
static func approx_tokens(text: String) -> int:
	return int(ceil(text.length() / 4.0))


static func _option(field: String, value: String, faction: String, ruleset: String) -> Variant:
	for o in options(field, faction, ruleset):
		if String(o[0]) == value:
			return o
	return null


static func _allowed(list: Array, v: String) -> bool:
	return list.is_empty() or v in list


static func _age(secs: int) -> String:
	if secs < 60:
		return "%d s" % secs
	return "%d min %d s" % [secs / 60, secs % 60]

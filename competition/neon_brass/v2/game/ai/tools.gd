class_name AiTools
extends RefCounted
## Spec §5: the single action space shared by humans and AIs.
##
## TOOL_TABLE is the only place tools are defined. From it we derive:
##   * openai_tools()          -> OpenAI-style `tools` list (JSON schema) for LLMs
##   * tool_list_text()        -> compact text description for models without native tools
##   * validate(cmd)           -> shape check + normalisation ({"ok", "cmd", "error"})
##   * from_tool_call(name,a)  -> converts an LLM tool call into a §5 command
##
## Validation here is *structural* only (types, ranges, enums, required args).
## Game-state checks (ownership, visibility, cost...) belong to Sim.submit.
## Error codes are the stable §5 codes: bad_tool, bad_args.

const MAX_COMMANDS := 12
const MAP_MAX := 63.0
const NOTE_MAX_CHARS := 200

## Arg types:
##   ids  : array of entity ids (int); a single id is accepted and wrapped
##   id   : one entity id (int)
##   num  : float (tile coordinates)
##   tile : int tile coordinate
##   int  : integer (with min/max clamp)
##   enum : string from "values"
##   str  : free string (with "max_len")
const TOOL_TABLE: Array = [
	{"name": "move", "sim": true,
		"desc": "Move units to tile coordinates (they ignore enemies on the way).",
		"args": [
			{"name": "units", "type": "ids", "required": true, "desc": "Ids of your units."},
			{"name": "x", "type": "num", "required": true, "desc": "Target tile x (0-63)."},
			{"name": "y", "type": "num", "required": true, "desc": "Target tile y (0-63)."},
		]},
	{"name": "attack", "sim": true,
		"desc": "Units chase and attack one visible enemy unit or building.",
		"args": [
			{"name": "units", "type": "ids", "required": true, "desc": "Ids of your units."},
			{"name": "target", "type": "id", "required": true, "desc": "Id of a visible enemy."},
		]},
	{"name": "attack_move", "sim": true,
		"desc": "Move to a point, engaging any enemy seen on the way. Best way to send an army.",
		"args": [
			{"name": "units", "type": "ids", "required": true, "desc": "Ids of your units."},
			{"name": "x", "type": "num", "required": true, "desc": "Target tile x (0-63)."},
			{"name": "y", "type": "num", "required": true, "desc": "Target tile y (0-63)."},
		]},
	{"name": "stop", "sim": true,
		"desc": "Stop units (cancel their orders).",
		"args": [
			{"name": "units", "type": "ids", "required": true, "desc": "Ids of your units."},
		]},
	{"name": "gather", "sim": true,
		"desc": "Workers gather brass from a node and auto-return it to the nearest HQ, looping.",
		"args": [
			{"name": "units", "type": "ids", "required": true, "desc": "Ids of your workers."},
			{"name": "node", "type": "id", "required": true, "desc": "Id of a brass_node."},
		]},
	{"name": "build", "sim": true,
		"desc": "A worker builds a structure with its top-left corner at tile (x,y). Cost is paid on placement. factory requires a finished barracks.",
		"args": [
			{"name": "unit", "type": "id", "required": true, "desc": "Id of one of your workers."},
			{"name": "building", "type": "enum", "values": ["barracks", "factory"], "required": true, "desc": "Structure type."},
			{"name": "x", "type": "tile", "required": true, "desc": "Top-left tile x."},
			{"name": "y", "type": "tile", "required": true, "desc": "Top-left tile y."},
		]},
	{"name": "train", "sim": true,
		"desc": "Queue units at a building (hq: worker, barracks: infantry, factory: tank). Queue holds 5.",
		"args": [
			{"name": "building", "type": "id", "required": true, "desc": "Id of your building."},
			{"name": "unit", "type": "enum", "values": ["worker", "infantry", "tank"], "required": true, "desc": "Unit type."},
			{"name": "count", "type": "int", "min": 1, "max": 5, "default": 1, "required": false, "desc": "How many (1-5)."},
		]},
	{"name": "cancel", "sim": true,
		"desc": "Cancel a production queue slot and get a refund.",
		"args": [
			{"name": "building", "type": "id", "required": true, "desc": "Id of your building."},
			{"name": "index", "type": "int", "min": 0, "max": 4, "required": true, "desc": "Queue slot (0 = current)."},
		]},
	{"name": "set_rally", "sim": true,
		"desc": "Set where new units from a building go. If node is a brass_node, new workers gather it.",
		"args": [
			{"name": "building", "type": "id", "required": true, "desc": "Id of your building."},
			{"name": "x", "type": "num", "required": true, "desc": "Rally tile x."},
			{"name": "y", "type": "num", "required": true, "desc": "Rally tile y."},
			{"name": "node", "type": "id", "required": false, "desc": "Optional brass_node id."},
		]},
	{"name": "use_ability", "sim": true,
		"desc": "Use a unit ability. Hackers infantry: 'hijack' converts an enemy worker in range (long cooldown).",
		"args": [
			{"name": "unit", "type": "id", "required": true, "desc": "Id of your unit."},
			{"name": "ability", "type": "str", "max_len": 32, "required": true, "desc": "Ability name, e.g. hijack."},
			{"name": "target", "type": "id", "required": false, "desc": "Target entity id."},
			{"name": "x", "type": "num", "required": false, "desc": "Target tile x."},
			{"name": "y", "type": "num", "required": false, "desc": "Target tile y."},
		]},
	{"name": "group", "sim": true,
		"desc": "Control groups: op=set stores units in slot 0-9, op=recall returns them.",
		"args": [
			{"name": "op", "type": "enum", "values": ["set", "recall"], "required": true, "desc": "set or recall."},
			{"name": "slot", "type": "int", "min": 0, "max": 9, "required": true, "desc": "Slot 0-9."},
			{"name": "units", "type": "ids", "required": false, "desc": "Units (for set)."},
		]},
	{"name": "wait", "sim": false,
		"desc": "Do nothing new; call me again in N ticks (20 ticks = 1 s).",
		"args": [
			{"name": "ticks", "type": "int", "min": 1, "max": 200, "required": true, "desc": "Ticks to wait (1-200)."},
		]},
	{"name": "note", "sim": false, "llm_only": true,
		"desc": "Write a short note (<=200 chars) to your future self; the last 3 notes are shown to you next time.",
		"args": [
			{"name": "text", "type": "str", "max_len": NOTE_MAX_CHARS, "required": true, "desc": "Plan / memory."},
		]},
]

## Common argument aliases produced by LLMs.
const ARG_ALIASES := {
	"unit_ids": "units", "unit_id": "units", "ids": "units", "selection": "units",
	"target_id": "target", "enemy": "target", "enemy_id": "target",
	"node_id": "node", "resource": "node", "resource_id": "node",
	"building_id": "building", "structure": "building", "worker": "unit", "worker_id": "unit",
	"amount": "count", "quantity": "count", "number": "count",
	"n": "ticks", "duration": "ticks", "message": "text", "note": "text", "slot_index": "index",
}

## Per-tool aliases where the meaning depends on the tool.
const TOOL_ARG_ALIASES := {
	"train": {"type": "unit", "unit_type": "unit", "building": "building", "from": "building", "producer": "building"},
	"build": {"type": "building", "building_type": "building", "structure": "building", "worker": "unit", "builder": "unit"},
	"use_ability": {"name": "ability", "ability_name": "ability"},
}

const TOOL_ALIASES := {
	"attackmove": "attack_move", "amove": "attack_move", "attack-move": "attack_move",
	"harvest": "gather", "mine": "gather", "construct": "build", "produce": "train",
	"rally": "set_rally", "ability": "use_ability", "idle": "wait", "pass": "wait",
}

## Ruleset v2 (docs/spec-v2.md §8): the v1 table with these changes, applied by table(): wider enums for build/train,
## `research`, the use_ability variants (jam, sweep; unit may be the hq), research cancel, and map-size-neutral
## coordinate text (v2 maps are 64 to 80 tiles). Every other tool is as v1. v1 never sees any of this.
const V2_ENUMS := {
	"build.building": ["barracks", "factory", "depot", "turret", "lab", "sensor"],
	"train.unit": ["worker", "infantry", "antiarmor", "tank", "siege", "drone"],
	"use_ability.ability": ["hijack", "jam", "sweep"],
}
const V2_TECHS := ["weapons", "armor", "logistics", "mobility", "swarm", "overclock", "fortress", "drone_wing"]
const V2_DESC := {
	"gather": "Workers gather brass from a node and auto-return it to the nearest hq or depot, looping.",
	"build": "A worker builds a structure with its top-left corner at tile (x,y). Cost is paid on placement. factory, turret and lab require a finished barracks; a turret must be within 8 tiles of your hq or a depot; sensor is Hackers only. The same type at the x,y of your unfinished building makes the worker resume it, free (one builder per site).",
	"train": "Queue units at a building (hq: worker; barracks: infantry, antiarmor; factory: tank, siege; Suits lab: drone after drone_wing). Queue holds 5.",
	"cancel": "Cancel a production queue slot and get a refund; index 0 on a researching lab cancels the research (full refund).",
	"use_ability": "Use an ability: hijack (Hackers infantry, target an enemy worker), jam (Hackers tank after overclock, target an enemy building that shoots), sweep (Suits hq, x and y anywhere on the map).",
	"use_ability.unit": "Id of your unit, or your hq for sweep.",
	"use_ability.ability": "hijack, jam or sweep.",
	"use_ability.target": "Target entity id (hijack, jam).",
	"use_ability.x": "Target tile x (sweep).",
	"use_ability.y": "Target tile y (sweep).",
}
const V2_RESEARCH := {"name": "research", "sim": true,
	"desc": "Start a research at your finished, idle lab. Upgrades: weapons, armor, logistics, mobility. Doctrines, one per game: swarm, overclock (Hackers); fortress, drone_wing (Suits).",
	"args": [
		{"name": "building", "type": "id", "required": true, "desc": "Id of your lab."},
		{"name": "tech", "type": "enum", "values": V2_TECHS, "required": true, "desc": "Tech id."},
	]}
## Extra spellings small models use, v2 only (v1 keeps its exact alias tables).
const TOOL_ALIASES_V2 := {"upgrade": "research", "research_tech": "research", "start_research": "research", "tech": "research"}
const TOOL_ARG_ALIASES_V2 := {
	"research": {"upgrade": "tech", "doctrine": "tech", "type": "tech", "tech_id": "tech", "research": "tech", "lab": "building", "lab_id": "building"},
	"use_ability": {"name": "ability", "ability_name": "ability", "caster": "unit", "hq": "unit", "target_id": "target"},
}
const ENUM_ALIASES_V2 := {"armour": "armor", "anti_armor": "antiarmor", "anti_armour": "antiarmor", "antiarmour": "antiarmor",
	"dronewing": "drone_wing", "artillery": "siege", "mortar": "siege", "emp": "jam", "scan": "sweep",
	"supply": "depot", "supply_depot": "depot", "expansion": "depot"}

static var _by_name: Dictionary = {}
static var _v2_table: Array = []
static var _by_name_v2: Dictionary = {}


## The tool table of a ruleset ("v1": TOOL_TABLE itself).
static func table(ruleset: String = "v1") -> Array:
	if ruleset != "v2":
		return TOOL_TABLE
	if _v2_table.is_empty():
		for t0 in TOOL_TABLE:
			var t: Dictionary = t0.duplicate(true)
			t["desc"] = V2_DESC.get(t.name, t.desc)
			for a in t.args:
				var key := "%s.%s" % [t.name, a.name]
				if V2_ENUMS.has(key):
					a["type"] = "enum"
					a["values"] = V2_ENUMS[key]
					a.erase("max_len")
				if a.name in ["x", "y"]:
					a["desc"] = String(a.desc).replace(" (0-63)", "")
				a["desc"] = V2_DESC.get(key, a.desc)
			_v2_table.append(t)
			if t.name == "train":
				_v2_table.append(V2_RESEARCH.duplicate(true))
	return _v2_table


static func spec_for(tool_name: String, ruleset: String = "v1") -> Dictionary:
	if ruleset == "v2":
		if _by_name_v2.is_empty():
			for t in table("v2"):
				_by_name_v2[t.name] = t
		return _by_name_v2.get(tool_name, {})
	if _by_name.is_empty():
		for t in TOOL_TABLE:
			_by_name[t.name] = t
	return _by_name.get(tool_name, {})


static func tool_names(include_llm_only: bool = true, ruleset: String = "v1") -> PackedStringArray:
	var out := PackedStringArray()
	for t in table(ruleset):
		if include_llm_only or not t.get("llm_only", false):
			out.append(t.name)
	return out


static func is_sim_tool(tool_name: String, ruleset: String = "v1") -> bool:
	return bool(spec_for(tool_name, ruleset).get("sim", false))


## res://ai/tools.json (v1) or res://ai/tools_v2.json.
static func tools_path(ruleset: String = "v1") -> String:
	return "res://ai/tools_v2.json" if ruleset == "v2" else "res://ai/tools.json"


# --------------------------------------------------------------------------
# Schema generation
# --------------------------------------------------------------------------

static func _arg_schema(a: Dictionary) -> Dictionary:
	var s := {}
	match a.type:
		"ids":
			s = {"type": "array", "items": {"type": "integer"}}
		"id", "tile":
			s = {"type": "integer"}
		"num":
			s = {"type": "number"}
		"int":
			s = {"type": "integer"}
			if a.has("min"): s["minimum"] = a.min
			if a.has("max"): s["maximum"] = a.max
		"enum":
			s = {"type": "string", "enum": a.values}
		"str":
			s = {"type": "string"}
			if a.has("max_len"): s["maxLength"] = a.max_len
	s["description"] = a.desc
	return s


## OpenAI-style function tools. `include` limits to a subset of names (empty = all).
static func openai_tools(include: PackedStringArray = PackedStringArray(), ruleset: String = "v1") -> Array:
	var out: Array = []
	for t in table(ruleset):
		if not include.is_empty() and not include.has(t.name):
			continue
		var props := {}
		var req: Array = []
		for a in t.args:
			props[a.name] = _arg_schema(a)
			if a.required:
				req.append(a.name)
		out.append({"type": "function", "function": {
			"name": t.name, "description": t.desc,
			"parameters": {"type": "object", "properties": props, "required": req}}})
	return out


## Canonical JSON text of openai_tools() (written to res://ai/tools.json, v2: tools_v2.json, for the harness).
static func tools_json(ruleset: String = "v1") -> String:
	return JSON.stringify(openai_tools(PackedStringArray(), ruleset), "  ", false) + "\n"


## Anthropic Messages API tool format.
static func anthropic_tools(ruleset: String = "v1") -> Array:
	var out: Array = []
	for f in openai_tools(PackedStringArray(), ruleset):
		out.append({"name": f.function.name, "description": f.function.description,
			"input_schema": f.function.parameters})
	return out


## One line per tool, for prompts of models without native tool calling.
static func tool_list_text(ruleset: String = "v1") -> String:
	var lines := PackedStringArray()
	for t in table(ruleset):
		var parts := PackedStringArray()
		for a in t.args:
			var ty: String = a.type
			if ty == "enum":
				ty = "|".join(PackedStringArray(a.values))
			elif ty == "ids":
				ty = "[id]"
			parts.append("%s%s:%s" % [a.name, "" if a.required else "?", ty])
		lines.append("- %s(%s): %s" % [t.name, ", ".join(parts), t.desc])
	return "\n".join(lines)


# --------------------------------------------------------------------------
# Validation / normalisation
# --------------------------------------------------------------------------

static func _err(code: String, detail: String, cmd: Variant = null) -> Dictionary:
	return {"ok": false, "error": code, "detail": detail, "cmd": cmd}


static func _to_int(v: Variant) -> Variant:
	match typeof(v):
		TYPE_INT:
			return v
		TYPE_FLOAT:
			if is_nan(v) or is_inf(v):
				return null
			if absf(v - roundf(v)) > 0.001:
				return null
			return int(roundf(v))
		TYPE_STRING:
			var s: String = v.strip_edges().trim_prefix("#")
			if s.is_valid_int():
				return s.to_int()
			if s.is_valid_float() and absf(s.to_float() - roundf(s.to_float())) < 0.001:
				return int(roundf(s.to_float()))
	return null


static func _to_num(v: Variant) -> Variant:
	match typeof(v):
		TYPE_INT, TYPE_FLOAT:
			var f := float(v)
			if is_nan(f) or is_inf(f):
				return null
			return f
		TYPE_STRING:
			if v.strip_edges().is_valid_float():
				return v.strip_edges().to_float()
	return null


static func _to_ids(v: Variant) -> Variant:
	if typeof(v) == TYPE_STRING:
		var s: String = v.strip_edges()
		if s.begins_with("["):
			var parsed: Variant = _parse_json(s)
			if typeof(parsed) == TYPE_ARRAY:
				v = parsed
		elif s.contains(","):
			v = Array(s.split(",", false))
	if typeof(v) in [TYPE_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY]:
		var out: Array = []
		for e in v:
			var i: Variant = _to_int(e)
			if i == null or int(i) < 0:
				return null
			if not out.has(i):
				out.append(i)
		return out
	var one: Variant = _to_int(v)
	if one == null or int(one) < 0:
		return null
	return [one]


static func _parse_json(s: String) -> Variant:
	var j := JSON.new()
	return j.data if j.parse(s) == OK else null


static func _canon_tool(name: Variant, ruleset: String = "v1") -> String:
	if typeof(name) != TYPE_STRING:
		return ""
	var n: String = name.strip_edges().to_lower().replace(" ", "_")
	n = TOOL_ALIASES.get(n, n)
	if ruleset == "v2":
		n = TOOL_ALIASES_V2.get(n, n)
	return n


## v2 enum value: case, spaces and hyphens normalised, common aliases and plurals accepted. null if not a value.
static func _enum_v2(s: String, values: Array) -> Variant:
	var k := s.strip_edges().to_lower().replace(" ", "_").replace("-", "_")
	if values.has(k):
		return k
	var al: String = ENUM_ALIASES_V2.get(k, "")
	if al != "" and values.has(al):
		return al
	if k.ends_with("s") and values.has(k.trim_suffix("s")):
		return k.trim_suffix("s")
	return null


## Validate + normalise a §5 command. Accepts:
##   {"tool": "move", "units": [1], "x": 3, "y": 4}
##   {"name": "move", "arguments": {...}}            (OpenAI / Ollama style)
##   {"function": {"name": ..., "arguments": "json"}} (raw OpenAI tool_call)
##   {"name": "move", "units": [1], "x": 3, "y": 4}  (flat: no arguments wrapper)
## Returns {"ok": true, "cmd": {normalised}} or {"ok": false, "error": code, "detail": String}.
## `ruleset` "v2" validates against the v2 table (spec-v2 §8); v1 behaviour is unchanged.
static func validate(raw: Variant, map_w: int = 64, map_h: int = 64, ruleset: String = "v1") -> Dictionary:
	if typeof(raw) != TYPE_DICTIONARY:
		return _err("bad_args", "command is not an object")
	var d: Dictionary = raw
	if d.has("function") and typeof(d.function) == TYPE_DICTIONARY:
		d = d.function
	# Name under a non-standard key (small models): tool_call/function/action/command.
	if not d.has("tool") and not d.has("name"):
		for k in ["tool_call", "function", "action", "command", "tool_name"]:
			if typeof(d.get(k)) == TYPE_STRING:
				d = d.duplicate()
				d["name"] = d[k]
				d.erase(k)
				break
	var tool_name := ""
	var args: Dictionary = {}
	if d.has("tool"):
		tool_name = _canon_tool(d.tool, ruleset)
		for k in d:
			if k != "tool":
				args[k] = d[k]
	elif d.has("name"):
		tool_name = _canon_tool(d.name, ruleset)
		var a: Variant = d.get("arguments", d.get("args", d.get("parameters", d.get("input", null))))
		if a == null:
			# Flat form {"name": "train", "building": 1, ...} (models sometimes drop the wrapper).
			a = {}
			for k in d:
				if k != "name":
					a[k] = d[k]
		if typeof(a) == TYPE_STRING:
			a = _parse_json(a) if a.strip_edges() != "" else {}
		if typeof(a) != TYPE_DICTIONARY:
			return _err("bad_args", "arguments not an object", {"tool": tool_name})
		args = a
	else:
		return _err("bad_tool", "missing tool name")
	var spec := spec_for(tool_name, ruleset)
	if spec.is_empty():
		return _err("bad_tool", "unknown tool '%s'" % str(tool_name), {"tool": tool_name})

	# Resolve aliases (only when the canonical key is absent and the alias is
	# not itself a real arg of this tool).
	var known := {}
	for a in spec.args:
		known[a.name] = a
	var resolved := {}
	for k in args:
		var key := String(k).strip_edges().to_lower()
		var per_tool: Dictionary = TOOL_ARG_ALIASES.get(tool_name, {})
		if ruleset == "v2" and TOOL_ARG_ALIASES_V2.has(tool_name):
			per_tool = per_tool.merged(TOOL_ARG_ALIASES_V2[tool_name], true)
		if not known.has(key) and per_tool.has(key):
			key = per_tool[key]
		elif not known.has(key) and ARG_ALIASES.has(key) and known.has(ARG_ALIASES[key]):
			key = ARG_ALIASES[key]
		if known.has(key) and not resolved.has(key):
			resolved[key] = args[k]

	var cmd := {"tool": tool_name}
	var mw := float(max(map_w, 1) - 1)
	var mh := float(max(map_h, 1) - 1)
	for a in spec.args:
		var nm: String = a.name
		if not resolved.has(nm) or resolved[nm] == null:
			if a.required:
				return _err("bad_args", "missing '%s'" % nm, cmd)
			if a.has("default"):
				cmd[nm] = a.default
			continue
		var v: Variant = resolved[nm]
		var nv: Variant = null
		match a.type:
			"ids":
				nv = _to_ids(v)
				if nv != null and (nv as Array).is_empty():
					nv = null
			"id":
				nv = _to_int(v)
				if typeof(v) == TYPE_ARRAY and v.size() == 1:
					nv = _to_int(v[0])
				if nv != null and int(nv) < 0:
					nv = null
			"num":
				nv = _to_num(v)
				if nv != null:
					var lim := mw if nm == "x" else mh
					nv = snappedf(clampf(nv, 0.0, lim), 0.01)
			"tile":
				var f: Variant = _to_num(v)
				if f != null:
					var lim2 := mw if nm == "x" else mh
					nv = int(clampf(floorf(f), 0.0, lim2))
			"int":
				var f2: Variant = _to_num(v)
				if f2 != null:
					nv = int(roundf(f2))
					if a.has("min"): nv = max(nv, a.min)
					if a.has("max"): nv = min(nv, a.max)
			"enum":
				if typeof(v) == TYPE_STRING:
					var s: String = v.strip_edges().to_lower()
					if a.values.has(s):
						nv = s
					elif ruleset == "v2":
						nv = _enum_v2(s, a.values)
			"str":
				if typeof(v) in [TYPE_STRING, TYPE_INT, TYPE_FLOAT]:
					var s2 := str(v).strip_edges()
					if s2 != "":
						nv = s2.substr(0, int(a.get("max_len", 200)))
		if nv == null:
			return _err("bad_args", "bad value for '%s': %s" % [nm, str(v).substr(0, 40)], cmd)
		cmd[nm] = nv
	# Tool-specific cross-arg rules.
	if tool_name == "group" and cmd.op == "set" and not cmd.has("units"):
		return _err("bad_args", "group set needs units", cmd)
	if tool_name == "use_ability" and cmd.has("x") != cmd.has("y"):
		return _err("bad_args", "use_ability needs both x and y", cmd)
	if ruleset == "v2" and tool_name == "use_ability":
		if cmd.ability == "sweep" and not cmd.has("x"):
			return _err("bad_args", "sweep needs x and y (any tile on the map)", cmd)
		if cmd.ability in ["hijack", "jam"] and not cmd.has("target"):
			return _err("bad_args", "%s needs a target (%s)" % [cmd.ability,
				"a visible enemy worker" if cmd.ability == "hijack" else "a visible enemy building that shoots"], cmd)
	return {"ok": true, "cmd": cmd}


## Validate a list of raw commands. Applies MAX_COMMANDS to the whole returned list
## (the runner counts wait/note too): sim commands get MAX_COMMANDS minus one slot
## for the merged `wait` and one for the last `note`, extras are dropped and reported.
## Returns {"commands": [note?, sim cmds..., wait?], "rejected": [{"raw","error","detail"}],
##          "dropped": int, "notes": [String]}
static func validate_batch(raws: Array, map_w: int = 64, map_h: int = 64, max_commands: int = MAX_COMMANDS, ruleset: String = "v1") -> Dictionary:
	var cmds: Array = []
	var rejected: Array = []
	var notes: Array = []
	var dropped := 0
	var wait_ticks := 0
	for r in raws:
		var v := validate(r, map_w, map_h, ruleset)
		if not v.ok:
			rejected.append({"raw": r, "error": v.error, "detail": v.detail})
			continue
		var c: Dictionary = v.cmd
		if c.tool == "note":
			notes.append(c.text)
			continue
		if c.tool == "wait":
			wait_ticks = max(wait_ticks, int(c.ticks))
			continue
		cmds.append(c)
	var has_wait := wait_ticks > 0
	for r in raws:
		if typeof(r) == TYPE_DICTIONARY and _canon_tool(r.get("tool", r.get("name", "")), ruleset) == "wait":
			has_wait = true
	var room := max_commands - (1 if has_wait else 0) - (1 if not notes.is_empty() else 0)
	if cmds.size() > room:
		dropped += cmds.size() - room
		cmds.resize(room)
	if not notes.is_empty():
		cmds.push_front({"tool": "note", "text": notes.back()})
	if wait_ticks > 0:
		cmds.append({"tool": "wait", "ticks": wait_ticks})
	return {"commands": cmds, "rejected": rejected, "dropped": dropped, "notes": notes}

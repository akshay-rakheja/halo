extends RefCounted
## Ruleset v2 tool schema (docs/spec-v2.md §8, game/ai/tools_v2.json) and v2 validation/repair of the new tools.

const Tools = preload("res://ai/tools.gd")
const Repair = preload("res://ai/repair.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")


static func _props(tools: Array, name: String) -> Dictionary:
	for f in tools:
		if f.function.name == name:
			return f.function.parameters
	return {}


func run(t) -> bool:
	var v2: Array = Tools.openai_tools(PackedStringArray(), "v2")
	var v1: Array = Tools.openai_tools()
	t.eq(v2.size(), v1.size() + 1, "v2 = v1 tools + research")
	t.check(FileAccess.get_file_as_string("res://ai/tools_v2.json") == Tools.tools_json("v2"),
		"ai/tools_v2.json matches the table (regenerate: -s res://ai/dev/export_tools.gd)")
	t.check(FileAccess.get_file_as_string("res://ai/tools.json") == Tools.tools_json(), "v1 tools.json unchanged")
	t.eq(_props(v2, "build").properties.building.enum, ["barracks", "factory", "depot", "turret", "lab", "sensor"], "v2 build enum")
	for f in v2:
		if f.function.name == "build":
			t.check(String(f.function.description).ends_with("The same type at the x,y of your unfinished building makes the worker resume it, free (one builder per site)."),
				"v2 build describes site resume: " + String(f.function.description))
	for f in v1:
		if f.function.name == "build":
			t.check(not String(f.function.description).contains("resume"), "v1 build has no resume")
	t.eq(_props(v2, "train").properties.unit.enum, ["worker", "infantry", "antiarmor", "tank", "siege", "drone"], "v2 train enum")
	t.eq(_props(v2, "research").properties.tech.enum, ["weapons", "armor", "logistics", "mobility", "swarm", "overclock", "fortress", "drone_wing"], "research techs")
	t.eq(_props(v2, "research").required, ["building", "tech"], "research required args")
	t.eq(_props(v2, "use_ability").properties.ability.enum, ["hijack", "jam", "sweep"], "v2 ability enum")
	t.eq(_props(v1, "use_ability").properties.ability.type, "string", "v1 ability stays a free string")
	t.check(not JSON.stringify(v2).contains("0-63"), "v2 coordinates are not tied to a 64-tile map")
	t.eq(Tools.anthropic_tools("v2").size(), v2.size(), "v2 anthropic tools")
	t.check(Tools.tool_list_text("v2").contains("- research(building:id, tech:"), "v2 text tool list has research")
	for f in v2:
		t.check(f.type == "function" and f.function.parameters.type == "object", "v2 schema shape " + f.function.name)

	# --- validation ---------------------------------------------------------------------------------------------------
	var v := Tools.validate({"tool": "research", "building": 7, "tech": "weapons"}, 72, 72, "v2")
	t.check(v.ok and v.cmd == {"tool": "research", "building": 7, "tech": "weapons"}, "research ok: %s" % [v])
	t.eq(Tools.validate({"tool": "research", "building": 7, "tech": "weapons"}).error, "bad_tool", "v1 has no research tool")
	v = Tools.validate({"name": "upgrade", "arguments": {"lab": 7, "upgrade": "Drone Wing"}}, 72, 72, "v2")
	t.check(v.ok and v.cmd == {"tool": "research", "building": 7, "tech": "drone_wing"}, "research aliases + 'Drone Wing': %s" % [v])
	v = Tools.validate({"tool": "research", "building": 7, "tech": "armour"}, 72, 72, "v2")
	t.check(v.ok and v.cmd.tech == "armor", "armour -> armor")
	t.eq(Tools.validate({"tool": "research", "building": 7, "tech": "nukes"}, 72, 72, "v2").error, "bad_args", "unknown tech")
	t.eq(Tools.validate({"tool": "research", "tech": "armor"}, 72, 72, "v2").error, "bad_args", "research needs a building")
	v = Tools.validate({"tool": "build", "unit": 4, "building": "Anti-Armor", "x": 1, "y": 1}, 72, 72, "v2")
	t.eq(v.error, "bad_args", "antiarmor is not a building")
	v = Tools.validate({"tool": "train", "building": 9, "unit": "Anti-Armor", "count": 2}, 72, 72, "v2")
	t.check(v.ok and v.cmd.unit == "antiarmor", "train anti-armor alias: %s" % [v])
	v = Tools.validate({"tool": "train", "building": 9, "unit": "tanks"}, 72, 72, "v2")
	t.check(v.ok and v.cmd.unit == "tank", "plural unit name")
	t.eq(Tools.validate({"tool": "build", "unit": 4, "building": "depot", "x": 1, "y": 1}).error, "bad_args", "v1 cannot build a depot")
	v = Tools.validate({"tool": "build", "unit": 4, "building": "turret", "x": 75.6, "y": 79}, 80, 80, "v2")
	t.check(v.ok and v.cmd.x == 75 and v.cmd.y == 79, "80x80 map: tile coords up to 79: %s" % [v])
	v = Tools.validate({"tool": "move", "units": [1], "x": 100, "y": 70.5}, 72, 72, "v2")
	t.check(v.ok and v.cmd.x == 71.0 and v.cmd.y == 70.5, "72x72 map clamp: %s" % [v])
	v = Tools.validate({"tool": "use_ability", "unit": 1, "ability": "sweep", "x": 40, "y": 30}, 72, 72, "v2")
	t.check(v.ok and v.cmd == {"tool": "use_ability", "unit": 1, "ability": "sweep", "x": 40.0, "y": 30.0}, "sweep ok: %s" % [v])
	t.eq(Tools.validate({"tool": "use_ability", "unit": 1, "ability": "sweep"}, 72, 72, "v2").error, "bad_args", "sweep needs x,y")
	t.eq(Tools.validate({"tool": "use_ability", "unit": 1, "ability": "sweep", "target": 4}, 72, 72, "v2").error, "bad_args", "sweep target only")
	v = Tools.validate({"tool": "use_ability", "unit": 9, "ability": "EMP", "target": 40}, 72, 72, "v2")
	t.check(v.ok and v.cmd.ability == "jam", "EMP -> jam: %s" % [v])
	var jam := Tools.validate({"tool": "use_ability", "unit": 9, "ability": "jam"}, 72, 72, "v2")
	t.check(not jam.ok and jam.error == "bad_args" and String(jam.detail).contains("needs a target"), "jam needs a target: %s" % [jam])
	t.eq(Tools.validate({"tool": "use_ability", "unit": 9, "ability": "fly"}, 72, 72, "v2").error, "bad_args", "unknown ability in v2")
	t.check(Tools.validate({"tool": "use_ability", "unit": 9, "ability": "fly"}).ok, "v1 keeps free-form ability names")
	v = Tools.validate({"tool": "cancel", "building": 61, "index": 0}, 72, 72, "v2")
	t.check(v.ok, "cancel (research) ok")
	var b := Tools.validate_batch([{"tool": "research", "building": 61, "tech": "mobility"}, {"tool": "upgrade", "building": 61, "tech": "armor"},
		{"tool": "wait", "ticks": 50}], 72, 72, 12, "v2")
	t.eq(b.commands.size(), 3, "v2 batch keeps research commands + wait")
	t.eq(b.commands.back(), {"tool": "wait", "ticks": 50}, "v2 batch: wait last")
	t.eq(Tools.validate_batch([{"tool": "research", "building": 61, "tech": "mobility"}]).rejected.size(), 1, "v1 batch rejects research")

	# --- repair (v2 only) ---------------------------------------------------------------------------------------------
	var obs: Dictionary = Fixtures.load_fixture("v2_mid_game")
	obs.available["research"] = {"61": ["armor", "logistics"]}
	var r := Repair.repair({"name": "research", "arguments": {"building": "lab", "tech": "armor"}}, obs)
	t.eq(r.call.arguments.building, 61, "research at 'lab' -> lab id")
	r = Repair.repair({"name": "research", "arguments": {"building": 40, "tech": "logistics"}}, obs)
	t.eq(r.call.arguments.building, 61, "research at a barracks -> the lab that can start it")
	r = Repair.repair({"name": "research", "arguments": {"building": 61, "tech": "armor"}}, obs)
	t.eq(r.repairs, [], "valid research untouched")
	var sw: Dictionary = obs.duplicate(true)
	sw.faction = "suits"
	r = Repair.repair({"name": "use_ability", "arguments": {"unit": 122, "ability": "sweep", "x": 50, "y": 50}}, sw)
	t.eq(r.call.arguments.unit, 1, "sweep caster -> hq")
	r = Repair.repair({"name": "use_ability", "arguments": {"unit": 1, "ability": "sweep", "target": 210}}, sw)
	t.check(r.call.arguments.get("x") == 57.5 and r.call.arguments.get("y") == 54.5 and not r.call.arguments.has("target"),
		"sweep target id -> its position: %s" % [r])
	r = Repair.repair({"name": "use_ability", "arguments": {"unit": 122, "ability": "jam", "target": 305}}, obs)
	t.check(int(r.call.arguments.unit) in [134, 135, 136], "jam from infantry -> a tank: %s" % [r])
	r = Repair.repair({"name": "use_ability", "arguments": {"unit": 134, "ability": "hijack", "target": 301}}, obs)
	t.check(int(r.call.arguments.unit) in [122, 123, 124, 125, 126], "hijack caster -> a ready infantry: %s" % [r])
	r = Repair.repair({"name": "build", "arguments": {"unit": 120, "building": "turret", "x": 13, "y": 5}}, obs)
	t.eq([r.call.arguments.x, r.call.arguments.y], [12, 4], "turret snaps to a 2x2 spot")
	r = Repair.repair({"name": "build", "arguments": {"unit": 120, "building": "depot", "x": 35, "y": 34}}, obs)
	t.eq([r.call.arguments.x, r.call.arguments.y], [34, 33], "depot snaps to the free centre site")
	r = Repair.repair({"name": "build", "arguments": {"unit": 120, "building": "depot", "x": 24, "y": 12}}, obs)
	t.eq([r.call.arguments.x, r.call.arguments.y], [22, 22], "taken site is not a depot target: nearest 3x3 spot")
	r = Repair.repair({"name": "build", "arguments": {"unit": 120, "building": "sensor", "x": 50, "y": 20}}, obs)
	t.eq(r.repairs, [], "sensor placement is never moved")
	r = Repair.repair({"name": "train", "arguments": {"building": 1, "unit": "siege"}}, obs)
	t.eq(r.call.arguments.building, 52, "siege at the hq -> the factory")
	# The v1 path ignores v2-only repairs.
	var v1o: Dictionary = Fixtures.load_fixture("mid_game")
	r = Repair.repair({"name": "research", "arguments": {"building": "lab", "tech": "armor"}}, v1o)
	t.eq(r.repairs, [], "no research repair on a v1 observation")
	return true

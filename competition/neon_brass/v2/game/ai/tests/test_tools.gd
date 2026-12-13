extends RefCounted

const Tools = preload("res://ai/tools.gd")


func run(t) -> bool:
	# Schema generation: one entry per table row, valid OpenAI shape.
	var tools: Array = Tools.openai_tools()
	t.eq(tools.size(), Tools.TOOL_TABLE.size(), "one schema per tool")
	var names := []
	for f in tools:
		t.check(f.type == "function" and f.function.parameters.type == "object", "schema shape " + f.function.name)
		names.append(f.function.name)
	for n in ["move", "attack", "attack_move", "stop", "gather", "build", "train", "cancel", "set_rally", "use_ability", "group", "wait", "note"]:
		t.check(names.has(n), "tool present: " + n)
	var build: Dictionary = tools[names.find("build")].function.parameters
	t.eq(build.properties.building.enum, ["barracks", "factory"], "build enum")
	t.eq(build.required, ["unit", "building", "x", "y"], "build required")
	t.check(JSON.parse_string(JSON.stringify(tools)) != null, "schema is JSON-serialisable")
	t.check(Tools.tool_list_text().contains("attack_move(units:[id], x:num, y:num)"), "text tool list")
	t.eq(Tools.anthropic_tools().size(), tools.size(), "anthropic tools")
	t.check(FileAccess.get_file_as_string("res://ai/tools.json") == Tools.tools_json(),
		"ai/tools.json matches the table (regenerate: -s res://ai/dev/export_tools.gd)")

	# Normalisation.
	var v := Tools.validate({"tool": "move", "units": [21.0, "22", 21], "x": "10.5", "y": 70})
	t.check(v.ok, "move ok")
	t.eq(v.cmd, {"tool": "move", "units": [21, 22], "x": 10.5, "y": 63.0}, "move normalised (dedupe, clamp, str->num)")
	v = Tools.validate({"name": "gather", "arguments": "{\"unit_ids\": 5, \"node_id\": 55}"})
	t.eq(v.cmd, {"tool": "gather", "units": [5], "node": 55}, "llm-style call with aliases + json string args")
	v = Tools.validate({"function": {"name": "Attack-Move", "arguments": {"units": [1, 2], "x": 3, "y": 4}}})
	t.eq(v.cmd.get("tool", ""), "attack_move", "tool alias + case")
	v = Tools.validate({"name": "set_rally", "building": 1, "x": 12, "y": 6, "node": 11})
	t.check(v.ok and int(v.cmd.building) == 1 and int(v.cmd.node) == 11, "flat call without an arguments wrapper %s" % [v])
	v = Tools.validate({"name": "train", "building": 9, "type": "tank"})
	t.check(v.ok and v.cmd.unit == "tank", "flat call keeps a 'type' alias %s" % [v])
	v = Tools.validate({"tool": "train", "building": 9, "unit": "Infantry"})
	t.eq(v.cmd, {"tool": "train", "building": 9, "unit": "infantry", "count": 1}, "train default count, enum case")
	v = Tools.validate({"tool": "train", "building": 9, "type": "tank", "count": 99})
	t.eq(v.cmd.get("count", -1), 5, "count clamped to 5")
	t.eq(v.cmd.get("unit", ""), "tank", "train 'type' alias")
	v = Tools.validate({"tool": "build", "worker": 4, "type": "factory", "x": 12.7, "y": 3})
	t.eq(v.cmd, {"tool": "build", "unit": 4, "building": "factory", "x": 12, "y": 3}, "build aliases + tile floor")
	v = Tools.validate({"tool": "wait", "ticks": 1000})
	t.eq(v.cmd.ticks, 200, "wait clamp")
	v = Tools.validate({"tool": "set_rally", "building": 3, "x": 5, "y": 5, "node": 55})
	t.check(v.ok and v.cmd.node == 55, "set_rally with node")
	v = Tools.validate({"tool": "use_ability", "unit": 7, "ability": "hijack", "target": 91})
	t.check(v.ok, "use_ability")
	v = Tools.validate({"tool": "group", "op": "recall", "slot": 3})
	t.check(v.ok, "group recall without units")
	v = Tools.validate({"tool": "note", "text": "x".repeat(500)})
	t.eq(v.cmd.text.length(), 200, "note truncated to 200")

	# Rejections with stable codes.
	t.eq(Tools.validate({"tool": "nuke", "units": [1]}).error, "bad_tool", "unknown tool")
	t.eq(Tools.validate({"units": [1]}).error, "bad_tool", "missing tool")
	t.eq(Tools.validate("move").error, "bad_args", "non-dict")
	t.eq(Tools.validate({"tool": "move", "units": [1], "x": 3}).error, "bad_args", "missing y")
	t.eq(Tools.validate({"tool": "move", "units": [], "x": 3, "y": 3}).error, "bad_args", "empty units")
	t.eq(Tools.validate({"tool": "move", "units": [1.5], "x": 3, "y": 3}).error, "bad_args", "fractional id")
	t.eq(Tools.validate({"tool": "move", "units": [-1], "x": 3, "y": 3}).error, "bad_args", "negative id")
	t.eq(Tools.validate({"tool": "build", "unit": 4, "building": "tower", "x": 1, "y": 1}).error, "bad_args", "bad enum")
	t.eq(Tools.validate({"tool": "attack", "units": [1], "target": "enemy hq"}).error, "bad_args", "non-numeric target")
	t.eq(Tools.validate({"tool": "move", "units": [1], "x": NAN, "y": 1}).error, "bad_args", "NaN coordinate")
	t.eq(Tools.validate({"tool": "group", "op": "set", "slot": 1}).error, "bad_args", "group set needs units")
	t.eq(Tools.validate({"tool": "use_ability", "unit": 1, "ability": "hijack", "x": 3}).error, "bad_args", "ability x without y")

	# Batch: cap at 12, notes extracted, waits merged and appended last.
	var raws: Array = [{"tool": "note", "text": "plan: rush"}, {"tool": "wait", "ticks": 30}, {"tool": "bogus"}]
	for i in 15:
		raws.append({"tool": "stop", "units": [i + 1]})
	var b := Tools.validate_batch(raws)
	t.eq(b.commands.size(), 12, "12 entries total incl. note + wait (runner counts them)")
	t.eq(b.commands.back(), {"tool": "wait", "ticks": 30}, "wait last")
	t.eq(b.commands[0], {"tool": "note", "text": "plan: rush"}, "note first (traced by runner)")
	t.eq(b.dropped, 5, "5 extra dropped")
	var b2 := Tools.validate_batch([{"tool": "stop", "units": [1]}] .duplicate())
	t.eq(b2.commands.size(), 1, "no wait/note -> nothing added")
	t.eq(b.notes, ["plan: rush"], "note extracted")
	t.eq(b.rejected.size(), 1, "bogus rejected")
	t.eq(b.rejected[0].error, "bad_tool", "rejection code")
	return true

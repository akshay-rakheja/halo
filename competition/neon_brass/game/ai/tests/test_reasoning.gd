extends RefCounted

const R = preload("res://ai/reasoning.gd")
const Tools = preload("res://ai/tools.gd")


func run(t) -> bool:
	# <think> + <tool_call> (Qwen / Hermes style)
	var txt := "<think>Enemy is far. Eco first.</think>\nGather now.\n<tool_call>\n{\"name\": \"gather\", \"arguments\": {\"units\": [10, 11], \"node\": 55}}\n</tool_call>\n<tool_call>{\"name\": \"train\", \"arguments\": {\"building\": 3, \"unit\": \"worker\"}}</tool_call>"
	var ex := R.extract("", txt, [])
	t.eq(ex.calls.size(), 2, "two tool_call blocks")
	t.eq(ex.parser, "tool_call_tags", "parser tags")
	t.check(ex.thinking.begins_with("Enemy is far."), "think captured")
	t.check(ex.thinking.contains("Gather now."), "visible prose appended")

	# Fenced JSON array (Gemma-style)
	txt = "I'll expand.\n```json\n[{\"tool\": \"move\", \"units\": [30], \"x\": 20, \"y\": 20}, {\"name\": \"wait\", \"arguments\": {\"ticks\": 40}}]\n```"
	ex = R.extract("", txt, [])
	t.eq(ex.calls.size(), 2, "fenced array")
	t.eq(ex.parser, "fenced_json", "parser fenced")
	t.eq(ex.thinking, "I'll expand.", "prose as thinking")

	# Wrapped {"tool_calls": [...]} bare JSON, trailing comma tolerated
	txt = "{\"tool_calls\": [{\"name\": \"stop\", \"arguments\": {\"units\": [5]}},]}"
	ex = R.extract("", txt, [])
	t.eq(ex.calls.size(), 1, "bare wrapped + lenient")

	# Llama style {"name":..., "parameters":...}
	txt = "{\"name\": \"attack\", \"parameters\": {\"units\": [1], \"target\": 88}}"
	ex = R.extract("", txt, [])
	var b := Tools.validate_batch(ex.calls)
	t.eq(b.commands, [{"tool": "attack", "units": [1], "target": 88}], "parameters key accepted")

	# Small-model variant: missing opening tag, name under "tool_call"
	ex = R.extract("", "{\"tool_call\": \"gather\", \"arguments\": {\"units\": [21, 22], \"node\": 55}}</tool_call>", [])
	b = Tools.validate_batch(ex.calls)
	t.eq(b.commands, [{"tool": "gather", "units": [21, 22], "node": 55}], "tool_call-as-name variant")

	# Native calls + reasoning field take priority
	ex = R.extract("deep thoughts", "ok", [{"name": "stop", "arguments": {"units": [1]}}])
	t.eq(ex.parser, "native", "native parser")
	t.eq(ex.thinking, "deep thoughts\n\nok", "reasoning field first")

	# Unclosed think (aborted stream): no calls, thinking kept
	ex = R.extract("", "<think>I should build a barracks at", [])
	t.eq(ex.calls.size(), 0, "no calls in cut stream")
	t.eq(ex.thinking, "I should build a barracks at", "partial thinking kept")

	# Calls only inside think (small models)
	ex = R.extract("", "<think>{\"name\":\"stop\",\"arguments\":{\"units\":[2]}}</think>", [])
	t.eq(ex.calls.size(), 1, "calls inside think as last resort")

	# Braces inside strings don't break matching
	var vals := R.extract_json_values("x {\"a\": \"}{\", \"b\": [1,2]} y")
	t.eq(vals.size(), 1, "string-aware brace matching")
	t.eq(vals[0].b, [1.0, 2.0], "parsed value")
	return true

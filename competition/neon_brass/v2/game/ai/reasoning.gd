class_name AiReasoning
extends RefCounted
## Spec §10: thinking capture + fallback tool-call parsing for model text.
##
## Priority for thinking: backend reasoning field (passed in) > <think>…</think>
## in content > visible prose before/around the tool calls.
## Priority for tool calls: native tool_calls (passed in) > <tool_call> blocks >
## ```json fences > bare JSON in content.


## Split content into {"thinking": String, "visible": String} using <think> tags.
static func split_think(content: String) -> Dictionary:
	var thinking := PackedStringArray()
	var visible := content
	var re := RegEx.create_from_string("(?s)<think(?:ing)?>(.*?)</think(?:ing)?>")
	for m in re.search_all(content):
		thinking.append(m.get_string(1).strip_edges())
	visible = re.sub(content, "", true)
	# Unclosed <think> (stream cut / abort): everything after it is thinking.
	var open_re := RegEx.create_from_string("(?s)<think(?:ing)?>(.*)$")
	var mo := open_re.search(visible)
	if mo:
		thinking.append(mo.get_string(1).strip_edges())
		visible = visible.substr(0, mo.get_start())
	# Some templates emit only the closing tag (thinking started by the template).
	var close_only := visible.find("</think>")
	if close_only >= 0:
		thinking.append(visible.substr(0, close_only).strip_edges())
		visible = visible.substr(close_only + 8)
	return {"thinking": "\n".join(thinking).strip_edges(), "visible": visible.strip_edges()}


## Parse tool calls from free text. Returns {"calls": [ {name, arguments} | {tool,...} ],
## "prose": String (text with call blocks removed), "parser": String}.
static func parse_tool_calls(text: String) -> Dictionary:
	var calls: Array = []
	var prose := text
	var parser := ""
	# 1) <tool_call>…</tool_call> (Hermes / Qwen style), also <function_call>.
	var re := RegEx.create_from_string("(?s)<(tool_call|function_call)>\\s*(.*?)\\s*(</\\1>|$)")
	var ms := re.search_all(text)
	if not ms.is_empty():
		for m in ms:
			for v in extract_json_values(m.get_string(2)):
				_collect(v, calls)
		prose = re.sub(text, "", true)
		parser = "tool_call_tags"
	# 2) fenced code blocks (```json / ```tool_code / ```).
	if calls.is_empty():
		var fre := RegEx.create_from_string("(?s)```[a-zA-Z_]*\\s*\\n?(.*?)```")
		var fms := fre.search_all(text)
		for m in fms:
			for v in extract_json_values(m.get_string(1)):
				_collect(v, calls)
		if not calls.is_empty():
			prose = fre.sub(text, "", true)
			parser = "fenced_json"
	# 3) bare JSON anywhere in the text.
	if calls.is_empty():
		for v in extract_json_values(text):
			_collect(v, calls)
		if not calls.is_empty():
			parser = "bare_json"
			prose = _remove_json(text)
	return {"calls": calls, "prose": prose.strip_edges(), "parser": parser}


static func _remove_json(text: String) -> String:
	var spans: Array = []
	extract_json_values(text, spans)
	var out := text
	for i in range(spans.size() - 1, -1, -1):
		var sp: Vector2i = spans[i]
		out = out.substr(0, sp.x) + out.substr(sp.y)
	return out


static func _looks_like_call(d: Dictionary) -> bool:
	if d.has("name") or d.has("tool") or (d.has("function") and typeof(d.function) == TYPE_DICTIONARY):
		return true
	for k in ["tool_call", "function", "action", "command", "tool_name"]:
		if typeof(d.get(k)) == TYPE_STRING and (d.has("arguments") or d.has("parameters") or d.has("args")):
			return true
	return false


static func _collect(v: Variant, calls: Array) -> void:
	if typeof(v) == TYPE_ARRAY:
		for e in v:
			_collect(e, calls)
	elif typeof(v) == TYPE_DICTIONARY:
		var d: Dictionary = v
		for k in ["tool_calls", "commands", "actions", "calls", "tools"]:
			if d.has(k) and typeof(d[k]) == TYPE_ARRAY:
				_collect(d[k], calls)
				return
		if _looks_like_call(d):
			calls.append(d)


## Scan text for top-level JSON objects/arrays (string-aware brace matching).
## If `spans` is given, appends Vector2i(start, end) for each parsed value.
static func extract_json_values(text: String, spans: Variant = null) -> Array:
	var out: Array = []
	var n := text.length()
	var i := 0
	while i < n:
		var ch := text[i]
		if ch == "{" or ch == "[":
			var end := _match_end(text, i)
			if end > i:
				var j := JSON.new()
				if j.parse(text.substr(i, end - i + 1)) == OK:
					out.append(j.data)
					if spans is Array:
						spans.append(Vector2i(i, end + 1))
					i = end + 1
					continue
				else:
					# Try a lenient fix: single quotes -> double quotes, trailing commas.
					var fixed := _lenient(text.substr(i, end - i + 1))
					if j.parse(fixed) == OK:
						out.append(j.data)
						if spans is Array:
							spans.append(Vector2i(i, end + 1))
						i = end + 1
						continue
		i += 1
	return out


static func _lenient(s: String) -> String:
	var t := s
	if not t.contains("\"") and t.contains("'"):
		t = t.replace("'", "\"")
	var re := RegEx.create_from_string(",\\s*([}\\]])")
	t = re.sub(t, "$1", true)
	return t


static func _match_end(text: String, start: int) -> int:
	var depth := 0
	var in_str := false
	var quote := ""
	var esc := false
	for k in range(start, text.length()):
		var c := text[k]
		if in_str:
			if esc:
				esc = false
			elif c == "\\":
				esc = true
			elif c == quote:
				in_str = false
			continue
		if c == "\"" or c == "'":
			in_str = true
			quote = c
		elif c == "{" or c == "[":
			depth += 1
		elif c == "}" or c == "]":
			depth -= 1
			if depth == 0:
				return k
	return -1


## Full extraction from one assistant turn.
## reasoning_field: thinking text the backend gave separately ("" if none)
## content: assistant content text
## native_calls: tool calls the backend parsed (OpenAI/Ollama style), may be empty
## Returns {"thinking": String, "calls": Array, "parser": String, "visible": String}
static func extract(reasoning_field: String, content: String, native_calls: Array) -> Dictionary:
	var st := split_think(content)
	var thinking := reasoning_field.strip_edges()
	if thinking == "":
		thinking = st.thinking
	var calls: Array = native_calls.duplicate()
	var parser := "native" if not calls.is_empty() else ""
	var prose: String = st.visible
	if calls.is_empty():
		var p := parse_tool_calls(st.visible)
		calls = p.calls
		parser = p.parser
		prose = p.prose
		# Some small models put the tool calls inside <think>. Use them as a last resort.
		if calls.is_empty() and st.thinking != "":
			var p2 := parse_tool_calls(st.thinking)
			if not p2.calls.is_empty():
				calls = p2.calls
				parser = p2.parser + "_in_think"
	var tag_re := RegEx.create_from_string("</?(tool_call|function_call)>")
	prose = tag_re.sub(prose, "", true).strip_edges()
	if thinking == "":
		thinking = prose
	elif prose != "" and prose.length() < 600:
		thinking = thinking + "\n\n" + prose
	return {"thinking": thinking.strip_edges(), "calls": calls, "parser": parser, "visible": st.visible}

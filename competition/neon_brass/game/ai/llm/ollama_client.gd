extends "res://ai/llm/llm_client.gd"
## Ollama native API: POST /api/chat with tools + think, streaming NDJSON.
## Capabilities (tools / thinking) are probed with POST /api/show; models without
## native tool support (e.g. gemma3) get no `tools` and use the text protocol.

var _probed := false
var keep_alive: String = "30m"


func _init(cfg: Dictionary = {}) -> void:
	backend = "ollama"
	super(cfg)
	keep_alive = String(cfg.get("keep_alive", keep_alive))


func default_base_url() -> String:
	return "http://127.0.0.1:11434"


func probe() -> Dictionary:
	var r: Dictionary = await _Http.post_json(_Http.join_url(base_url, "/api/show"), {"model": model}, 5000)
	if not r.ok:
		var msg := String(r.error)
		if r.status == 404:
			msg = "model_not_found"
		return {"ok": false, "error": msg, "detail": String(r.body).substr(0, 200)}
	var caps: Array = []
	if typeof(r.json) == TYPE_DICTIONARY:
		caps = r.json.get("capabilities", [])
	if not caps.is_empty():
		if not extra.has("native_tools"):
			native_tools = caps.has("tools")
		supports_thinking = caps.has("thinking")
	_probed = true
	return {"ok": true, "capabilities": caps, "native_tools": native_tools, "thinking": supports_thinking}


func chat(messages: Array, tools: Array, opts: Dictionary = {}) -> Dictionary:
	if not _probed:
		await probe()
	var res := empty_result()
	var t0 := Time.get_ticks_msec()
	var payload := {"model": model, "messages": messages, "stream": true, "keep_alive": keep_alive,
		"options": {"temperature": float(opts.get("temperature", extra.get("temperature", 0.4))),
			"num_ctx": int(extra.get("num_ctx", 8192)),
			"num_predict": int(opts.get("max_tokens", extra.get("max_tokens", 1024)))}}
	var think: Variant = extra.get("think", null)
	if supports_thinking and think != false and not extra.has("max_tokens"):
		# Thinking models spend most of the budget reasoning; leave room for tool calls.
		payload.options.num_predict = 4096
	if native_tools and not tools.is_empty():
		payload["tools"] = tools
	# think: config true/false/"low"/"medium"/"high"; default on when the model supports it.
	if supports_thinking:
		payload["think"] = think if think != null else true
	var st := {"thinking": "", "content": ""}
	var calls: Array = []
	var final := {}
	var on_thinking: Callable = opts.get("on_thinking", Callable())
	var on_content: Callable = opts.get("on_content", Callable())
	var first := [-1]
	var on_line := func(line: String) -> void:
		var ev: Variant = _Http.parse_json(line)
		if typeof(ev) != TYPE_DICTIONARY:
			return
		if first[0] < 0:
			first[0] = Time.get_ticks_msec() - t0
		var m: Dictionary = ev.get("message", {})
		var th := String(m.get("thinking", ""))
		if th != "":
			st.thinking += th
			if on_thinking.is_valid():
				on_thinking.call(st.thinking)
		var ct := String(m.get("content", ""))
		if ct != "":
			st.content += ct
			if on_content.is_valid():
				on_content.call(st.content)
		for tc in m.get("tool_calls", []):
			var f: Dictionary = tc.get("function", {})
			calls.append({"name": String(f.get("name", "")), "arguments": parse_args(f.get("arguments", {}))})
		if ev.get("done", false):
			final.merge(ev, true)
	var r: Dictionary = await _Http.post_json(_Http.join_url(base_url, "/api/chat"), payload,
		int(opts.get("max_ms", 60000)), PackedStringArray(),
		{"on_line": on_line, "should_abort": opts.get("should_abort", Callable())})
	res.latency_ms = Time.get_ticks_msec() - t0
	res.first_token_ms = first[0]
	res.thinking = st.thinking
	res.content = st.content
	res.tool_calls = calls
	res.aborted = r.aborted
	res.timed_out = r.timed_out
	if not r.ok:
		var body := String(r.body)
		# Retry paths for capability mismatches the probe missed.
		if r.status == 400 and body.contains("does not support tools") and native_tools:
			native_tools = false
			res.error = "tools_unsupported"
		elif r.status == 400 and body.contains("does not support thinking") and supports_thinking:
			supports_thinking = false
			res.error = "thinking_unsupported"
		else:
			res.error = r.error if (body == "" or r.timed_out or r.aborted) else "%s: %s" % [r.error, body.substr(0, 200)]
		res.ok = false
	var est := estimate_tokens(st.thinking)
	res.tokens = {"prompt": int(final.get("prompt_eval_count", 0)),
		"completion": int(final.get("eval_count", 0)),
		"reasoning": est, "reasoning_estimated": true}
	res.native_tools = native_tools
	return res


## Installed models: [{name, size, capabilities?}].
func list_models() -> Array:
	var r: Dictionary = await _Http.get_json(_Http.join_url(base_url, "/api/tags"), 3000)
	if not r.ok or typeof(r.json) != TYPE_DICTIONARY:
		return []
	var out: Array = []
	for m in r.json.get("models", []):
		out.append({"name": m.get("name", ""), "size": m.get("size", 0), "details": m.get("details", {})})
	return out

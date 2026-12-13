extends "res://ai/llm/llm_client.gd"
## OpenAI-compatible /v1/chat/completions with SSE streaming.
## Used by backends: llama_server (llama.cpp, start with --jinja for tools),
## mlx (mlx_lm.server), openai_compat (vLLM, LM Studio, ...), remote_api (OpenAI-style hosts).
## Reasoning is read from delta.reasoning_content / delta.reasoning; tool calls are
## accumulated from streamed deltas. If the server rejects `tools`, the caller can
## retry in text-protocol mode (error "tools_unsupported").


func _init(cfg: Dictionary = {}) -> void:
	if backend == "":
		backend = String(cfg.get("backend", "openai_compat"))
	super(cfg)


func default_base_url() -> String:
	match backend:
		"mlx":
			return "http://127.0.0.1:8081"
		"llama_server":
			return "http://127.0.0.1:8080"
	return "http://127.0.0.1:8080"


func _endpoint(path: String) -> String:
	var b := base_url
	while b.ends_with("/"):
		b = b.substr(0, b.length() - 1)
	if b.ends_with("/v1"):
		return b + path
	return b + "/v1" + path


func _headers() -> PackedStringArray:
	var h := PackedStringArray()
	if api_key != "":
		h.append("Authorization: Bearer " + api_key)
	for k in extra.get("headers", {}):
		h.append("%s: %s" % [k, extra.headers[k]])
	return h


func probe() -> Dictionary:
	var r: Dictionary = await _Http.get_json(_endpoint("/models"), 4000, _headers())
	if not r.ok:
		return {"ok": false, "error": r.error}
	var ids: Array = []
	if typeof(r.json) == TYPE_DICTIONARY:
		for m in r.json.get("data", []):
			ids.append(m.get("id", ""))
	if model == "" and not ids.is_empty():
		model = ids[0]
	var template_note := ""
	if not extra.has("native_tools"):
		hybrid_prompt = true
		if backend == "llama_server":
			# llama.cpp exposes the chat template; tool support = template mentions tools.
			var pr: Dictionary = await _Http.get_json(_Http.join_url(base_url.trim_suffix("/v1"), "/props"), 3000, _headers())
			if pr.ok and typeof(pr.json) == TYPE_DICTIONARY and pr.json.has("chat_template"):
				var tpl := String(pr.json.chat_template)
				native_tools = tpl.contains("tool")
				hybrid_prompt = false
				template_note = "template_tools=%s" % str(native_tools)
	return {"ok": true, "models": ids, "native_tools": native_tools, "hybrid_prompt": hybrid_prompt, "note": template_note}


func list_models() -> Array:
	var p := await probe()
	return p.get("models", [])


func chat(messages: Array, tools: Array, opts: Dictionary = {}) -> Dictionary:
	var res := empty_result()
	var t0 := Time.get_ticks_msec()
	var payload := {"messages": _cache_marked(messages), "stream": true,
		"stream_options": {"include_usage": true},
		"temperature": float(opts.get("temperature", extra.get("temperature", 0.4))),
		"max_tokens": int(opts.get("max_tokens", extra.get("max_tokens", 1024)))}
	if model != "":
		payload["model"] = model
	if native_tools and not tools.is_empty():
		payload["tools"] = tools
		payload["tool_choice"] = "auto"
	if extra.has("reasoning_effort"):
		payload["reasoning_effort"] = extra.reasoning_effort
	if backend == "llama_server":
		payload["reasoning_format"] = String(extra.get("reasoning_format", "auto"))
	var ctk: Dictionary = {}
	if backend in ["llama_server", "mlx"] and extra.get("think", null) == false:
		ctk["enable_thinking"] = false
	# Any server: chat_template_kwargs from the config (e.g. {"thinking": false} for DeepSeek on a hosted API).
	if typeof(extra.get("chat_template_kwargs")) == TYPE_DICTIONARY:
		ctk.merge(extra.chat_template_kwargs, true)
	if not ctk.is_empty():
		payload["chat_template_kwargs"] = ctk
	var st := {"thinking": "", "content": "", "usage": {}, "sse": false}
	var acc: Dictionary = {}  # tool call index -> {name, args}
	var on_thinking: Callable = opts.get("on_thinking", Callable())
	var on_content: Callable = opts.get("on_content", Callable())
	var first := [-1]
	var on_line := func(line: String) -> void:
		var l := line.strip_edges()
		if not l.begins_with("data:"):
			return
		st.sse = true
		var data := l.substr(5).strip_edges()
		if data == "[DONE]":
			return
		var ev: Variant = _Http.parse_json(data)
		if typeof(ev) != TYPE_DICTIONARY:
			return
		if first[0] < 0:
			first[0] = Time.get_ticks_msec() - t0
		if typeof(ev.get("usage", null)) == TYPE_DICTIONARY:
			st.usage = ev.usage
		for ch in ev.get("choices", []):
			var d: Dictionary = ch.get("delta", ch.get("message", {}))
			var rc: Variant = d.get("reasoning_content", d.get("reasoning", null))
			if typeof(rc) == TYPE_STRING and rc != "":
				st.thinking += rc
				if on_thinking.is_valid():
					on_thinking.call(st.thinking)
			var ct: Variant = d.get("content", null)
			if typeof(ct) == TYPE_STRING and ct != "":
				st.content += ct
				if on_content.is_valid():
					on_content.call(st.content)
			var tcs: Variant = d.get("tool_calls", null)
			if typeof(tcs) == TYPE_ARRAY:
				for tc in tcs:
					var idx := int(tc.get("index", acc.size()))
					if not acc.has(idx):
						acc[idx] = {"name": "", "args": ""}
					var f: Dictionary = tc.get("function", {})
					if f.has("name") and f.name != null:
						acc[idx].name += String(f.name)
					var a: Variant = f.get("arguments", null)
					if typeof(a) == TYPE_STRING:
						acc[idx].args += a
					elif typeof(a) == TYPE_DICTIONARY:
						acc[idx].args = JSON.stringify(a)
	var r: Dictionary = await _Http.post_json(_endpoint("/chat/completions"), payload,
		int(opts.get("max_ms", 60000)), _headers(),
		{"on_line": on_line, "should_abort": opts.get("should_abort", Callable())})
	res.latency_ms = Time.get_ticks_msec() - t0
	res.first_token_ms = first[0]
	res.aborted = r.aborted
	res.timed_out = r.timed_out
	# Server ignored stream=true: parse a plain JSON completion.
	if r.ok and not st.sse:
		var j: Variant = _Http.parse_json(r.body)
		if typeof(j) == TYPE_DICTIONARY:
			for ch in j.get("choices", []):
				var m: Dictionary = ch.get("message", {})
				var rcv: Variant = m.get("reasoning_content", m.get("reasoning", null))
				if typeof(rcv) == TYPE_STRING:
					st.thinking += rcv
				var cv: Variant = m.get("content", null)
				if typeof(cv) == TYPE_STRING:
					st.content += cv
				var i := 0
				for tc in m.get("tool_calls", []):
					var f2: Dictionary = tc.get("function", {})
					acc[i] = {"name": String(f2.get("name", "")), "args": f2.get("arguments", "")}
					i += 1
			if typeof(j.get("usage", null)) == TYPE_DICTIONARY:
				st.usage = j.usage
	var keys := acc.keys()
	keys.sort()
	for k in keys:
		var e: Dictionary = acc[k]
		var args: Variant = e.args
		res.tool_calls.append({"name": e.name, "arguments": parse_args(args) if typeof(args) == TYPE_STRING and args != "" else (args if typeof(args) == TYPE_DICTIONARY else {})})
	res.thinking = st.thinking
	res.content = st.content
	if not r.ok:
		var body := String(r.body)
		var low := body.to_lower()
		if r.status >= 400 and native_tools and payload.has("tools") and (low.contains("tool") or low.contains("jinja")):
			native_tools = false
			res.error = "tools_unsupported"
		else:
			res.error = r.error if (body == "" or r.timed_out or r.aborted) else "%s: %s" % [r.error, body.substr(0, 200)]
		res.ok = false
	var u: Dictionary = st.usage
	var reasoning := 0
	var estimated := false
	var det: Variant = u.get("completion_tokens_details", null)
	if typeof(det) == TYPE_DICTIONARY and det.get("reasoning_tokens", null) != null:
		reasoning = int(det.reasoning_tokens)
	else:
		reasoning = estimate_tokens(st.thinking)
		estimated = true
	res.tokens = {"prompt": int(u.get("prompt_tokens", 0)), "completion": int(u.get("completion_tokens", 0)),
		"reasoning": reasoning, "reasoning_estimated": estimated}
	# prompt_tokens includes cache reads and writes here; report them apart, as the Anthropic client does.
	var pdet: Variant = u.get("prompt_tokens_details", null)
	if typeof(pdet) == TYPE_DICTIONARY:
		for pair in [["cached_tokens", "cache_read"], ["cache_write_tokens", "cache_write"]]:
			var n := int(pdet.get(pair[0])) if pdet.get(pair[0]) != null else 0
			if n > 0:
				res.tokens[pair[1]] = n
				res.tokens.prompt = maxi(0, int(res.tokens.prompt) - n)
	# OpenRouter bills each request and reports the charge.
	if u.get("cost") != null:
		res.tokens["cost_usd"] = float(u.cost)
	res.native_tools = native_tools
	return res


## Whether to mark the system prompt as a cache breakpoint ("cache_control", Anthropic-style).
## Config "cache": true/false; by default on for Claude models behind OpenRouter. Other hosts
## cache prefixes automatically and may reject content-part arrays, so they stay untouched.
func _cache_enabled() -> bool:
	if extra.has("cache"):
		return bool(extra.cache)
	return base_url.contains("openrouter.ai") and model.begins_with("anthropic/")


## The system prompt (plus the tools before it) is the same on every turn; the state message is not.
## A breakpoint at the end of the system message caches that prefix (reads cost ~5% of input).
func _cache_marked(messages: Array) -> Array:
	if not _cache_enabled():
		return messages
	var out := messages.duplicate()
	for i in out.size():
		var m: Dictionary = out[i]
		if String(m.get("role", "")) == "system" and typeof(m.get("content")) == TYPE_STRING and String(m.content) != "":
			var mm := m.duplicate()
			mm.content = [{"type": "text", "text": m.content, "cache_control": {"type": "ephemeral"}}]
			out[i] = mm
			break
	return out

extends "res://ai/llm/llm_client.gd"
## Anthropic Messages API (raw HTTP; GDScript has no official SDK).
## remote_api controller with "provider": "anthropic". Key comes from the env var
## named in config "api_key_env" (default ANTHROPIC_API_KEY); never from files.
## Uses adaptive thinking with summarized display so the Thinking Panel has text,
## and output_config.effort (default "low": think time costs game time).

const API_VERSION := "2026-10-21"
const DEFAULT_MODEL := "claude-sonnet-5-5"


func _init(cfg: Dictionary = {}) -> void:
	backend = "anthropic"
	var c := cfg.duplicate()
	if not c.has("api_key_env"):
		c["api_key_env"] = "ANTHROPIC_API_KEY"
	if String(c.get("model", "")) == "":
		c["model"] = DEFAULT_MODEL
	super(c)


func default_base_url() -> String:
	return "https://api.anthropic.com"


func probe() -> Dictionary:
	if api_key == "":
		return {"ok": false, "error": "missing_api_key (set env %s)" % String(extra.get("api_key_env", "ANTHROPIC_API_KEY"))}
	return {"ok": true, "native_tools": true}


## Split OpenAI-style messages into (system, messages) for the Messages API.
static func _convert(messages: Array) -> Dictionary:
	var system := PackedStringArray()
	var out: Array = []
	for m in messages:
		if m.role == "system":
			system.append(String(m.content))
		else:
			out.append({"role": m.role, "content": String(m.content)})
	return {"system": "\n\n".join(system), "messages": out}


func chat(messages: Array, tools: Array, opts: Dictionary = {}) -> Dictionary:
	var res := empty_result()
	if api_key == "":
		res.ok = false
		res.error = "missing_api_key"
		return res
	var t0 := Time.get_ticks_msec()
	var conv := _convert(messages)
	# Each decision is one call with the same tools + system prompt and a fresh user turn: mark the
	# end of that shared prefix cacheable (reads cost ~5% of base input on current models).
	var system: Variant = conv.system
	if bool(extra.get("cache", true)) and String(conv.system) != "":
		system = [{"type": "text", "text": conv.system, "cache_control": {"type": "ephemeral"}}]
	var payload := {"model": model, "max_tokens": int(extra.get("max_tokens", 16000)),
		"system": system, "messages": conv.messages,
		"thinking": {"type": "adaptive", "display": "summarized"},
		"output_config": {"effort": String(extra.get("effort", "low"))}}
	var headers := PackedStringArray(["x-api-key: " + api_key, "anthropic-version: " + API_VERSION])
	if bool(extra.get("fallbacks", true)):
		headers.append("anthropic-beta: server-side-fallback-2026-07-01")
		payload["fallbacks"] = "default"
	if not tools.is_empty():
		# Convert OpenAI function tools -> Anthropic tools.
		var at: Array = []
		for t in tools:
			var f: Dictionary = t.get("function", t)
			at.append({"name": f.name, "description": f.get("description", ""),
				"input_schema": f.get("parameters", f.get("input_schema", {"type": "object"}))})
		payload["tools"] = at
	var r: Dictionary = await _Http.post_json(_Http.join_url(base_url, "/v1/messages"), payload,
		int(opts.get("max_ms", 60000)), headers, {"should_abort": opts.get("should_abort", Callable())})
	res.latency_ms = Time.get_ticks_msec() - t0
	res.aborted = r.aborted
	res.timed_out = r.timed_out
	if not r.ok:
		res.ok = false
		res.error = "%s: %s" % [r.error, String(r.body).substr(0, 300)]
		return res
	var j: Variant = r.json
	if typeof(j) != TYPE_DICTIONARY:
		res.ok = false
		res.error = "bad_json"
		return res
	if String(j.get("stop_reason", "")) == "refusal":
		res.ok = false
		res.error = "refusal"
	var thinking := PackedStringArray()
	var content := PackedStringArray()
	for b in j.get("content", []):
		match String(b.get("type", "")):
			"thinking":
				thinking.append(String(b.get("thinking", "")))
			"text":
				content.append(String(b.get("text", "")))
			"tool_use":
				res.tool_calls.append({"name": String(b.get("name", "")), "arguments": b.get("input", {})})
	res.thinking = "\n".join(thinking).strip_edges()
	res.content = "\n".join(content).strip_edges()
	var on_thinking: Callable = opts.get("on_thinking", Callable())
	if on_thinking.is_valid() and res.thinking != "":
		on_thinking.call(res.thinking)
	var u: Dictionary = j.get("usage", {})
	res.tokens = {"prompt": int(u.get("input_tokens", 0)), "completion": int(u.get("output_tokens", 0)),
		"reasoning": estimate_tokens(res.thinking), "reasoning_estimated": true,
		"cache_read": int(u.get("cache_read_input_tokens", 0)), "cache_write": int(u.get("cache_creation_input_tokens", 0))}
	return res

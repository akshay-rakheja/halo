extends RefCounted
## Client protocol tests against an in-process mock server (no network, no models).

const Mock = preload("res://ai/tests/mock_llm_server.gd")
const Ollama = preload("res://ai/llm/ollama_client.gd")
const OpenAI = preload("res://ai/llm/openai_client.gd")
const Anthropic = preload("res://ai/llm/anthropic_client.gd")
const Factory = preload("res://ai/controller_factory.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")
const Tools = preload("res://ai/tools.gd")

const MSGS := [{"role": "system", "content": "sys"}, {"role": "user", "content": "obs"}]


static func _sse(obj: Dictionary) -> String:
	return "data: " + JSON.stringify(obj) + "\n\n"


func run(t) -> bool:
	var m = Mock.new()
	t.check(m.start(), "mock server listening")

	# --- Ollama: capabilities probe + NDJSON stream with thinking and tool calls
	m.routes["/api/show"] = {"chunks": [JSON.stringify({"capabilities": ["completion", "tools", "thinking"]})]}
	m.routes["/api/chat"] = {"type": "application/x-ndjson", "delay_frames": 1, "chunks": [
		JSON.stringify({"message": {"role": "assistant", "content": "", "thinking": "Need "}, "done": false}) + "\n",
		JSON.stringify({"message": {"role": "assistant", "content": "", "thinking": "more brass."}, "done": false}) + "\n",
		JSON.stringify({"message": {"role": "assistant", "content": "", "tool_calls": [{"function": {"name": "gather", "arguments": {"units": [10, 11], "node": 55}}}]}, "done": false}) + "\n",
		JSON.stringify({"message": {"role": "assistant", "content": ""}, "done": true, "prompt_eval_count": 1234, "eval_count": 56}) + "\n"]}
	var oc = Ollama.new({"base_url": m.url(), "model": "x"})
	var p: Dictionary = await oc.probe()
	t.check(p.ok and oc.native_tools and oc.supports_thinking, "ollama probe capabilities")
	var partials: Array = []
	var r: Dictionary = await oc.chat(MSGS, Tools.openai_tools(), {"max_ms": 5000, "on_thinking": func(s): partials.append(s)})
	t.check(r.ok, "ollama chat ok: " + str(r.error))
	t.eq(r.thinking, "Need more brass.", "ollama thinking accumulated")
	t.eq(partials, ["Need ", "Need more brass."], "ollama streamed partial thinking")
	t.eq(r.tool_calls, [{"name": "gather", "arguments": {"units": [10.0, 11.0], "node": 55.0}}], "ollama tool calls")
	t.eq(r.tokens.prompt, 1234, "ollama prompt tokens")
	var req: Dictionary = JSON.parse_string(m.requests.back().body)
	t.check(req.think == true and req.stream == true and req.tools.size() == Tools.TOOL_TABLE.size(), "ollama request: think + stream + tools")

	# --- OpenAI-compatible SSE: reasoning_content + tool-call argument deltas + usage
	m.routes["/v1/chat/completions"] = {"type": "text/event-stream", "delay_frames": 1, "chunks": [
		_sse({"choices": [{"delta": {"reasoning_content": "Enemy near. "}}]}),
		_sse({"choices": [{"delta": {"content": "Defend."}}]}),
		_sse({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "a", "function": {"name": "attack_move", "arguments": "{\"units\": [30"}}]}}]}),
		_sse({"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": ", 31], \"x\": 22, \"y\": 19}"}}]}}]}),
		_sse({"choices": [{"delta": {"tool_calls": [{"index": 1, "id": "b", "function": {"name": "wait", "arguments": "{\"ticks\": 40}"}}]}}]}),
		_sse({"choices": [], "usage": {"prompt_tokens": 900, "completion_tokens": 70, "completion_tokens_details": {"reasoning_tokens": 12}}}),
		"data: [DONE]\n\n"]}
	var ac = OpenAI.new({"backend": "mlx", "base_url": m.url(), "model": "mlx-community/x"})
	r = await ac.chat(MSGS, Tools.openai_tools(), {"max_ms": 5000})
	t.check(r.ok, "openai chat ok: " + str(r.error))
	t.eq(r.thinking, "Enemy near. ", "openai reasoning_content")
	t.eq(r.content, "Defend.", "openai content")
	t.eq(r.tool_calls.size(), 2, "openai two tool calls")
	t.eq(r.tool_calls[0].arguments, {"units": [30.0, 31.0], "x": 22.0, "y": 19.0}, "openai streamed argument deltas joined")
	t.eq(r.tokens, {"prompt": 900, "completion": 70, "reasoning": 12, "reasoning_estimated": false}, "openai usage incl. reasoning tokens")
	t.check(m.requests.back().path == "/v1/chat/completions", "base_url without /v1 gets /v1")
	var rc = OpenAI.new({"backend": "remote_api", "base_url": m.url() + "/v1", "model": "x",
		"chat_template_kwargs": {"thinking": false}, "reasoning_effort": "low"})
	await rc.chat(MSGS, Tools.openai_tools(), {"max_ms": 5000})
	var rbody: Dictionary = JSON.parse_string(m.requests.back().body)
	t.eq(rbody.get("chat_template_kwargs"), {"thinking": false}, "config chat_template_kwargs reach a remote server")
	t.eq(rbody.get("reasoning_effort"), "low", "config reasoning_effort passes through")
	m.routes["/v1/chat/completions"] = {"type": "text/event-stream", "chunks": [
		_sse({"choices": [{"delta": {"content": "ok"}}]}),
		_sse({"choices": [], "usage": {"prompt_tokens": 1000, "completion_tokens": 5, "prompt_tokens_details": {"cached_tokens": 800}}}),
		"data: [DONE]\n\n"]}
	var cr: Dictionary = await rc.chat(MSGS, [], {"max_ms": 5000})
	t.eq([cr.tokens.prompt, cr.tokens.get("cache_read", -1)], [200, 800], "cached prompt tokens reported apart")
	t.eq(typeof(rbody.messages[0].content), TYPE_STRING, "no cache marker by default on non-OpenRouter hosts")
	# --- OpenRouter + Claude: system prompt marked as a cache breakpoint; cache writes and cost reported
	m.routes["/v1/chat/completions"] = {"type": "text/event-stream", "chunks": [
		_sse({"choices": [{"delta": {"content": "ok"}}]}),
		_sse({"choices": [], "usage": {"prompt_tokens": 1000, "completion_tokens": 5, "cost": 0.0042,
			"prompt_tokens_details": {"cached_tokens": 0, "cache_write_tokens": 900}}}),
		"data: [DONE]\n\n"]}
	var orc = OpenAI.new({"backend": "remote_api", "base_url": m.url() + "/v1", "model": "anthropic/claude-sonnet-5.5"})
	orc.base_url = "https://openrouter.ai/api/v1"
	t.check(orc._cache_enabled(), "cache on by default for Claude via OpenRouter")
	orc.base_url = m.url() + "/v1"
	orc.extra["cache"] = true
	var ocr: Dictionary = await orc.chat(MSGS, [], {"max_ms": 5000})
	var obody: Dictionary = JSON.parse_string(m.requests.back().body)
	t.eq(obody.messages[0].content, [{"type": "text", "text": MSGS[0].content, "cache_control": {"type": "ephemeral"}}], "system prompt carries cache_control")
	t.eq(typeof(MSGS[0].content), TYPE_STRING, "caller's messages untouched")
	t.eq([ocr.tokens.prompt, ocr.tokens.get("cache_write", -1), ocr.tokens.get("cost_usd", -1.0)], [100, 900, 0.0042], "cache writes and OpenRouter cost reported")

	# --- OpenAI-compatible: server rejects tools -> tools_unsupported
	m.routes["/v1/chat/completions"] = {"status": 400, "chunks": ["{\"error\": \"tools param requires --jinja flag\"}"]}
	r = await ac.chat(MSGS, Tools.openai_tools(), {"max_ms": 5000})
	t.eq(r.error, "tools_unsupported", "tools rejection detected")
	t.check(not ac.native_tools, "client switched to text protocol")

	# --- abort mid-stream (max_think_ms / cancel)
	var slow: Array = []
	for i in 200:
		slow.append(JSON.stringify({"message": {"content": "", "thinking": "x"}, "done": false}) + "\n")
	m.routes["/api/chat"] = {"type": "application/x-ndjson", "delay_frames": 2, "chunks": slow}
	var t0 := Time.get_ticks_msec()
	r = await oc.chat(MSGS, [], {"max_ms": 300})
	t.check(r.timed_out and not r.ok, "ollama call aborted at max_ms")
	t.check(Time.get_ticks_msec() - t0 < 1500, "abort is prompt (%d ms)" % (Time.get_ticks_msec() - t0))
	t.check(r.thinking.length() > 0, "partial thinking kept after abort")

	# --- Anthropic Messages API (non-streaming)
	m.routes["/v1/messages"] = {"chunks": [JSON.stringify({"stop_reason": "tool_use", "content": [
		{"type": "thinking", "thinking": "Push now."},
		{"type": "text", "text": "Attacking."},
		{"type": "tool_use", "id": "t1", "name": "attack", "input": {"units": [30], "target": 88}}],
		"usage": {"input_tokens": 1500, "output_tokens": 80}})]}
	OS.set_environment("NB_TEST_KEY", "test-key-not-real")
	var an = Anthropic.new({"base_url": m.url(), "api_key_env": "NB_TEST_KEY"})
	t.eq(an.model, "claude-sonnet-5-5", "anthropic default model")
	r = await an.chat(MSGS, Tools.openai_tools(), {"max_ms": 5000})
	t.check(r.ok, "anthropic ok: " + str(r.error))
	t.eq(r.thinking, "Push now.", "anthropic thinking block")
	t.eq(r.tool_calls, [{"name": "attack", "arguments": {"units": [30.0], "target": 88.0}}], "anthropic tool_use")
	var areq: Dictionary = JSON.parse_string(m.requests.back().body)
	t.check(typeof(areq.system) == TYPE_ARRAY and areq.system[0].text == "sys" and areq.system[0].cache_control.type == "ephemeral" \
		and areq.messages.size() == 1 and areq.tools[0].has("input_schema"), "anthropic request shape (system cached)")
	t.eq(areq.thinking, {"type": "adaptive", "display": "summarized"}, "anthropic adaptive thinking")
	t.check(m.requests.back().headers.contains("x-api-key: test-key-not-real"), "key from env var header")
	var no_key = Anthropic.new({"base_url": m.url(), "api_key_env": "NB_DEFINITELY_UNSET_VAR"})
	r = await no_key.chat(MSGS, [], {})
	t.eq(r.error, "missing_api_key", "missing key is a clean error")

	# --- Full LlmController decision through the mock (text-protocol model)
	m.routes["/api/show"] = {"chunks": [JSON.stringify({"capabilities": ["completion"]})]}
	m.routes["/api/chat"] = {"type": "application/x-ndjson", "chunks": [
		JSON.stringify({"message": {"content": "Barracks first.\n<tool_call>{\"name\": \"train\", \"arguments\": {\"building\": \"barracks\", \"unit\": \"infantry\"}}</tool_call>\n<tool_call>{\"name\": \"note\", \"arguments\": {\"text\": \"tech to factory\"}}</tool_call>"}, "done": false}) + "\n",
		JSON.stringify({"message": {"content": ""}, "done": true, "prompt_eval_count": 10, "eval_count": 5}) + "\n"]}
	var ctl = Factory.create({"type": "llm", "backend": "ollama", "model": "m", "base_url": m.url()}, 0)
	var obs: Dictionary = Fixtures.load_fixture("mid_game")
	var d: Dictionary = await ctl.decide(obs, {"tick": 3000, "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fast"})
	t.eq(d.commands, [{"tool": "note", "text": "tech to factory"}, {"tool": "train", "building": 9, "unit": "infantry", "count": 1}], "decision: note + repaired train")
	t.eq(d.thinking, "Barracks first.", "decision thinking from prose")
	t.check(d.prompt_meta.system_prompt.contains("<tool_call>"), "text protocol in system prompt for non-tool model")
	t.check(d.prompt_meta.user_prompt.contains("Tick 3000") and d.prompt_meta.user_prompt.contains("ADVISOR"), "lite user prompt recorded with advisor")
	t.eq(d.raw.repairs, ["train.building 'barracks' -> 9"], "repair logged")
	obs.erase("last_decision")  # runner normally injects it; fall back to ctx.last_cost
	var d2: Dictionary = await ctl.decide(obs, {"tick": 3100, "last_cost": {"ms": 500, "ticks": 10}, "time_mode": "fast"})
	var up: String = d2.prompt_meta.user_prompt
	t.check(up.contains("tech to factory") and up.contains("500 ms = 10 ticks"), "rolling notes + last cost in next prompt")
	t.check(ctl.has_method("cancel"), "controller exposes cancel()")

	# --- Lite PLAN line: required by the prompt, streamed to the panel, recorded in raw.plan
	m.routes["/api/chat"] = {"type": "application/x-ndjson", "delay_frames": 2, "chunks": [
		JSON.stringify({"message": {"content": "PLAN: Economy first, then a barracks"}, "done": false}) + "\n",
		JSON.stringify({"message": {"content": " at 6 workers.\nUSE 1\n<tool_call>{\"name\": \"wait\", \"arguments\": {\"ticks\": 60}}</tool_call>"}, "done": false}) + "\n",
		JSON.stringify({"message": {"content": ""}, "done": true, "prompt_eval_count": 10, "eval_count": 5}) + "\n"]}
	var parts: Array = []
	ctl.thinking_partial.connect(func(_p, txt): parts.append(txt))
	var d3: Dictionary = await ctl.decide(obs, {"tick": 3200, "time_mode": "fast"})
	t.check(d3.prompt_meta.system_prompt.contains("PLAN:") and d3.prompt_meta.get("plan", false), "lite system prompt asks for a PLAN line")
	t.eq(d3.raw.get("plan", ""), "Economy first, then a barracks at 6 workers.", "raw.plan extracted")
	t.check(String(d3.thinking).begins_with("PLAN: Economy first"), "decision thinking shows the plan: " + String(d3.thinking))
	t.check(parts.size() >= 2 and String(parts[0]) == "PLAN: Economy first, then a barracks", "plan streamed to the panel in parts: " + str(parts))
	t.check(not parts.any(func(x): return String(x).contains("tool_call")), "tool-call blocks are not streamed as thinking")
	var off = Factory.create({"type": "llm", "backend": "ollama", "model": "m", "base_url": m.url(), "plan": false}, 0)
	var d4: Dictionary = await off.decide(obs, {"tick": 3300, "time_mode": "fast"})
	t.check(not d4.prompt_meta.system_prompt.contains("PLAN:") and not d4.prompt_meta.get("plan", true), "plan:false keeps the old one-sentence prompt")
	m.stop()
	return true

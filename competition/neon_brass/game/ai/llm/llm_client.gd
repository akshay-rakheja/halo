extends RefCounted
## Base for LLM backends. Subclasses implement chat() as a coroutine.
##
## chat(messages, tools, opts) -> {
##   "ok": bool, "error": String,
##   "content": String, "thinking": String,
##   "tool_calls": [{"name": String, "arguments": Dictionary}],
##   "tokens": {"prompt": int, "completion": int, "reasoning": int, "reasoning_estimated": bool},
##   "latency_ms": int, "first_token_ms": int, "aborted": bool, "timed_out": bool,
##   "native_tools": bool, "model": String, "backend": String
## }
## opts: {"max_ms": int, "on_thinking": Callable(String full_so_far), "on_content": Callable(String),
##        "should_abort": Callable() -> bool, "temperature": float, "max_tokens": int}

const _Http = preload("res://ai/net/ai_http.gd")

var backend: String = ""
var base_url: String = ""
var model: String = ""
var api_key: String = ""
var extra: Dictionary = {}
## Whether the model accepts the OpenAI `tools` list. Updated by probe()/fallbacks.
var native_tools: bool = true
var supports_thinking: bool = false
## Unknown tool support: send native tools AND describe the <tool_call> text protocol.
var hybrid_prompt: bool = false


func _init(cfg: Dictionary = {}) -> void:
	backend = String(cfg.get("backend", backend))
	base_url = String(cfg.get("base_url", default_base_url()))
	model = String(cfg.get("model", ""))
	extra = cfg
	var env_name := String(cfg.get("api_key_env", ""))
	if env_name != "":
		api_key = OS.get_environment(env_name)
	if cfg.has("native_tools"):
		native_tools = bool(cfg.native_tools)


func default_base_url() -> String:
	return "http://127.0.0.1:8080"


## Check server reachable + model capabilities. Coroutine. Returns {"ok", "error", ...}.
func probe() -> Dictionary:
	return {"ok": true}


func chat(_messages: Array, _tools: Array, _opts: Dictionary = {}) -> Dictionary:
	return empty_result("not_implemented")


func empty_result(error: String = "") -> Dictionary:
	return {"ok": error == "", "error": error, "content": "", "thinking": "", "tool_calls": [],
		"tokens": {"prompt": 0, "completion": 0, "reasoning": 0, "reasoning_estimated": false},
		"latency_ms": 0, "first_token_ms": -1, "aborted": false, "timed_out": false,
		"native_tools": native_tools, "model": model, "backend": backend}


## Rough token estimate (chars/4) when a backend gives no count.
static func estimate_tokens(text: String) -> int:
	return int(ceil(text.length() / 4.0))


static func parse_args(a: Variant) -> Dictionary:
	if typeof(a) == TYPE_DICTIONARY:
		return a
	if typeof(a) == TYPE_STRING:
		var v: Variant = _Http.parse_json(a)
		if typeof(v) == TYPE_DICTIONARY:
			return v
		return {"_unparsed": a}
	return {}

class_name AiFactory
extends RefCounted
## Builds a Controller from a §6 controller config dict.
## Spec §15: static create(cfg, player) -> Controller (faction optional; controllers
## otherwise read it from the first observation).
##   AiFactory.create({"type":"scripted","level":"hard"}, 1)
##   AiFactory.create({"type":"llm","backend":"ollama","model":"qwen2.5:7b-instruct"}, 0, "hackers")
## Also parses CLI shorthands for --p0= / --p1= (spec §7):
##   "human", "scripted", "scripted:hard", "ollama:gemma3:4b", "llama_server", "mlx:<model>",
##   "openai_compat:<model>@http://host:port", "remote:anthropic:claude-sonnet-5-5", or a JSON object.

const _Controller = preload("res://ai/controller.gd")
const _Scripted = preload("res://ai/scripted_bot.gd")
const _Llm = preload("res://ai/llm_controller.gd")
const _Ollama = preload("res://ai/llm/ollama_client.gd")
const _OpenAI = preload("res://ai/llm/openai_client.gd")
const _Anthropic = preload("res://ai/llm/anthropic_client.gd")

const LLM_BACKENDS := ["ollama", "llama_server", "mlx", "openai_compat"]


static func make_client(cfg: Dictionary) -> RefCounted:
	var backend := String(cfg.get("backend", "ollama"))
	if String(cfg.get("type", "")) == "remote_api":
		var provider := String(cfg.get("provider", ""))
		if provider == "" and String(cfg.get("base_url", "")).contains("anthropic.com"):
			provider = "anthropic"
		if provider == "" and String(cfg.get("model", "")).begins_with("claude"):
			provider = "anthropic"
		if provider == "anthropic":
			return _Anthropic.new(cfg)
		var c := cfg.duplicate()
		c["backend"] = "remote_api"
		if not c.has("api_key_env"):
			c["api_key_env"] = "OPENAI_API_KEY"
		if not c.has("base_url"):
			c["base_url"] = "https://api.openai.com/v1"
		return _OpenAI.new(c)
	match backend:
		"ollama":
			return _Ollama.new(cfg)
		_:
			return _OpenAI.new(cfg)


static func create(cfg: Dictionary, player: int, faction: String = "") -> RefCounted:
	var t := String(cfg.get("type", "scripted"))
	match t:
		"scripted":
			return _Scripted.new(player, cfg, faction)
		"llm", "remote_api":
			return _Llm.new(player, cfg, faction, make_client(cfg))
		_:
			# human (UI submits directly) or unknown: inert controller used only for tracing.
			return _Controller.new(player, cfg, faction)


static func parse_shorthand(s: String) -> Dictionary:
	var str_ := s.strip_edges()
	if str_.begins_with("{"):
		var j := JSON.new()
		if j.parse(str_) == OK and typeof(j.data) == TYPE_DICTIONARY:
			return j.data
	var base_url := ""
	var at := str_.rfind("@http")
	if at >= 0:
		base_url = str_.substr(at + 1)
		str_ = str_.substr(0, at)
	var head := str_.get_slice(":", 0)
	var rest := str_.substr(head.length() + 1) if str_.contains(":") else ""
	var out := {}
	match head:
		"human":
			out = {"type": "human"}
		"scripted", "bot":
			out = {"type": "scripted", "level": rest if rest in ["easy", "normal", "hard"] else "normal"}
		"remote", "remote_api":
			var provider := rest.get_slice(":", 0)
			var model := rest.substr(provider.length() + 1) if rest.contains(":") else ""
			out = {"type": "remote_api", "provider": provider, "model": model}
		"llm":
			return parse_shorthand(rest + ("@" + base_url if base_url != "" else ""))
		_:
			if head in LLM_BACKENDS:
				out = {"type": "llm", "backend": head, "model": rest}
			else:
				out = {"type": "scripted", "level": "normal"}
	if base_url != "":
		out["base_url"] = base_url
	return out

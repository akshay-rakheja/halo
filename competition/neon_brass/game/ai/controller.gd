class_name Controller
extends RefCounted
## Spec §8. Base class for every player controller (scripted bot, LLM, remote API).
##
## The runner always does `var d = await controller.decide(obs, ctx)`.
## ctx = {"tick": int, "last_cost": {"ms": int, "ticks": int}, "time_mode": String}
## Returns {
##   "commands": [ §5 cmd, ... ]   (a trailing {"tool":"wait","ticks":n} is allowed),
##   "thinking": String,
##   "latency_ms": int,
##   "tokens": {"prompt": int, "completion": int, "reasoning": int},  (optional)
##   "raw": Variant                                                   (optional, for traces)
## }

## Emitted while a model streams its reasoning (for the Thinking Panel).
## `text` is the full thinking-so-far, not a delta.
signal thinking_partial(player: int, text: String)
## Emitted when a decision completes (same dict decide() returns).
signal decision_made(player: int, decision: Dictionary)

var player: int = 0
var faction: String = ""
## The controller config dict from the match config (§6).
var config: Dictionary = {}


func _init(p_player: int = 0, p_config: Dictionary = {}, p_faction: String = "") -> void:
	player = p_player
	config = p_config
	faction = p_faction


func decide(_obs: Dictionary, _ctx: Dictionary) -> Dictionary:
	return make_decision([{"tool": "wait", "ticks": 20}], "", 0)


## Human-readable description for UIs / traces.
func describe() -> String:
	return String(config.get("type", "controller"))


## Static metadata for trace prompt_meta.
func prompt_meta() -> Dictionary:
	return {"backend": String(config.get("backend", config.get("type", ""))),
		"model": String(config.get("model", config.get("level", "")))}


## Called once before the match (e.g. warm a model). Coroutine-capable.
func prepare() -> Dictionary:
	return {"ok": true}


## Called when the match ends; free sockets / processes.
func shutdown() -> void:
	pass


static func make_decision(commands: Array, thinking: String, latency_ms: int,
		tokens: Dictionary = {}, raw: Variant = null) -> Dictionary:
	var d := {"commands": commands, "thinking": thinking, "latency_ms": latency_ms}
	if not tokens.is_empty():
		d["tokens"] = tokens
	if raw != null:
		d["raw"] = raw
	return d

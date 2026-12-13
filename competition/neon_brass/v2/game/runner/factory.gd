class_name RunnerFactory
extends RefCounted
# Builds the Sim and the per-player Controllers for a match config.
# Real implementations (SIM lane: res://sim/sim.gd, AI lane: res://ai/...) are preferred;
# the dev fakes in runner/dev/ are used when the real ones are missing, or when the config
# says "dev_fakes": true, or the controller type is a dev_* type.

const SIM_PATH := "res://sim/sim.gd"
const FAKE_SIM_PATH := "res://runner/dev/fake_sim.gd"
const FAKE_BOT_PATH := "res://runner/dev/fake_bot.gd"
# Candidate AI-lane factories, tried in order. Each must expose a static method
# create(cfg: Dictionary, player: int) -> Controller   (or make/from_config with same args).
const AI_FACTORY_PATHS := ["res://ai/controller_factory.gd", "res://ai/factory.gd", "res://ai/controllers.gd"]
const AI_FACTORY_METHODS := ["create", "make", "from_config", "create_controller"]

const SCRIPTED_TYPES := ["scripted", "dev_bot", "dev_scripted"]


static func uses_fake_sim(config: Dictionary) -> bool:
	return bool(config.get("dev_fakes", false)) or not ResourceLoader.exists(SIM_PATH)


static func make_sim(config: Dictionary) -> Variant:
	if not uses_fake_sim(config):
		var s: Script = load(SIM_PATH)
		if s != null and s.can_instantiate():
			return s.new(config)
		push_warning("runner: %s failed to load, falling back to dev fake sim" % SIM_PATH)
	return load(FAKE_SIM_PATH).new(config)


static func is_scripted(ccfg: Dictionary) -> bool:
	return str(ccfg.get("type", "")) in SCRIPTED_TYPES


## Returns {"controller": Object, "impl": String (path/class used), "error": String}
static func make_controller(ccfg: Dictionary, player: int, config: Dictionary) -> Dictionary:
	var type := str(ccfg.get("type", "scripted"))
	if type == "human":
		return {"controller": null, "impl": "human", "error": ""}
	if type.begins_with("dev_") or bool(config.get("dev_fakes", false)):
		return {"controller": _fake(ccfg, player), "impl": FAKE_BOT_PATH, "error": ""}
	for path in AI_FACTORY_PATHS:
		if not ResourceLoader.exists(path):
			continue
		var scr: Script = load(path)
		if scr == null:
			continue
		var inst: Variant = null
		for m in AI_FACTORY_METHODS:
			# static methods are callable on the Script resource itself
			if scr.has_method(m) or _script_has_method(scr, m):
				inst = scr.call(m, ccfg, player)
				break
		if inst != null:
			if "player" in inst:
				inst.player = player
			return {"controller": inst, "impl": path, "error": ""}
	# No AI lane factory yet: scripted falls back to the dev bot; llm types emulate latency.
	if type == "scripted":
		push_warning("runner: no AI controller factory found; using dev bot for scripted player %d" % player)
		return {"controller": _fake(ccfg, player), "impl": FAKE_BOT_PATH, "error": ""}
	if type in ["llm", "remote_api"]:
		if bool(config.get("allow_fake_llm", false)):
			var c2 := ccfg.duplicate()
			c2["latency_ms"] = int(ccfg.get("latency_ms", 300))
			return {"controller": _fake(c2, player), "impl": FAKE_BOT_PATH, "error": ""}
		return {"controller": null, "impl": "", "error": "no AI controller factory for type '%s' (AI lane not merged?)" % type}
	return {"controller": null, "impl": "", "error": "unknown controller type '%s'" % type}


static func _script_has_method(scr: Script, m: String) -> bool:
	for info in scr.get_script_method_list():
		if info.get("name", "") == m:
			return true
	return false


static func _fake(ccfg: Dictionary, player: int) -> Object:
	return load(FAKE_BOT_PATH).new(player, ccfg)

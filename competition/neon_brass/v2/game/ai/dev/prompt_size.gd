extends SceneTree
## Prints the rules-only prompts of a ruleset and their size (tokens measured as chars/4).
##   godot --headless --path game -s res://ai/dev/prompt_size.gd -- [--ruleset=v2] [--fixture=v2_mid_game] [--obs=<obs.json>] [--print]
## --obs reads a JSON observation (e.g. one dumped from a real match) instead of a fixture.

const Prompt = preload("res://ai/prompt.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")


func _initialize() -> void:
	var a := {}
	for s in OS.get_cmdline_user_args():
		if s.begins_with("--"):
			var kv := s.substr(2).split("=", true, 1)
			a[kv[0]] = kv[1] if kv.size() > 1 else "true"
	var rs := String(a.get("ruleset", "v2"))
	var sys_native := Prompt.system_prompt_rules(true, false, 12, true, rs)
	var sys_text := Prompt.system_prompt_rules(false, false, 12, true, rs)
	var obs: Dictionary
	if a.has("obs"):
		obs = Fixtures._intify(JSON.parse_string(FileAccess.get_file_as_string(String(a.obs))))
	else:
		obs = Fixtures.load_fixture(String(a.get("fixture", "v2_mid_game" if rs == "v2" else "mid_game")))
	var notes := ["t7000: did: train,gather | PLAN: Hold the natural and finish overclock.",
		"t7100: did: build,attack_move | PLAN: Take the north mast with the infantry."]
	var user := Prompt.user_message_rules(obs, {"tick": int(obs.get("tick", 0)), "max_ticks": 72000}, notes,
		String(obs.get("faction", "hackers")), true)
	if a.has("print"):
		print(sys_native)
		print("\n========== USER ==========\n")
		print(user)
	print("ruleset %s: system (native tools) %d chars = %d tokens; system (text tools) %d chars = %d tokens; user %d chars = %d tokens" % [
		rs, sys_native.length(), sys_native.length() / 4, sys_text.length(), sys_text.length() / 4, user.length(), user.length() / 4])
	quit(0)

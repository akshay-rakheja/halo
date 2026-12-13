class_name Runner
extends RefCounted
# Static entry points for main.gd (UI lane) and runner/cli_main.gd.
#
# main.gd usage (in _ready):
#     if Runner.run_from_args(OS.get_cmdline_user_args()):
#         return   # the runner owns the process now and calls get_tree().quit(code) itself
#
# run_from_args handles: --match (headless), --verify-replay, --replay with --headless.
# It returns false for anything else (menus, rendered matches, rendered replays) so the UI can
# take over; for a rendered match the UI can call Runner.prepare_match(args) to get a set-up
# MatchRunner and drive it with advance_realtime()/tick_once()/submit_human().
#
# Exit codes: 0 ok, 1 usage/config/runtime error, 3 replay hash mismatch.

const U := preload("res://runner/rutil.gd")
const Cli := preload("res://runner/cli.gd")
const MatchRunnerScript := preload("res://runner/match_runner.gd")
const ReplayIOScript := preload("res://runner/replay_io.gd")


static func _all_args(args: PackedStringArray) -> PackedStringArray:
	# Accept args both after `--` (user args) and, for convenience, before it.
	var out := PackedStringArray(args)
	for a in OS.get_cmdline_args():
		if a.begins_with("--match") or a.begins_with("--verify-replay"):
			if not a in out:
				out.append(a)
	return out


static func is_headless() -> bool:
	return DisplayServer.get_name() == "headless"


## Returns true when the runner took over (it will quit the SceneTree when done).
static func run_from_args(args: PackedStringArray = PackedStringArray()) -> bool:
	if args.is_empty():
		args = OS.get_cmdline_user_args()
	var opts := Cli.parse(_all_args(args))
	if opts.has("verify-replay") or (opts.has("replay") and is_headless()):
		_verify_async(str(opts.get("verify-replay", opts.get("replay", ""))))
		return true
	if opts.has("match"):
		var built := Cli.build_config(opts)
		if built["error"] != "":
			_fail(built["error"])
			return true
		var cfg: Dictionary = built["config"]
		if not is_headless() and not bool(cfg.get("headless", true)) and not opts.has("headless-run"):
			return false  # rendered match: UI lane drives it via prepare_match()
		_match_async(cfg)
		return true
	return false


## For rendered play/spectate: build + set up a MatchRunner (no loop started).
## Returns {"runner": MatchRunner or null, "error": String}
static func prepare_match(args: PackedStringArray = PackedStringArray(), config_override: Dictionary = {}) -> Dictionary:
	if args.is_empty():
		args = OS.get_cmdline_user_args()
	var opts := Cli.parse(args)
	var cfg: Dictionary
	if not config_override.is_empty():
		cfg = Cli.apply_overrides(config_override, opts)
	else:
		var built := Cli.build_config(opts)
		if built["error"] != "":
			return {"runner": null, "error": built["error"]}
		cfg = built["config"]
	var r = MatchRunnerScript.new()
	var err: String = r.setup(cfg)
	return {"runner": r if err == "" else null, "error": err}


static func _tree() -> SceneTree:
	return Engine.get_main_loop() as SceneTree


static func _emit(obj: Dictionary) -> void:
	print(JSON.stringify(obj, "", false))


static func _fail(msg: String, code: int = 1) -> void:
	printerr("runner error: " + msg)
	_emit({"error": msg})
	_tree().quit(code)


static func _match_async(cfg: Dictionary) -> void:
	# The fast-mode loop never yields except while an async (LLM) call is in flight; during
	# those waits, sleep between engine frames instead of spinning a core (adds <=2 ms polling).
	OS.low_processor_usage_mode = true
	OS.low_processor_usage_mode_sleep_usec = 2000
	for p in cfg.get("players", []):
		if str(p.get("controller", {}).get("type", "")) == "human":
			push_warning("runner: headless match with a human player; that player will issue no commands")
	var r = MatchRunnerScript.new()
	var err: String = r.setup(cfg)
	if err != "":
		_fail(err)
		return
	var summary: Dictionary = await r.run_headless()
	_emit(summary)
	_tree().quit(0)


static func _verify_async(path: String) -> void:
	# one frame so the tree is fully up (and to keep this a coroutine like _match_async)
	await _tree().process_frame
	var res := ReplayIOScript.verify(path)
	_emit(res)
	_tree().quit(0 if res.get("ok", false) else (1 if res.has("error") else 3))

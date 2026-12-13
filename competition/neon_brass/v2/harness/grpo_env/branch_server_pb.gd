extends SceneTree
## The GRPO branch server (runner/branch_server.gd) with playback sources (branch_playback.gd): matches whose model
## seat is played back from its trace, as well as scripted-vs-scripted ones (handled exactly as branch_server.gd does).
## Same protocol, plus {"cmd": "state", ...} for build_pool_pb.py. Run from the game dir with this file beside it:
##
##   godot --headless --path game -s res://../harness/grpo_env/branch_server_pb.gd
##
## branch_client.py starts it instead of branch_server.gd when NB_BRANCH_SERVER names it (branch_service.py
## --server-script does that for the service's processes).

const Core := preload("branch_playback.gd")

var core: Variant


func _initialize() -> void:
	if OS.get_environment("NB_GIT_SHA") == "":
		OS.set_environment("NB_GIT_SHA", "branch_server")
	core = Core.new()
	var cap := OS.get_environment("NB_BRANCH_SNAPSHOTS")
	if cap.is_valid_int():
		core.max_snapshots = maxi(1, int(cap))
	_loop.call_deferred()


func _emit(d: Dictionary) -> void:
	print(JSON.stringify(d, "", false))


func _loop() -> void:
	_emit({"type": "ready", "engine": Engine.get_version_info().get("string", ""), "pid": OS.get_process_id(),
		"playback": true})
	while true:
		var line := OS.read_string_from_stdin(1 << 24).strip_edges()
		if line == "":
			break
		var req: Variant = JSON.parse_string(line)
		if not (req is Dictionary):
			_emit({"id": null, "error": "bad json"})
			continue
		var cmd := str(req.get("cmd", ""))
		if cmd == "quit":
			_emit({"id": req.get("id"), "bye": true})
			break
		if cmd == "ping":
			_emit({"id": req.get("id"), "pong": true, "stats": core.stats})
			continue
		if cmd == "clear":
			core.clear_cache()
			_emit({"id": req.get("id"), "cleared": true})
			continue
		var resp: Dictionary = await core.handle(req)
		_emit(resp)
	quit(0)

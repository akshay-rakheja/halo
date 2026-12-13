extends SceneTree
## GRPO branch server: scores one LLM move by restoring a scripted-vs-scripted match to a decision
## point, applying the move for one seat, and playing on with the scripted bots.
##
##   godot --headless --path game -s res://runner/branch_server.gd
##
## Protocol: one JSON object per line on stdin, one JSON object per line on stdout. Godot may print
## its own banner/warnings; clients should ignore stdout lines that are not JSON objects with an
## "id" or "type" key. The first protocol line is {"type": "ready", ...}. A blank line or EOF stops
## the server. Requests and responses: docs/grpo_env.md. Special requests:
##   {"id": .., "cmd": "ping"}   -> {"id", "pong": true, "stats"}
##   {"id": .., "cmd": "clear"}  -> drops the snapshot cache
##   {"id": .., "cmd": "quit"}

const Core := preload("res://runner/branch_core.gd")

var core: Variant


func _initialize() -> void:
	# The trace writer asks git for a sha on every runner setup; a fixed value avoids a subprocess.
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
	_emit({"type": "ready", "engine": Engine.get_version_info().get("string", ""), "pid": OS.get_process_id()})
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

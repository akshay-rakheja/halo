extends SceneTree
## LLM smoke check: one real decision against a fixture observation.
##   godot --headless --path game -s res://ai/dev/llm_smoke.gd -- --backend=ollama --model=qwen2.5:7b-instruct
## Options:
##   --backend=ollama|llama_server|mlx|openai_compat|remote_api   --model=NAME   --base_url=URL
##   --provider=anthropic|openai (remote_api)   --api_key_env=VAR
##   --fixture=early_game|mid_game|under_attack (default mid_game)   --faction=hackers|suits
##   --runs=N (default 1; later runs include rolling notes)   --max_think_ms=N (default 60000)
##   --think=true|false (ollama)   --native_tools=true|false (force)   --json (print the decision JSON)
##   --detect (list backends + catalog and exit)
##   --pull=<catalog id or ollama tag> (ollama /api/pull with progress)
##   --download=<catalog id> (resumable GGUF download to user://models/)  --serve (then spawn llama-server and smoke it)
##   --min-free-gb=N (pull/download: free space that must remain afterwards; default 2)
## Exit: 0 = got >= 1 valid command each run, 2 = model answered but no valid command, 1 = backend error.

const Factory = preload("res://ai/controller_factory.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")
const Tools = preload("res://ai/tools.gd")
const Catalog = preload("res://ai/model_catalog.gd")
const Downloader = preload("res://ai/model_downloader.gd")

var frames := 0


func _initialize() -> void:
	process_frame.connect(func(): frames += 1)
	_main.call_deferred()


static func args() -> Dictionary:
	var out := {}
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--"):
			var kv := a.substr(2).split("=", true, 1)
			out[kv[0]] = kv[1] if kv.size() > 1 else "true"
	return out


static func _bool(v: Variant) -> bool:
	return String(v).to_lower() in ["1", "true", "yes", "on"]


func _main() -> void:
	var a := args()
	var code := 0
	if a.has("detect"):
		code = await _detect()
	elif a.has("pull"):
		code = await _pull(String(a.pull), a)
	elif a.has("download"):
		code = await _download(a)
	else:
		code = await _smoke(a, {})
	quit(code)


func _detect() -> int:
	var d = Downloader.new()
	var b: Dictionary = await d.detect_backends()
	print(JSON.stringify(b, "  "))
	var cat = Catalog.new()
	print("catalog (fits %.0f GB RAM):" % Catalog.system_ram_gb())
	for e in cat.recommended():
		var have := ""
		if e.has("ollama") and b.ollama.models.has(e.ollama):
			have = " [ollama: installed]"
		if cat.is_downloaded(e):
			have += " [gguf: downloaded]"
		print("  %-26s %-50s %5.2f GB  ram>=%d  %s%s" % [e.id, e.display_name, e.size_gb, e.ram_gb, ",".join(PackedStringArray(e.backends)), have])
	return 0


func _pull(id: String, a: Dictionary = {}) -> int:
	var cat = Catalog.new()
	var e: Dictionary = cat.find(id)
	var tag: String = String(e.get("ollama", id)) if not e.is_empty() else id
	var d = Downloader.new()
	if a.has("min-free-gb"):
		d.min_free_after = int(float(a["min-free-gb"]) * 1e9)
	var last := [0]
	d.progress.connect(func(_i, done, total, status):
		var now := Time.get_ticks_msec()
		if now - last[0] > 1000:
			last[0] = now
			print("  %s %s %s" % [status, _mb(done), ("/ " + _mb(total)) if total > 0 else ""]))
	var t0 := Time.get_ticks_msec()
	var r: Dictionary = await d.ollama_pull(tag, 3600000, int(float(e.get("size_gb", 0)) * 1e9) if not e.is_empty() else 0)
	print(JSON.stringify({"pull": tag, "ok": r.ok, "error": r.error, "wall_ms": Time.get_ticks_msec() - t0, "frames": frames}))
	return 0 if r.ok else 1


func _download(a: Dictionary) -> int:
	var cat = Catalog.new()
	var e: Dictionary = cat.find(String(a.download))
	if e.is_empty():
		print(JSON.stringify({"error": "unknown catalog id " + String(a.download)}))
		return 1
	var d = Downloader.new()
	if a.has("min-free-gb"):
		d.min_free_after = int(float(a["min-free-gb"]) * 1e9)
	var last := [0]
	d.progress.connect(func(_i, done, total, status):
		var now := Time.get_ticks_msec()
		if now - last[0] > 2000:
			last[0] = now
			print("  %s %s / %s" % [status, _mb(done), _mb(total)]))
	var t0 := Time.get_ticks_msec()
	var r: Dictionary = await d.download_gguf(e)
	print(JSON.stringify({"download": e.id, "ok": r.ok, "error": r.get("error", ""), "path": r.get("path", ""),
		"abs_path": ProjectSettings.globalize_path(String(r.get("path", ""))), "wall_ms": Time.get_ticks_msec() - t0}))
	if not r.ok or not a.has("serve"):
		return 0 if r.ok else 1
	var s: Dictionary = await d.spawn_llama_server(r.path)
	print(JSON.stringify({"llama_server": s}))
	if not s.ok:
		return 1
	var code := await _smoke({"backend": "llama_server", "base_url": s.base_url, "model": e.id,
		"fixture": a.get("fixture", "mid_game"), "max_think_ms": a.get("max_think_ms", "60000")}, {})
	d.stop_spawned()
	return code


static func _mb(n: int) -> String:
	return "%.1f MB" % (n / 1048576.0)


func _smoke(a: Dictionary, _extra: Dictionary) -> int:
	var backend := String(a.get("backend", "ollama"))
	var cfg := {"type": "remote_api" if backend == "remote_api" else "llm", "backend": backend,
		"model": String(a.get("model", "qwen2.5:7b-instruct" if backend == "ollama" else "")),
		"max_think_ms": int(a.get("max_think_ms", "60000"))}
	for k in ["base_url", "provider", "api_key_env", "effort"]:
		if a.has(k):
			cfg[k] = a[k]
	if a.has("think"):
		cfg["think"] = _bool(a.think)
	if a.has("native_tools"):
		cfg["native_tools"] = _bool(a.native_tools)
	var obs: Dictionary = Fixtures.load_fixture(String(a.get("fixture", "mid_game")))
	var faction := String(a.get("faction", obs.get("faction", "hackers")))
	obs["faction"] = faction
	var ctl = Factory.create(cfg, 0, faction)
	var probe: Dictionary = await ctl.prepare()
	print("probe: ", JSON.stringify(probe))
	if not probe.get("ok", false):
		print(JSON.stringify({"ok": false, "error": probe.get("error", "probe failed")}))
		return 1
	var parts := [0, 0]
	ctl.thinking_partial.connect(func(_p, t):
		parts[0] += 1
		parts[1] = t.length())
	var runs := int(a.get("runs", "1"))
	var code := 0
	var known := _known_ids(obs)
	for i in runs:
		var f0 := frames
		var d: Dictionary = await ctl.decide(obs, {"tick": int(obs.tick), "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fast"})
		var valid := 0
		var bad_refs := 0
		for c in d.commands:
			if c.tool in ["wait", "note"]:
				continue
			valid += 1
			for k in ["units"]:
				for id in c.get(k, []):
					if known.get(int(id), "") != "own":
						bad_refs += 1
			for k in ["unit", "building"]:
				if typeof(c.get(k)) == TYPE_INT and known.get(int(c[k]), "") != "own":
					bad_refs += 1
			if c.has("target") and known.get(int(c.target), "") != "enemy":
				bad_refs += 1
			if c.has("node") and known.get(int(c.node), "") != "res":
				bad_refs += 1
		var raw: Dictionary = d.get("raw", {})
		var summary := {
			"run": i + 1, "backend": raw.get("backend", ""), "model": raw.get("model", ""),
			"ok": raw.get("ok", false), "error": raw.get("error", ""), "timed_out": raw.get("timed_out", false),
			"latency_ms": d.latency_ms, "first_token_ms": raw.get("first_token_ms", -1),
			"cost_ticks": int(ceil(d.latency_ms / 50.0)), "tokens": d.get("tokens", {}),
			"native_tools": raw.get("native_tools", false), "parser": raw.get("parser", ""),
			"valid_commands": valid, "rejected": raw.get("rejected", []).size(), "dropped": raw.get("dropped", 0),
			"bad_id_refs": bad_refs, "thinking_chars": d.thinking.length(), "stream_updates": parts[0],
			"frames_during_call": frames - f0, "notes": raw.get("notes", []),
		}
		print(JSON.stringify(summary))
		print("thinking: ", d.thinking.substr(0, 600).replace("\n", " "))
		for c in d.commands:
			print("  cmd ", JSON.stringify(c))
		for r in raw.get("rejected", []):
			print("  rejected ", JSON.stringify(r))
		if a.has("json"):
			print(JSON.stringify(d))
		if not raw.get("ok", false) and valid == 0:
			code = 1
		elif valid == 0 and code == 0:
			code = 2
		parts[0] = 0
	return code


static func _known_ids(obs: Dictionary) -> Dictionary:
	var ids := {}
	var own: Dictionary = obs.own
	if own.hq != null:
		ids[int(own.hq.id)] = "own"
	for b in own.buildings:
		ids[int(b.id)] = "own"
	for u in own.units:
		ids[int(u.id)] = "own"
	for e in obs.visible_enemies:
		ids[int(e.id)] = "enemy"
	for r in obs.visible_resources:
		ids[int(r.id)] = "res"
	return ids

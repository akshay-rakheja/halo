class_name RunnerCli
extends RefCounted
# CLI parsing for spec §7 (`godot --path game [--headless] -- <args>`).
#
#   --match=<config.json | default>     run a match (default = built-in scripted-vs-scripted config)
#   --verify-replay=<replay.json>       headless determinism check: re-run replay, compare final_hash
#   --replay=<replay.json>              (rendered playback is the UI lane's; headless => verify)
# Overrides applied on top of the config:
#   --seed=N --speed=F --time-mode=realtime|fast|fixed --max-ticks=N --fixed-latency=N
#   --p0=<controller> --p1=<controller>   JSON object, or shorthand:
#        scripted[:easy|normal|hard] | human | dev_bot | dev_llm[:latency_ms]
#        llm:<backend>:<model...>       e.g. llm:ollama:qwen2.5:7b-instruct
#        remote_api:<model>
#   --f0=hackers|suits --f1=...   --trace=<path> --replay-out=<path> --match-id=<id>
#   --map=<res://...json | name | pool> --dev (force dev fake sim + bots) --allow-fake-llm
#   --ruleset=v1|v2   (docs/spec-v2.md §1; v1 removes the key, since a v1 config carries none)

const U := preload("res://runner/rutil.gd")


static func parse(args: PackedStringArray) -> Dictionary:
	var out := {}
	for a in args:
		if not a.begins_with("--"):
			continue
		var body := a.substr(2)
		var eq := body.find("=")
		if eq == -1:
			out[body] = true
		else:
			out[body.substr(0, eq)] = body.substr(eq + 1)
	return out


static func default_config() -> Dictionary:
	return {
		"seed": 1234,
		"map": "res://data/maps/district_one.json",
		"max_ticks": 72000,
		"players": [
			{"faction": "hackers", "controller": {"type": "scripted", "level": "normal"}},
			{"faction": "suits", "controller": {"type": "scripted", "level": "normal"}},
		],
		"time_mode": "fast",
		"speed": 1.0,
		"fixed_latency_ticks": 0,
		"trace_path": "traces/run_default.jsonl",
		"replay_path": "recordings/run_default.replay.json",
		"headless": true,
	}


static func controller_from_shorthand(s: String) -> Dictionary:
	var st := s.strip_edges()
	if st.begins_with("{"):
		var v: Variant = JSON.parse_string(st)
		return U.normalize(v) if v is Dictionary else {"type": "invalid", "raw": s}
	var parts := st.split(":")
	var type := parts[0]
	match type:
		"scripted":
			return {"type": "scripted", "level": parts[1] if parts.size() > 1 else "normal"}
		"dev_llm":
			return {"type": "dev_llm", "latency_ms": int(parts[1]) if parts.size() > 1 else 300}
		"llm":
			var backend := parts[1] if parts.size() > 1 else "ollama"
			var model := ":".join(parts.slice(2)) if parts.size() > 2 else "qwen2.5:7b-instruct"
			return {"type": "llm", "backend": backend, "model": model}
		"remote_api":
			return {"type": "remote_api", "model": ":".join(parts.slice(1))}
	return {"type": type}


## Returns {"config": Dictionary, "error": String}
static func build_config(opts: Dictionary) -> Dictionary:
	var src := str(opts.get("match", "default"))
	var cfg: Dictionary
	if src == "default" or src == "true" or src == "":
		cfg = default_config()
	else:
		var v: Variant = U.read_json(src)
		if not (v is Dictionary):
			return {"config": {}, "error": "cannot read match config '%s' (resolved %s)" % [src, U.resolve_path(src)]}
		cfg = v
	cfg = apply_overrides(cfg, opts)
	return {"config": cfg, "error": ""}


static func apply_overrides(cfg_in: Dictionary, opts: Dictionary) -> Dictionary:
	var cfg: Dictionary = cfg_in.duplicate(true)
	if opts.has("seed"):
		cfg["seed"] = int(opts["seed"])
	if opts.has("speed"):
		cfg["speed"] = float(opts["speed"])
	if opts.has("time-mode"):
		cfg["time_mode"] = str(opts["time-mode"])
	if opts.has("max-ticks"):
		cfg["max_ticks"] = int(opts["max-ticks"])
	if opts.has("fixed-latency"):
		cfg["fixed_latency_ticks"] = int(opts["fixed-latency"])
	if opts.has("trace"):
		cfg["trace_path"] = str(opts["trace"])
	if opts.has("replay-out"):
		cfg["replay_path"] = str(opts["replay-out"])
	if opts.has("match-id"):
		cfg["match_id"] = str(opts["match-id"])
	if opts.has("map"):
		cfg["map"] = str(opts["map"])
	if opts.has("ruleset"):
		# MatchRunner.setup rejects anything but v1/v2. v1 is the default, so it leaves the config without the key.
		var rs := str(opts["ruleset"])
		if rs == "v1":
			cfg.erase("ruleset")
		else:
			cfg["ruleset"] = rs
	if opts.has("dev"):
		cfg["dev_fakes"] = true
	if opts.has("allow-fake-llm"):
		cfg["allow_fake_llm"] = true
	var players: Array = cfg.get("players", [])
	while players.size() < 2:
		players.append({"faction": "hackers" if players.is_empty() else "suits", "controller": {"type": "scripted"}})
	for i in range(2):
		if opts.has("p%d" % i):
			players[i]["controller"] = controller_from_shorthand(str(opts["p%d" % i]))
		if opts.has("f%d" % i):
			players[i]["faction"] = str(opts["f%d" % i])
	cfg["players"] = players
	return cfg

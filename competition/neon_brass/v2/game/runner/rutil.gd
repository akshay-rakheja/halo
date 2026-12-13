class_name RunnerUtil
extends RefCounted
# Shared helpers for the runner: JSON canonicalisation, file IO, path resolution.
# Everything here is static. Other runner scripts preload this file (no reliance on the
# class_name cache, so `-s` scripts work in a fresh clone).

const TICK_MS := 50
# Keys whose values are floats in the §5 command schema (except for `build`, where x/y are ints).
const FLOAT_KEYS := ["x", "y"]
# Rulesets a match config may name (docs/spec-v2.md §1). A config without "ruleset" is v1.
const RULESETS := ["v1", "v2"]


## The config's ruleset ("v1" when the key is missing).
static func ruleset_of(config: Dictionary) -> String:
	return str(config.get("ruleset", "v1"))


## Name of the map the sim actually loaded (spec-v2 §1: a v2 config may leave the map to the sim, or say
## "pool"). Prefers a sim accessor, then the sim's `map_name` property, then observe(0).map.name.
static func sim_map_name(sim: Variant) -> String:
	if sim == null:
		return ""
	if sim.has_method("map_name"):
		return str(sim.map_name())
	if "map_name" in sim:
		return str(sim.get("map_name"))
	var o: Variant = sim.observe(0)
	if o is Dictionary and o.get("map") is Dictionary:
		return str(o["map"].get("name", ""))
	return ""


## Godot's JSON parser yields floats for every number. Convert integral floats to ints,
## recursively, so configs and commands round-trip identically (live run == replay).
static func normalize(v: Variant) -> Variant:
	match typeof(v):
		TYPE_FLOAT:
			var f: float = v
			if is_finite(f) and f == floorf(f) and absf(f) < 9.0e15:
				return int(f)
			return f
		TYPE_DICTIONARY:
			var out := {}
			for k in v:
				out[k] = normalize(v[k])
			return out
		TYPE_ARRAY:
			var arr: Array = []
			for x in v:
				arr.append(normalize(x))
			return arr
	return v


## Canonical form of a §5 command: JSON round-trip, integral floats -> int, except x/y which
## are floats for every tool but `build` (spec §5: build takes int tile coords).
static func canon_cmd(cmd: Variant) -> Dictionary:
	if not (cmd is Dictionary):
		return {"tool": "", "_invalid": str(cmd)}
	var parsed: Variant = JSON.parse_string(JSON.stringify(cmd))
	if not (parsed is Dictionary):
		return {"tool": "", "_invalid": str(cmd)}
	var c: Dictionary = normalize(parsed)
	var is_build := str(c.get("tool", "")) == "build"
	for k in FLOAT_KEYS:
		if c.has(k) and (c[k] is int or c[k] is float):
			c[k] = int(c[k]) if is_build else float(c[k])
	return c


static func repo_root() -> String:
	# game/ is the Godot project; the repo root is its parent.
	return ProjectSettings.globalize_path("res://").trim_suffix("/").get_base_dir()


## Resolve an output/input path: res:// and user:// are globalised, absolute paths kept,
## relative paths are taken relative to $NB_OUT_ROOT or else the repo root.
static func resolve_path(p: String) -> String:
	if p == "":
		return ""
	if p.begins_with("res://") or p.begins_with("user://"):
		return ProjectSettings.globalize_path(p)
	if p.is_absolute_path():
		return p
	var root := OS.get_environment("NB_OUT_ROOT")
	if root == "":
		root = repo_root()
	return root.path_join(p).simplify_path()


static func ensure_dir_for(path: String) -> void:
	var d := path.get_base_dir()
	if d != "" and not DirAccess.dir_exists_absolute(d):
		DirAccess.make_dir_recursive_absolute(d)


static func read_json(path: String) -> Variant:
	var p := path if (path.begins_with("res://") or path.begins_with("user://")) else resolve_path(path)
	if not FileAccess.file_exists(p):
		return null
	var txt := FileAccess.get_file_as_string(p)
	var v: Variant = JSON.parse_string(txt)
	return normalize(v) if v != null else null


static func write_json(path: String, data: Variant, indent: String = "") -> bool:
	ensure_dir_for(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		push_error("runner: cannot write %s (%s)" % [path, error_string(FileAccess.get_open_error())])
		return false
	f.store_string(JSON.stringify(data, indent, false))
	f.store_string("\n")
	f.close()
	return true


static func hex64(h: int) -> String:
	return "%016x" % h


static func cost_ticks_for(latency_ms: int) -> int:
	return int(ceil(float(latency_ms) / float(TICK_MS)))


static func git_sha() -> String:
	var env := OS.get_environment("NB_GIT_SHA")
	if env != "":
		return env
	var out: Array = []
	var code := OS.execute("git", ["-C", repo_root(), "rev-parse", "HEAD"], out, true)
	if code == 0 and not out.is_empty():
		return str(out[0]).strip_edges()
	return "unknown"

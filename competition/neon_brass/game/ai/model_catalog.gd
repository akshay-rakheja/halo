class_name AiModelCatalog
extends RefCounted
## Model picker backend. Reads res://ai/data/model_catalog.json.
## Entry fields: id, display_name, family, params, backends[], size_gb, ram_gb,
##   ollama (tag)?, hf {repo, file, files[], size_bytes}?, native_tools_ollama, thinking,
##   license, notes?, recommended?, fine_tuned?, placeholder?, base_model?
## Top level: "default" names the entry new players should start with (benchmarked in docs/ai.md).
## GGUF downloads live in user://models/ (never in the repo).

const CATALOG_PATH := "res://ai/data/model_catalog.json"
const MODELS_DIR := "user://models"
## GGUF files (or symlinks to them) dropped here show up in the picker as llama-server models,
## so models already on disk elsewhere can be used without copying:
##   ln -s /path/to/model.gguf "<user data>/models/local/"
const LOCAL_DIR := "user://models/local"
const DEFAULT_URLS := {
	"ollama": "http://127.0.0.1:11434",
	"llama_server": "http://127.0.0.1:8080",
	"mlx": "http://127.0.0.1:8081",
	"openai_compat": "http://127.0.0.1:8000",
}

var _data: Dictionary = {}


func _init(path: String = CATALOG_PATH) -> void:
	var j := JSON.new()
	if FileAccess.file_exists(path) and j.parse(FileAccess.get_file_as_string(path)) == OK:
		_data = j.data
	else:
		push_warning("model catalog missing or invalid: " + path)
		_data = {"models": []}


func entries() -> Array:
	return _data.get("models", [])


func find(id: String) -> Dictionary:
	for e in entries():
		if e.id == id or e.get("ollama", "") == id:
			return e
	return {}


## The catalog's default model (top-level "default"; falls back to the first recommended entry).
func default_entry() -> Dictionary:
	var e := find(String(_data.get("default", "")))
	if not e.is_empty():
		return e
	for x in entries():
		if x.get("recommended", false):
			return x
	return {}


## Entries that fit in `ram_gb` (default: this machine's physical RAM), real models first.
func recommended(ram_gb: float = -1.0) -> Array:
	if ram_gb < 0:
		ram_gb = system_ram_gb()
	var out := entries().filter(func(e): return float(e.ram_gb) <= ram_gb)
	out.sort_custom(func(a, b):
		if a.get("placeholder", false) != b.get("placeholder", false):
			return not a.get("placeholder", false)
		var da: bool = a.id == _data.get("default", "")
		var db: bool = b.id == _data.get("default", "")
		if da != db:
			return da
		if a.get("recommended", false) != b.get("recommended", false):
			return a.get("recommended", false)
		return float(a.size_gb) < float(b.size_gb))
	return out


static func system_ram_gb() -> float:
	var mi := OS.get_memory_info()
	return float(mi.get("physical", 0)) / 1073741824.0


static func _slug(repo: String) -> String:
	return repo.replace("/", "__")


## Entries for the GGUF files in LOCAL_DIR (symlinks followed): {id: "local:<file>", local_path, ...}.
static func local_ggufs(dir: String = LOCAL_DIR) -> Array:
	var out: Array = []
	var d := DirAccess.open(dir)
	if d == null:
		return out
	var files := Array(d.get_files())
	files.sort()
	for f in files:
		if not String(f).to_lower().ends_with(".gguf"):
			continue
		var path := dir.path_join(f)
		var fa := FileAccess.open(path, FileAccess.READ)
		if fa == null:
			continue   # dangling symlink
		var gb := fa.get_length() / 1e9
		fa.close()
		out.append({"id": "local:" + String(f), "display_name": String(f).get_basename(), "local": true,
			"local_path": path, "backends": ["llama_server"], "size_gb": snappedf(gb, 0.01),
			"ram_gb": ceilf(gb * 1.5 + 1.0), "license": "see the model's card",
			"notes": "Local file in %s (no download). The game starts llama-server with it." % dir})
	return out


func _find_local(id: String) -> Dictionary:
	for e in local_ggufs():
		if e.id == id:
			return e
	return {}


## user:// path of the (first) GGUF file for an entry.
func local_gguf_path(entry: Dictionary) -> String:
	if entry.has("local_path"):
		return String(entry.local_path)
	if not entry.has("hf"):
		return ""
	return "%s/%s/%s" % [MODELS_DIR, _slug(entry.hf.repo), entry.hf.file]


func is_downloaded(entry: Dictionary) -> bool:
	if entry.has("local_path"):
		return FileAccess.file_exists(String(entry.local_path))
	if not entry.has("hf"):
		return false
	for f in entry.hf.get("files", [entry.hf.file]):
		if not FileAccess.file_exists("%s/%s/%s" % [MODELS_DIR, _slug(entry.hf.repo), f]):
			return false
	return true


## §6 controller dict for an entry on a backend.
func controller_config(id: String, backend: String = "ollama", base_url: String = "") -> Dictionary:
	var e := find(id)
	if e.is_empty() and id.begins_with("local:"):
		e = _find_local(id)
	if e.is_empty():
		return {}
	var cfg := {"type": "llm", "backend": backend, "base_url": base_url if base_url != "" else DEFAULT_URLS.get(backend, "")}
	match backend:
		"ollama":
			cfg["model"] = String(e.get("ollama", id))
		_:
			# llama-server serves whatever it loaded; the model name is informational.
			cfg["model"] = String(e.hf.file).get_basename() if e.has("hf") else String(e.get("display_name", id))
	return cfg

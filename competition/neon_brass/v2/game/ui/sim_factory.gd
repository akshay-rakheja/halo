class_name SimFactory
extends RefCounted
## Small helpers between the UI and other lanes' data: map JSON for the renderer and
## the AI lane's model catalog (res://ai/model_catalog.gd) for the match-setup picker.
## Sims and controllers are built by the runner (runner/factory.gd, ai/controller_factory.gd).

const DEFAULT_MAP := "res://data/maps/district_one.json"

## Resolve a §6 "map" value the same way Sim._init does (name, file name or path).
static func map_path(m: Variant) -> String:
	var path := str(m if m != null else DEFAULT_MAP)
	if not path.begins_with("res://") and not path.begins_with("user://") and not path.begins_with("/"):
		path = "res://data/maps/" + path + ("" if path.ends_with(".json") else ".json")
	return path

## Map JSON for rendering: the dict the sim loaded, else the file named in config.
static func load_map(config: Dictionary, sim: Object = null) -> Dictionary:
	if sim and "_map_data" in sim and sim._map_data is Dictionary and not sim._map_data.is_empty():
		return sim._map_data
	var m = config.get("map", DEFAULT_MAP)
	if m is Dictionary:
		return m
	var d = JSON.parse_string(FileAccess.get_file_as_string(map_path(m))) if FileAccess.file_exists(map_path(m)) else null
	if d is Dictionary:
		return d
	push_warning("[ui] map %s not found" % str(m))
	return {"name": "empty", "width": 64, "height": 64, "tiles": [], "starts": [{"x": 8, "y": 8}, {"x": 56, "y": 56}], "resources": []}

## Picker rows: one per (catalog model, backend) pair, recommended + fitting first.
## Each row: {label, note, controller: §6 dict}. Placeholder (not yet trained) models last.
static func model_choices() -> Array:
	var out: Array = []
	var cat := AiModelCatalog.new()
	var ram := AiModelCatalog.system_ram_gb()
	var models: Array = cat.entries().duplicate()
	models.sort_custom(func(a, b):
		var ka := [1 if a.get("placeholder", false) else 0, 1 if float(a.get("ram_gb", 0)) > ram and ram > 0 else 0, 0 if a.get("recommended", false) else 1]
		var kb := [1 if b.get("placeholder", false) else 0, 1 if float(b.get("ram_gb", 0)) > ram and ram > 0 else 0, 0 if b.get("recommended", false) else 1]
		return ka < kb)
	for e in models:
		for be in e.get("backends", ["ollama"]):
			var cc: Dictionary = cat.controller_config(str(e.id), str(be))
			if cc.is_empty():
				continue
			var tags: PackedStringArray = []
			if e.get("recommended", false):
				tags.append("recommended")
			if e.get("placeholder", false):
				tags.append("placeholder")
			if ram > 0 and float(e.get("ram_gb", 0)) > ram:
				tags.append("needs %d GB RAM" % int(e.ram_gb))
			if be != "ollama" and e.has("hf"):
				tags.append("downloaded" if cat.is_downloaded(e) else "not downloaded")
			var label := "%s · %s" % [str(e.get("display_name", e.id)), str(be).replace("_", "-")]
			var note := "%s @ %s · %.1f GB · %s" % [str(cc.get("model", "")), str(cc.get("base_url", "")), float(e.get("size_gb", 0)), str(e.get("license", ""))]
			if not tags.is_empty():
				note += "  [" + ", ".join(tags) + "]"
			if e.has("notes"):
				note += "\n" + str(e.notes)
			out.append({"label": label, "note": note, "controller": cc, "entry": e, "backend": str(be)})
	# GGUF files linked into user://models/local (models already on disk, no download).
	for e in AiModelCatalog.local_ggufs():
		var cc: Dictionary = cat.controller_config(str(e.id), "llama_server")
		out.append({"label": "%s · llama-server (local file)" % str(e.display_name),
			"note": "%s · %.1f GB · %s" % [ProjectSettings.globalize_path(str(e.local_path)), float(e.size_gb), str(e.notes)],
			"controller": cc, "entry": e, "backend": "llama_server"})
	return out

## A city map for decorative backdrops (menu).
static func backdrop_map() -> Dictionary:
	return load_map({"map": DEFAULT_MAP})

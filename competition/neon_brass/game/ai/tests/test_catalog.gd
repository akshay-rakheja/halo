extends RefCounted

const Catalog = preload("res://ai/model_catalog.gd")


func run(t) -> bool:
	var cat = Catalog.new()
	var entries: Array = cat.entries()
	t.check(entries.size() >= 8, "catalog has entries (%d)" % entries.size())
	var ids := {}
	for e in entries:
		t.check(not ids.has(e.id), "unique id " + e.id)
		ids[e.id] = true
		t.check(e.has("display_name") and e.has("backends") and e.has("size_gb") and e.has("ram_gb"), "fields " + e.id)
		t.check(e.has("ollama") or e.has("hf"), "has a source " + e.id)
		if e.has("hf"):
			t.check(String(e.hf.file).ends_with(".gguf"), "gguf file " + e.id)
	var ft: Array = entries.filter(func(e): return e.get("fine_tuned", false))
	t.check(not ft.is_empty(), "fine-tuned placeholder entries present")
	for e in ft:
		t.check(e.get("placeholder", false) and String(e.hf.repo).contains("TODO"), "fine-tuned entry clearly TODO: " + e.id)
	t.check(cat.find("qwen2.5-7b-instruct").get("ollama", "") == "qwen2.5:7b-instruct", "find by id")
	var cfg: Dictionary = cat.controller_config("gemma3-4b", "ollama")
	t.eq(cfg, {"type": "llm", "backend": "ollama", "model": "gemma3:4b", "base_url": "http://127.0.0.1:11434"}, "controller config from catalog")
	t.check(cat.local_gguf_path(cat.find("qwen3-1.7b")).begins_with("user://models/"), "downloads go to user://models/")
	t.eq(cat.default_entry().get("id", ""), "qwen3-1.7b", "default model is qwen3-1.7b")
	t.check(cat.default_entry().get("recommended", false), "default model is recommended")
	t.eq(entries.filter(func(e): return e.get("recommended", false)).size(), 1, "exactly one recommended entry")
	t.eq(cat.recommended(8)[0].id, "qwen3-1.7b", "default sorts first")
	t.check(cat.recommended(8).all(func(e): return e.ram_gb <= 8), "recommended filters by RAM")
	return true

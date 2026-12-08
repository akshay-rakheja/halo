extends RefCounted
## Model downloader disk-space guard (#26): refuse when the disk would drop under the margin,
## abort when it falls under the floor mid-download, and remove partial files on a space
## failure. Offline: uses the in-process mock server and a temp Ollama store.

const Downloader = preload("res://ai/model_downloader.gd")
const Catalog = preload("res://ai/model_catalog.gd")
const Mock = preload("res://ai/tests/mock_llm_server.gd")

const HUGE := 1 << 62


func _entry(size_bytes: int) -> Dictionary:
	return {"id": "space-test", "hf": {"repo": "test-org/space-test", "file": "m.gguf", "files": ["m.gguf"], "size_bytes": size_bytes}}


func _dir() -> String:
	return "%s/%s" % [Catalog.MODELS_DIR, Catalog._slug("test-org/space-test")]


func _write(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


func _cleanup() -> void:
	var abs_dir := ProjectSettings.globalize_path(_dir())
	for f in ["m.gguf", "m.gguf.part"]:
		if FileAccess.file_exists(abs_dir.path_join(f)):
			DirAccess.remove_absolute(abs_dir.path_join(f))
	DirAccess.remove_absolute(abs_dir)


func run(t) -> bool:
	var d = Downloader.new()
	# --- free space and the margin check
	var free: int = Downloader.free_bytes("user://")
	t.check(free > 0, "free_bytes(user://) > 0 (%d)" % free)
	t.check(Downloader.free_bytes(ProjectSettings.globalize_path("user://models/does/not/exist")) == free, "free_bytes walks up to an existing dir")
	t.check(d.check_space(1 << 20, "user://").ok, "1 MB fits")
	var big: Dictionary = d.check_space(HUGE, "user://")
	t.check(not big.ok and String(big.error).contains("not enough disk space") and String(big.error).contains("safety margin"), "huge download refused: " + String(big.error))
	t.check(not d.check_space(maxi(free - d.min_free_after + (1 << 20), 0), "user://").ok, "refused when it would leave less than the margin")

	# --- GGUF: refused up front, stale .part removed, no network touched
	_cleanup()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_dir()))
	_write(_dir() + "/m.gguf.part", "partial")
	d.hf_base = "http://127.0.0.1:9"  # would fail loudly if contacted
	var r: Dictionary = await d.download_gguf(_entry(HUGE))
	t.check(not r.ok and r.get("no_space", false), "gguf refused for space")
	t.check(String(r.error).contains("removed 1 partial"), "refusal reports removed partials: " + String(r.error))
	t.check(not FileAccess.file_exists(_dir() + "/m.gguf.part"), "partial file removed on refusal")

	# --- GGUF: free space falls under the floor mid-download -> abort, .part removed
	var m = Mock.new()
	t.check(m.start(), "mock server listening")
	var chunks: Array = []
	for i in 8:
		chunks.append("x".repeat(4096))
	m.routes["/test-org/space-test/resolve/main/m.gguf"] = {"status": 200, "type": "application/octet-stream", "chunks": chunks, "delay_frames": 2}
	d.hf_base = m.url()
	d.space_poll_bytes = 1
	d.abort_floor = HUGE
	var r2: Dictionary = await d.download_gguf(_entry(1 << 20))
	t.check(not r2.ok and r2.get("no_space", false) and String(r2.error).contains("aborted: free disk space"), "mid-download abort: " + String(r2.error))
	t.check(not FileAccess.file_exists(_dir() + "/m.gguf.part") and not FileAccess.file_exists(_dir() + "/m.gguf"), "partial removed after mid-download abort")

	# --- GGUF: normal download still works and keeps the file
	d.abort_floor = 0
	d.space_poll_bytes = 64 * 1024 * 1024
	var r3: Dictionary = await d.download_gguf(_entry(8 * 4096))
	t.check(r3.ok and FileAccess.file_exists(_dir() + "/m.gguf"), "download completes when space is fine: " + String(r3.get("error", "")))
	_cleanup()

	# --- Ollama: refused up front (local server), and mid-pull abort cleans new partial blobs
	var old_env := OS.get_environment("OLLAMA_MODELS")
	var store := ProjectSettings.globalize_path("user://test_ollama_store")
	DirAccess.make_dir_recursive_absolute(store.path_join("blobs"))
	OS.set_environment("OLLAMA_MODELS", store)
	d.ollama_url = m.url()
	var r4: Dictionary = await d.ollama_pull("tiny:1b", 5000, HUGE)
	t.check(not r4.ok and r4.get("no_space", false) and m.requests.filter(func(q): return q.path == "/api/pull").is_empty(), "ollama pull refused before contacting the server")
	_write(store.path_join("blobs/sha256-abc-partial"), "p")
	_write(store.path_join("blobs/sha256-def"), "complete blob")
	m.routes["/api/pull"] = {"status": 200, "type": "application/x-ndjson", "delay_frames": 2, "chunks": [
		'{"status":"pulling abc","total":1000,"completed":10}\n', '{"status":"pulling abc","total":1000,"completed":500}\n',
		'{"status":"success"}\n']}
	d.abort_floor = HUGE
	d.space_poll_bytes = 1
	var r5: Dictionary = await d.ollama_pull("tiny:1b", 5000, 0)
	t.check(not r5.ok and r5.get("no_space", false) and String(r5.error).contains("removed 1 partial blob"), "ollama mid-pull abort: " + String(r5.error))
	t.check(not FileAccess.file_exists(store.path_join("blobs/sha256-abc-partial")), "ollama partial blob removed")
	t.check(FileAccess.file_exists(store.path_join("blobs/sha256-def")), "complete blobs untouched")
	DirAccess.remove_absolute(store.path_join("blobs/sha256-def"))
	DirAccess.remove_absolute(store.path_join("blobs"))
	DirAccess.remove_absolute(store)
	OS.set_environment("OLLAMA_MODELS", old_env)
	m.stop()
	return true

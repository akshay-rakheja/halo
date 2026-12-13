class_name AiModelDownloader
extends RefCounted
## Model acquisition + backend management for the model picker.
##   * detect_backends(): which of ollama / llama-server / mlx are installed and running
##   * ollama_pull(tag): POST /api/pull with streaming progress
##   * download_gguf(entry): resumable HTTP download from Hugging Face to user://models/
##   * spawn_llama_server(gguf_path): start llama-server on a free port, wait for /health
##   * ensure(entry, backend): do whatever is needed and return a controller config
## Disk space: a download is refused unless `min_free_after` bytes would stay free once it
## completes, and aborted if free space falls under `abort_floor` while it runs. A download
## that fails for space removes its partial files, so a failed attempt never leaves the disk
## fuller than it found it. (Network failures keep the .part for resume.)
## All network calls are non-blocking coroutines (see AiHttp).

signal progress(id: String, done_bytes: int, total_bytes: int, status: String)
signal finished(id: String, ok: bool, error: String)

const _Http = preload("res://ai/net/ai_http.gd")
const _Catalog = preload("res://ai/model_catalog.gd")

const HF_BASE := "https://huggingface.co"
const SEARCH_PATHS := ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "~/.local/bin"]

var catalog = _Catalog.new()
var ollama_url := "http://127.0.0.1:11434"
var cancelled := false
var spawned_pids: Array = []

const GIB := 1024 * 1024 * 1024
## Refuse a download unless this much stays free after it completes.
var min_free_after: int = 2 * GIB
## Abort a running download when free space drops under this.
var abort_floor: int = GIB / 2
## How often (bytes received) a running download re-checks free space.
var space_poll_bytes: int = 64 * 1024 * 1024
## Hugging Face base URL (tests point it at a mock server).
var hf_base := HF_BASE


func cancel() -> void:
	cancelled = true


# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

static func find_executable(names: Array) -> String:
	var dirs: Array = []
	for d in OS.get_environment("PATH").split(":" if OS.get_name() != "Windows" else ";", false):
		dirs.append(d)
	for d in SEARCH_PATHS:
		dirs.append(String(d).replace("~", OS.get_environment("HOME")))
	for d in dirs:
		for n in names:
			var p := "%s/%s" % [d, n]
			if FileAccess.file_exists(p):
				return p
			if OS.get_name() == "Windows" and FileAccess.file_exists(p + ".exe"):
				return p + ".exe"
	return ""


## Returns {"ollama": {installed, running, version, models[]}, "llama_server": {installed, path, running, url},
##          "mlx": {installed, path, running, url}}
func detect_backends(llama_url: String = "http://127.0.0.1:8080", mlx_url: String = "http://127.0.0.1:8081") -> Dictionary:
	var out := {}
	var ol := {"installed": find_executable(["ollama"]) != "", "running": false, "version": "", "models": [], "url": ollama_url}
	var v: Dictionary = await _Http.get_json(_Http.join_url(ollama_url, "/api/version"), 1500)
	if v.ok and typeof(v.json) == TYPE_DICTIONARY:
		ol.running = true
		ol.version = String(v.json.get("version", ""))
		var tags: Dictionary = await _Http.get_json(_Http.join_url(ollama_url, "/api/tags"), 3000)
		if tags.ok and typeof(tags.json) == TYPE_DICTIONARY:
			for m in tags.json.get("models", []):
				ol.models.append(String(m.get("name", "")))
	out["ollama"] = ol
	var lp := find_executable(["llama-server"])
	var lh: Dictionary = await _Http.get_json(_Http.join_url(llama_url, "/health"), 1500)
	out["llama_server"] = {"installed": lp != "", "path": lp, "running": lh.ok, "url": llama_url}
	var mp := find_executable(["mlx_lm.server"])
	var mh: Dictionary = await _Http.get_json(_Http.join_url(mlx_url, "/v1/models"), 1500)
	out["mlx"] = {"installed": mp != "", "path": mp, "running": mh.ok, "url": mlx_url}
	return out


# ---------------------------------------------------------------------------
# Disk space
# ---------------------------------------------------------------------------

## Free bytes on the volume holding `path` (user://, res:// or absolute; the nearest existing
## parent directory is used). -1 when unknown.
static func free_bytes(path: String) -> int:
	var p := ProjectSettings.globalize_path(path) if path.contains("://") else path
	while p != "" and not DirAccess.dir_exists_absolute(p):
		var up := p.get_base_dir()
		if up == p:
			break
		p = up
	var d := DirAccess.open(p if p != "" else "/")
	if d == null:
		return -1
	return int(d.get_space_left())


## {"ok", "free", "needed", "error"}: ok when `needed` more bytes still leave `min_free_after`
## free at `path`. Unknown free space (-1) does not block.
func check_space(needed: int, path: String) -> Dictionary:
	var free := free_bytes(path)
	var ok := free < 0 or free - maxi(needed, 0) >= min_free_after
	var err := "" if ok else "not enough disk space: %s needs %s plus a %s safety margin, but only %s is free (%s)" % [
		"the download" if needed > 0 else "it", _gb(needed), _gb(min_free_after), _gb(free), ProjectSettings.globalize_path(path) if path.contains("://") else path]
	return {"ok": ok, "free": free, "needed": needed, "error": err}


static func _gb(n: int) -> String:
	return "%.2f GB" % (float(n) / 1e9)


## Ollama's model store (OLLAMA_MODELS, default ~/.ollama/models). Only meaningful when the
## Ollama server is local.
static func ollama_models_dir() -> String:
	var env := OS.get_environment("OLLAMA_MODELS")
	if env != "":
		return env
	return OS.get_environment("HOME").path_join(".ollama/models")


func _ollama_is_local() -> bool:
	return ollama_url.contains("127.0.0.1") or ollama_url.contains("localhost")


## Deletes Ollama `*-partial*` blobs modified since `since_unix` (left behind by a pull we
## aborted for space). Returns the number of files removed.
static func clean_ollama_partials(since_unix: int) -> int:
	var dir := ollama_models_dir().path_join("blobs")
	var d := DirAccess.open(dir)
	if d == null:
		return 0
	var n := 0
	for f in d.get_files():
		if f.contains("-partial") and FileAccess.get_modified_time(dir.path_join(f)) >= since_unix:
			if DirAccess.remove_absolute(dir.path_join(f)) == OK:
				n += 1
	return n


# ---------------------------------------------------------------------------
# Ollama
# ---------------------------------------------------------------------------

func ollama_has(tag: String) -> bool:
	var tags: Dictionary = await _Http.get_json(_Http.join_url(ollama_url, "/api/tags"), 3000)
	if not tags.ok or typeof(tags.json) != TYPE_DICTIONARY:
		return false
	for m in tags.json.get("models", []):
		var n := String(m.get("name", ""))
		if n == tag or n == tag + ":latest":
			return true
	return false


## Streams /api/pull progress. Returns {"ok", "error"}. `expected_bytes` (catalog size) enables
## the free-space check when the Ollama server is local; the pull is also aborted (and its
## partial blobs removed) if free space falls under `abort_floor` while it runs.
func ollama_pull(tag: String, timeout_ms: int = 3600000, expected_bytes: int = 0) -> Dictionary:
	cancelled = false
	var local := _ollama_is_local()
	var store := ollama_models_dir()
	if local and expected_bytes > 0:
		var sp := check_space(expected_bytes, store)
		if not sp.ok:
			finished.emit(tag, false, sp.error)
			return {"ok": false, "error": sp.error, "no_space": true}
	var started := int(Time.get_unix_time_from_system()) - 2
	var st := {"error": "", "success": false, "no_space": false, "next_check": 0}
	var on_line := func(line: String) -> void:
		var ev: Variant = _Http.parse_json(line)
		if typeof(ev) != TYPE_DICTIONARY:
			return
		if ev.has("error"):
			st.error = String(ev.error)
			if st.error.to_lower().contains("no space"):
				st.no_space = true
			return
		var status := String(ev.get("status", ""))
		var done := int(ev.get("completed", 0))
		progress.emit(tag, done, int(ev.get("total", 0)), status)
		if status == "success":
			st.success = true
		if local and done >= int(st.next_check):
			st.next_check = done + space_poll_bytes
			var free := free_bytes(store)
			if free >= 0 and free < abort_floor:
				st.no_space = true
				st.error = "aborted: free disk space fell to %s (floor %s)" % [_gb(free), _gb(abort_floor)]
	var r: Dictionary = await _Http.post_json(_Http.join_url(ollama_url, "/api/pull"), {"model": tag, "stream": true},
		timeout_ms, PackedStringArray(), {"on_line": on_line,
		"should_abort": func() -> bool: return cancelled or st.no_space})
	var ok: bool = r.ok and st.success and not st.no_space
	var err: String = st.error if st.error != "" else ("" if ok else String(r.error))
	if st.no_space and local:
		var n := clean_ollama_partials(started)
		err += " (removed %d partial blob(s))" % n
	finished.emit(tag, ok, err)
	return {"ok": ok, "error": err, "no_space": st.no_space}


# ---------------------------------------------------------------------------
# GGUF download (resumable)
# ---------------------------------------------------------------------------

## Downloads every file of entry.hf into user://models/<repo>/ . Partial files are
## kept as *.part and resumed with an HTTP Range request.
func download_gguf(entry: Dictionary, timeout_ms: int = 6 * 3600000) -> Dictionary:
	cancelled = false
	if not entry.has("hf"):
		return {"ok": false, "error": "no_hf_source"}
	if entry.get("placeholder", false):
		var e0 := "placeholder model (repo %s not published yet)" % entry.hf.repo
		finished.emit(entry.id, false, e0)
		return {"ok": false, "error": e0}
	var files: Array = entry.hf.get("files", [entry.hf.file])
	var dir := "%s/%s" % [_Catalog.MODELS_DIR, _Catalog._slug(entry.hf.repo)]
	var grand_total := int(entry.hf.get("size_bytes", 0))
	if grand_total > 0:
		var sp := check_space(grand_total - _bytes_present(dir, files), dir)
		if not sp.ok:
			var removed := clean_partials(entry)
			if removed > 0:
				sp.error += " (removed %d partial file(s))" % removed
			finished.emit(entry.id, false, sp.error)
			return {"ok": false, "error": sp.error, "no_space": true}
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var done_before := 0
	for f in files:
		var url := "%s/%s/resolve/main/%s" % [hf_base, entry.hf.repo, String(f).uri_encode().replace("%2F", "/")]
		var r := await download_file(url, "%s/%s" % [dir, f], entry.id, done_before, grand_total, timeout_ms)
		if not r.ok:
			if r.get("no_space", false):
				var removed := clean_partials(entry)
				r.error = String(r.error) + " (removed %d partial file(s))" % removed
			finished.emit(entry.id, false, r.error)
			return r
		done_before += int(r.bytes)
	finished.emit(entry.id, true, "")
	return {"ok": true, "path": "%s/%s" % [dir, files[0]], "error": ""}


## Bytes already on disk for `files` in `dir` (finished files plus .part files).
static func _bytes_present(dir: String, files: Array) -> int:
	var n := 0
	for f in files:
		for p in ["%s/%s" % [dir, f], "%s/%s.part" % [dir, f]]:
			if FileAccess.file_exists(p):
				var fa := FileAccess.open(p, FileAccess.READ)
				if fa:
					n += fa.get_length()
					fa.close()
	return n


## Deletes this entry's *.part files. Returns how many were removed.
func clean_partials(entry: Dictionary) -> int:
	if not entry.has("hf"):
		return 0
	var dir := "%s/%s" % [_Catalog.MODELS_DIR, _Catalog._slug(entry.hf.repo)]
	var n := 0
	for f in entry.hf.get("files", [entry.hf.file]):
		var p := ProjectSettings.globalize_path("%s/%s.part" % [dir, f])
		if FileAccess.file_exists(p) and DirAccess.remove_absolute(p) == OK:
			n += 1
	return n


func download_file(url: String, dest: String, id: String = "", offset_done: int = 0, grand_total: int = 0,
		timeout_ms: int = 6 * 3600000) -> Dictionary:
	if FileAccess.file_exists(dest):
		var f0 := FileAccess.open(dest, FileAccess.READ)
		var n0 := f0.get_length()
		f0.close()
		return {"ok": true, "bytes": n0, "error": ""}
	var part := dest + ".part"
	var have := 0
	if FileAccess.file_exists(part):
		var fp := FileAccess.open(part, FileAccess.READ)
		have = fp.get_length()
		fp.close()
	var headers := PackedStringArray(["User-Agent: neon-brass-game"])
	if have > 0:
		headers.append("Range: bytes=%d-" % have)
	var token := OS.get_environment("HF_TOKEN")
	if token != "":
		headers.append("Authorization: Bearer " + token)
	var st := {"file": null, "written": have, "total": 0, "last_emit": 0, "error": "", "no_space": false,
		"next_check": have + space_poll_bytes}
	var on_headers := func(status: int, hd: Dictionary) -> void:
		if status == 206:
			st.file = FileAccess.open(part, FileAccess.READ_WRITE)
			st.file.seek_end()
			var cr := String(hd.get("content-range", ""))
			st.total = int(cr.get_slice("/", 1)) if cr.contains("/") else have + int(hd.get("content-length", "0"))
		elif status == 200:
			# Server ignored Range (or fresh download): start over.
			st.file = FileAccess.open(part, FileAccess.WRITE)
			st.written = 0
			st.total = int(hd.get("content-length", "0"))
		elif status == 416:
			st.total = have  # already complete
	var on_chunk := func(chunk: PackedByteArray) -> void:
		if st.file == null:
			return
		if st.no_space:
			return
		if not st.file.store_buffer(chunk) or st.file.get_error() != OK:
			st.no_space = true
			st.error = "write failed (%s); disk full?" % error_string(st.file.get_error())
			return
		st.written += chunk.size()
		if int(st.written) >= int(st.next_check):
			st.next_check = int(st.written) + space_poll_bytes
			var free := free_bytes(part.get_base_dir())
			if free >= 0 and free < abort_floor:
				st.no_space = true
				st.error = "aborted: free disk space fell to %s (floor %s)" % [_gb(free), _gb(abort_floor)]
				return
		var now := Time.get_ticks_msec()
		if now - int(st.last_emit) > 250:
			st.last_emit = now
			var tot: int = grand_total if grand_total > 0 else int(st.total)
			progress.emit(id, offset_done + int(st.written), tot, "downloading")
	var r: Dictionary = await _Http.request(HTTPClient.METHOD_GET, url, headers, "",
		{"timeout_ms": timeout_ms, "on_headers": on_headers, "on_chunk": on_chunk,
		"should_abort": func() -> bool: return cancelled or st.no_space, "read_chunk_size": 1 << 20})
	if st.file != null:
		st.file.flush()
		st.file.close()
	if st.no_space:
		return {"ok": false, "bytes": int(st.written), "error": String(st.error), "no_space": true}
	if r.status == 416 or (r.ok and (int(st.total) == 0 or int(st.written) >= int(st.total))):
		DirAccess.rename_absolute(ProjectSettings.globalize_path(part), ProjectSettings.globalize_path(dest))
		return {"ok": true, "bytes": int(st.written), "error": ""}
	var err := String(r.error)
	if r.ok:
		err = "incomplete (%d/%d bytes); call again to resume" % [st.written, st.total]
	return {"ok": false, "bytes": int(st.written), "error": err}


# ---------------------------------------------------------------------------
# llama-server process
# ---------------------------------------------------------------------------

static func free_port(start: int = 8080, end: int = 8199) -> int:
	for p in range(start, end + 1):
		var s := TCPServer.new()
		if s.listen(p, "127.0.0.1") == OK:
			s.stop()
			return p
	return -1


## Starts llama-server for a GGUF (user:// or absolute path). Waits until /health is OK.
## Returns {"ok", "pid", "port", "base_url", "error"}.
func spawn_llama_server(gguf_path: String, port: int = 0, ctx_size: int = 8192, extra_args: Array = [],
		wait_ms: int = 180000) -> Dictionary:
	var bin := find_executable(["llama-server"])
	if bin == "":
		return {"ok": false, "error": "llama-server not found in PATH"}
	if port <= 0:
		port = free_port()
	var abs_path := ProjectSettings.globalize_path(gguf_path) if gguf_path.begins_with("user://") or gguf_path.begins_with("res://") else gguf_path
	# --log-disable keeps the server's logs off our stdout (the runner prints a JSON summary there).
	var args := ["-m", abs_path, "--host", "127.0.0.1", "--port", str(port), "-c", str(ctx_size), "--jinja", "--log-disable"]
	args.append_array(extra_args)
	var pid := OS.create_process(bin, args)
	if pid <= 0:
		return {"ok": false, "error": "create_process failed"}
	spawned_pids.append(pid)
	var url := "http://127.0.0.1:%d" % port
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < wait_ms:
		if not OS.is_process_running(pid):
			return {"ok": false, "pid": pid, "error": "llama-server exited (bad model path or port in use?)"}
		var h: Dictionary = await _Http.get_json(url + "/health", 1000)
		if h.ok:
			return {"ok": true, "pid": pid, "port": port, "base_url": url, "error": ""}
		var tree := Engine.get_main_loop() as SceneTree
		if tree:
			await tree.create_timer(0.5).timeout
	return {"ok": false, "pid": pid, "error": "llama-server did not become healthy in time"}


func stop_spawned() -> void:
	for pid in spawned_pids:
		if OS.is_process_running(pid):
			OS.kill(pid)
	spawned_pids.clear()


## High level: make `entry` usable on `backend`; returns a §6 controller config or {"error"}.
func ensure(entry: Dictionary, backend: String = "ollama") -> Dictionary:
	match backend:
		"ollama":
			var tag := String(entry.get("ollama", ""))
			if tag == "":
				return {"error": "no ollama tag for " + entry.id}
			if not await ollama_has(tag):
				var r := await ollama_pull(tag, 3600000, int(float(entry.get("size_gb", 0)) * 1e9))
				if not r.ok:
					return {"error": r.error}
			return catalog.controller_config(entry.id, "ollama", ollama_url)
		"llama_server":
			var d := await download_gguf(entry)
			if not d.ok:
				return {"error": d.error}
			var s := await spawn_llama_server(d.path)
			if not s.ok:
				return {"error": s.error}
			var cfg: Dictionary = catalog.controller_config(entry.id, "llama_server", s.base_url)
			cfg["server_pid"] = s.pid
			return cfg
	return {"error": "unsupported backend " + backend}

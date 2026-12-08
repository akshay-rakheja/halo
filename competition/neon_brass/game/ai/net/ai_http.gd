class_name AiHttp
extends RefCounted
## Non-blocking HTTP(S) helper built on HTTPClient. Every call is a coroutine
## that yields one frame (SceneTree.process_frame) per poll, so the game never
## stalls while a model thinks or a model file downloads.
##
## Works from game code and from `-s` SceneTree scripts (headless CLI).
## Supports streaming (line callback or raw chunk callback), abort by deadline
## or by a Callable, redirects, and Range requests (download resume).

const DEFAULT_TIMEOUT_MS := 30000


## Parse "http(s)://host[:port]/path?q" into parts.
static func parse_url(url: String) -> Dictionary:
	var scheme := "http"
	var rest := url
	var i := url.find("://")
	if i >= 0:
		scheme = url.substr(0, i).to_lower()
		rest = url.substr(i + 3)
	var slash := rest.find("/")
	var hostport := rest if slash < 0 else rest.substr(0, slash)
	var path := "/" if slash < 0 else rest.substr(slash)
	var host := hostport
	var port := 443 if scheme == "https" else 80
	var colon := hostport.rfind(":")
	if colon > 0 and not hostport.ends_with("]"):
		host = hostport.substr(0, colon)
		port = int(hostport.substr(colon + 1))
	return {"scheme": scheme, "host": host, "port": port, "path": path,
		"origin": "%s://%s:%d" % [scheme, host, port]}


static func join_url(base_url: String, path: String) -> String:
	var b := base_url.strip_edges()
	while b.ends_with("/"):
		b = b.substr(0, b.length() - 1)
	if not path.begins_with("/"):
		path = "/" + path
	return b + path


## Quiet JSON parse: returns null on error instead of printing engine errors.
static func parse_json(text: String) -> Variant:
	if text.strip_edges() == "":
		return null
	var j := JSON.new()
	if j.parse(text) != OK:
		return null
	return j.data


static func _tree() -> SceneTree:
	return Engine.get_main_loop() as SceneTree


static func _wait_frame() -> void:
	var t := _tree()
	if t != null:
		await t.process_frame
	else:
		OS.delay_msec(2)


## Perform a request.
## opts:
##   timeout_ms: int        hard deadline for the whole request (default 30 s)
##   on_line: Callable(String)          called per '\n'-terminated line (streaming APIs)
##   on_chunk: Callable(PackedByteArray) called per body chunk (downloads); body not buffered
##   on_headers: Callable(status:int, headers:Dictionary) once, before the body (final hop only)
##   should_abort: Callable() -> bool  polled every frame
##   max_redirects: int (default 5)
##   read_chunk_size: int (default 65536)
## Returns {"ok":bool, "status":int, "headers":Dictionary(lowercase keys), "body":String,
##          "error":String, "aborted":bool, "timed_out":bool, "elapsed_ms":int, "url":String(final)}
static func request(method: int, url: String, headers: PackedStringArray = PackedStringArray(),
		body: String = "", opts: Dictionary = {}) -> Dictionary:
	var t0 := Time.get_ticks_msec()
	var timeout_ms: int = int(opts.get("timeout_ms", DEFAULT_TIMEOUT_MS))
	var max_redirects: int = int(opts.get("max_redirects", 5))
	var cur_url := url
	var res: Dictionary = {}
	for _hop in range(max_redirects + 1):
		res = await _request_once(method, cur_url, headers, body, opts, t0, timeout_ms)
		var st: int = res.get("status", 0)
		if st in [301, 302, 303, 307, 308] and res.headers.has("location"):
			var loc: String = res.headers["location"]
			if loc.begins_with("/"):
				loc = parse_url(cur_url).origin + loc
			if parse_url(loc).host != parse_url(cur_url).host:
				# Never forward credentials to another host (e.g. HF -> CDN).
				var kept := PackedStringArray()
				for h in headers:
					if not h.to_lower().begins_with("authorization:"):
						kept.append(h)
				headers = kept
			cur_url = loc
			if st == 303:
				method = HTTPClient.METHOD_GET
				body = ""
			continue
		break
	res["elapsed_ms"] = Time.get_ticks_msec() - t0
	res["url"] = cur_url
	return res


static func _request_once(method: int, url: String, headers: PackedStringArray, body: String,
		opts: Dictionary, t0: int, timeout_ms: int) -> Dictionary:
	var out := {"ok": false, "status": 0, "headers": {}, "body": "", "error": "",
		"aborted": false, "timed_out": false}
	var u := parse_url(url)
	var on_line: Callable = opts.get("on_line", Callable())
	var on_chunk: Callable = opts.get("on_chunk", Callable())
	var should_abort: Callable = opts.get("should_abort", Callable())
	var c := HTTPClient.new()
	c.read_chunk_size = int(opts.get("read_chunk_size", 65536))
	var tls: TLSOptions = TLSOptions.client() if u.scheme == "https" else null
	var err := c.connect_to_host(u.host, u.port, tls)
	if err != OK:
		out.error = "connect_failed:%d" % err
		return out

	var check := func() -> String:
		if Time.get_ticks_msec() - t0 > timeout_ms:
			return "timeout"
		if should_abort.is_valid() and should_abort.call():
			return "aborted"
		return ""

	# Connect.
	while c.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		c.poll()
		var why: String = check.call()
		if why != "":
			c.close()
			return _fail(out, why)
		await _wait_frame()
	if c.get_status() != HTTPClient.STATUS_CONNECTED:
		out.error = "connect_failed:status_%d" % c.get_status()
		c.close()
		return out

	var hdrs := PackedStringArray(headers)
	err = c.request(method, u.path, hdrs, body)
	if err != OK:
		out.error = "request_failed:%d" % err
		c.close()
		return out
	while c.get_status() == HTTPClient.STATUS_REQUESTING:
		c.poll()
		var why2: String = check.call()
		if why2 != "":
			c.close()
			return _fail(out, why2)
		await _wait_frame()
	if not c.has_response():
		out.error = "no_response:status_%d" % c.get_status()
		c.close()
		return out

	out.status = c.get_response_code()
	var hd := {}
	for line in c.get_response_headers():
		var k := line.find(":")
		if k > 0:
			hd[line.substr(0, k).strip_edges().to_lower()] = line.substr(k + 1).strip_edges()
	out.headers = hd
	var is_redirect: bool = out.status in [301, 302, 303, 307, 308] and hd.has("location")
	var on_headers: Callable = opts.get("on_headers", Callable())
	if on_headers.is_valid() and not is_redirect:
		on_headers.call(out.status, hd)

	var buf := PackedByteArray()      # whole body (when not streaming to on_chunk)
	var linebuf := PackedByteArray()  # pending partial line
	while c.get_status() == HTTPClient.STATUS_BODY:
		c.poll()
		var got_any := false
		while c.get_status() == HTTPClient.STATUS_BODY:
			var chunk := c.read_response_body_chunk()
			if chunk.is_empty():
				break
			got_any = true
			if is_redirect:
				continue
			if on_chunk.is_valid() and out.status < 400:
				on_chunk.call(chunk)
			else:
				buf.append_array(chunk)
			if on_line.is_valid() and out.status < 400:
				linebuf.append_array(chunk)
				var nl := linebuf.find(10)
				while nl >= 0:
					var line_bytes := linebuf.slice(0, nl)
					linebuf = linebuf.slice(nl + 1)
					on_line.call(line_bytes.get_string_from_utf8())
					nl = linebuf.find(10)
			if c.get_status() != HTTPClient.STATUS_BODY:
				break
		var why3: String = check.call()
		if why3 != "":
			out.body = buf.get_string_from_utf8()
			c.close()
			return _fail(out, why3)
		if not got_any:
			await _wait_frame()
	if on_line.is_valid() and not linebuf.is_empty() and out.status < 400:
		on_line.call(linebuf.get_string_from_utf8())
	out.body = buf.get_string_from_utf8()
	out.ok = out.status >= 200 and out.status < 300
	if not out.ok and out.error == "":
		out.error = "http_%d" % out.status
	c.close()
	return out


static func _fail(out: Dictionary, why: String) -> Dictionary:
	out.ok = false
	out.error = why
	out.aborted = why == "aborted"
	out.timed_out = why == "timeout"
	return out


## Convenience: GET returning parsed JSON (or null) in "json".
static func get_json(url: String, timeout_ms: int = 5000, headers: PackedStringArray = PackedStringArray()) -> Dictionary:
	var r := await request(HTTPClient.METHOD_GET, url, headers, "", {"timeout_ms": timeout_ms})
	r["json"] = parse_json(r.body) if r.ok and r.body != "" else null
	return r


static func post_json(url: String, payload: Variant, timeout_ms: int = 30000,
		headers: PackedStringArray = PackedStringArray(), opts: Dictionary = {}) -> Dictionary:
	var h := PackedStringArray(["Content-Type: application/json"])
	h.append_array(headers)
	var o := opts.duplicate()
	o["timeout_ms"] = timeout_ms
	var r := await request(HTTPClient.METHOD_POST, url, h, JSON.stringify(payload), o)
	r["json"] = parse_json(r.body) if r.body != "" and not o.has("on_line") else null
	return r

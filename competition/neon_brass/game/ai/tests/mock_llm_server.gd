extends RefCounted
## Tiny in-process HTTP server for client tests (no external processes).
## Serves canned responses by path; supports slow streaming to test abort.

var server := TCPServer.new()
var port := 0
var routes: Dictionary = {}   # path -> {"status": int, "headers": [..], "chunks": [String], "delay_frames": int}
var requests: Array = []      # [{"method","path","headers","body"}]
var _conns: Array = []
var running := false


func start() -> bool:
	for p in range(18700, 18800):
		if server.listen(p, "127.0.0.1") == OK:
			port = p
			running = true
			_loop()
			return true
	return false


func stop() -> void:
	running = false
	server.stop()


func url() -> String:
	return "http://127.0.0.1:%d" % port


func _loop() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	while running:
		if server.is_connection_available():
			_serve(server.take_connection())
		await tree.process_frame


func _serve(peer: StreamPeerTCP) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var buf := PackedByteArray()
	var header_end := -1
	var content_len := 0
	var t0 := Time.get_ticks_msec()
	while running and Time.get_ticks_msec() - t0 < 5000:
		peer.poll()
		var n := peer.get_available_bytes()
		if n > 0:
			buf.append_array(peer.get_data(n)[1])
		var s := buf.get_string_from_utf8()
		if header_end < 0:
			header_end = s.find("\r\n\r\n")
			if header_end >= 0:
				for line in s.substr(0, header_end).split("\r\n"):
					if line.to_lower().begins_with("content-length:"):
						content_len = int(line.substr(15).strip_edges())
		if header_end >= 0 and buf.size() >= header_end + 4 + content_len:
			break
		await tree.process_frame
	var text := buf.get_string_from_utf8()
	var first := text.get_slice("\r\n", 0)
	var path := first.get_slice(" ", 1)
	requests.append({"method": first.get_slice(" ", 0), "path": path,
		"headers": text.substr(0, header_end), "body": text.substr(header_end + 4)})
	var r: Dictionary = routes.get(path, {"status": 404, "chunks": ["not found"]})
	var body_chunks: Array = r.get("chunks", [])
	var head := "HTTP/1.1 %d X\r\nConnection: close\r\nContent-Type: %s\r\n" % [int(r.get("status", 200)), String(r.get("type", "application/json"))]
	for h in r.get("headers", []):
		head += h + "\r\n"
	var delay := int(r.get("delay_frames", 0))
	if delay == 0:
		var all := "".join(PackedStringArray(body_chunks))
		head += "Content-Length: %d\r\n\r\n" % all.to_utf8_buffer().size()
		peer.put_data((head + all).to_utf8_buffer())
	else:
		head += "Transfer-Encoding: chunked\r\n\r\n"
		peer.put_data(head.to_utf8_buffer())
		for c in body_chunks:
			for _i in delay:
				await tree.process_frame
			if not running or peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
				return
			var b: PackedByteArray = String(c).to_utf8_buffer()
			peer.put_data(("%x\r\n" % b.size()).to_utf8_buffer() + b + "\r\n".to_utf8_buffer())
		peer.put_data("0\r\n\r\n".to_utf8_buffer())
	for _i in 3:
		await tree.process_frame
	peer.disconnect_from_host()

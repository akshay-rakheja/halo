extends RefCounted
## Hand-written §9 observations used until the SIM lane's Sim lands.

const DIR := "res://ai/dev/fixtures/"


static func load_fixture(name: String) -> Dictionary:
	var path := DIR + name + (".json" if not name.ends_with(".json") else "")
	var j := JSON.new()
	if j.parse(FileAccess.get_file_as_string(path)) != OK:
		push_error("bad fixture " + path)
		return {}
	return _intify(j.data)


## JSON numbers parse as float in Godot; the real Sim emits ints for ids/ticks.
## Convert integral floats back to int so fixtures look like Sim.observe().
static func _intify(v: Variant) -> Variant:
	match typeof(v):
		TYPE_FLOAT:
			return int(v) if v == floor(v) and absf(v) < 1e9 and not _keep_float else v
		TYPE_ARRAY:
			var a: Array = []
			for e in v:
				a.append(_intify(e))
			return a
		TYPE_DICTIONARY:
			var d := {}
			for k in v:
				d[k] = _intify(v[k]) if not (k in ["x", "y"] and typeof(v[k]) == TYPE_FLOAT) else v[k]
			return d
	return v


static var _keep_float := false

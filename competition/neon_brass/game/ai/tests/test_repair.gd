extends RefCounted
## repair.gd against an observation shaped like the real sim's (game/sim/sim.gd observe()).

const Repair = preload("res://ai/repair.gd")

const OBS := {
	"tick": 900, "faction": "hackers",
	"own": {
		"hq": {"id": 1, "x": 10.0, "y": 10.0, "queue": []},
		"buildings": [{"id": 26, "type": "barracks", "x": 13.5, "y": 10.5, "done": true, "queue": []}],
		"units": [
			{"id": 3, "type": "worker", "x": 12.0, "y": 8.0, "state": "gathering"},
			{"id": 4, "type": "worker", "x": 11.0, "y": 9.0, "state": "idle"},
		],
	},
	"visible_resources": [{"id": 11, "x": 14.0, "y": 6.0, "amount": 900}],
	"available": {"train": {"1": ["worker"], "26": ["infantry"]}, "build": ["barracks", "factory"],
		"build_spots": {"3x3": [[16, 9], [9, 14]]}},
}


func _fix(name: String, args: Dictionary) -> Dictionary:
	return Repair.repair({"name": name, "arguments": args}, OBS)


func run(t) -> bool:
	# Flat call (no arguments wrapper): repair keeps the arguments that sit beside the name.
	var fl := Repair.repair({"name": "train", "building": 26, "unit": "worker"}, OBS)
	t.eq(fl.call.arguments.building, 1, "flat call: worker at a barracks -> hq")
	var r := _fix("train", {"building": 26, "unit": "worker"})
	t.eq(r.call.arguments.building, 1, "worker at a barracks -> hq")
	t.eq(r.repairs, ["train.building 26 cannot train worker -> 1"], "train redirect logged")
	r = _fix("train", {"building": 26, "unit": "infantry"})
	t.eq(r.repairs, [], "valid train untouched")
	r = _fix("train", {"building": "barracks", "unit": "infantry"})
	t.eq(r.call.arguments.building, 26, "type name -> barracks id")

	r = _fix("build", {"unit": 4, "building": "barracks", "x": 11, "y": 9})
	t.eq([r.call.arguments.x, r.call.arguments.y], [16, 9], "off-list spot snaps to nearest suggested spot")
	t.eq(r.repairs, ["build (11,9) -> suggested spot (16,9)"], "snap logged")
	r = _fix("build", {"unit": 4, "building": "factory", "x": 16, "y": 9})
	t.eq(r.repairs, [], "suggested spot untouched")
	var no_spots: Dictionary = OBS.duplicate(true)
	no_spots.available.erase("build_spots")
	r = Repair.repair({"name": "build", "arguments": {"unit": 4, "building": "barracks", "x": 30, "y": 30}}, no_spots)
	t.eq([r.call.arguments.x, r.call.arguments.y], [30, 30], "no spots given -> coordinates left alone")
	return true
